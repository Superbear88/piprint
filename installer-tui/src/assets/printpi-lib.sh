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
