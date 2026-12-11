# Alpine Headless Raw Printserver (`piprint`)

[![Release](https://img.shields.io/github/v/release/Superbear88/piprint)](https://github.com/Superbear88/piprint/releases/latest)
[![Build & Release](https://github.com/Superbear88/piprint/actions/workflows/test.yml/badge.svg)](https://github.com/Superbear88/piprint/actions/workflows/test.yml)

Zero-maintenance, 100% offline-bootable raw TCP printserver (Port `9100`, HP JetDirect / Socket compatible) built on **Alpine Linux (`aarch64` & `x86_64` diskless RAM mode)** with persistent `lbu` overlay configuration, BusyBox Web UI, and native Rust installers (**Terminal TUI** + **Desktop GUI**).

---

## Features

- **100% Offline First Boot:** Downloads `socat`, `busybox-extras`, and all recursive `.apk` dependencies in a fast local temp directory and copies them cleanly onto the target's `cache/` directory — no internet connection required on the printserver.
- **Three Ways to Build the Boot Medium:**
- **Automatic Setup-AP Wi-Fi QR Receipt**: On first boot in Setup-AP mode (`<hostname>-Setup` @ `192.168.4.1`), `piprint` automatically prints a 1-bit raster ESC/POS Wi-Fi QR code receipt with SSID, password, Web-UI URL, and paper cut. Can be reprinted anytime via the **Print Setup Wi-Fi QR** button in the Web UI (`/cgi-bin/config.cgi`).
  1. **Rust Terminal TUI (`installer-tui/`):** Zero-dependency `ratatui` binary (~2.5 MB static `musl` executable) that runs in any terminal or SSH session on **Alpine Linux (`x86_64`/`aarch64`), Debian/Ubuntu, and macOS** without X11/Wayland/OpenGL.
  2. **Rust Desktop GUI (`installer/`):** Native `eframe`/`egui` graphical wizard for **macOS (Apple Silicon & Intel), Linux (`x86_64`), and Alpine Linux (`musl`)**.
  3. **POSIX/Bash CLI Builder (`build-alpine-ovl.sh`):** Zero-compile interactive shell builder for macOS and Linux.
- **Automatic Setup-AP Wi-Fi QR Receipt:** On first boot in Setup-AP mode (`<Hostname>-Setup` @ `192.168.4.1`), `piprint` automatically prints a 1-bit raster ESC/POS Wi-Fi QR code receipt with SSID, password, Web-UI URL, and paper cut. Can be reprinted anytime via the **Print Setup Wi-Fi QR** button in the Web UI (`/cgi-bin/config.cgi`).
- **Multi-Architecture Printserver Targets:**
  - **`aarch64`:** Raspberry Pi Zero 2 W, Pi 3, Pi 4, Pi 5 (`LBU_MEDIA=mmcblk0p1`, `bcm2835_wdt` hardware watchdog).
  - **`x86_64`:** 64-bit Mini-PCs, Thin Clients, and USB boot sticks (`LBU_MEDIA=sda1`, `softdog` watchdog).
- **Plug & Play USB + USB-to-Parallel Support:** Maps `/dev/usb/lp0` to `/dev/bondrucker` via `mdev` hotplug and forwards raw TCP port `9100` 1:1 to the printer.
- **Multi-Protocol Support (Receipts & Labels):**
  - **ESC/POS** (Epson, Bixolon, generic thermal receipt printers — Cut: `GS V A 3`)
  - **Star Line Mode** (Star Micronics — Auto-detected via USB VID `0519`, Cut: `ESC d 3`)
  - **Zebra ZPL** (Auto-detected via Zebra USB VID `0a5f` — `^XA ... ^XZ`)
  - **Zebra EPL2** (Selectable via Web UI or CLI TUI — `N / A / P1`)
- **Zero-Dependency Web UI (Port `80`):** Built on BusyBox `httpd` + POSIX CGI (`/var/www/cgi-bin/config.cgi`), protected with HTTP Basic Auth (`root` + your root password).
- **Three Wi-Fi Operating Modes & WPA2-AES Setup AP (`udhcpd`):**
  - `DHCP` — Automatic IPv4 in POS Wi-Fi (falls back to WPA2-AES `<Hostname>-Setup` AP with built-in DHCP server if unreachable)
  - `STATIC` — Fixed IPv4/CIDR + Gateway/DNS in POS Wi-Fi (falls back to Setup AP if unreachable)
  - `AP` — **Manual Setup Access Point Switch** (`<Hostname>-Setup`, WPA2-AES/CCMP, `192.168.4.1/24`, DHCP pool `192.168.4.10–192.168.4.50`) — switch directly into standalone hotspot mode anytime via Web UI or `/root/set-ip.sh`.

---

## Prebuilt Releases (No Compile Required)

Ready-to-run release binaries for **macOS (Apple Silicon & Intel)** and **Linux (`x86_64` & `aarch64` static `musl`)** are published automatically on the [GitHub Releases](https://github.com/Superbear88/piprint/releases) page alongside `SHA256SUMS`.

### macOS Desktop GUI (`.app` Bundle)
1. Download `piprint-installer-macos-*.app.zip` from [Releases](https://github.com/Superbear88/piprint/releases/latest).
2. Extract and remove the macOS Gatekeeper quarantine attribute before opening:

    unzip -q piprint-installer-macos-*.app.zip
    xattr -dr com.apple.quarantine piprint-installer.app
    open piprint-installer.app

### Linux Terminal TUI (Static `musl` Binary)

    chmod +x piprint-installer-tui-*
    ./piprint-installer-tui-*

### Verify Release Checksums

    shasum -a 256 -c SHA256SUMS --ignore-missing

### SD Card & Setup AP Notes
- Format the SD card / USB drive as **FAT32 (MBR)**.
- Choose a **Root / AP password with at least 8 characters** (enforced for WPA2-PSK compliance).
- If no client Wi-Fi is reachable within 20 seconds on first boot, the device starts its **WPA2-AES** hotspot (`<Hostname>-Setup`, password = your root password), assigns client IPs via `dnsmasq` (`192.168.4.10–192.168.4.50`, gateway `192.168.4.1`), and automatically prints a raster ESC/POS Wi-Fi QR code receipt for instant mobile connection.

---

## Repository Structure

    piprint/
    ├── build-alpine-ovl.sh          # Interactive Bash builder (macOS & Linux)
    ├── test-build.sh                # Dry-run & POSIX syntax verification
    ├── emulate-container.sh         # Native aarch64 container simulation (Docker / OrbStack)
    ├── webserver.png                # Web UI screenshot
    ├── installer-tui/               # Rust Terminal TUI installer (ratatui, static musl ready)
    │   ├── Cargo.toml
    │   └── src/
    ├── installer/                   # Rust Desktop GUI installer (eframe / egui)
    │   ├── Cargo.toml
    │   └── src/
    └── .github/workflows/test.yml   # Automated CI & multi-platform Release builds

---

## Build from Source

### Option A: Rust Terminal TUI Installer (`installer-tui` — Alpine, Linux & macOS)

Runs in any terminal or SSH session with zero graphical libraries required:

    cd installer-tui
    cargo run --release

To build a 100% static binary for **Alpine Linux (`x86_64` or `aarch64`)**:

    cargo zigbuild --release --target x86_64-unknown-linux-musl
    # Output: target/x86_64-unknown-linux-musl/release/piprint-tui

### Option B: Rust Desktop GUI Installer (`installer` — macOS, Linux & Alpine)

    cd installer
    cargo run --release

*(On minimal Alpine Linux desktops without hardware 3D drivers, install `apk add mesa-gl libxkbcommon wayland-libs-egl` and run with `LIBGL_ALWAYS_SOFTWARE=1`.)*

### Option C: Interactive Shell Script (`build-alpine-ovl.sh`)

    chmod +x build-alpine-ovl.sh
    ./build-alpine-ovl.sh

---

## Web Interface & CLI Management

### Web Configuration UI (`http://<ip>/`)

![Web Configuration UI](webserver.png)

- **URL:** `http://<pi-ip>/` (or `[http://192.168.4.1/](http://192.168.4.1/)` when in Setup AP mode)
- **Username:** `root`
- **Password:** The root password configured during setup (synced with `/etc/shadow` SHA-512 hash in `/etc/httpd.conf`)

From the browser you can:
- **Configure Wi-Fi & Network (`wlan0`):** Switch between **DHCP Client**, **Static IPv4 Client**, and **Force Setup Access Point (`<Hostname>-Setup` @ `192.168.4.1/24`)** in a single unified card, keep your existing Wi-Fi password when changing IP modes, persist via `lbu commit`, and apply immediately (*Apply Network Now*).
- **Switch Printer Protocols:** Select `AUTO`, `ESCPOS`, `STAR`, `ZPL`, or `EPL` (software-only, no printer EEPROM writes) and trigger a test print.
- **Reprint Setup Wi-Fi QR:** Click **Print Setup Wi-Fi QR** to reprint the Setup-AP QR code and connection details anytime.
- **Update Credentials:** Change the `root` password across SSH, Web UI, and `lbu`.

### SSH & Interactive Console TUIs

    ssh root@<pi-ip>
    /root/set-printer.sh   # Printer protocol, status receipt toggle & test print
    /root/set-ip.sh        # Network mode switch (Static IP / DHCP / Force Setup AP)

---

## Local Testing & Container Simulation

### 1. Dry-Run Build & POSIX Syntax Verification

    chmod +x test-build.sh
    ./test-build.sh --fast

### 2. Native `aarch64` Container Simulation (OrbStack / Docker)

    chmod +x emulate-container.sh
    ./emulate-container.sh

- **Web UI:** `http://localhost:8080/` — Login: **`root`** / **`RootPass123`**
- **SSH Access:** `ssh -p 2222 root@localhost` — Password: **`RootPass123`**
- **Raw TCP Port:** `localhost:9100` (test with `printf 'Hello POS\n' | nc -w 1 localhost 9100`)
- **Cleanup:** `docker rm -f printpi-sim`

