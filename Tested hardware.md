# Tested & Supported Hardware

This document tracks single-board computers (SBCs), thermal receipt/label printers, and adapters that have been physically verified with the **Alpine Headless USB-to-TCP Raw Printserver**, along with general compatibility guidelines.

---

## 1. Verified Single-Board Computers (SBCs)

| Board | SoC / Architecture | Wi-Fi | Status | Notes |
| :--- | :--- | :--- | :--- | :--- |
| **Raspberry Pi Zero 2 W** | BCM2710A1 (`aarch64`) | 2.4 GHz 802.11n (`wlan0`) | **Verified (Primary)** | Requires a Micro-USB OTG adapter/cable on the inner `USB` data port. Uses `bcm2835_wdt` hardware watchdog. |

---

## 2. Verified Printers & Interface Adapters

| Manufacturer & Model | Connection / Interface | Effective Protocol & Cutter | Status | Notes |
| :--- | :--- | :--- | :--- | :--- |
| **Epson TM-T88IV** | Parallel (IEEE-1284 / Centronics) via **USB-to-Parallel Adapter** | ESC/POS (`\x1d\x56\x41\x03`) | **Verified** | Exposes `/dev/usb/lp0` via the Linux `usblp` driver. Note: `VID:PID` reported by the Pi belongs to the USB-to-Parallel bridge chip rather than Epson (`04b8`), so `AUTO` mode defaults cleanly to ESC/POS. |

---

## 3. General Compatibility Requirements (Untested Devices)

Additional thermal receipt or label printers and `aarch64` Raspberry Pi boards have **not yet been physically verified**, but will work out of the box if they meet these requirements:

- **Standard USB Printer Class (`usblp`):** Native USB printers or USB-to-Parallel (IEEE-1284) adapters must expose USB interface class `07` so the Alpine kernel creates `/dev/usb/lp0` (symlinked to `/dev/bondrucker`). Adapters that enumerate as USB-to-Serial (`/dev/ttyUSB0`) or host-based GDI/raster-only printers are not supported by raw `/dev/usb/lp0` forwarding.
- **Supported Command Languages:**
  - **ESC/POS** (Epson, Bixolon, Citizen, Metapace, generic 58/80 mm thermal printers) — auto-selected by default.
  - **Star Line Mode** (Star Micronics USB VID `0519`, or forced via `/root/set-printer.sh` when connected through a USB-to-Parallel adapter).
  - **ZPL / EPL2** (Zebra USB VID `0a5f` auto-selects ZPL; EPL2 selectable via `/root/set-printer.sh`).
- **Compatible `aarch64` Raspberry Pi Models:** Raspberry Pi 3 Model B/B+ and Raspberry Pi 4 Model B run the same `alpine-rpi-*-aarch64` release and overlay (using their full-size USB-A ports directly).

> **Note:** First-generation **Raspberry Pi Zero W** (BCM2835) uses the 32-bit `armhf`/`armv7` architecture and is **not** compatible with the `aarch64` `.apk` packages cached by `build-alpine-ovl.sh`.

---

## 4. Cabling, Power & SD Card Recommendations

- **USB OTG Connection (Pi Zero 2 W):** Use a short, shielded Micro-USB OTG adapter or OTG cable connected to the Pi Zero 2 W's inner **USB** data port (not the outer **PWR IN** port).
- **Power Supply:** A reliable **5 V / 2.5 A** Micro-USB power supply is recommended to prevent voltage drops during Wi-Fi association.
- **microSD Card:** Any **8 GB+** Class 10 or Industrial microSD card formatted as **FAT32** (MBR). Because `/media/mmcblk0p1` remains mounted **read-only** during normal operation (written only during `lbu commit`), SD card wear is virtually eliminated even when power is cut abruptly at the end of a business day.

---

## 5. Contributing Verified Hardware

If you verify another printer, USB-to-Parallel adapter chipset, or Raspberry Pi board:

1. Check the `USB: xxxx:xxxx` line printed on the **PRINTSERVER READY** receipt/label (or run `/root/set-printer.sh` via SSH).
2. Open a Pull Request adding the exact model and interface setup to Section 1 or Section 2 of `HARDWARE.md`.