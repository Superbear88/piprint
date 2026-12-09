# Alpine Headless USB-to-TCP Raw Printserver (Raspberry Pi Zero 2 W)

A lightweight, read-only, 100% offline-booting **Alpine Linux (`aarch64`)** printserver appliance for USB thermal receipt and label printers (Epson, Star Micronics, Zebra, Bixolon, etc.). It exposes `/dev/usb/lp0` (symlinked to `/dev/bondrucker`) as a bidirectional raw TCP socket on **Port `9100`** (`JetDirect` / `Raw`) using `socat`.

## Features

- **One-Step SD Card Provisioning (Linux & macOS):** `build-alpine-ovl.sh` detects mounted SD cards, automatically downloads and extracts the latest Alpine Linux Raspberry Pi (`aarch64`) release if missing, caches `socat` and all `.apk` dependencies offline, and writes `headless.apkovl.tar.gz`.
- **Automatic Fallback Access Point:** Connects to the configured POS Wi-Fi network via DHCP by default. If the Wi-Fi network is unreachable within 20 seconds, it automatically spawns a WPA2 fallback hotspot (`<hostname>-Setup` on `192.168.4.1/24`) for field recovery.
- **Boot Status Output with Auto-Protocol Detection:** Every boot (and `rawprint` service restart) prints a status receipt or label displaying the hostname, Wi-Fi mode, assigned IP address, and USB Vendor/Product ID. Automatically selects the proper format based on USB Vendor ID:
  - `0519` (Star Micronics) $\rightarrow$ **Star Line Mode** (`\x1b\x64\x03` cut)
  - `0a5f` (Zebra Technologies) $\rightarrow$ **ZPL** (`^XA ... ^XZ` label)
  - Default (Epson `04b8`, Bixolon, etc.) $\rightarrow$ **ESC/POS** (`\x1d\x56\x41\x03` cut)
- **Interactive Network TUI (`/root/set-ip.sh`):** Zero-dependency POSIX shell TUI to switch `wlan0` between **DHCP** and **Static IP** and persist changes safely via `lbu commit` while keeping the SD card mounted read-only during normal operation.
- **Interactive Printer Mode TUI (`/root/set-printer.sh`):** Software-only protocol & cutter switcher (`AUTO`, `STAR`, `ESCPOS`, `ZPL`, `EPL`) plus boot status output toggle (`ON`/`OFF`) stored in `/etc/printer.conf` (persisted via `lbu commit`, zero EEPROM writes).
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
├── HARDWARE.md           # Verified hardware list & compatibility notes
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
3. **Credentials & Hostname:** Enter the **POS Wi-Fi SSID & Password**, a **Root Password** (minimum 8 characters; also serves as the WPA2 passphrase for `<hostname>-Setup`), and the **Hostname** (default: `printpi`).

### 3. First Boot
1. Connect the USB printer to the Raspberry Pi Zero 2 W (via OTG adapter) and power it on.
2. On first boot, `firstboot-printer` installs the cached `.apk` packages offline, generates SSH host keys, enables the hardware and cron watchdogs, persists `<hostname>.apkovl.tar.gz` via `lbu commit`, remounts `/media/mmcblk0p1` read-only, and prints the **PRINTSERVER READY** receipt or label showing the assigned IP address.

---

## On-Device Management TUIs

### Network Configuration (`/root/set-ip.sh`)
Switch between **DHCP** and a **Static IP** at any time without editing files manually:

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

### Printer Language & Status Output Mode (`/root/set-printer.sh`)
Override the software printer protocol (`STAR`, `ESCPOS`, `ZPL`, `EPL`) or disable the boot status print without writing to printer EEPROM:

```sh
ssh root@<current-ip>
/root/set-printer.sh
```

```text
+----------------------------------------------------------+
|         ALPINE PRINTSERVER - PRINTER MODE                |
+----------------------------------------------------------+
  Detected USB  : 04b8:0202 (EPSON TM-T88IV)
  Config Mode   : AUTO
  Effective Mode: ESC/POS Mode (auto-detected, Cut: GS V A 3)
  Status Output : ENABLED (prints on boot/restart)
+----------------------------------------------------------+
  [1] Auto-Detect by USB Vendor ID (0519=Star, 0a5f=ZPL, else ESC/POS)
  [2] Force Star Line Mode  (Software Cut: ESC d 3)
  [3] Force ESC/POS Mode    (Software Cut: GS V A 3)
  [4] Force Zebra ZPL Mode  (Label: ^XA ... ^XZ)
  [5] Force Zebra EPL Mode  (Label: N / P1)
  [6] Toggle Boot Status Receipt / Label (ON / OFF)
  [7] Print Test Receipt / Label Now
  [0] Exit
+----------------------------------------------------------+
```

- **[1]–[5]:** Sets `PRINTER_MODE` (`AUTO`, `STAR`, `ESCPOS`, `ZPL`, or `EPL`) in `/etc/printer.conf` and persists via `lbu commit`.
- **[6]:** Enables or disables the automatic **PRINTSERVER READY** receipt/label printed on boot and hotplug events.
- **[7]:** Prints a test receipt or label using the currently active protocol.

---

## Testing & POS / Label Integration

### Automated Dry-Run Test (Fake SD Card)
Run `test-build.sh` on Linux or macOS to execute a full end-to-end build into a temporary directory (downloading the Alpine RPi base image, caching offline APKs, building the overlay, and validating POSIX syntax of all packaged scripts with `sh -n`):

```bash
chmod +x test-build.sh
./test-build.sh
# Or keep temporary directories for inspection:
./test-build.sh --keep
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