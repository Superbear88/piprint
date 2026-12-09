# Alpine Headless USB-to-TCP Raw Printserver (Raspberry Pi Zero 2 W)

A lightweight, read-only, 100% offline-booting **Alpine Linux (`aarch64`)** printserver appliance for USB thermal receipt and label printers (Epson, Star Micronics, Zebra, Bixolon, etc.). It exposes `/dev/usb/lp0` (symlinked to `/dev/bondrucker`) as a bidirectional raw TCP socket on **Port `9100`** (`JetDirect` / `Raw`) using `socat`.

## Features

- **One-Step SD Card Provisioning (Linux & macOS):** `build-alpine-ovl.sh` detects mounted SD cards, automatically downloads and extracts the latest Alpine Linux Raspberry Pi (`aarch64`) release if missing, recursively caches `socat` and all `.apk` dependencies offline, and writes `headless.apkovl.tar.gz`.
- **Automatic Fallback Access Point:** Connects to the configured POS Wi-Fi network via DHCP by default. If the Wi-Fi network is unreachable within 20 seconds, it automatically spawns a WPA2 fallback hotspot (`<hostname>-Setup` on `192.168.4.1/24`) for field recovery.
- **Built-in Web Configuration UI (Port `80`):** Zero-dependency BusyBox `httpd` + POSIX CGI interface (`http://<ip>/` or `http://192.168.4.1/`) protected by HTTP Basic Auth (`root` + your root password). Configure printer protocol/cutter modes, DHCP/Static IPv4, POS Wi-Fi credentials, and the root password directly from any browser.
- **Boot Status Output with Auto-Protocol Detection:** Every boot (and `rawprint` service restart) prints a status receipt or label displaying the hostname, Wi-Fi mode, assigned IP address, and USB Vendor/Product ID. Automatically selects the proper format based on USB Vendor ID:
  - `0519` (Star Micronics) $\rightarrow$ **Star Line Mode** (`\x1b\x64\x03` cut)
  - `0a5f` (Zebra Technologies) $\rightarrow$ **ZPL** (`^XA ... ^XZ` label)
  - Default (Epson `04b8`, USB-to-Parallel bridges, Bixolon, etc.) $\rightarrow$ **ESC/POS** (`\x1d\x56\x41\x03` cut)
- **On-Device SSH TUIs (`/root/set-ip.sh` & `/root/set-printer.sh`):** Interactive POSIX shell menus for terminal-based network and printer management, persisting all changes via `lbu commit` while keeping `/media/mmcblk0p1` mounted read-only during normal operation.
- **USB Hotplug & Multi-Layer Watchdog:**
  - `mdev` USB hotplug handler (`/root/printer-hotplug.sh`) automatically restarts `rawprint` when the printer is power-cycled or reconnected.
  - 1-minute `crond` watchdog (`/root/print-watchdog.sh`) monitors Wi-Fi connectivity and the port `9100` listener.
  - Broadcom hardware watchdog (`bcm2835_wdt`) automatically reboots the Raspberry Pi on kernel hangs.

---

## Repository Structure

```text
.
├── build-alpine-ovl.sh   # Host builder script (Linux & macOS) to provision SD card & offline overlay
├── test-build.sh         # Automated end-to-end dry-run test using a temporary fake SD card
├── HARDWARE.md           # Verified hardware list & USB-to-Parallel compatibility notes
├── .gitignore            # Ignores local cache/, *.apkovl.tar.gz, and downloaded base images
├── LICENSE               # MIT License
└── README.md
```

See [HARDWARE.md](HARDWARE.md) for verified devices and USB/power recommendations.

---

## Quick Start

### 1. Format the SD Card
Format a microSD card as **FAT32** (MBR partition scheme) and insert it into your Linux or macOS machine.

### 2. Run the Builder Script (Linux & macOS)
Requires `bash`, `curl`, `tar`, and `python3`.

```bash
chmod +x build-alpine-ovl.sh
./build-alpine-ovl.sh
```

1. **Select Target:** Choose your mounted SD card partition from the detected list (`/Volumes/...`, `/media/...`, `/run/media/...`, `/mnt/...`).
2. **Base Image Download:** If `boot/vmlinuz-rpi` is not yet present on the card, confirm `[Y]` to automatically download and extract the latest Alpine Linux RPi `aarch64` release.
3. **Credentials & Hostname:** Enter the **POS Wi-Fi SSID & Password**, a **Root Password** (minimum 8 characters; used for SSH, the Web UI, and the `<hostname>-Setup` fallback AP), and the **Hostname** (default: `printpi`).

### 3. First Boot
1. Connect the USB printer (or USB-to-Parallel adapter) to the Raspberry Pi Zero 2 W via OTG adapter and power it on.
2. On first boot, `firstboot-printer` installs the cached `.apk` packages offline, generates SSH host keys, syncs the root SHA-512 hash into `/etc/httpd.conf`, starts `miniweb` (Port `80`) and `rawprint` (Port `9100`), persists `<hostname>.apkovl.tar.gz` via `lbu commit`, remounts `/media/mmcblk0p1` read-only, and prints the **PRINTSERVER READY** receipt or label showing the assigned IP address.

