# Alpine Headless Raw Printserver (`piprint`)

Zero-maintenance, 100% offline-bootable raw TCP printserver (Port `9100`, HP JetDirect / Socket compatible) built on **Alpine Linux (`aarch64` & `x86_64` diskless RAM mode)** with persistent `lbu` overlay configuration, BusyBox Web UI, and native Rust installers (**Terminal TUI** + **Desktop GUI**).

---

## Features

* **100% Offline First Boot:** Downloads `socat`, `busybox-extras`, and all recursive `.apk` dependencies onto the target's `cache/` directory during build time — no internet connection required on the printserver.
* **Three Ways to Build the Boot Medium:**
  1. **Rust Terminal TUI (`installer-tui/`):** Zero-dependency `ratatui` binary (~2.5 MB static `musl` executable) that runs in any terminal or SSH session on **Alpine Linux (`x86_64`/`aarch64`), Debian/Ubuntu, and macOS** without X11/Wayland/OpenGL.
  2. **Rust Desktop GUI (`installer/`):** Native `eframe`/`egui` graphical wizard for **macOS (Apple Silicon & Intel), Linux (`x86_64`), and Alpine Linux (`musl`)**.
  3. **POSIX/Bash CLI Builder (`build-alpine-ovl.sh`):** Zero-compile interactive shell builder for macOS and Linux.
* **Multi-Architecture Printserver Targets:**
  * **`aarch64`:** Raspberry Pi Zero 2 W, Pi 3, Pi 4, Pi 5 (`LBU_MEDIA=mmcblk0p1`, `bcm2835_wdt` hardware watchdog).
  * **`x86_64`:** 64-bit Mini-PCs, Thin Clients, and USB boot sticks (`LBU_MEDIA=sda1`, `softdog` watchdog).
* **Plug & Play USB + USB-to-Parallel Support:** Maps `/dev/usb/lp0` to `/dev/bondrucker` via `mdev` hotplug and forwards raw TCP port `9100` 1:1 to the printer.
* **Multi-Protocol Support (Receipts & Labels):**
  * **ESC/POS** (Epson, Bixolon, generic thermal receipt printers — Cut: `GS V A 3`)
  * **Star Line Mode** (Star Micronics — Auto-detected via USB VID `0519`, Cut: `ESC d 3`)
  * **Zebra ZPL** (Auto-detected via Zebra USB VID `0a5f` — `^XA ... ^XZ`)
  * **Zebra EPL2** (Selectable via Web UI or CLI TUI — `N / A / P1`)
* **Zero-Dependency Web UI (Port `80`):** Built on BusyBox `httpd` + POSIX CGI (`/var/www/cgi-bin/config.cgi`), protected with HTTP Basic Auth (`root` + your root password).
* **Three Wi-Fi Operating Modes & Manual AP Mode Switch:**
  * `DHCP` — Automatic IPv4 in POS Wi-Fi (falls back to `<Hostname>-Setup` AP if unreachable)
  * `STATIC` — Fixed IPv4/CIDR + Gateway/DNS in POS Wi-Fi (falls back to Setup AP if unreachable)
  * `AP` — **Manual Setup Access Point Switch** (`<Hostname>-Setup` on `192.168.4.1/24`) — switch directly into standalone hotspot mode anytime via Web UI or `/root/set-ip.sh`.

---

## Repository Structure

```text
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
└── .github/workflows/test.yml   # Automated CI builds for Alpine musl, Linux & macOS
```

---

## Quick Start

### Option A: Rust Terminal TUI Installer (`installer-tui` — Alpine, Linux & macOS)

Runs in any terminal or SSH session with zero graphical libraries required:

```bash
cd installer-tui
cargo run --release
```

To build a 100% static binary for **Alpine Linux (`x86_64` or `aarch64`)**:
```bash
cargo zigbuild --release --target x86_64-unknown-linux-musl
# Output: target/x86_64-unknown-linux-musl/release/piprint-tui
```

### Option B: Rust Desktop GUI Installer (`installer` — macOS, Linux & Alpine)

```bash
cd installer
cargo run --release
```

*(On minimal Alpine Linux desktops without hardware 3D drivers, install `apk add mesa-gl libxkbcommon wayland-libs-egl` and run with `LIBGL_ALWAYS_SOFTWARE=1`.)*

### Option C: Interactive Shell Script (`build-alpine-ovl.sh`)

```bash
chmod +x build-alpine-ovl.sh
./build-alpine-ovl.sh
```

---

## Web Interface & CLI Management

### Web Configuration UI (`http://<ip>/`)

![Web Configuration UI](webserver.png)

* **URL:** `http://<pi-ip>/` (or `http://192.168.4.1/` when in Setup AP mode)
* **Username:** `root`
* **Password:** The root password configured during setup (synced with `/etc/shadow` SHA-512 hash in `/etc/httpd.conf`)

From the browser you can:
* **Configure Wi-Fi & Network (`wlan0`):** Switch between **DHCP Client**, **Static IPv4 Client**, and **Force Setup Access Point (`<Hostname>-Setup` @ `192.168.4.1/24`)** in a single unified card, keep your existing Wi-Fi password when changing IP modes, persist via `lbu commit`, and apply immediately (*Apply Network Now*).
* **Switch Printer Protocols:** Select `AUTO`, `ESCPOS`, `STAR`, `ZPL`, or `EPL` (software-only, no printer EEPROM writes) and trigger a test print.
* **Update Credentials:** Change the `root` password across SSH, Web UI, and `lbu`.

### SSH & Interactive Console TUIs
```bash
ssh root@<pi-ip>
/root/set-printer.sh   # Printer protocol, status receipt toggle & test print
/root/set-ip.sh        # Network mode switch (Static IP / DHCP / Force Setup AP)
```

---

## Local Testing & Container Simulation

### 1. Dry-Run Build & POSIX Syntax Verification
```bash
chmod +x test-build.sh
./test-build.sh --fast
```

### 2. Native `aarch64` Container Simulation (OrbStack / Docker)
```bash
chmod +x emulate-container.sh
./emulate-container.sh
```
* **Web UI:** `http://localhost:8080/` — Login: **`root`** / **`RootPass123`**
* **SSH Access:** `ssh -p 2222 root@localhost` — Password: **`RootPass123`**
* **Raw TCP Port:** `localhost:9100` (test with `printf 'Hello POS\n' | nc -w 1 localhost 9100`)
* **Cleanup:** `docker rm -f printpi-sim`

---

## Initializing a New Git Repository

```bash
git init
cat << 'EOF' > .gitignore
*.dmg
*.img
headless.apkovl.tar.gz
cache/
boot/
installer/target/
installer-tui/target/
EOF
git add .
git commit -m "Initial commit: Alpine headless printserver with Rust TUI & GUI installers"
```
