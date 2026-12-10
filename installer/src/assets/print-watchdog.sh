#!/bin/sh
if ! ip -4 -o addr show wlan0 2>/dev/null | grep -q "192.168.4.1"; then
    if ! wpa_cli -i wlan0 status 2>/dev/null | grep -q "wpa_state=COMPLETED"; then
        /root/wifi-fallback.sh >/dev/null 2>&1 || true
    fi
fi

if [ -c /dev/usb/lp0 ]; then
    [ -L /dev/bondrucker ] || ln -sf /dev/usb/lp0 /dev/bondrucker
    if ! rc-service rawprint status >/dev/null 2>&1 || ! netstat -tuln 2>/dev/null | grep -q ":9100 "; then
        rc-service rawprint restart >/dev/null 2>&1 || true
    fi
fi
