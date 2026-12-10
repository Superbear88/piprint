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
if grep -q '^# MODE=AP' /root/wifi-fallback.sh 2>/dev/null; then
    [ -x /root/print-wifi-qr.sh ] && /root/print-wifi-qr.sh || true
    if [ -x /usr/sbin/dnsmasq ]; then
        killall dnsmasq 2>/dev/null || true
        start-stop-daemon --start --background --exec /usr/sbin/dnsmasq -- --keep-in-foreground --conf-file=/etc/dnsmasq.conf
    fi
fi
rc-service miniweb restart || true
rc-service rawprint restart || true
