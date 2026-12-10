#!/usr/bin/env bash
set -euo pipefail

echo "=== Alpine Headless Printserver Builder (Linux & macOS | 100% Offline) ==="

# Safe prompt helpers (handle both interactive TTYs and piped stdin in CI/tests)
prompt_read() {
    local prompt_text="$1"
    local var_name="$2"
    local val=""
    if [[ -t 0 ]]; then
        read -rp "$prompt_text" val
    else
        printf "%s" "$prompt_text"
        IFS= read -r val || true
        echo ""
    fi
    printf -v "$var_name" "%s" "$val"
}

prompt_secret() {
    local prompt_text="$1"
    local var_name="$2"
    local val=""
    if [[ -t 0 ]]; then
        read -rsp "$prompt_text" val
        echo ""
    else
        printf "%s" "$prompt_text"
        IFS= read -r val || true
        echo ""
    fi
    printf -v "$var_name" "%s" "$val"
}

# ------------------------------------------------------------------------------
# 1. Interactive Target / SD Card Selection (Linux & macOS)
# ------------------------------------------------------------------------------
CANDIDATES=()
for base in /Volumes /media /run/media /mnt; do
    if [[ -d "$base" ]]; then
        for d in "$base"/* "$base"/*/*; do
            if [[ -d "$d" && -w "$d" && "$d" != "/Volumes/Macintosh HD" ]]; then
                CANDIDATES+=("$d")
            fi
        done
    fi
done

echo ""
echo "Select target directory (SD card boot partition):"
echo "  [0] Current directory ($(pwd))"
idx=1
for c in "${CANDIDATES[@]}"; do
    echo "  [$idx] $c"
    idx=$((idx + 1))
done
echo "  [c] Enter custom path"

