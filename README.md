# Alpine Headless USB-to-TCP Raw Printserver (Raspberry Pi Zero 2 W)

A lightweight, read-only, 100% offline-booting **Alpine Linux (`aarch64`)** printserver appliance for USB thermal receipt printers (Star Micronics, Epson, Bixolon, etc.). It exposes `/dev/usb/lp0` (symlinked to `/dev/bondrucker`) as a raw TCP socket on **Port `9100`** (`JetDirect` / `Raw`) using `socat`.

## Features

- **One-Step SD Card Provisioning (Linux & macOS):** `build-alpine-ovl.sh` detects mounted SD cards, automatically downloads and extracts the latest Alpine Linux Raspberry Pi (`aarch64`) release if missing, caches `socat` and all `.apk` dependencies offline, and writes `headless.apkovl.tar.gz`.
- **Automatic Fallback Access Point:** Connects to the configured POS Wi-Fi network via DHCP by default. If the Wi-Fi network is unreachable within 20 seconds, it automatically spawns a WPA2 fallback hotspot (`<hostname>-Setup` on `192.168.4.1/24`) for field recovery.
- **Boot Status Receipt with Auto-Cut Detection:** Every boot (and `rawprint` service restart) prints a status receipt displaying the hostname, Wi-Fi mode, assigned IP address, and USB Vendor/Product ID. Automatically selects the proper cutter sequence based on USB Vendor ID (`0519` Star Line Mode `\x1b\x64\x03` vs. ESC/POS `\x1d\x56\x41\x03`).
- **Interactive Network TUI (`/root/set-ip.sh`):** Zero-dependency POSIX shell TUI to switch `wlan0` between **DHCP** and **Static IP** and persist changes safely via `lbu commit` while keeping the SD card mounted read-only during normal operation.
- **Interactive Printer Mode TUI (`/root/set-printer.sh`):** Software-only cutter & emulation switcher (`AUTO`, `STAR`, `ESCPOS`) plus boot status receipt toggle (`ON`/`OFF`) stored in `/etc/printer.conf` (persisted via `lbu commit`, zero EEPROM writes).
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
├── .gitignore            # Ignores local cache/, *.apkovl.tar.gz, and downloaded base images
├── LICENSE               # MIT License
└── README.md
```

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
1. Connect the USB receipt printer to the Raspberry Pi Zero 2 W (via OTG adapter) and power it on.
2. On first boot, `firstboot-printer` installs the cached `.apk` packages offline, generates SSH host keys, enables the hardware and cron watchdogs, persists `<hostname>.apkovl.tar.gz` via `lbu commit`, remounts `/media/mmcblk0p1` read-only, and prints the **PRINTSERVER READY** receipt showing the assigned IP address.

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
  [3] Print Current Status Receipt
  [0] Exit
+----------------------------------------------------------+
```

- **[1] Set Static IP Address:** Prompts for an IPv4 address in CIDR notation (e.g., `10.0.0.135/24`) and a Gateway/DNS IP (e.g., `10.0.0.138`), updates `/root/wifi-fallback.sh`, commits the overlay to `mmcblk0p1`, and optionally applies the IP immediately while printing an updated status receipt.
- **[2] Switch to DHCP:** Reverts `wlan0` back to `udhcpc` (DHCP) and persists the change.

### Printer Cutter & Status Receipt Mode (`/root/set-printer.sh`)
Override the software cutter sequence or disable the boot status receipt without writing to printer EEPROM:

```sh
ssh root@<current-ip>
/root/set-printer.sh
```

```text
+----------------------------------------------------------+
|         ALPINE PRINTSERVER - PRINTER MODE                |
+----------------------------------------------------------+
  Detected USB  : 0519:0003 (Star Micronics)
  Config Mode   : AUTO
  Effective Cut : Star Line Mode (auto via VID 0519)
  Status Receipt: ENABLED (prints on boot/restart)
+----------------------------------------------------------+
  [1] Auto-Detect by USB Vendor ID (Default)
  [2] Force Star Line Mode  (Software Cut: ESC d 3)
  [3] Force ESC/POS Mode    (Software Cut: GS V A 3)
  [4] Toggle Boot Status Receipt (ON / OFF)
  [5] Print Test Receipt & Cut Now
  [0] Exit
+----------------------------------------------------------+
```

- **[1]–[3]:** Sets `PRINTER_MODE` (`AUTO`, `STAR`, or `ESCPOS`) in `/etc/printer.conf` and persists via `lbu commit`. Useful if a Star printer is configured in ESC/POS emulation mode via memory switches.
- **[4]:** Enables or disables the automatic **PRINTSERVER READY** receipt printed on boot and hotplug events.
- **[5]:** Prints a test receipt using the currently selected software cutter sequence.

---

## Testing & POS Integration

### Automated Dry-Run Test (Fake SD Card)
Run `test-build.sh` on Linux or macOS to execute a full end-to-end build into a temporary directory (downloading the Alpine RPi base image, caching offline APKs, building the overlay, and validating POSIX syntax of all packaged scripts with `sh -n`):

```bash
chmod +x test-build.sh
./test-build.sh
```

By default, temporary directories are automatically removed upon exit. Pass `--keep` (`-k`) to inspect the generated fake SD card and extracted overlay tree afterwards:

```bash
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
```

### POS Software Settings
- **Connection Type:** Network / LAN Printer (`Raw TCP` / `JetDirect`)
- **IP Address:** `<assigned-ip>` (e.g., `10.0.0.135`)
- **Port:** `9100`
- **Driver / Emulation:** Star Line Mode or ESC/POS (matching your printer's DIP switch / memory switch configuration)

## License

MIT
