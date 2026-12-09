# Tested & Supported Hardware

This document lists the hardware configurations that have been physically tested and verified with the Alpine Headless Raw Printserver, as well as general compatibility requirements for additional devices.

---

## Single-Board Computers (SBCs)

| Board | Architecture | Status | Notes |
| :--- | :--- | :--- | :--- |
| **Raspberry Pi Zero 2 W** | `aarch64` (BCM2710A1) | **Tested & Verified** | Primary target platform. Uses onboard Wi-Fi (`wlan0`) and `bcm2835_wdt` hardware watchdog. |

---

## Thermal Receipt Printers (USB)

| Brand & Model | USB `VID:PID` | Emulation / Cutter | Status | Notes |
| :--- | :--- | :--- | :--- | :--- |
| **Epson TM-T88IV** (USB interface) | `04b8:0202` | ESC/POS (`\x1d\x56\x41\x03`) | **Tested & Verified** | Exposes `/dev/usb/lp0` (`usblp` kernel driver). Auto-cut and raw TCP printing on port `9100` verified. |

---

## General Compatibility Requirements (Untested Devices)

Other thermal receipt printers and Raspberry Pi boards have **not yet been physically tested**, but should work out of the box if they meet the following criteria:

- **USB Printer Class (`usblp`):** The printer must present itself as a standard USB Printer Class device (`bInterfaceClass = 07`, creating `/dev/usb/lp0` under Linux). Printers requiring proprietary host-based raster filters (GDI/CUPS-only) are not supported by raw TCP forwarding.
- **Command Protocol:** Must accept raw **ESC/POS** or **Star Line Mode** byte streams over TCP port `9100`.
- **Other `aarch64` Raspberry Pi Models:** Boards supported by the Alpine Linux `aarch64` RPi kernel (such as Raspberry Pi 3B/3B+, 4B, or Zero W2) with `wlan0` Wi-Fi support.

*Tested another printer or board successfully? Feel free to open a pull request to add it to the verified table above.*

---

## Cabling, Power & Storage Recommendations

- **USB OTG Adapter (Pi Zero 2 W):** Use a short, shielded Micro-USB OTG adapter or OTG cable to connect the printer's USB Type-B cable to the Pi Zero 2 W's **data** Micro-USB port (the inner port labeled `USB`, not `PWR IN`).
- **Power Supply:** A reliable **5 V / 2.5 A** power supply is recommended to prevent Wi-Fi brownouts under load. (The USB receipt printer uses its own 24 V external power brick and draws negligible current from the Pi's USB port.)
- **microSD Card:** Any **8 GB+** Class 10 / Industrial microSD card formatted as **FAT32** (MBR). Because `/media/mmcblk0p1` remains mounted **read-only** during normal operation, SD card wear is virtually eliminated.