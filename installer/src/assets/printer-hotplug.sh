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
