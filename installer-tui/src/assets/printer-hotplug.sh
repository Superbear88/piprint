#!/bin/sh
case "$ACTION" in
    add)
        ln -sf /dev/usb/lp0 /dev/bondrucker
        if [ -x /etc/init.d/rawprint ]; then
            rc-service rawprint stop 2>/dev/null || true
if grep -q '^# MODE=AP' /root/wifi-fallback.sh 2>/dev/null && [ -x /root/print-wifi-qr.sh ]; then /root/print-wifi-qr.sh || true; fi
rc-service rawprint start >/dev/null 2>&1 || true
        fi
        ;;
    remove)
        rm -f /dev/bondrucker
        if [ -x /etc/init.d/rawprint ]; then
            rc-service rawprint stop >/dev/null 2>&1 || true
        fi
        ;;
esac