TARGET_DIR=""
while [[ -z "$TARGET_DIR" ]]; do
    prompt_read "Target selection [0]: " CHOICE
    CHOICE="${CHOICE:-0}"
    if [[ "$CHOICE" == "0" ]]; then
        TARGET_DIR="."
    elif [[ "$CHOICE" == "c" || "$CHOICE" == "C" ]]; then
        prompt_read "Custom path: " CUSTOM_PATH
        if [[ -d "$CUSTOM_PATH" && -w "$CUSTOM_PATH" ]]; then
            TARGET_DIR="$CUSTOM_PATH"
        else
            echo "Directory does not exist or is not writable."
        fi
    elif [[ "$CHOICE" =~ ^[0-9]+$ ]] && (( CHOICE >= 1 && CHOICE <= ${#CANDIDATES[@]} )); then
        TARGET_DIR="${CANDIDATES[$((CHOICE - 1))]}"
    else
        echo "Invalid selection."
    fi
done

echo "Using target: $TARGET_DIR"
echo ""

# ------------------------------------------------------------------------------
# 2. Optional: Download & Extract Alpine Linux RPi Base Image to SD Card
# ------------------------------------------------------------------------------
if [[ ! -f "$TARGET_DIR/boot/vmlinuz-rpi" ]]; then
    prompt_read "Alpine Linux base files not found on $TARGET_DIR. Download & extract latest RPi aarch64 release? [Y/n]: " DL_BASE
    DL_BASE="${DL_BASE:-Y}"
    if [[ "$DL_BASE" =~ ^[YyJj]$ ]]; then
        RPI_REL_URL="https://dl-cdn.alpinelinux.org/alpine/latest-stable/releases/aarch64"
        echo "Fetching latest Alpine RPi aarch64 release filename..."
        RPI_TARBALL=$(curl -fsSL "$RPI_REL_URL/latest-releases.yaml" | awk '/file: alpine-rpi-.*-aarch64\.tar\.gz/ {print $2; exit}')
        if [[ -z "$RPI_TARBALL" ]]; then
            echo "Error: Could not resolve latest Alpine RPi tarball from $RPI_REL_URL/latest-releases.yaml"
            exit 1
        fi
        echo "Downloading $RPI_TARBALL ..."
        TMP_RPI=$(mktemp)
        curl -fL --progress-bar "$RPI_REL_URL/$RPI_TARBALL" -o "$TMP_RPI"
        echo "Extracting Alpine base system to $TARGET_DIR ..."
        tar --no-same-owner --no-same-permissions -xzf "$TMP_RPI" -C "$TARGET_DIR"
        rm -f "$TMP_RPI"
        echo "Alpine base system extracted."
        echo ""
    fi
fi

# ------------------------------------------------------------------------------
# 3. Wi-Fi & Credentials Setup
# ------------------------------------------------------------------------------
while [[ -z "${WIFI_SSID:-}" ]]; do
    prompt_read "POS Wi-Fi SSID: " WIFI_SSID
done

while true; do
    prompt_secret "POS Wi-Fi Password: " WIFI_PSK
    [[ -z "$WIFI_PSK" ]] && continue
    prompt_secret "Confirm POS Wi-Fi Password: " WIFI_PSK_CONFIRM
    [[ "$WIFI_PSK" == "$WIFI_PSK_CONFIRM" ]] && break
    echo "Passwords do not match. Please try again."
done

while true; do
    prompt_secret "Root Password (min. 8 chars, used for SSH, Web UI & Fallback AP WPA2): " ROOT_PW
    if [[ ${#ROOT_PW} -lt 8 ]]; then
        echo "Too short: WPA2 requires at least 8 characters."
        continue
    fi
    prompt_secret "Confirm Root Password: " ROOT_PW_CONFIRM
    [[ "$ROOT_PW" == "$ROOT_PW_CONFIRM" ]] && break
    echo "Passwords do not match. Please try again."
done

prompt_read "Hostname [printpi]: " HOSTNAME
HOSTNAME="${HOSTNAME:-printpi}"

# Prevent macOS Spotlight from indexing the SD card (harmless on Linux)
if [[ "$(uname -s)" == "Darwin" ]]; then
    touch "$TARGET_DIR/.metadata_never_index" 2>/dev/null || true
fi

OUT_FILE="$TARGET_DIR/headless.apkovl.tar.gz"
CACHE_DIR="$TARGET_DIR/cache"
mkdir -p "$CACHE_DIR"

# ------------------------------------------------------------------------------
# 4. Download Offline Alpine aarch64 Packages (with Recursive Dependency Resolution)
# ------------------------------------------------------------------------------
echo "Downloading offline aarch64 packages to $CACHE_DIR ..."
BASE_URL="https://dl-cdn.alpinelinux.org/alpine/latest-stable/main/aarch64"
curl -fsSL "$BASE_URL/APKINDEX.tar.gz" -o "$CACHE_DIR/APKINDEX.tar.gz"

PKGS=$(python3 - "$CACHE_DIR/APKINDEX.tar.gz" << 'PY'
import sys, tarfile, re

with tarfile.open(sys.argv[1], "r:gz") as tf:
    data = tf.extractfile("APKINDEX").read().decode("utf-8", errors="ignore")

packages = {}
provides = {}

for block in data.strip().split("\n\n"):
    meta = {}
    for line in block.splitlines():
        if ":" in line:
            k, v = line.split(":", 1)
            meta[k] = v
    pkg = meta.get("P")
    if not pkg:
        continue
    packages[pkg] = meta
    provides.setdefault(pkg, pkg)
    for p in meta.get("p", "").split():
        pname = re.split(r"[=<>~]", p, 1)[0]
        provides.setdefault(pname, pkg)

# Resolve socat + busybox-extras + all transitive dependencies from APKINDEX
queue = ["socat", "busybox-extras", "dnsmasq"]
resolved = set()
while queue:
    cur = queue.pop(0)
    real_pkg = provides.get(cur)
    if not real_pkg or real_pkg in resolved or real_pkg not in packages:
        continue
    resolved.add(real_pkg)
    for dep in packages[real_pkg].get("D", "").split():
        if dep.startswith("!"):
            continue
        dname = re.split(r"[=<>~]", dep, 1)[0]
        if dname not in resolved:
            queue.append(dname)

for pkg in sorted(resolved):
    print(f"{pkg}-{packages[pkg]['V']}.apk")
PY
)

for pkg_file in $PKGS; do
    echo " -> $pkg_file"
    curl -fsSL "$BASE_URL/$pkg_file" -o "$CACHE_DIR/$pkg_file"
done

# ------------------------------------------------------------------------------
# 5. Assemble Overlay Filesystem
# ------------------------------------------------------------------------------
WORKDIR=$(mktemp -d)
trap 'rm -rf "$WORKDIR"' EXIT

mkdir -p "$WORKDIR/etc/apk" \
         "$WORKDIR/etc/network" \
         "$WORKDIR/etc/wpa_supplicant" \
         "$WORKDIR/etc/ssh" \
         "$WORKDIR/etc/lbu" \
         "$WORKDIR/etc/init.d" \
         "$WORKDIR/etc/crontabs" \
         "$WORKDIR/etc/runlevels/sysinit" \
         "$WORKDIR/etc/runlevels/boot" \
         "$WORKDIR/etc/runlevels/default" \
         "$WORKDIR/var/www/cgi-bin" \
         "$WORKDIR/root"

# Hostname & Timezone
echo "$HOSTNAME" > "$WORKDIR/etc/hostname"
ln -sf /usr/share/zoneinfo/Europe/Vienna "$WORKDIR/etc/localtime"

# LBU Persistence Target
cat << 'EOF' > "$WORKDIR/etc/lbu/lbu.conf"
LBU_MEDIA=mmcblk0p1
EOF

# Hardware Watchdog Kernel Module (Broadcom RPi)
cat << 'EOF' > "$WORKDIR/etc/modules"
bcm2835_wdt
EOF

# Default Printer Emulation & Status Receipt Config (persisted via lbu)
cat << 'EOF' > "$WORKDIR/etc/printer.conf"
PRINTER_MODE="AUTO"
STATUS_RECEIPT="1"
EOF

# Initial Root Password for First Boot (used for /etc/shadow + Web UI Basic Auth)
printf 'root:%s\n' "$ROOT_PW" > "$WORKDIR/root/.init_pw"
chmod 600 "$WORKDIR/root/.init_pw"

# APK Repositories & World
cat << 'EOF' > "$WORKDIR/etc/apk/repositories"
https://dl-cdn.alpinelinux.org/alpine/latest-stable/main
https://dl-cdn.alpinelinux.org/alpine/latest-stable/community
EOF

cat << 'EOF' > "$WORKDIR/etc/apk/world"
alpine-base
openssh
wpa_supplicant
socat
busybox-extras
dnsmasq
EOF

# Network Interface & WPA Supplicant Configs
cat << 'EOF' > "$WORKDIR/etc/network/interfaces"
auto lo
iface lo inet loopback

auto wlan0
iface wlan0 inet manual
    up /root/wifi-fallback.sh
EOF

cat << EOF > "$WORKDIR/etc/wpa_supplicant/client.conf"
ctrl_interface=/var/run/wpa_supplicant
ap_scan=1

network={
    ssid="$WIFI_SSID"
    psk="$WIFI_PSK"
}
EOF
chmod 600 "$WORKDIR/etc/wpa_supplicant/client.conf"

cat << EOF > "$WORKDIR/etc/wpa_supplicant/ap.conf"
ctrl_interface=/var/run/wpa_supplicant
ap_scan=2

network={
    ssid="$HOSTNAME-Setup"
    mode=2
    frequency=2437
    proto=RSN
    key_mgmt=WPA-PSK
    pairwise=CCMP
    group=CCMP
    psk="$ROOT_PW"
}
EOF
chmod 600 "$WORKDIR/etc/wpa_supplicant/ap.conf"

cat << 'EOF' > "$WORKDIR/etc/dnsmasq.conf"
port=0
interface=wlan0
user=root
bind-dynamic
dhcp-authoritative
dhcp-range=192.168.4.10,192.168.4.50,255.255.255.0,24h
dhcp-option=3,192.168.4.1
dhcp-leasefile=/tmp/dnsmasq.leases
EOF

# Wi-Fi Manager Script (Default: DHCP, Fallback: 192.168.4.1 AP)
cat << 'EOF' > "$WORKDIR/root/wifi-fallback.sh"
#!/bin/sh
set -e

w=0
while [ ! -d /sys/class/net/wlan0 ] && [ "$w" -lt 15 ]; do
    sleep 1
    w=$((w + 1))
done

ip link set wlan0 up
killall wpa_supplicant dnsmasq udhcpd udhcpc 2>/dev/null || true
rm -f /var/run/wpa_supplicant/wlan0

wpa_supplicant -B -i wlan0 -c /etc/wpa_supplicant/client.conf
i=0
CONNECTED=0
while [ "$i" -lt 20 ]; do
    if wpa_cli -i wlan0 status 2>/dev/null | grep -q "wpa_state=COMPLETED"; then
        CONNECTED=1
        break
    fi
    sleep 1
    i=$((i + 1))
done

if [ "$CONNECTED" -eq 1 ]; then
    udhcpc -i wlan0 -n -q -t 10
    exit 0
fi

killall wpa_supplicant 2>/dev/null || true
rm -f /var/run/wpa_supplicant/wlan0
wpa_supplicant -B -i wlan0 -c /etc/wpa_supplicant/ap.conf
sleep 2
ip addr flush dev wlan0
ip addr replace 192.168.4.1/24 dev wlan0
if [ -x /usr/sbin/dnsmasq ]; then start-stop-daemon --start --background --exec /usr/sbin/dnsmasq -- --keep-in-foreground --conf-file=/etc/dnsmasq.conf; fi
EOF
chmod +x "$WORKDIR/root/wifi-fallback.sh"

# USB Printer Hotplug Hook (/root/printer-hotplug.sh)
cat << 'EOF' > "$WORKDIR/root/printer-hotplug.sh"
#!/bin/sh
case "$ACTION" in
    add)
        ln -sf /dev/usb/lp0 /dev/bondrucker
        if [ -x /etc/init.d/rawprint ]; then
            rc-service rawprint restart >/dev/null 2>&1 || true
        fi
        ;;
    remove)
        rm -f /dev/bondrucker
        if [ -x /etc/init.d/rawprint ]; then
            rc-service rawprint stop >/dev/null 2>&1 || true
        fi
        ;;
esac
EOF
chmod +x "$WORKDIR/root/printer-hotplug.sh"

# Minute-by-Minute Print & Wi-Fi Watchdog (/root/print-watchdog.sh)
cat << 'EOF' > "$WORKDIR/root/print-watchdog.sh"
#!/bin/sh
# 1. Check Wi-Fi connection (unless intentionally running in Fallback / Forced AP mode)
if ! ip -4 -o addr show wlan0 2>/dev/null | grep -q "192.168.4.1"; then
    if ! wpa_cli -i wlan0 status 2>/dev/null | grep -q "wpa_state=COMPLETED"; then
        /root/wifi-fallback.sh >/dev/null 2>&1 || true
    fi
fi

# 2. Check USB printer device node & rawprint TCP listener on port 9100
if [ -c /dev/usb/lp0 ]; then
    [ -L /dev/bondrucker ] || ln -sf /dev/usb/lp0 /dev/bondrucker
    if ! rc-service rawprint status >/dev/null 2>&1 || ! netstat -tuln 2>/dev/null | grep -q ":9100 "; then
        rc-service rawprint restart >/dev/null 2>&1 || true
    fi
fi
EOF
chmod +x "$WORKDIR/root/print-watchdog.sh"

# Root Crontab for Print & Wi-Fi Watchdog
cat << 'EOF' > "$WORKDIR/etc/crontabs/root"
* * * * * /root/print-watchdog.sh
EOF

# Shared Helper Library for Network & Printer Config (/root/printpi-lib.sh)
# Used by CLI TUIs (set-ip.sh, set-printer.sh) and BusyBox Web UI CGI
cat << 'EOF' > "$WORKDIR/root/printpi-lib.sh"
#!/bin/sh
WIFI_SCRIPT="/root/wifi-fallback.sh"
CONF_FILE="/etc/printer.conf"
WPA_CLIENT="/etc/wpa_supplicant/client.conf"
HTTPD_CONF="/etc/httpd.conf"
BOOT_DEV="/media/mmcblk0p1"

get_net_mode() {
    if [ -f "$WIFI_SCRIPT" ] && grep -q "# MODE=AP" "$WIFI_SCRIPT"; then
        echo "AP"
    elif [ -f "$WIFI_SCRIPT" ] && grep -q "udhcpc" "$WIFI_SCRIPT"; then
        echo "DHCP"
    elif [ -f "$WIFI_SCRIPT" ] && grep -q "ip route replace default" "$WIFI_SCRIPT"; then
        echo "STATIC"
    else
        echo "UNKNOWN"
    fi
}

get_current_ip() {
    ip -4 -o addr show wlan0 2>/dev/null | awk '{print $4}' | head -n1
}

get_current_gw() {
    ip route 2>/dev/null | awk '/^default/ {print $3; exit}'
}

get_wifi_ssid() {
    grep -m1 'ssid=' "$WPA_CLIENT" 2>/dev/null | cut -d'"' -f2
}

get_wifi_psk() {
    grep -m1 'psk=' "$WPA_CLIENT" 2>/dev/null | cut -d'"' -f2
}

validate_cidr() {
    echo "$1" | grep -Eq '^([0-9]{1,3}\.){3}[0-9]{1,3}/([0-9]|[12][0-9]|3[0-2])$'
}

validate_ip() {
    echo "$1" | grep -Eq '^([0-9]{1,3}\.){3}[0-9]{1,3}$'
}

write_wifi_script() {
    MODE="$1"
    STATIC_IP="$2"
    GATEWAY="$3"

    if [ "$MODE" = "AP" ]; then
        cat << 'INNER_AP' > "$WIFI_SCRIPT"
#!/bin/sh
# MODE=AP
set -e

w=0
while [ ! -d /sys/class/net/wlan0 ] && [ "$w" -lt 15 ]; do
    sleep 1
    w=$((w + 1))
done

ip link set wlan0 up
killall wpa_supplicant dnsmasq udhcpd udhcpc 2>/dev/null || true
rm -f /var/run/wpa_supplicant/wlan0
wpa_supplicant -B -i wlan0 -c /etc/wpa_supplicant/ap.conf
sleep 2
ip addr flush dev wlan0
ip addr replace 192.168.4.1/24 dev wlan0
if [ -x /usr/sbin/dnsmasq ]; then start-stop-daemon --start --background --exec /usr/sbin/dnsmasq -- --keep-in-foreground --conf-file=/etc/dnsmasq.conf; fi
if [ ! -f /tmp/ap-qr-printed ] && [ -r /etc/wpa_supplicant/ap.conf ]; then
    (
        w=0
        while [ ! -c /dev/usb/lp0 ] && [ "$w" -lt 20 ]; do sleep 1; w=$((w + 1)); done
        [ -c /dev/usb/lp0 ] || exit 0
        touch /tmp/ap-qr-printed
        awk -F'"' '
            /ssid=/ { ssid=$2 }
            /psk=/  { psk=$2 }
            END {
                if (ssid == "") exit
                es = ssid; gsub(/[\\;:" ]/, "\\&", es)
                ep = psk;  gsub(/[\\;:" ]/, "\\&", ep)
                pay = "WIFI:T:WPA;S:" es ";P:" ep ";;"
                l = length(pay) + 3
                pl = sprintf("%c", l % 256)
                ph = sprintf("%c", int(l / 256))
                printf "\033@\033a\001\033!\020piprint Setup-AP\033!\000\n\n"
                printf "\035(k\004\0001A2\000\035(k\003\0001C\006\035(k\003\0001E1"
                printf "\035(k%s%s1P0%s\035(k\003\0001Q0\n\n", pl, ph, pay
                printf "\033a\000WLAN: %s\nPass: %s\nWeb:  http://192.168.4.1\n\n\n\n\035V\002\000", ssid, psk
            }
        ' /etc/wpa_supplicant/ap.conf > /dev/usb/lp0 2>/dev/null || true
    ) &
fi
INNER_AP
        chmod +x "$WIFI_SCRIPT"
        return 0
    fi

    cat << 'INNER_HEAD' > "$WIFI_SCRIPT"
#!/bin/sh
set -e

w=0
while [ ! -d /sys/class/net/wlan0 ] && [ "$w" -lt 15 ]; do
    sleep 1
    w=$((w + 1))
done

ip link set wlan0 up
killall wpa_supplicant dnsmasq udhcpd udhcpc 2>/dev/null || true
rm -f /var/run/wpa_supplicant/wlan0

wpa_supplicant -B -i wlan0 -c /etc/wpa_supplicant/client.conf
i=0
CONNECTED=0
while [ "$i" -lt 20 ]; do
    if wpa_cli -i wlan0 status 2>/dev/null | grep -q "wpa_state=COMPLETED"; then
        CONNECTED=1
        break
    fi
    sleep 1
    i=$((i + 1))
done

if [ "$CONNECTED" -eq 1 ]; then
INNER_HEAD

    if [ "$MODE" = "DHCP" ]; then
        cat << 'INNER_DHCP' >> "$WIFI_SCRIPT"
    udhcpc -i wlan0 -n -q -t 10
    exit 0
fi
INNER_DHCP
    else
        cat << INNER_STATIC >> "$WIFI_SCRIPT"
    ip addr flush dev wlan0
    ip addr add "$STATIC_IP" dev wlan0
    ip route replace default via "$GATEWAY" dev wlan0
    printf 'nameserver %s\n' "$GATEWAY" > /etc/resolv.conf
    exit 0
fi
INNER_STATIC
    fi

    cat << 'INNER_TAIL' >> "$WIFI_SCRIPT"

killall wpa_supplicant 2>/dev/null || true
rm -f /var/run/wpa_supplicant/wlan0
wpa_supplicant -B -i wlan0 -c /etc/wpa_supplicant/ap.conf
sleep 2
ip addr flush dev wlan0
ip addr replace 192.168.4.1/24 dev wlan0
if [ -x /usr/sbin/dnsmasq ]; then start-stop-daemon --start --background --exec /usr/sbin/dnsmasq -- --keep-in-foreground --conf-file=/etc/dnsmasq.conf; fi
if [ ! -f /tmp/ap-qr-printed ] && [ -r /etc/wpa_supplicant/ap.conf ]; then
    (
        w=0
        while [ ! -c /dev/usb/lp0 ] && [ "$w" -lt 20 ]; do sleep 1; w=$((w + 1)); done
        [ -c /dev/usb/lp0 ] || exit 0
        touch /tmp/ap-qr-printed
        awk -F'"' '
            /ssid=/ { ssid=$2 }
            /psk=/  { psk=$2 }
            END {
                if (ssid == "") exit
                es = ssid; gsub(/[\\;:" ]/, "\\&", es)
                ep = psk;  gsub(/[\\;:" ]/, "\\&", ep)
                pay = "WIFI:T:WPA;S:" es ";P:" ep ";;"
                l = length(pay) + 3
                pl = sprintf("%c", l % 256)
                ph = sprintf("%c", int(l / 256))
                printf "\033@\033a\001\033!\020piprint Setup-AP\033!\000\n\n"
                printf "\035(k\004\0001A2\000\035(k\003\0001C\006\035(k\003\0001E1"
                printf "\035(k%s%s1P0%s\035(k\003\0001Q0\n\n", pl, ph, pay
                printf "\033a\000WLAN: %s\nPass: %s\nWeb:  http://192.168.4.1\n\n\n\n\035V\002\000", ssid, psk
            }
        ' /etc/wpa_supplicant/ap.conf > /dev/usb/lp0 2>/dev/null || true
    ) &
fi
INNER_TAIL
    chmod +x "$WIFI_SCRIPT"
}

write_wifi_creds() {
    NEW_SSID="$1"
    NEW_PSK="$2"
    cat << WPAEOF > "$WPA_CLIENT"
ctrl_interface=/var/run/wpa_supplicant
ap_scan=1

network={
    ssid="$NEW_SSID"
    psk="$NEW_PSK"
}
WPAEOF
    chmod 600 "$WPA_CLIENT"
}

sync_httpd_auth() {
    ROOT_HASH=$(awk -F: '$1=="root"{print $2}' /etc/shadow 2>/dev/null || true)
    if [ -n "$ROOT_HASH" ]; then
        printf '/:root:%s\n' "$ROOT_HASH" > "$HTTPD_CONF"
        chmod 600 "$HTTPD_CONF"
    fi
}

load_printer_conf() {
    PRINTER_MODE="AUTO"
    STATUS_RECEIPT="1"
    [ -f "$CONF_FILE" ] && . "$CONF_FILE"
}

save_printer_conf() {
    cat << CONF > "$CONF_FILE"
PRINTER_MODE="$PRINTER_MODE"
STATUS_RECEIPT="$STATUS_RECEIPT"
CONF
}

get_usb_vid() {
    if [ -c /dev/usb/lp0 ]; then
        USB_DEV_DIR=$(readlink -f /sys/class/usbmisc/lp0/device/.. 2>/dev/null || true)
        cat "$USB_DEV_DIR/idVendor" 2>/dev/null || echo "0000"
    else
        echo "0000"
    fi
}

get_usb_info() {
    if [ -c /dev/usb/lp0 ]; then
        USB_DEV_DIR=$(readlink -f /sys/class/usbmisc/lp0/device/.. 2>/dev/null || true)
        VID=$(cat "$USB_DEV_DIR/idVendor" 2>/dev/null || echo "0000")
        PID=$(cat "$USB_DEV_DIR/idProduct" 2>/dev/null || echo "0000")
        PROD=$(cat "$USB_DEV_DIR/product" 2>/dev/null || echo "USB Printer")
        echo "${VID}:${PID} (${PROD})"
    else
        echo "No printer detected on /dev/usb/lp0"
    fi
}

resolve_effective_mode() {
    case "$PRINTER_MODE" in
        STAR|ESCPOS|ZPL|EPL) echo "$PRINTER_MODE" ;;
        *)
            VID=$(get_usb_vid)
            case "$VID" in
                0519) echo "STAR" ;;
                0a5f) echo "ZPL" ;;
                *)    echo "ESCPOS" ;;
            esac
            ;;
    esac
}

get_resolved_desc() {
    EFF=$(resolve_effective_mode)
    if [ "$PRINTER_MODE" = "AUTO" ]; then
        SRC="auto via USB VID"
    else
        SRC="forced"
    fi
    case "$EFF" in
        STAR)   echo "Star Line Mode ($SRC, Cut: ESC d 3)" ;;
        ZPL)    echo "Zebra ZPL Label ($SRC, ^XA..^XZ)" ;;
        EPL)    echo "Zebra EPL2 Label ($SRC, N/A/P1)" ;;
        *)      echo "ESC/POS Receipt ($SRC, Cut: GS V A 3)" ;;
    esac
}

print_test_output() {
    [ -c /dev/usb/lp0 ] || return 1
    ln -sf /dev/usb/lp0 /dev/bondrucker
    EFF=$(resolve_effective_mode)
    HOST=$(hostname)
    IP_ADDR=$(ip -4 -o addr show wlan0 2>/dev/null | awk '{print $4}' | cut -d/ -f1)

    case "$EFF" in
        ZPL)
            printf "^XA\n^CI28\n^FO30,30^A0N,30,30^FDPRINTER MODE TEST^FS\n^FO30,68^GB380,2,2^FS\n^FO30,82^A0N,24,24^FDHost: %s^FS\n^FO30,110^A0N,24,24^FDIP:   %s^FS\n^FO30,138^A0N,24,24^FDMode: %s (ZPL)^FS\n^XZ\n" \
                "$HOST" "${IP_ADDR:-No IP}" "$PRINTER_MODE" > /dev/bondrucker
            ;;
        EPL)
            printf "\nN\nA30,20,0,3,1,1,N,\"PRINTER MODE TEST\"\nLO30,55,380,2\nA30,70,0,2,1,1,N,\"Host: %s\"\nA30,95,0,2,1,1,N,\"IP:   %s\"\nA30,120,0,2,1,1,N,\"Mode: %s (EPL)\"\nP1\n" \
                "$HOST" "${IP_ADDR:-No IP}" "$PRINTER_MODE" > /dev/bondrucker
            ;;
        STAR)
            printf "\x1b\x40\n==============================\n" > /dev/bondrucker
            printf "  PRINTER MODE TEST\n" >> /dev/bondrucker
            printf "==============================\n" >> /dev/bondrucker
            printf "Setting : %s\n" "$PRINTER_MODE" >> /dev/bondrucker
            printf "Active  : Star Line Mode\n" >> /dev/bondrucker
            printf "==============================\n\n\n\n\x1b\x64\x03" >> /dev/bondrucker
            ;;
        *)
            printf "\x1b\x40\n==============================\n" > /dev/bondrucker
            printf "  PRINTER MODE TEST\n" >> /dev/bondrucker
            printf "==============================\n" >> /dev/bondrucker
            printf "Setting : %s\n" "$PRINTER_MODE" >> /dev/bondrucker
            printf "Active  : ESC/POS Mode\n" >> /dev/bondrucker
            printf "==============================\n\n\n\n\x1d\x56\x41\x03" >> /dev/bondrucker
            ;;
    esac
    return 0
}

