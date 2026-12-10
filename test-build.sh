#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BUILDER="$SCRIPT_DIR/build-alpine-ovl.sh"

KEEP_TEMP=0
SKIP_BASE_DL=0
for arg in "$@"; do
    case "$arg" in
        --keep|-k)
            KEEP_TEMP=1
            ;;
        --skip-base|--fast)
            SKIP_BASE_DL=1
            ;;
        --help|-h)
            echo "Usage: $0 [--keep|-k] [--fast]"
            echo "  --keep, -k   Keep temporary fake SD card and extracted overlay directories after test"
            echo "  --fast       Skip downloading the full ~60 MB Alpine RPi tarball (tests overlay & APKs only)"
            exit 0
            ;;
        *)
            echo "Unknown option: $arg"
            echo "Usage: $0 [--keep|-k] [--fast]"
            exit 1
            ;;
    esac
done

[[ -f "$BUILDER" ]] || { echo "FAIL: $BUILDER not found"; exit 1; }

echo "=== Full End-to-End Dry-Run Test ==="

FAKE_SD=$(mktemp -d /tmp/fake-sdcard.XXXXXX)
TMP_CHECK=$(mktemp -d /tmp/fake-check.XXXXXX)

cleanup() {
    if [[ "$KEEP_TEMP" -eq 1 ]]; then
        echo ""
        echo "[INFO] --keep specified. Temporary directories preserved:"
        echo "  Fake SD card : $FAKE_SD"
        echo "  Overlay tree : $TMP_CHECK"
    else
        rm -rf "$FAKE_SD" "$TMP_CHECK"
    fi
}
trap cleanup EXIT

DL_ANSWER="Y"
[[ "$SKIP_BASE_DL" -eq 1 ]] && DL_ANSWER="n"

# Feed automated inputs into build-alpine-ovl.sh:
# c -> custom path -> $FAKE_SD -> Y/n -> SSID -> PSK -> PSK -> RootPW -> RootPW -> Hostname
printf "c\n%s\n%s\nTestPOS-WiFi\nTestPassword123\nTestPassword123\nRootPass123\nRootPass123\ntestpi\n" "$FAKE_SD" "$DL_ANSWER" \
    | bash "$BUILDER"

echo ""
echo "=== Verifying Full SD Card Contents & Generated Overlay ==="

# 1. Verify Alpine RPi base boot files (unless --fast was passed)
if [[ "$SKIP_BASE_DL" -eq 0 ]]; then
    [[ -f "$FAKE_SD/boot/vmlinuz-rpi" ]] || { echo "FAIL: boot/vmlinuz-rpi missing"; exit 1; }
    [[ -f "$FAKE_SD/boot/initramfs-rpi" ]] || { echo "FAIL: boot/initramfs-rpi missing"; exit 1; }
    [[ -f "$FAKE_SD/config.txt" ]] || { echo "FAIL: config.txt missing"; exit 1; }
    echo "[OK] Alpine Linux RPi base image extracted (kernel, initramfs, bootloader files)."
fi

# 2. Verify overlay archive & offline APK cache (including resolved dependencies)
[[ -f "$FAKE_SD/headless.apkovl.tar.gz" ]] || { echo "FAIL: headless.apkovl.tar.gz missing"; exit 1; }
ls "$FAKE_SD/cache/"socat-*.apk >/dev/null 2>&1 || { echo "FAIL: socat APK missing in cache"; exit 1; }
ls "$FAKE_SD/cache/"busybox-extras-*.apk >/dev/null 2>&1 || { echo "FAIL: busybox-extras APK missing in cache"; exit 1; }
ls "$FAKE_SD/cache/"libcrypto*.apk >/dev/null 2>&1 || { echo "FAIL: libcrypto dependency APK missing in cache"; exit 1; }
echo "[OK] Overlay (headless.apkovl.tar.gz) and offline APK cache (socat, busybox-extras, libs) created."

# 3. Extract overlay and validate POSIX shell syntax & required files
tar -xzf "$FAKE_SD/headless.apkovl.tar.gz" -C "$TMP_CHECK"

REQUIRED_FILES=(
    "etc/hostname"
    "etc/lbu/lbu.conf"
    "etc/modules"
    "etc/printer.conf"
    "etc/httpd.conf"
    "etc/crontabs/root"
    "etc/network/interfaces"
    "etc/wpa_supplicant/client.conf"
    "etc/wpa_supplicant/ap.conf"
    "etc/dnsmasq.conf"
    "etc/ssh/sshd_config"
    "etc/init.d/rawprint"
    "etc/init.d/miniweb"
    "etc/init.d/firstboot-printer"
    "root/printpi-lib.sh"
    "root/wifi-fallback.sh"
    "root/printer-hotplug.sh"
    "root/print-watchdog.sh"
    "root/set-ip.sh"
    "root/set-printer.sh"
    "root/setup-printer.sh"
    "var/www/index.html"
    "var/www/cgi-bin/config.cgi"
)

for req in "${REQUIRED_FILES[@]}"; do
    [[ -f "$TMP_CHECK/$req" ]] || { echo "FAIL: Missing $req inside overlay"; exit 1; }
done
echo "[OK] All ${#REQUIRED_FILES[@]} expected configuration files, web UI files, and scripts present."

# 4. Verify ZPL, EPL & Manual AP Mode support
grep -q "0a5f" "$TMP_CHECK/root/printpi-lib.sh" || { echo "FAIL: Zebra VID 0a5f missing in printpi-lib.sh"; exit 1; }
grep -q "MODE=AP" "$TMP_CHECK/root/printpi-lib.sh" || { echo "FAIL: Manual AP mode missing in printpi-lib.sh"; exit 1; }
grep -q "ZPL" "$TMP_CHECK/root/set-printer.sh" || { echo "FAIL: ZPL mode missing in set-printer.sh"; exit 1; }
grep -q "EPL" "$TMP_CHECK/root/set-printer.sh" || { echo "FAIL: EPL mode missing in set-printer.sh"; exit 1; }
grep -q "0a5f" "$TMP_CHECK/etc/init.d/rawprint" || { echo "FAIL: Zebra VID 0a5f missing in rawprint"; exit 1; }
echo "[OK] Zebra ZPL/EPL modes and manual AP mode verified."

for script in "$TMP_CHECK"/root/*.sh "$TMP_CHECK"/etc/init.d/* "$TMP_CHECK"/var/www/cgi-bin/*.cgi; do
    sh -n "$script"
    echo "[OK] POSIX syntax valid: ${script#$TMP_CHECK}"
done

echo ""
echo "=== FULL FAKE SD CARD TEST PASSED ==="
