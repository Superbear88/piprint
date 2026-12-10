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
rc-service miniweb start
rc-service rawprint start