commit_all_lbu() {
    mount -o remount,rw "$BOOT_DEV" 2>/dev/null || true
    lbu include /root
    lbu include /etc/init.d/rawprint
    lbu include /etc/printer.conf
    lbu include /etc/httpd.conf
    lbu include /etc/mdev.conf
    lbu include /etc/crontabs
    lbu include /etc/modules
    lbu include /var/www
    lbu commit -d mmcblk0p1
    sync
    mount -o remount,ro "$BOOT_DEV" 2>/dev/null || true
}
EOF
chmod +x "$WORKDIR/root/printpi-lib.sh"

# Interactive Network TUI (/root/set-ip.sh)
cat << 'EOF' > "$WORKDIR/root/set-ip.sh"
#!/bin/sh
set -e
. /root/printpi-lib.sh

C_RESET='\033[0m'
C_BOLD='\033[1m'
C_CYAN='\033[36m'
C_GREEN='\033[32m'
C_YELLOW='\033[33m'
C_RED='\033[31m'

require_root() {
    if [ "$(id -u)" -ne 0 ]; then
        printf "${C_RED}Error: This script must be run as root.${C_RESET}\n"
        exit 1
    fi
}

commit_overlay() {
    printf "\n${C_CYAN}[*] Saving configuration to SD card (lbu commit)...${C_RESET}\n"
    commit_all_lbu
    printf "${C_GREEN}[✓] Configuration persisted on %s.${C_RESET}\n" "$BOOT_DEV"
}

