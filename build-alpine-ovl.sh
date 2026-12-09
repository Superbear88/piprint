#!/usr/bin/env bash
set -euo pipefail

echo "=== Alpine Printserver Builder (100% Offline + DHCP + set-static-ip.sh + socat + Fallback-AP) ==="

while [[ -z "${WIFI_SSID:-}" ]]; do
    read -rp "Kassen-WLAN SSID: " WIFI_SSID
done

while true; do
    read -rsp "Kassen-WLAN Passwort: " WIFI_PSK
    echo ""
    [[ -z "$WIFI_PSK" ]] && continue
    read -rsp "Kassen-WLAN Passwort wiederholen: " WIFI_PSK_CONFIRM
    echo ""
    [[ "$WIFI_PSK" == "$WIFI_PSK_CONFIRM" ]] && break
    echo "Passwörter stimmen nicht überein – bitte erneut eingeben."
done

while true; do
    read -rsp "Root-Passwort (min. 8 Zeichen für Fallback-AP): " ROOT_PW
    echo ""
    if [[ ${#ROOT_PW} -lt 8 ]]; then
        echo "Zu kurz: WPA2 für den Fallback-AP erfordert mindestens 8 Zeichen."
        continue
    fi
    read -rsp "Root-Passwort wiederholen: " ROOT_PW_CONFIRM
    echo ""
    [[ "$ROOT_PW" == "$ROOT_PW_CONFIRM" ]] && break
    echo "Passwörter stimmen nicht überein – bitte erneut eingeben."
done

read -rp "Hostname [printpi]: " HOSTNAME
HOSTNAME="${HOSTNAME:-printpi}"

# Zielpfad auf SD-Karte erkennen (sonst lokales Verzeichnis)
TARGET_DIR="."
for d in /Volumes/PIBOOT /Volumes/BOOT /Volumes/NO\ NAME /media/*/BOOT /mnt; do
    [[ -d "$d" && -w "$d" ]] && TARGET_DIR="$d" && break
done

# macOS Spotlight-Indizierung auf der SD-Karte unterbinden
touch "$TARGET_DIR/.metadata_never_index" 2>/dev/null || true

OUT_FILE="$TARGET_DIR/headless.apkovl.tar.gz"
CACHE_DIR="$TARGET_DIR/cache"
mkdir -p "$CACHE_DIR"

echo "Lade Offline-Pakete für aarch64 nach $CACHE_DIR ..."
BASE_URL="https://dl-cdn.alpinelinux.org/alpine/latest-stable/main/aarch64"
curl -fsSL "$BASE_URL/APKINDEX.tar.gz" -o "$CACHE_DIR/APKINDEX.tar.gz"

PKGS=$(python3 - "$CACHE_DIR/APKINDEX.tar.gz" << 'PY'
import sys, tarfile

wanted = {
    "socat", "readline", "ncurses-libs", "ncurses-terminfo-base",
    "libncursesw", "libformw", "libmenuw", "libpanelw", "openssl"
}
found = {}
with tarfile.open(sys.argv[1], "r:gz") as tf:
    data = tf.extractfile("APKINDEX").read().decode("utf-8", errors="ignore")

for block in data.strip().split("\n\n"):
    meta = {}
    for line in block.splitlines():
        if ":" in line:
            k, v = line.split(":", 1)
            meta[k] = v
    pkg = meta.get("P")
    if pkg in wanted and pkg not in found:
        found[pkg] = f"{pkg}-{meta['V']}.apk"

for fname in found.values():
    print(fname)
PY
)

for pkg_file in $PKGS; do
    echo " -> $pkg_file"
    curl -fsSL "$BASE_URL/$pkg_file" -o "$CACHE_DIR/$pkg_file"
done

WORKDIR=$(mktemp -d)
trap 'rm -rf "$WORKDIR"' EXIT

mkdir -p "$WORKDIR/etc/apk" \
         "$WORKDIR/etc/network" \
         "$WORKDIR/etc/wpa_supplicant" \
         "$WORKDIR/etc/ssh" \
         "$WORKDIR/etc/lbu" \
         "$WORKDIR/etc/init.d" \
         "$WORKDIR/etc/runlevels/sysinit" \
         "$WORKDIR/etc/runlevels/boot" \
         "$WORKDIR/etc/runlevels/default" \
         "$WORKDIR/root"

# 1. Hostname & Zeitzone
echo "$HOSTNAME" > "$WORKDIR/etc/hostname"
ln -sf /usr/share/zoneinfo/Europe/Vienna "$WORKDIR/etc/localtime"

# 2. LBU Zielmedium auf SD-Karte festlegen
cat << 'EOF' > "$WORKDIR/etc/lbu/lbu.conf"
LBU_MEDIA=mmcblk0p1
EOF

# 3. Initiales Root-Passwort für Erstboot hinterlegen
printf 'root:%s\n' "$ROOT_PW" > "$WORKDIR/root/.init_pw"
chmod 600 "$WORKDIR/root/.init_pw"

# 4. Repositories & Pakete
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

# 5. Netzwerk direkt über /etc/network/interfaces steuern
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

# 6. WLAN-Manager-Skript (Standard: DHCP im Kassen-WLAN, sonst Fallback-AP 192.168.4.1)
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

# 7. Hilfsskript am Pi zum nachträglichen Umstellen auf statische IP (/root/set-static-ip.sh)
cat << 'EOF' > "$WORKDIR/root/set-static-ip.sh"
#!/bin/sh
set -e

echo "=== Statische IP für Kassen-WLAN setzen ==="
printf "Statische IP inkl. Prefix [10.0.0.135/24]: "
read STATIC_IP
STATIC_IP="${STATIC_IP:-10.0.0.135/24}"

printf "Gateway & DNS [10.0.0.138]: "
read GATEWAY
GATEWAY="${GATEWAY:-10.0.0.138}"

mount -o remount,rw /media/mmcblk0p1 2>/dev/null || true

cat << INNER > /root/wifi-fallback.sh
#!/bin/sh
set -e

w=0
while [ ! -d /sys/class/net/wlan0 ] && [ "\$w" -lt 15 ]; do
    sleep 1
    w=\$((w + 1))
done

ip link set wlan0 up
killall wpa_supplicant udhcpd udhcpc 2>/dev/null || true
rm -f /var/run/wpa_supplicant/wlan0

wpa_supplicant -B -i wlan0 -c /etc/wpa_supplicant/client.conf
i=0
CONNECTED=0
while [ "\$i" -lt 20 ]; do
    if wpa_cli -i wlan0 status 2>/dev/null | grep -q "wpa_state=COMPLETED"; then
        CONNECTED=1
        break
    fi
    sleep 1
    i=\$((i + 1))
done

if [ "\$CONNECTED" -eq 1 ]; then
    ip addr flush dev wlan0
    ip addr add "$STATIC_IP" dev wlan0
    ip route replace default via "$GATEWAY" dev wlan0
    printf "nameserver %s\n" "$GATEWAY" > /etc/resolv.conf
    exit 0
fi

killall wpa_supplicant 2>/dev/null || true
rm -f /var/run/wpa_supplicant/wlan0
ip addr flush dev wlan0
ip addr add 192.168.4.1/24 dev wlan0
wpa_supplicant -B -i wlan0 -c /etc/wpa_supplicant/ap.conf
touch /var/lib/misc/udhcpd.leases
udhcpd /etc/udhcpd.conf
INNER
chmod +x /root/wifi-fallback.sh

lbu include /root
lbu commit -d mmcblk0p1
sync
mount -o remount,ro /media/mmcblk0p1 2>/dev/null || true

echo "Gespeichert: $STATIC_IP (Gateway/DNS: $GATEWAY)"
printf "Jetzt direkt übernehmen & Status-Bon drucken? [j/N]: "
read APPLY
case "$APPLY" in
    j|J|y|Y)
        /root/wifi-fallback.sh
        rc-service rawprint restart
        ;;
esac
EOF
chmod +x "$WORKDIR/root/set-static-ip.sh"

# 8. SSH: Root-Login per Passwort
cat << 'EOF' > "$WORKDIR/etc/ssh/sshd_config"
PermitRootLogin yes
PasswordAuthentication yes
Subsystem sftp /usr/lib/ssh/sftp-server
EOF

# 9. Raw-Print Dienst auf Port 9100 mit socat & Status-Bon bei jedem Start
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

    if [ "$VENDOR_ID" = "0519" ]; then
        CUT_SEQ="\x1b\x64\x03"
        EMUL="Star Line"
    else
        CUT_SEQ="\x1d\x56\x41\x03"
        EMUL="ESC/POS"
    fi

    printf "\x1b\x40\n==============================\n" > /dev/bondrucker
    printf "  PRINTSERVER BEREIT\n" >> /dev/bondrucker
    printf "==============================\n" >> /dev/bondrucker
    printf "Host: %s\n" "$HOST" >> /dev/bondrucker
    printf "Netz: %s\n" "$MODE" >> /dev/bondrucker
    printf "IP:   %s\n" "${IP_ADDR:-Keine IP}" >> /dev/bondrucker
    printf "Port: 9100 (%s)\n" "$EMUL" >> /dev/bondrucker
    printf "USB:  %s:%s\n" "$VENDOR_ID" "$PRODUCT_ID" >> /dev/bondrucker
    printf "==============================\n\n\n\n%b" "$CUT_SEQ" >> /dev/bondrucker
}
EOF
chmod +x "$WORKDIR/etc/init.d/rawprint"

# 10. Offline-Paketinstallation beim Erststart (/root/setup-printer.sh)
cat << 'EOF' > "$WORKDIR/root/setup-printer.sh"
#!/bin/sh
set -e

mount -o remount,rw /media/mmcblk0p1 2>/dev/null || true
mkdir -p /media/mmcblk0p1/cache
rm -rf /etc/apk/cache
ln -s /media/mmcblk0p1/cache /etc/apk/cache

apk add --no-network --allow-untrusted /media/mmcblk0p1/cache/*.apk

sed -i '/usb\/lp0/d' /etc/mdev.conf 2>/dev/null || true
echo "usb/lp0 root:lp 660 >bondrucker" >> /etc/mdev.conf

rc-update -u
rc-service rawprint start
EOF
chmod +x "$WORKDIR/root/setup-printer.sh"

# 11. OpenRC-Dienst für Erststart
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

# 12. Runlevels verknüpfen
ln -sf /etc/init.d/modloop "$WORKDIR/etc/runlevels/sysinit/modloop"
ln -sf /etc/init.d/hwdrivers "$WORKDIR/etc/runlevels/sysinit/hwdrivers"
ln -sf /etc/init.d/mdev "$WORKDIR/etc/runlevels/sysinit/mdev"

ln -sf /etc/init.d/networking "$WORKDIR/etc/runlevels/boot/networking"
ln -sf /etc/init.d/sshd "$WORKDIR/etc/runlevels/default/sshd"
ln -sf /etc/init.d/firstboot-printer "$WORKDIR/etc/runlevels/default/firstboot-printer"
ln -sf /etc/init.d/rawprint "$WORKDIR/etc/runlevels/default/rawprint"

(cd "$WORKDIR" && COPYFILE_DISABLE=1 tar --no-xattrs -czf - *) > "$OUT_FILE"
echo "Fertig erstellt: $OUT_FILE (inkl. Offline-Pakete in $CACHE_DIR)"
