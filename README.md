# Alpine Headless Raw Printserver (Raspberry Pi Zero 2 W)

Zero-maintenance, 100% offline-bootable raw TCP printserver (Port `9100`, HP JetDirect / Socket compatible) built on **Alpine Linux (`aarch64` diskless RAM mode)** with persistent `lbu` overlay configuration.

---

## Features

* **100% Offline First Boot:** Downloads `socat`, `busybox-extras`, and all recursive `.apk` dependencies onto the SD card's `cache/` directory during build time — no internet connection required on the Raspberry Pi.
* **Plug & Play USB + USB-to-Parallel Support:** Automatically maps `/dev/usb/lp0` to `/dev/bondrucker` via `mdev` hotplug and forwards raw TCP port `9100` 1:1 to the printer.
* **Multi-Protocol Support (Receipts & Labels):**
  * **ESC/POS** (Epson, Bixolon, generic thermal receipt printers — Cut: `GS V A 3`)
  * **Star Line Mode** (Star Micronics — Auto-detected via USB VID `0519`, Cut: `ESC d 3`)
  * **Zebra ZPL** (Auto-detected via Zebra USB VID `0a5f` — `^XA ... ^XZ`)
  * **Zebra EPL2** (Selectable via Web UI or CLI TUI — `N / A / P1`)
* **Zero-Dependency Web UI (Port `80`):** Built on BusyBox `httpd` + POSIX CGI (`/var/www/cgi-bin/config.cgi`), protected with HTTP Basic Auth (`root` + your root password).
* **Three Wi-Fi Operating Modes & Manual AP Mode Switch:**
  * `DHCP` — Automatic IPv4 in POS Wi-Fi (falls back to Setup AP if unreachable)
  * `STATIC` — Fixed IPv4/CIDR + Gateway/DNS in POS Wi-Fi (falls back to Setup AP if unreachable)
  * `AP` — **Manual Setup Access Point Switch** (`<Hostname>-Setup` on `192.168.4.1/24`) — switch directly into standalone hotspot mode anytime via Web UI or `/root/set-ip.sh` without needing invalid Wi-Fi credentials.
* **Self-Healing & SD-Card Safe:** Runs entirely in RAM (`tmpfs`), mounts `/media/mmcblk0p1` read-only after `lbu commit`, and monitors Wi-Fi + port `9100` every minute via `print-watchdog.sh` and hardware watchdog `bcm2835_wdt`.

---

## Quick Start (Build SD Card on macOS or Linux)

1. Format a microSD card as **FAT32** (`MS-DOS`).
2. Run the interactive builder script:
   ```bash
   chmod +x build-alpine-ovl.sh
   ./build-alpine-ovl.sh
   ```
3. Select the mounted SD card, let it download & extract the latest Alpine RPi `aarch64` release, and enter your **POS Wi-Fi SSID/Password**, **Root Password** (min. 8 characters, also used as WPA2 password for the `<Hostname>-Setup` AP), and **Hostname** (default: `printpi`).
4. Insert the SD card into the Raspberry Pi Zero 2 W, connect the USB printer, and power it on. On first boot, the printer prints a status receipt/label showing its IP address and active emulation mode.

---

## Web Interface & CLI Management

### Web Configuration UI (`http://<ip>/`)

![Web Configuration UI](webserver.png)

* **URL:** `http://<pi-ip>/` (or `http://192.168.4.1/` when in Setup AP mode)
* **Username:** `root`
* **Password:** The root password configured during `build-alpine-ovl.sh` (synced with `/etc/shadow` SHA-512 hash in `/etc/httpd.conf`)

From the browser you can:
* **Configure Wi-Fi & Network (`wlan0`):** Switch between **DHCP Client**, **Static IPv4 Client**, and **Force Setup Access Point (`<Hostname>-Setup` @ `192.168.4.1/24`)** in a single unified card, keep your existing Wi-Fi password when changing IP modes, persist via `lbu commit`, and apply immediately (*Apply Network Now*).
* **Switch Printer Protocols:** Select `AUTO`, `ESCPOS`, `STAR`, `ZPL`, or `EPL` (software-only, no printer EEPROM writes) and trigger a test print.
* **Update Credentials:** Change the `root` password across SSH, Web UI, and `lbu`.

### Switching Between Client Mode and Setup AP Mode
* **To force Setup AP mode:** In the Web UI under *Wi-Fi & Network Configuration (`wlan0`)*, select **Force Setup Access Point (`<Hostname>-Setup` @ `192.168.4.1/24`)** → **Save Wi-Fi & Network** → **Apply Network Now** (or run `/root/set-ip.sh` → `[3] Force Setup Access Point`). Connect to `<Hostname>-Setup` (WPA2 password = root password) and open `http://192.168.4.1/`.
* **To return to POS Wi-Fi:** Open `http://192.168.4.1/`, select **DHCP Client** or **Static IPv4 Client**, enter your POS Wi-Fi SSID (and password if changed), save, and click **Apply Network Now**.

### SSH & Interactive Console TUIs
```bash
ssh root@<pi-ip>
/root/set-printer.sh   # Printer protocol, status receipt toggle & test print
/root/set-ip.sh        # Network mode switch (Static IP / DHCP / Force Setup AP)
```

---

## Local Testing & Container Simulation (macOS / Linux)

### 1. Dry-Run Build & POSIX Syntax Verification
```bash
chmod +x test-build.sh
./test-build.sh --fast   # Fast overlay & APK dependency check (use without --fast for full RPi tarball test)
```

### 2. Native `aarch64` Container Simulation (OrbStack / Docker)
```bash
chmod +x emulate-container.sh
./emulate-container.sh
```
* **Web UI:** `http://localhost:8080/` — Login: **`root`** / **`RootPass123`**
* **Raw TCP Port:** `localhost:9100` (test with `printf 'Hello POS\n' | nc -w 1 localhost 9100`)
* **SSH:** `ssh -p 2222 root@localhost` — Password: **`RootPass123`**
* **Cleanup:** `docker rm -f printpi-sim`