apply_now_prompt() {
    printf "\n${C_YELLOW}Apply network changes now & print new status receipt? [y/N]: ${C_RESET}"
    read -r APPLY
    case "$APPLY" in
        y|Y|yes|YES)
            printf "${C_CYAN}[*] Reconfiguring wlan0 (SSH/Web session may disconnect if IP changed)...${C_RESET}\n"
            "$WIFI_SCRIPT"
            if [ -x /etc/init.d/rawprint ]; then
                rc-service rawprint restart
            fi
            ;;
        *)
            printf "${C_YELLOW}[!] Changes saved. They will take effect on the next reboot.${C_RESET}\n"
            ;;
    esac
}

configure_static() {
    CUR_IP=$(get_current_ip)
    CUR_GW=$(get_current_gw)
    DEFAULT_IP="${CUR_IP:-10.0.0.135/24}"
    DEFAULT_GW="${CUR_GW:-10.0.0.138}"

    printf "\n${C_BOLD}--- Configure Static IP ---${C_RESET}\n"
    while true; do
        printf "Static IP with CIDR prefix [${C_CYAN}%s${C_RESET}]: " "$DEFAULT_IP"
        read -r INPUT_IP
        INPUT_IP="${INPUT_IP:-$DEFAULT_IP}"
        if validate_cidr "$INPUT_IP"; then
            break
        fi
        printf "${C_RED}Invalid format. Please use CIDR notation (e.g. 10.0.0.135/24).${C_RESET}\n"
    done

    while true; do
        printf "Default Gateway & DNS      [${C_CYAN}%s${C_RESET}]: " "$DEFAULT_GW"
        read -r INPUT_GW
        INPUT_GW="${INPUT_GW:-$DEFAULT_GW}"
        if validate_ip "$INPUT_GW"; then
            break
        fi
        printf "${C_RED}Invalid IPv4 address (e.g. 10.0.0.138).${C_RESET}\n"
    done

    write_wifi_script "STATIC" "$INPUT_IP" "$INPUT_GW"
    commit_overlay
    apply_now_prompt
}

configure_dhcp() {
    printf "\n${C_BOLD}--- Switch to DHCP ---${C_RESET}\n"
    printf "Configure wlan0 to obtain an IP address automatically via DHCP? [y/N]: "
    read -r CONFIRM
    case "$CONFIRM" in
        y|Y|yes|YES)
            write_wifi_script "DHCP" "" ""
            commit_overlay
            apply_now_prompt
            ;;
        *)
            printf "${C_YELLOW}Cancelled.${C_RESET}\n"
            ;;
    esac
}

configure_ap() {
    HOST=$(hostname)
    printf "\n${C_BOLD}--- Force Setup Access Point (AP Mode) ---${C_RESET}\n"
    printf "Start standalone hotspot '${C_CYAN}%s-Setup${C_RESET}' on ${C_CYAN}192.168.4.1/24${C_RESET}? [y/N]: " "$HOST"
    read -r CONFIRM
    case "$CONFIRM" in
        y|Y|yes|YES)
            write_wifi_script "AP" "" ""
            commit_overlay
            apply_now_prompt
            ;;
        *)
            printf "${C_YELLOW}Cancelled.${C_RESET}\n"
            ;;
    esac
}

