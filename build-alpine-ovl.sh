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
    prompt_secret "Root Password (min. 8 chars, also used for Fallback AP WPA2): " ROOT_PW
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

# Resolve socat + all its transitive dependencies automatically from APKINDEX
queue = ["socat"]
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

# Initial Root Password for First Boot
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
    key_mgmt=WPA-PSK
    psk="$ROOT_PW"
}
EOF
chmod 600 "$WORKDIR/etc/wpa_supplicant/ap.conf"

cat << 'EOF' > "$WORKDIR/etc/udhcpd.conf"
start 192.168.4.10
end 192.168.4.50
interface wlan0
option subnet 255.255.255.0
option router 192.168.4.1
option lease 86400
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
killall wpa_supplicant udhcpd udhcpc 2>/dev/null || true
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
ip addr flush dev wlan0
ip addr add 192.168.4.1/24 dev wlan0
wpa_supplicant -B -i wlan0 -c /etc/wpa_supplicant/ap.conf
touch /var/lib/misc/udhcpd.leases
udhcpd /etc/udhcpd.conf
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
# 1. Check Wi-Fi connection (unless intentionally running in Fallback AP mode)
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

# Interactive Network TUI (/root/set-ip.sh)
cat << 'EOF' > "$WORKDIR/root/set-ip.sh"
#!/bin/sh
set -e

WIFI_SCRIPT="/root/wifi-fallback.sh"
BOOT_DEV="/media/mmcblk0p1"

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

get_current_mode() {
    if [ -f "$WIFI_SCRIPT" ] && grep -q "udhcpc" "$WIFI_SCRIPT"; then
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

    cat << 'INNER_HEAD' > "$WIFI_SCRIPT"
#!/bin/sh
set -e

w=0
while [ ! -d /sys/class/net/wlan0 ] && [ "$w" -lt 15 ]; do
    sleep 1
    w=$((w + 1))
done

ip link set wlan0 up
killall wpa_supplicant udhcpd udhcpc 2>/dev/null || true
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
ip addr flush dev wlan0
ip addr add 192.168.4.1/24 dev wlan0
wpa_supplicant -B -i wlan0 -c /etc/wpa_supplicant/ap.conf
touch /var/lib/misc/udhcpd.leases
udhcpd /etc/udhcpd.conf
INNER_TAIL
    chmod +x "$WIFI_SCRIPT"
}

commit_overlay() {
    printf "\n${C_CYAN}[*] Saving configuration to SD card (lbu commit)...${C_RESET}\n"
    mount -o remount,rw "$BOOT_DEV" 2>/dev/null || true
    lbu include /root
    lbu commit -d mmcblk0p1
    sync
    mount -o remount,ro "$BOOT_DEV" 2>/dev/null || true
    printf "${C_GREEN}[✓] Configuration persisted on %s.${C_RESET}\n" "$BOOT_DEV"
}

apply_now_prompt() {
    printf "\n${C_YELLOW}Apply network changes now & print new status receipt? [y/N]: ${C_RESET}"
    read -r APPLY
    case "$APPLY" in
        y|Y|yes|YES)
            printf "${C_CYAN}[*] Reconfiguring wlan0 (SSH session may disconnect if IP changed)...${C_RESET}\n"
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

