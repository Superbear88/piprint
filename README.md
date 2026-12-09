# Alpine Headless USB-to-TCP Raw Printserver (Raspberry Pi Zero 2 W)

A lightweight, read-only, 100% offline-booting **Alpine Linux (`aarch64`)** printserver appliance for USB thermal receipt printers (Star Micronics, Epson, Bixolon, etc.). It exposes `/dev/usb/lp0` (symlinked to `/dev/bondrucker`) as a raw TCP socket on **Port `9100`** (`JetDirect` / `Raw`) using `socat`.

## Features

- **One-Step SD Card Provisioning (Linux & macOS):** `build-alpine-ovl.sh` detects mounted SD cards across `/Volumes`, `/media`, `/run/media`, and `/mnt`, automatically downloads and extracts the latest official **Alpine Linux Raspberry Pi (`aarch64`)** release onto a blank FAT32 SD card if not already present, caches `socat` + dependencies offline into `cache/`, and builds `headless.apkovl.tar.gz`.
- **Automatic Fallback Access Point:** Connects to the configured POS Wi-Fi network via DHCP by default. If the Wi-Fi network is unreachable within 20 seconds, it automatically spawns a WPA2 fallback hotspot (`<hostname>-Setup` on `192.168.4.1/24`) for field recovery.
- **Boot Status Receipt with Auto-Cut Detection:** Every boot (and `rawprint` service restart) prints a status receipt displaying the hostname, Wi-Fi mode, assigned IP address, and USB Vendor/Product ID. Automatically selects the proper cutter sequence based on USB Vendor ID (`0519` Star Line Mode `\x1b\x64\x03` vs. ESC/POS `\x1d\x56\x41\x03`).
- **Three-Layer Self-Healing Watchdog:**
  1. **USB Hotplug (`mdev` + `/root/printer-hotplug.sh`):** Immediately updates `/dev/bondrucker` and restarts `rawprint` whenever the receipt printer is power-cycled or reconnected.
  2. **Process & Wi-Fi Watchdog (`crond` + `/root/print-watchdog.sh`):** Runs every minute to verify `wpa_supplicant` connectivity, `/dev/usb/lp0` mapping, and TCP listener availability on port `9100`, automatically recovering any stalled service.
  3. **Hardware Watchdog (`bcm2835_wdt`):** Enables the Raspberry Pi Broadcom hardware watchdog daemon to automatically reboot the appliance in the event of a kernel lockup.
- **Interactive Terminal UI (`set-ip.sh`):** Built-in zero-dependency POSIX shell TUI to switch `wlan0` between **DHCP** and **Static IP** and persist changes safely via `lbu commit` while keeping the SD card mounted read-only during normal operation.
- **Automated End-to-End Dry-Run Test (`test-build.sh`):** Validates the full SD card provisioning pipeline, offline package caching, and POSIX shell syntax against a temporary fake SD card without needing physical hardware.

---

## Repository Structure

```text
.
├── build-alpine-ovl.sh   # Cross-platform (Linux & macOS) builder & SD card provisioner
├── test-build.sh         # Automated end-to-end fake SD card & syntax validation test
├── .gitignore            # Excludes offline APK caches and generated build artifacts
├── LICENSE               # MIT License
└── README.md             # Setup, network TUI, watchdog, testing, and POS integration guide
```

---

## Quick Start

### 1. Format the SD Card
Format a microSD card as **FAT32** (`MS-DOS (FAT)` with MBR partition scheme) and insert it into your Linux or macOS machine.

### 2. Run the Builder Script (Linux & macOS)
Requires `bash`, `curl`, `tar`, and `python3`.

```bash
chmod +x build-alpine-ovl.sh
./build-alpine-ovl.sh
```

1. **Select Target:** Choose your mounted SD card partition from the detected list (`/Volumes/...`, `/media/...`, `/run/media/...`, `/mnt/...`).
2. **Base Image Download:** If `boot/vmlinuz-rpi` is not yet present on the card, confirm `[Y]` to automatically download and extract the latest Alpine Linux RPi `aarch64` release.
3. **Credentials & Hostname:** Enter the **POS Wi-Fi SSID & Password**, a **Root Password** (minimum 8 characters; also used as the WPA2 passphrase for `<hostname>-Setup`), and the **Hostname** (default: `printpi`).

Once finished, safely eject the SD card.

### 3. First Boot
1. Connect the USB receipt printer to the Raspberry Pi Zero 2 W (via OTG adapter) and power it on.
2. On first boot, `firstboot-printer` installs the cached `.apk` packages offline, generates SSH host keys, enables `crond` and the `bcm2835_wdt` hardware watchdog, persists `<hostname>.apkovl.tar.gz` via `lbu commit`, remounts `/media/mmcblk0p1` read-only, and prints the **PRINTSERVER READY** receipt showing the assigned IP address.

---

## Network Configuration (`set-ip.sh`)

To switch between **DHCP** and a **Static IP** at any time without editing configuration files manually:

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
- **[3] Print Current Status Receipt:** Restarts `rawprint` to reprint the current network and USB printer status slip.

---

## Automated Testing (Fake SD Card)

You can run a full end-to-end test of `build-alpine-ovl.sh` without a physical SD card using `test-build.sh`:

```bash
chmod +x test-build.sh
./test-build.sh
```

What `test-build.sh` verifies:
1. Creates an isolated temporary fake SD card directory (`/tmp/fake-sdcard.*`).
2. Runs `./build-alpine-ovl.sh` end-to-end, including downloading and extracting the latest Alpine Linux RPi `aarch64` base image and offline `.apk` cache.
3. Verifies that all kernel/bootloader files, `headless.apkovl.tar.gz`, and all 16 expected scripts/configurations exist.
4. Validates POSIX shell syntax (`sh -n`) for every script packaged inside the overlay and automatically cleans up temporary directories upon exit.

To inspect the generated fake SD card and extracted overlay contents after the test completes, pass `--keep`:

```bash
./test-build.sh --keep
```

---

## Testing & POS Integration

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