draw_ui() {
    clear 2>/dev/null || true
    MODE=$(get_net_mode)
    CUR_IP=$(get_current_ip)
    CUR_GW=$(get_current_gw)
    HOST=$(hostname)

    printf "${C_CYAN}${C_BOLD}"
    printf "+----------------------------------------------------------+\n"
    printf "|         ALPINE PRINTSERVER - NETWORK MANAGER             |\n"
    printf "+----------------------------------------------------------+\n"
    printf "${C_RESET}"
    printf "  Hostname    : ${C_BOLD}%s${C_RESET}\n" "$HOST"
    printf "  Config Mode : ${C_GREEN}${C_BOLD}%s${C_RESET}\n" "$MODE"
    printf "  Active IP   : ${C_BOLD}%s${C_RESET}\n" "${CUR_IP:-None}"
    printf "  Gateway     : ${C_BOLD}%s${C_RESET}\n" "${CUR_GW:-None}"
    printf "  Setup AP    : 192.168.4.1/24 (%s-Setup)\n" "$HOST"
    printf "${C_CYAN}"
    printf "+----------------------------------------------------------+\n"
    printf "${C_RESET}"
    printf "  ${C_BOLD}[1]${C_RESET} Set Static IP Address (IPv4/CIDR + Gateway/DNS)\n"
    printf "  ${C_BOLD}[2]${C_RESET} Switch to DHCP (Automatic IP in POS Wi-Fi)\n"
    printf "  ${C_BOLD}[3]${C_RESET} Force Setup Access Point (192.168.4.1 Hotspot)\n"
    printf "  ${C_BOLD}[4]${C_RESET} Print Current Status Receipt / Label\n"
    printf "  ${C_BOLD}[0]${C_RESET} Exit\n"
    printf "${C_CYAN}"
    printf "+----------------------------------------------------------+\n"
    printf "${C_RESET}"
    printf "Select an option [0-4]: "
}

main() {
    require_root
    while true; do
        draw_ui
        read -r CHOICE
        case "$CHOICE" in
            1)
                configure_static
                printf "\nPress Enter to return to menu..."
                read -r _
                ;;
            2)
                configure_dhcp
                printf "\nPress Enter to return to menu..."
                read -r _
                ;;
            3)
                configure_ap
                printf "\nPress Enter to return to menu..."
                read -r _
                ;;
            4)
                if [ -x /etc/init.d/rawprint ]; then
                    printf "\n${C_CYAN}[*] Restarting rawprint to trigger status output...${C_RESET}\n"
                    rc-service rawprint restart
                else
                    printf "\n${C_RED}Service /etc/init.d/rawprint not found.${C_RESET}\n"
                fi
                printf "\nPress Enter to return to menu..."
                read -r _
                ;;
            0|q|Q)
                printf "Exiting.\n"
                exit 0
                ;;
            *)
                printf "${C_RED}Invalid selection.${C_RESET}\n"
                sleep 1
                ;;
        esac
    done
}

main "$@"
EOF
chmod +x "$WORKDIR/root/set-ip.sh"

# Interactive Printer Mode Switcher TUI (/root/set-printer.sh)
cat << 'EOF' > "$WORKDIR/root/set-printer.sh"
#!/bin/sh
set -e
. /root/printpi-lib.sh

C_RESET='\033[0m'
C_BOLD='\033[1m'
C_CYAN='\033[36m'
C_GREEN='\033[32m'
C_YELLOW='\033[33m'
C_RED='\033[31m'

require_root() {
    if [ "$(id -u)" -ne 0 ]; then
        printf "${C_RED}Error: This script must be run as root.${C_RESET}\n"
        exit 1
    fi
}

persist_printer() {
    save_printer_conf
    printf "\n${C_CYAN}[*] Persisting printer configuration (lbu commit)...${C_RESET}\n"
    commit_all_lbu
    printf "${C_GREEN}[✓] Configuration saved on %s.${C_RESET}\n" "$BOOT_DEV"
}

draw_ui() {
    clear 2>/dev/null || true
    load_printer_conf
    USB_STR=$(get_usb_info)
    RESOLVED=$(get_resolved_desc)
    if [ "$STATUS_RECEIPT" = "1" ]; then
        RECEIPT_STR="${C_GREEN}${C_BOLD}ENABLED${C_RESET} (prints on boot/restart)"
    else
        RECEIPT_STR="${C_YELLOW}${C_BOLD}DISABLED${C_RESET} (silent start)"
    fi

    printf "${C_CYAN}${C_BOLD}"
    printf "+----------------------------------------------------------+\n"
    printf "|         ALPINE PRINTSERVER - PRINTER MODE                |\n"
    printf "+----------------------------------------------------------+\n"
    printf "${C_RESET}"
    printf "  Detected USB  : ${C_BOLD}%s${C_RESET}\n" "$USB_STR"
    printf "  Config Mode   : ${C_GREEN}${C_BOLD}%s${C_RESET}\n" "$PRINTER_MODE"
    printf "  Effective Out : %s\n" "$RESOLVED"
    printf "  Status Print  : %b\n" "$RECEIPT_STR"
    printf "${C_CYAN}"
    printf "+----------------------------------------------------------+\n"
    printf "${C_RESET}"
    printf "  ${C_BOLD}[1]${C_RESET} Auto-Detect by USB VID (0519=Star, 0a5f=ZPL, else ESC/POS)\n"
    printf "  ${C_BOLD}[2]${C_RESET} Force Star Line Mode  (Software Cut: ESC d 3)\n"
    printf "  ${C_BOLD}[3]${C_RESET} Force ESC/POS Mode    (Software Cut: GS V A 3)\n"
    printf "  ${C_BOLD}[4]${C_RESET} Force ZPL Mode        (Zebra Programming Language)\n"
    printf "  ${C_BOLD}[5]${C_RESET} Force EPL Mode        (Eltron Programming Language 2)\n"
    printf "  ${C_BOLD}[6]${C_RESET} Toggle Boot Status Receipt / Label (ON / OFF)\n"
    printf "  ${C_BOLD}[7]${C_RESET} Print Test Receipt / Label Now\n"
    printf "  ${C_BOLD}[0]${C_RESET} Exit\n"
    printf "${C_CYAN}"
    printf "+----------------------------------------------------------+\n"
    printf "${C_RESET}"
    printf "Select an option [0-7]: "
}

main() {
    require_root
    while true; do
        draw_ui
        read -r CHOICE
        case "$CHOICE" in
            1) load_printer_conf; PRINTER_MODE="AUTO"; persist_printer; printf "\nPress Enter..."; read -r _ ;;
            2) load_printer_conf; PRINTER_MODE="STAR"; persist_printer; printf "\nPress Enter..."; read -r _ ;;
            3) load_printer_conf; PRINTER_MODE="ESCPOS"; persist_printer; printf "\nPress Enter..."; read -r _ ;;
            4) load_printer_conf; PRINTER_MODE="ZPL"; persist_printer; printf "\nPress Enter..."; read -r _ ;;
            5) load_printer_conf; PRINTER_MODE="EPL"; persist_printer; printf "\nPress Enter..."; read -r _ ;;
            6)
                load_printer_conf
                if [ "$STATUS_RECEIPT" = "1" ]; then STATUS_RECEIPT="0"; else STATUS_RECEIPT="1"; fi
                persist_printer
                printf "\nPress Enter..."
                read -r _
                ;;
            7)
                load_printer_conf
                printf "\n${C_CYAN}[*] Sending test output...${C_RESET}\n"
                if print_test_output; then
                    printf "${C_GREEN}[✓] Test print sent.${C_RESET}\n"
                else
                    printf "${C_RED}Error: /dev/usb/lp0 not found.${C_RESET}\n"
                fi
                printf "\nPress Enter..."
                read -r _
                ;;
            0|q|Q) printf "Exiting.\n"; exit 0 ;;
            *) printf "${C_RED}Invalid selection.${C_RESET}\n"; sleep 1 ;;
        esac
    done
}

main "$@"
EOF
chmod +x "$WORKDIR/root/set-printer.sh"

# ------------------------------------------------------------------------------
# Mini Web Server (BusyBox httpd on Port 80, Basic Auth via root password)
# ------------------------------------------------------------------------------
cat << 'EOF' > "$WORKDIR/etc/httpd.conf"
/:root:*
EOF
chmod 600 "$WORKDIR/etc/httpd.conf"