draw_ui() {
    clear 2>/dev/null || true
    MODE=$(get_current_mode)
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
    printf "  Fallback AP : 192.168.4.1/24 (%s-Setup)\n" "$HOST"
    printf "${C_CYAN}"
    printf "+----------------------------------------------------------+\n"
    printf "${C_RESET}"
    printf "  ${C_BOLD}[1]${C_RESET} Set Static IP Address (IPv4/CIDR + Gateway/DNS)\n"
    printf "  ${C_BOLD}[2]${C_RESET} Switch to DHCP (Automatic IP)\n"
    printf "  ${C_BOLD}[3]${C_RESET} Print Current Status Receipt / Label\n"
    printf "  ${C_BOLD}[0]${C_RESET} Exit\n"
    printf "${C_CYAN}"
    printf "+----------------------------------------------------------+\n"
    printf "${C_RESET}"
    printf "Select an option [0-3]: "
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

# Interactive Printer Mode Switcher TUI (/root/set-printer.sh) - Software Override Only (No EEPROM Writes)
cat << 'EOF' > "$WORKDIR/root/set-printer.sh"
#!/bin/sh
set -e

CONF_FILE="/etc/printer.conf"
BOOT_DEV="/media/mmcblk0p1"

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

load_conf() {
    PRINTER_MODE="AUTO"
    STATUS_RECEIPT="1"
    [ -f "$CONF_FILE" ] && . "$CONF_FILE"
}

save_conf() {
    cat << CONF > "$CONF_FILE"
PRINTER_MODE="$PRINTER_MODE"
STATUS_RECEIPT="$STATUS_RECEIPT"
CONF
    printf "\n${C_CYAN}[*] Persisting printer configuration (lbu commit)...${C_RESET}\n"
    mount -o remount,rw "$BOOT_DEV" 2>/dev/null || true
    lbu include "$CONF_FILE"
    lbu commit -d mmcblk0p1
    sync
    mount -o remount,ro "$BOOT_DEV" 2>/dev/null || true
    printf "${C_GREEN}[✓] Configuration saved on %s.${C_RESET}\n" "$BOOT_DEV"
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
    if [ ! -c /dev/usb/lp0 ]; then
        printf "\n${C_RED}Error: /dev/usb/lp0 not found. Is the printer connected and powered on?${C_RESET}\n"
        return
    fi
    ln -sf /dev/usb/lp0 /dev/bondrucker
    EFF=$(resolve_effective_mode)
    HOST=$(hostname)
    IP_ADDR=$(ip -4 -o addr show wlan0 2>/dev/null | awk '{print $4}' | cut -d/ -f1)

    printf "\n${C_CYAN}[*] Sending %s test output to /dev/bondrucker...${C_RESET}\n" "$EFF"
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
    printf "${C_GREEN}[✓] Test print sent.${C_RESET}\n"
}

draw_ui() {
    clear 2>/dev/null || true
    load_conf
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
            1)
                load_conf
                PRINTER_MODE="AUTO"
                save_conf
                printf "\nPress Enter to return to menu..."
                read -r _
                ;;
            2)
                load_conf
                PRINTER_MODE="STAR"
                save_conf
                printf "\nPress Enter to return to menu..."
                read -r _
                ;;
            3)
                load_conf
                PRINTER_MODE="ESCPOS"
                save_conf
                printf "\nPress Enter to return to menu..."
                read -r _
                ;;
            4)
                load_conf
                PRINTER_MODE="ZPL"
                save_conf
                printf "\nPress Enter to return to menu..."
                read -r _
                ;;
            5)
                load_conf
                PRINTER_MODE="EPL"
                save_conf
                printf "\nPress Enter to return to menu..."
                read -r _
                ;;
            6)
                load_conf
                if [ "$STATUS_RECEIPT" = "1" ]; then
                    STATUS_RECEIPT="0"
                else
                    STATUS_RECEIPT="1"
                fi
                save_conf
                printf "\nPress Enter to return to menu..."
                read -r _
                ;;
            7)
                load_conf
                print_test_output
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
chmod +x "$WORKDIR/root/set-printer.sh"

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
        MODE="FALLBACK-AP (${HOST}-Setup)"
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

apk add --no-network --allow-untrusted /media/mmcblk0p1/cache/*.apk

sed -i '/usb\/lp0/d' /etc/mdev.conf 2>/dev/null || true
echo "usb/lp0 root:lp 660 */root/printer-hotplug.sh" >> /etc/mdev.conf

modprobe bcm2835_wdt 2>/dev/null || true

rc-update -u
rc-service rawprint start
EOF
chmod +x "$WORKDIR/root/setup-printer.sh"

# Firstboot OpenRC Service
cat << 'EOF' > "$WORKDIR/etc/init.d/firstboot-printer"
#!/sbin/openrc-run
depend() {
    need networking localmount
    before sshd rawprint
}
start() {
    if [ -f /root/.init_pw ]; then
        chpasswd -c SHA512 < /root/.init_pw
        rm -f /root/.init_pw
    fi

    if /root/setup-printer.sh; then
        ssh-keygen -A
        mount -o remount,rw /media/mmcblk0p1 2>/dev/null || true
        rc-update del firstboot-printer default
        rm -f /etc/init.d/firstboot-printer
        rm -f /media/mmcblk0p1/headless.apkovl.tar.gz
        lbu include /root
        lbu include /etc/init.d/rawprint
        lbu include /etc/printer.conf
        lbu include /etc/mdev.conf
        lbu include /etc/crontabs
        lbu include /etc/modules
        lbu commit -d mmcblk0p1
        sync
        mount -o remount,ro /media/mmcblk0p1 2>/dev/null || true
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
