#!/usr/bin/env bash
set -euo pipefail

KEEP_TEMP=0
for arg in "$@"; do
    case "$arg" in
        --keep|-k)
            KEEP_TEMP=1
            ;;
        --help|-h)
            echo "Usage: $0 [--keep|-k]"
            echo "  --keep, -k   Keep temporary fake SD card and extracted overlay directories after test"
            exit 0
            ;;
        *)
            echo "Unknown option: $arg"
            echo "Usage: $0 [--keep|-k]"
            exit 1
            ;;
    esac
done

echo "=== Full End-to-End Dry-Run Test (with Alpine Base Image Download) ==="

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

# Feed automated inputs into build-alpine-ovl.sh:
# c -> custom path -> $FAKE_SD -> Y (download & extract full Alpine RPi aarch64 release) -> SSID -> PSK -> PSK -> RootPW -> RootPW -> Hostname
printf "c\n%s\nY\nTestPOS-WiFi\nTestPassword123\nTestPassword123\nRootPass123\nRootPass123\ntestpi\n" "$FAKE_SD" \
    | ./build-alpine-ovl.sh

echo ""
echo "=== Verifying Full SD Card Contents & Generated Overlay ==="

# 1. Verify Alpine RPi base boot files were downloaded and extracted
[[ -f "$FAKE_SD/boot/vmlinuz-rpi" ]] || { echo "FAIL: boot/vmlinuz-rpi missing"; exit 1; }
[[ -f "$FAKE_SD/boot/initramfs-rpi" ]] || { echo "FAIL: boot/initramfs-rpi missing"; exit 1; }
[[ -f "$FAKE_SD/config.txt" ]] || { echo "FAIL: config.txt missing"; exit 1; }
echo "[OK] Alpine Linux RPi base image extracted (kernel, initramfs, bootloader files)."

# 2. Verify overlay archive & offline APK cache
[[ -f "$FAKE_SD/headless.apkovl.tar.gz" ]] || { echo "FAIL: headless.apkovl.tar.gz missing"; exit 1; }
ls "$FAKE_SD/cache/"socat-*.apk >/dev/null 2>&1 || { echo "FAIL: socat APK missing in cache"; exit 1; }
echo "[OK] Overlay (headless.apkovl.tar.gz) and offline APK cache created."

# 3. Extract overlay and validate POSIX shell syntax & required files
tar -xzf "$FAKE_SD/headless.apkovl.tar.gz" -C "$TMP_CHECK"

REQUIRED_FILES=(
    "etc/hostname"
    "etc/lbu/lbu.conf"
    "etc/modules"
    "etc/printer.conf"
    "etc/crontabs/root"
    "etc/network/interfaces"
    "etc/wpa_supplicant/client.conf"
    "etc/wpa_supplicant/ap.conf"
    "etc/udhcpd.conf"
    "etc/ssh/sshd_config"
    "etc/init.d/rawprint"
    "etc/init.d/firstboot-printer"
    "root/wifi-fallback.sh"
    "root/printer-hotplug.sh"
    "root/print-watchdog.sh"
    "root/set-ip.sh"
    "root/set-printer.sh"
    "root/setup-printer.sh"
)

for req in "${REQUIRED_FILES[@]}"; do
    [[ -f "$TMP_CHECK/$req" ]] || { echo "FAIL: Missing $req inside overlay"; exit 1; }
done
echo "[OK] All ${#REQUIRED_FILES[@]} expected configuration files and scripts present in overlay."

for script in "$TMP_CHECK"/root/*.sh "$TMP_CHECK"/etc/init.d/*; do
    sh -n "$script"
    echo "[OK] POSIX syntax valid: ${script#$TMP_CHECK}"
done

echo ""
echo "=== FULL FAKE SD CARD TEST PASSED ==="