cat << 'EOF' > "$WORKDIR/var/www/index.html"
<!DOCTYPE html>
<html>
<head>
<meta http-equiv="refresh" content="0; url=/cgi-bin/config.cgi">
<title>Printserver Config</title>
</head>
<body><a href="/cgi-bin/config.cgi">Open Printserver Configuration</a></body>
</html>
EOF

cat << 'EOF' > "$WORKDIR/var/www/cgi-bin/config.cgi"
#!/bin/sh
. /root/printpi-lib.sh

urldecode() {
    printf '%b' "$(echo "$1" | sed 's/+/ /g; s/%\([0-9A-Fa-f][0-9A-Fa-f]\)/\\x\1/g')"
}

html_escape() {
    printf '%s' "$1" | sed 's/&/\&amp;/g; s/</\&lt;/g; s/>/\&gt;/g; s/"/\&quot;/g'
}

MSG=""
MSG_CLASS="ok"

if [ "$REQUEST_METHOD" = "POST" ]; then
    BODY=$(cat)
    ACTION=""
    PRINTER_MODE_IN=""
    STATUS_RECEIPT_IN="0"
    NET_MODE_IN=""
    STATIC_IP_IN=""
    GATEWAY_IN=""
    WIFI_SSID_IN=""
    WIFI_PSK_IN=""
    NEW_ROOT_PW_IN=""

    OLD_IFS="$IFS"
    IFS='&'
    for pair in $BODY; do
        k=$(urldecode "${pair%%=*}")
        v=$(urldecode "${pair#*=}")
        case "$k" in
            action) ACTION="$v" ;;
            printer_mode) PRINTER_MODE_IN="$v" ;;
            status_receipt) STATUS_RECEIPT_IN="$v" ;;
            net_mode) NET_MODE_IN="$v" ;;
            static_ip) STATIC_IP_IN="$v" ;;
            gateway) GATEWAY_IN="$v" ;;
            wifi_ssid) WIFI_SSID_IN="$v" ;;
            wifi_psk) WIFI_PSK_IN="$v" ;;
            new_root_pw) NEW_ROOT_PW_IN="$v" ;;
        esac
    done
    IFS="$OLD_IFS"

    case "$ACTION" in
        save_printer)
            load_printer_conf
            case "$PRINTER_MODE_IN" in
                AUTO|STAR|ESCPOS|ZPL|EPL) PRINTER_MODE="$PRINTER_MODE_IN" ;;
            esac
            if [ "$STATUS_RECEIPT_IN" = "1" ]; then
                STATUS_RECEIPT="1"
            else
                STATUS_RECEIPT="0"
            fi
            save_printer_conf
            commit_all_lbu
            MSG="Printer configuration saved and persisted to SD card."
            ;;
        test_print)
            load_printer_conf
            if print_test_output; then
                MSG="Test receipt / label sent to /dev/bondrucker."
            else
                MSG="Error: No USB printer found on /dev/usb/lp0."
                MSG_CLASS="err"
            fi
            ;;
        save_network)
            if [ "$NET_MODE_IN" = "AP" ]; then
                write_wifi_script "AP" "" ""
                commit_all_lbu
                MSG="Setup Access Point mode saved (192.168.4.1/24). Click 'Apply Network Now' or reboot to start hotspot."
            else
                EFF_PSK="$WIFI_PSK_IN"
                [ -z "$EFF_PSK" ] && EFF_PSK="$(get_wifi_psk)"

                if [ -z "$WIFI_SSID_IN" ]; then
                    MSG="POS Wi-Fi SSID must not be empty."
                    MSG_CLASS="err"
                elif [ ${#EFF_PSK} -lt 8 ]; then
                    MSG="Wi-Fi WPA2 password must be at least 8 characters."
                    MSG_CLASS="err"
                elif [ "$NET_MODE_IN" = "STATIC" ]; then
                    if validate_cidr "$STATIC_IP_IN" && validate_ip "$GATEWAY_IN"; then
                        write_wifi_creds "$WIFI_SSID_IN" "$EFF_PSK"
                        write_wifi_script "STATIC" "$STATIC_IP_IN" "$GATEWAY_IN"
                        commit_all_lbu
                        MSG="Wi-Fi & Static IP ($STATIC_IP_IN) saved. Click 'Apply Network Now' or reboot to activate."
                    else
                        MSG="Invalid Static IP (use CIDR, e.g. 10.0.0.135/24) or Gateway IPv4."
                        MSG_CLASS="err"
                    fi
                else
                    write_wifi_creds "$WIFI_SSID_IN" "$EFF_PSK"
                    write_wifi_script "DHCP" "" ""
                    commit_all_lbu
                    MSG="Wi-Fi & DHCP settings saved. Click 'Apply Network Now' or reboot to activate."
                fi
            fi
            ;;
        apply_network)
            (sleep 1; "$WIFI_SCRIPT" >/dev/null 2>&1; rc-service rawprint restart >/dev/null 2>&1 || true) &
            MSG="Reconfiguring wlan0 now. Reconnect via POS Wi-Fi or Setup AP (http://192.168.4.1/)."
            ;;
        save_password)
            if [ ${#NEW_ROOT_PW_IN} -ge 8 ]; then
                printf 'root:%s\n' "$NEW_ROOT_PW_IN" | chpasswd -c SHA512
                sync_httpd_auth
                commit_all_lbu
                MSG="Root password updated for SSH, Web UI, and lbu backup. Browser will ask to log in again."
            else
                MSG="Password too short (minimum 8 characters)."
                MSG_CLASS="err"
            fi
            ;;
    esac
fi

load_printer_conf
HOST=$(html_escape "$(hostname)")
NET_MODE=$(get_net_mode)
CUR_IP=$(html_escape "$(get_current_ip)")
CUR_GW=$(html_escape "$(get_current_gw)")
CUR_SSID=$(html_escape "$(get_wifi_ssid)")
USB_STR=$(html_escape "$(get_usb_info)")
RESOLVED_DESC=$(html_escape "$(get_resolved_desc)")

[ -z "$CUR_IP" ] && CUR_IP_INPUT="10.0.0.135/24" || CUR_IP_INPUT="$CUR_IP"
[ -z "$CUR_GW" ] && CUR_GW_INPUT="10.0.0.138" || CUR_GW_INPUT="$CUR_GW"

SEL_AUTO=""; SEL_STAR=""; SEL_ESCPOS=""; SEL_ZPL=""; SEL_EPL=""
case "$PRINTER_MODE" in
    STAR) SEL_STAR="selected" ;;
    ESCPOS) SEL_ESCPOS="selected" ;;
    ZPL) SEL_ZPL="selected" ;;
    EPL) SEL_EPL="selected" ;;
    *) SEL_AUTO="selected" ;;
esac

CHK_RECEIPT=""
[ "$STATUS_RECEIPT" = "1" ] && CHK_RECEIPT="checked"

SEL_DHCP=""; SEL_STATIC=""; SEL_AP=""
case "$NET_MODE" in
    STATIC) SEL_STATIC="selected" ;;
    AP)     SEL_AP="selected" ;;
    *)      SEL_DHCP="selected" ;;
esac