---

## Managing the Printserver

### Option A: Browser Web UI (`http://<ip>/`)
Open `http://<assigned-ip>/` (or `http://192.168.4.1/` when connected to the `<hostname>-Setup` fallback AP) in any browser:

- **Username:** `root`
- **Password:** `<your-root-password>`

From the Web UI you can:
1. **Printer Protocol & Cutter Mode:** Switch between `AUTO`, `ESCPOS`, `STAR`, `ZPL`, and `EPL` (software-only, no EEPROM writes), toggle the boot status receipt/label (`ON`/`OFF`), or trigger a test print.
2. **IPv4 Network (`wlan0`):** Switch between **DHCP** and **Static IPv4** (CIDR notation + Gateway/DNS) and apply immediately.
3. **POS Wi-Fi Credentials:** Update the target Wi-Fi SSID and WPA2 password.
4. **Admin / Root Password:** Update the `root` password across `/etc/shadow`, `/etc/httpd.conf`, and the `lbu` overlay backup.

### Option B: SSH Terminal TUIs

#### Network Configuration (`/root/set-ip.sh`)
```sh
ssh root@<current-ip>
/root/set-ip.sh
```

```text
+----------------------------------------------------------+
|         ALPINE PRINTSERVER - NETWORK MANAGER             |
+----------------------------------------------------------+
  Hostname    : printpi
  Config Mode : DHCP
  Active IP   : 10.0.0.135/24
  Gateway     : 10.0.0.138
  Fallback AP : 192.168.4.1/24 (printpi-Setup)
+----------------------------------------------------------+
  [1] Set Static IP Address (IPv4/CIDR + Gateway/DNS)
  [2] Switch to DHCP (Automatic IP)
  [3] Print Current Status Receipt / Label
  [0] Exit
+----------------------------------------------------------+
```

#### Printer Language & Status Output Mode (`/root/set-printer.sh`)
```sh
ssh root@<current-ip>
/root/set-printer.sh
```

```text
+----------------------------------------------------------+
|         ALPINE PRINTSERVER - PRINTER MODE                |
+----------------------------------------------------------+
  Detected USB  : 067b:2305 (IEEE-1284 Controller)
  Config Mode   : AUTO
  Effective Out : ESC/POS Receipt (auto via USB VID, Cut: GS V A 3)
  Status Print  : ENABLED (prints on boot/restart)
+----------------------------------------------------------+
  [1] Auto-Detect by USB VID (0519=Star, 0a5f=ZPL, else ESC/POS)
  [2] Force Star Line Mode  (Software Cut: ESC d 3)
  [3] Force ESC/POS Mode    (Software Cut: GS V A 3)
  [4] Force ZPL Mode        (Zebra Programming Language)
  [5] Force EPL Mode        (Eltron Programming Language 2)
  [6] Toggle Boot Status Receipt / Label (ON / OFF)
  [7] Print Test Receipt / Label Now
  [0] Exit
+----------------------------------------------------------+
```

---

## Testing & POS / Label Integration

### Automated Dry-Run Test (Fake SD Card)
Run `test-build.sh` on Linux or macOS to execute an automated end-to-end build into a temporary directory (caching offline APKs, building the overlay, checking ZPL/EPL/WebUI files, and validating POSIX syntax of all packaged scripts with `sh -n`):

```bash
chmod +x test-build.sh

# Full test including Alpine RPi base tarball download:
./test-build.sh

# Fast test (skips ~60 MB RPi tarball download, tests overlay & APKs only):
./test-build.sh --fast

# Keep temporary directories afterwards for manual inspection:
./test-build.sh --fast --keep
```

### Verify Raw Port 9100 from Linux / macOS
```bash
# Port check
nc -zv -w 2 10.0.0.135 9100

# Send test receipt (ESC/POS)
printf "\x1b\x40Test Print OK\n\n\n\x1d\x56\x41\x03" | nc -w 2 10.0.0.135 9100

# Send test receipt (Star Line Mode)
printf "\x1b\x40Test Print OK\n\n\n\x1b\x64\x03" | nc -w 2 10.0.0.135 9100

# Send test label (Zebra ZPL)
printf "^XA^FO40,40^A0N,35,35^FDZPL TEST OK^FS^XZ\n" | nc -w 2 10.0.0.135 9100

# Send test label (Zebra/Eltron EPL)
printf "\nN\nA40,40,0,3,1,1,N,\"EPL TEST OK\"\nP1\n" | nc -w 2 10.0.0.135 9100
```

### POS / ERP Software Settings
- **Connection Type:** Network / LAN Printer (`Raw TCP` / `JetDirect`)
- **IP Address:** `<assigned-ip>` (e.g., `10.0.0.135`)
- **Port:** `9100`
- **Driver / Language:** ESC/POS, Star Line Mode, ZPL, or EPL

## License

MIT