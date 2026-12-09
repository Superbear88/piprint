#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BUILDER="$SCRIPT_DIR/build-alpine-ovl.sh"
CONTAINER_NAME="printpi-sim"
HOST_WEB_PORT="${HOST_WEB_PORT:-8080}"
HOST_RAW_PORT="${HOST_RAW_PORT:-9100}"
HOST_SSH_PORT="${HOST_SSH_PORT:-2222}"

if command -v docker >/dev/null 2>&1; then
    RT="docker"
elif command -v podman >/dev/null 2>&1; then
    RT="podman"
else
    echo "Error: Neither docker (OrbStack / Docker Desktop) nor podman found in PATH."
    exit 1
fi

[[ -f "$BUILDER" ]] || { echo "Error: $BUILDER not found"; exit 1; }

TMP_SD=$(mktemp -d /tmp/printpi-container-sd.XXXXXX)
cleanup() {
    rm -rf "$TMP_SD"
}
trap cleanup EXIT

echo "=== 1. Building Overlay & Offline Cache (without RPi kernel tarball) ==="
printf "c\n%s\nn\nTestPOS-WiFi\nTestPassword123\nTestPassword123\nRootPass123\nRootPass123\nprintpi\n" "$TMP_SD" \
    | bash "$BUILDER"

echo ""
echo "=== 2. Starting Native aarch64 Alpine Container ($CONTAINER_NAME) ==="
"$RT" rm -f "$CONTAINER_NAME" >/dev/null 2>&1 || true

"$RT" run -d \
    --name "$CONTAINER_NAME" \
    --hostname printpi \
    --privileged \
    -p "${HOST_WEB_PORT}:80" \
    -p "${HOST_RAW_PORT}:9100" \
    -p "${HOST_SSH_PORT}:22" \
    -v "$TMP_SD:/media/mmcblk0p1" \
    alpine:latest \
    sh -c 'tail -f /dev/null' >/dev/null

echo "=== 3. Extracting Overlay, Simulating USB Printer & Booting Services ==="
"$RT" exec "$CONTAINER_NAME" sh -e -c '
    # Extract to staging dir first and preserve container-specific files (/etc/hostname, /etc/apk/world)
    mkdir -p /tmp/ovl
    tar -xzf /media/mmcblk0p1/headless.apkovl.tar.gz -C /tmp/ovl
    rm -f /tmp/ovl/etc/hostname /tmp/ovl/etc/apk/world
    cp -a /tmp/ovl/. /
    rm -rf /tmp/ovl

    # Map wlan0 checks in scripts to eth0 inside the container
    sed -i "s/wlan0/eth0/g" /root/printpi-lib.sh /etc/init.d/rawprint

    # Simulate USB printer character device (/dev/usb/lp0 -> /dev/bondrucker)
    mkdir -p /dev/usb
    rm -f /dev/usb/lp0 /dev/bondrucker
    touch /tmp/virtual-printer.out
    ln -sf /tmp/virtual-printer.out /dev/bondrucker

    # Set root password & sync BusyBox httpd Basic Auth hash
    . /root/printpi-lib.sh
    if [ -f /root/.init_pw ]; then
        chpasswd -c SHA512 < /root/.init_pw
        rm -f /root/.init_pw
        sync_httpd_auth
    fi

    # Install cached offline APKs (socat + libs) & openrc/openssh for container services
    apk add --no-network --allow-untrusted /media/mmcblk0p1/cache/*.apk
    apk add --no-cache openrc openssh >/dev/null

    # Start OpenRC softlevel default (sshd, miniweb)
    mkdir -p /run/openrc
    touch /run/openrc/softlevel
    rc-service sshd start
    rc-service miniweb start

    # Start rawprint socat listener directly onto /dev/bondrucker file
    start-stop-daemon --start --background --make-pidfile --pidfile /run/rawprint.pid \
        --exec /usr/bin/socat -- TCP-LISTEN:9100,fork,reuseaddr OPEN:/dev/bondrucker,creat,append
'

echo ""
echo "=================================================================="
echo "  Alpine Printserver Simulation Running ($CONTAINER_NAME)"
echo "=================================================================="
echo "  Web UI (Basic Auth) : http://localhost:${HOST_WEB_PORT}/"
echo "    Username          : root"
echo "    Password          : RootPass123"
echo ""
echo "  SSH Access          : ssh -p ${HOST_SSH_PORT} root@localhost (Password: RootPass123)"
echo "  Raw TCP Print Port  : localhost:${HOST_RAW_PORT}"
echo "  Test Print Command  : printf 'Hello POS\\n' | nc -w 1 localhost ${HOST_RAW_PORT}"
echo "  View Printer Output : $RT exec $CONTAINER_NAME cat /tmp/virtual-printer.out"
echo ""
echo "  Interactive TUIs    : $RT exec -it $CONTAINER_NAME /root/set-printer.sh"
echo "                        $RT exec -it $CONTAINER_NAME /root/set-ip.sh"
echo "  Stop & Remove       : $RT rm -f $CONTAINER_NAME"
echo "=================================================================="