printf "Content-Type: text/html; charset=utf-8\r\n\r\n"
cat << HTMLEOF
<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>${HOST} - Printserver Config</title>
<style>
  body { font-family: system-ui, -apple-system, sans-serif; background: #0f172a; color: #e2e8f0; margin: 0; padding: 16px; }
  .wrap { max-width: 680px; margin: 0 auto; }
  h1 { font-size: 1.35rem; margin: 0 0 12px; color: #38bdf8; }
  .card { background: #1e293b; border: 1px solid #334155; border-radius: 8px; padding: 16px; margin-bottom: 16px; }
  h2 { font-size: 1.05rem; margin: 0 0 12px; color: #f8fafc; border-bottom: 1px solid #334155; padding-bottom: 6px; }
  .kv { display: grid; grid-template-columns: 145px 1fr; gap: 6px; font-size: 0.9rem; }
  .kv span:first-child { color: #94a3b8; }
  label { display: block; font-size: 0.85rem; color: #cbd5e1; margin: 10px 0 4px; }
  input[type=text], input[type=password], select {
    width: 100%; box-sizing: border-box; padding: 8px 10px; border-radius: 6px;
    border: 1px solid #475569; background: #0f172a; color: #f8fafc; font-size: 0.95rem;
  }
  .hint { font-size: 0.8rem; color: #94a3b8; margin-top: 4px; }
  .info-box {
    margin-top: 12px; padding: 10px 12px; border-radius: 6px;
    background: #0f172a; border: 1px solid #334155; font-size: 0.85rem; color: #cbd5e1;
  }
  .chk { display: flex; align-items: center; gap: 8px; margin-top: 12px; font-size: 0.9rem; }
  .row { display: flex; gap: 8px; flex-wrap: wrap; margin-top: 14px; }
  button {
    background: #0284c7; color: #fff; border: none; border-radius: 6px; padding: 9px 14px;
    font-size: 0.9rem; font-weight: 600; cursor: pointer;
  }
  button.sec { background: #334155; }
  button.warn { background: #d97706; }
  .msg { padding: 10px 14px; border-radius: 6px; margin-bottom: 14px; font-size: 0.9rem; }
  .ok { background: #064e3b; border: 1px solid #10b981; color: #d1fae5; }
  .err { background: #7f1d1d; border: 1px solid #ef4444; color: #fee2e2; }
</style>
</head>
<body>
<div class="wrap">
  <h1>Alpine Raw Printserver &mdash; ${HOST}</h1>
HTMLEOF

if [ -n "$MSG" ]; then
    printf '<div class="msg %s">%s</div>\n' "$MSG_CLASS" "$(html_escape "$MSG")"
fi

cat << HTMLEOF
  <div class="card">
    <h2>System &amp; Printer Status</h2>
    <div class="kv">
      <span>Raw TCP Port:</span><span><strong>9100</strong> (JetDirect / Socket)</span>
      <span>Active IP:</span><span><strong>${CUR_IP:-None}</strong> (${NET_MODE})</span>
      <span>POS Wi-Fi SSID:</span><span>${CUR_SSID:-Not configured}</span>
      <span>Setup AP SSID:</span><span>${HOST}-Setup (192.168.4.1/24)</span>
      <span>Detected USB:</span><span>${USB_STR}</span>
      <span>Effective Output:</span><span>${RESOLVED_DESC}</span>
    </div>
  </div>

  <div class="card">
    <h2>Printer Protocol &amp; Cutter Mode</h2>
    <form method="post" action="/cgi-bin/config.cgi">
      <label for="printer_mode">Command / Cutter Mode (Software-only, no EEPROM writes)</label>
      <select id="printer_mode" name="printer_mode">
        <option value="AUTO" ${SEL_AUTO}>AUTO (0519=Star, 0a5f=ZPL, else ESC/POS)</option>
        <option value="ESCPOS" ${SEL_ESCPOS}>Force ESC/POS (Cut: GS V A 3)</option>
        <option value="STAR" ${SEL_STAR}>Force Star Line Mode (Cut: ESC d 3)</option>
        <option value="ZPL" ${SEL_ZPL}>Force Zebra ZPL (^XA ... ^XZ)</option>
        <option value="EPL" ${SEL_EPL}>Force Zebra EPL2 (N / A / P1)</option>
      </select>
      <label class="chk">
        <input type="checkbox" name="status_receipt" value="1" ${CHK_RECEIPT}>
        Print status receipt / label on boot &amp; USB hotplug
      </label>
      <div class="row">
        <button type="submit" name="action" value="save_printer">Save Printer Config</button>
        <button type="submit" name="action" value="test_print" class="sec">Print Test Receipt / Label</button>
      </div>
    </form>
  </div>

  <div class="card">
    <h2>Wi-Fi &amp; Network Configuration (wlan0)</h2>
    <form method="post" action="/cgi-bin/config.cgi">
      <label for="net_mode">Operating Mode</label>
      <select id="net_mode" name="net_mode" onchange="updateNetFields()">
        <option value="DHCP" ${SEL_DHCP}>DHCP Client (Automatic IP in POS Wi-Fi + AP Fallback)</option>
        <option value="STATIC" ${SEL_STATIC}>Static IPv4 Client (Fixed IP in POS Wi-Fi + AP Fallback)</option>
        <option value="AP" ${SEL_AP}>Force Setup Access Point (${HOST}-Setup @ 192.168.4.1/24)</option>
      </select>

      <div id="client_fields">
        <label for="wifi_ssid">POS Wi-Fi SSID</label>
        <input type="text" id="wifi_ssid" name="wifi_ssid" value="${CUR_SSID}">

        <label for="wifi_psk">POS Wi-Fi WPA2 Password</label>
        <input type="password" id="wifi_psk" name="wifi_psk" placeholder="Leave blank to keep current Wi-Fi password">
        <div class="hint">Leave blank when only switching between DHCP and Static IP.</div>
      </div>

      <div id="static_fields">
        <label for="static_ip">Static IP (CIDR notation, e.g. 10.0.0.135/24)</label>
        <input type="text" id="static_ip" name="static_ip" value="${CUR_IP_INPUT}">

        <label for="gateway">Default Gateway &amp; DNS (e.g. 10.0.0.138)</label>
        <input type="text" id="gateway" name="gateway" value="${CUR_GW_INPUT}">
      </div>

      <div id="ap_info" class="info-box" style="display:none;">
        Standalone Hotspot: <strong>${HOST}-Setup</strong> &bull; IP: <strong>192.168.4.1/24</strong> (DHCP .10&ndash;.50)<br>
        WPA2 Password matches the current <strong>root</strong> password.
      </div>

      <div class="row">
        <button type="submit" name="action" value="save_network">Save Wi-Fi &amp; Network</button>
        <button type="submit" name="action" value="apply_network" class="warn">Apply Network Now</button>
      </div>
    </form>
  </div>

  <div class="card">
    <h2>Admin / Root Password (SSH &amp; Web UI)</h2>
    <form method="post" action="/cgi-bin/config.cgi">
      <label for="new_root_pw">New Root Password (min. 8 characters)</label>
      <input type="password" id="new_root_pw" name="new_root_pw" placeholder="Enter new root password">
      <div class="row">
        <button type="submit" name="action" value="save_password">Change Root Password</button>
      </div>
    </form>
  </div>
</div>
<script>
function updateNetFields() {
  var m = document.getElementById('net_mode').value;
  document.getElementById('client_fields').style.display = (m === 'AP') ? 'none' : 'block';
  document.getElementById('static_fields').style.display = (m === 'STATIC') ? 'block' : 'none';
  document.getElementById('ap_info').style.display = (m === 'AP') ? 'block' : 'none';
}
updateNetFields();
</script>
</body>
</html>
HTMLEOF
EOF
chmod +x "$WORKDIR/var/www/cgi-bin/config.cgi"

# BusyBox httpd OpenRC Service (Port 80, Basic Auth protected)
cat << 'EOF' > "$WORKDIR/etc/init.d/miniweb"
#!/sbin/openrc-run
name="miniweb"
command="/usr/sbin/httpd"
command_args="-f -p 80 -h /var/www -c /etc/httpd.conf -r Printserver-Admin"
command_background="yes"
pidfile="/run/miniweb.pid"
depend() {
    need net localmount
}
EOF
chmod +x "$WORKDIR/etc/init.d/miniweb"

# SSH Configuration
cat << 'EOF' > "$WORKDIR/etc/ssh/sshd_config"
PermitRootLogin yes
PasswordAuthentication yes
Subsystem sftp /usr/lib/ssh/sftp-server
EOF

# Raw-Print Service (Port 9100 via socat + Auto/Forced Star, ESC/POS, ZPL, EPL Status Output)
cat << 'EOF' > "$WORKDIR/etc/init.d/rawprint"
#!/sbin/openrc-run
name="rawprint"
command="/usr/bin/socat"
command_args="TCP-LISTEN:9100,fork,reuseaddr GOPEN:/dev/bondrucker"
command_background="yes"
pidfile="/run/rawprint.pid"
depend() {
    need net localmount
}
start_pre() {
    i=0
    while [ ! -c /dev/usb/lp0 ] && [ "$i" -lt 15 ]; do
        sleep 1
        i=$((i + 1))
    done
    [ -c /dev/usb/lp0 ] || return 1
    ln -sf /dev/usb/lp0 /dev/bondrucker
    [ -c /dev/bondrucker ] || return 1

    PRINTER_MODE="AUTO"
    STATUS_RECEIPT="1"
    [ -f /etc/printer.conf ] && . /etc/printer.conf

    [ "$STATUS_RECEIPT" = "1" ] || return 0

    USB_DEV_DIR=$(readlink -f /sys/class/usbmisc/lp0/device/.. 2>/dev/null || true)
    VENDOR_ID=$(cat "$USB_DEV_DIR/idVendor" 2>/dev/null || echo "0000")
    PRODUCT_ID=$(cat "$USB_DEV_DIR/idProduct" 2>/dev/null || echo "0000")
    IP_ADDR=$(ip -4 -o addr show wlan0 | awk '{print $4}' | cut -d/ -f1)
    HOST=$(hostname)

    if [ "$IP_ADDR" = "192.168.4.1" ]; then
        MODE="SETUP-AP (${HOST}-Setup)"
    else
        SSID=$(grep -m1 'ssid=' /etc/wpa_supplicant/client.conf | cut -d'"' -f2)
        MODE="WLAN ($SSID)"
    fi

    case "$PRINTER_MODE" in
        STAR)
            EFF_LANG="STAR"
            EMUL="Star Line [forced]"
            ;;
        ESCPOS)
            EFF_LANG="ESCPOS"
            EMUL="ESC/POS [forced]"
            ;;
        ZPL)
            EFF_LANG="ZPL"
            EMUL="ZPL [forced]"
            ;;
        EPL)
            EFF_LANG="EPL"
            EMUL="EPL2 [forced]"
            ;;
        *)
            case "$VENDOR_ID" in
                0519)
                    EFF_LANG="STAR"
                    EMUL="Star Line [auto]"
                    ;;
                0a5f)
                    EFF_LANG="ZPL"
                    EMUL="ZPL [auto]"
                    ;;
                *)
                    EFF_LANG="ESCPOS"
                    EMUL="ESC/POS [auto]"
                    ;;
            esac
            ;;
    esac

    case "$EFF_LANG" in
        ZPL)
            printf "^XA\n^CI28\n^FO30,25^A0N,30,30^FDPRINTSERVER READY^FS\n^FO30,62^GB380,2,2^FS\n^FO30,76^A0N,22,22^FDHost: %s^FS\n^FO30,104^A0N,22,22^FDNet:  %s^FS\n^FO30,132^A0N,22,22^FDIP:   %s^FS\n^FO30,160^A0N,22,22^FDPort: 9100 (%s)^FS\n^FO30,188^A0N,22,22^FDUSB:  %s:%s^FS\n^XZ\n" \
                "$HOST" "$MODE" "${IP_ADDR:-No IP}" "$EMUL" "$VENDOR_ID" "$PRODUCT_ID" > /dev/bondrucker
            ;;
        EPL)
            printf "\nN\nA30,20,0,3,1,1,N,\"PRINTSERVER READY\"\nLO30,55,380,2\nA30,70,0,2,1,1,N,\"Host: %s\"\nA30,95,0,2,1,1,N,\"Net:  %s\"\nA30,120,0,2,1,1,N,\"IP:   %s\"\nA30,145,0,2,1,1,N,\"Port: 9100 (%s)\"\nA30,170,0,2,1,1,N,\"USB:  %s:%s\"\nP1\n" \
                "$HOST" "$MODE" "${IP_ADDR:-No IP}" "$EMUL" "$VENDOR_ID" "$PRODUCT_ID" > /dev/bondrucker
            ;;
        *)
            if [ "$EFF_LANG" = "STAR" ]; then
                CUT_SEQ="\x1b\x64\x03"
            else
                CUT_SEQ="\x1d\x56\x41\x03"
            fi
            printf "\x1b\x40\n==============================\n" > /dev/bondrucker
            printf "  PRINTSERVER READY\n" >> /dev/bondrucker
            printf "==============================\n" >> /dev/bondrucker
            printf "Host: %s\n" "$HOST" >> /dev/bondrucker
            printf "Net:  %s\n" "$MODE" >> /dev/bondrucker
            printf "IP:   %s\n" "${IP_ADDR:-No IP}" >> /dev/bondrucker
            printf "Port: 9100 (%s)\n" "$EMUL" >> /dev/bondrucker
            printf "USB:  %s:%s\n" "$VENDOR_ID" "$PRODUCT_ID" >> /dev/bondrucker
            printf "==============================\n\n\n\n%b" "$CUT_SEQ" >> /dev/bondrucker
            ;;
    esac
}
EOF
chmod +x "$WORKDIR/etc/init.d/rawprint"

# Offline Package Setup Script (/root/setup-printer.sh)
cat << 'EOF' > "$WORKDIR/root/setup-printer.sh"
#!/bin/sh
set -e

mount -o remount,rw /media/mmcblk0p1 2>/dev/null || true
mkdir -p /media/mmcblk0p1/cache
rm -rf /etc/apk/cache
ln -s /media/mmcblk0p1/cache /etc/apk/cache

rm -f /media/mmcblk0p1/cache/._* /media/mmcblk0p1/cache/*.[0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f].apk
apk add --no-network --allow-untrusted --repositories-file /dev/null /media/mmcblk0p1/cache/[a-z0-9]*.apk || {
    for pkg in /media/mmcblk0p1/cache/[a-z0-9]*.apk; do
        apk add --no-network --allow-untrusted --repositories-file /dev/null "$pkg" 2>/dev/null || true
    done
}

sed -i '/usb\/lp0/d' /etc/mdev.conf 2>/dev/null || true
echo "usb/lp0 root:lp 660 */root/printer-hotplug.sh" >> /etc/mdev.conf

modprobe bcm2835_wdt 2>/dev/null || true

rc-update -u
rc-service miniweb restart || true
rc-service rawprint restart || true
if grep -q '^# MODE=AP' /root/wifi-fallback.sh 2>/dev/null && [ -x /etc/init.d/dnsmasq ]; then
    rc-update add dnsmasq default
    rc-service dnsmasq restart
fi
if grep -q '^# MODE=AP' /root/wifi-fallback.sh 2>/dev/null && [ -x /usr/sbin/dnsmasq ] && ! pgrep -x dnsmasq >/dev/null 2>&1; then
    start-stop-daemon --start --background --exec /usr/sbin/dnsmasq -- --keep-in-foreground --conf-file=/etc/dnsmasq.conf
fi
EOF
chmod +x "$WORKDIR/root/setup-printer.sh"

# Firstboot OpenRC Service
cat << 'EOF' > "$WORKDIR/etc/init.d/firstboot-printer"
#!/sbin/openrc-run
depend() {
    need networking localmount
    before sshd rawprint miniweb
}
start() {
    . /root/printpi-lib.sh
    if [ -f /root/.init_pw ]; then
        chpasswd -c SHA512 < /root/.init_pw
        rm -f /root/.init_pw
        sync_httpd_auth
    fi

    if /root/setup-printer.sh; then
        ssh-keygen -A
        mount -o remount,rw /media/mmcblk0p1 2>/dev/null || true
        rc-update del firstboot-printer default
        rm -f /etc/init.d/firstboot-printer
        rm -f /media/mmcblk0p1/headless.apkovl.tar.gz
        commit_all_lbu
        eend 0
    else
        eend 1
    fi
}
EOF
chmod +x "$WORKDIR/etc/init.d/firstboot-printer"

# Runlevel Symlinks
ln -sf /etc/init.d/modloop "$WORKDIR/etc/runlevels/sysinit/modloop"
ln -sf /etc/init.d/hwdrivers "$WORKDIR/etc/runlevels/sysinit/hwdrivers"
ln -sf /etc/init.d/mdev "$WORKDIR/etc/runlevels/sysinit/mdev"

ln -sf /etc/init.d/networking "$WORKDIR/etc/runlevels/boot/networking"
ln -sf /etc/init.d/sshd "$WORKDIR/etc/runlevels/default/sshd"
ln -sf /etc/init.d/crond "$WORKDIR/etc/runlevels/default/crond"
ln -sf /etc/init.d/watchdog "$WORKDIR/etc/runlevels/default/watchdog"
ln -sf /etc/init.d/miniweb "$WORKDIR/etc/runlevels/default/miniweb"
ln -sf /etc/init.d/firstboot-printer "$WORKDIR/etc/runlevels/default/firstboot-printer"
ln -sf /etc/init.d/rawprint "$WORKDIR/etc/runlevels/default/rawprint"

# ------------------------------------------------------------------------------
# 6. Cross-Platform Archive Creation (Linux & macOS compatible)
# ------------------------------------------------------------------------------
if [[ "$(uname -s)" == "Darwin" ]]; then
    (cd "$WORKDIR" && COPYFILE_DISABLE=1 tar --no-xattrs -czf - *) > "$OUT_FILE"
else
    (cd "$WORKDIR" && tar --owner=0 --group=0 -czf - *) > "$OUT_FILE"
fi

sync 2>/dev/null || true
echo ""
echo "Successfully built: $OUT_FILE (including offline packages in $CACHE_DIR)"
