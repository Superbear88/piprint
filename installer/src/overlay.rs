use crate::apk::TargetArch;
use anyhow::{Context, Result};
use flate2::write::GzEncoder;
use flate2::Compression;
use std::fs::File;
use std::path::Path;
use tar::{Builder, EntryType, Header};

#[derive(Clone, Debug)]
pub struct BuildConfig {
    pub target_dir: std::path::PathBuf,
    pub arch: TargetArch,
    pub download_base: bool,
    pub wifi_ssid: String,
    pub wifi_psk: String,
    pub root_pw: String,
    pub hostname: String,
    pub net_mode: NetMode,
    pub static_ip: String,
    pub gateway: String,
    pub lbu_media: String,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum NetMode {
    Dhcp,
    Static,
    Ap,
}

impl NetMode {
    pub fn label(&self) -> &'static str {
        match self {
            NetMode::Dhcp => "DHCP Client (Automatic IP in POS Wi-Fi + AP Fallback)",
            NetMode::Static => "Static IPv4 Client (Fixed IP in POS Wi-Fi + AP Fallback)",
            NetMode::Ap => "Force Setup Access Point (<Hostname>-Setup @ 192.168.4.1/24)",
        }
    }
}

fn append_file(builder: &mut Builder<GzEncoder<File>>, path: &str, content: &[u8], mode: u32) -> Result<()> {
    let mut header = Header::new_gnu();
    header.set_path(path)?;
    header.set_size(content.len() as u64);
    header.set_mode(mode);
    header.set_uid(0);
    header.set_gid(0);
    header.set_entry_type(EntryType::Regular);
    header.set_cksum();
    builder.append(&header, content)?;
    Ok(())
}

fn append_symlink(builder: &mut Builder<GzEncoder<File>>, path: &str, target: &str) -> Result<()> {
    let mut header = Header::new_gnu();
    header.set_path(path)?;
    header.set_size(0);
    header.set_mode(0o777);
    header.set_uid(0);
    header.set_gid(0);
    header.set_entry_type(EntryType::Symlink);
    header.set_link_name(target)?;
    header.set_cksum();
    builder.append(&header, std::io::empty())?;
    Ok(())
}

fn generate_wifi_script(cfg: &BuildConfig) -> String {
    match cfg.net_mode {
        NetMode::Ap => r#"#!/bin/sh
# MODE=AP
set -e

w=0
while [ ! -d /sys/class/net/wlan0 ] && [ "$w" -lt 15 ]; do
    sleep 1
    w=$((w + 1))
done

ip link set wlan0 up
killall wpa_supplicant dnsmasq udhcpd udhcpc 2>/dev/null || true
rm -f /var/run/wpa_supplicant/wlan0
wpa_supplicant -B -i wlan0 -c /etc/wpa_supplicant/ap.conf
sleep 2
ip addr flush dev wlan0
ip addr replace 192.168.4.1/24 dev wlan0
if [ -x /usr/sbin/dnsmasq ]; then start-stop-daemon --start --background --exec /usr/sbin/dnsmasq -- --keep-in-foreground --conf-file=/etc/dnsmasq.conf; fi
" + r#""#
        .to_string(),
        NetMode::Dhcp => r#"#!/bin/sh
set -e

w=0
while [ ! -d /sys/class/net/wlan0 ] && [ "$w" -lt 15 ]; do
    sleep 1
    w=$((w + 1))
done

ip link set wlan0 up
killall wpa_supplicant dnsmasq udhcpd udhcpc 2>/dev/null || true
rm -f /var/run/wpa_supplicant/wlan0

wpa_supplicant -B -i wlan0 -c /etc/wpa_supplicant/client.conf
i=0
CONNECTED=0
while [ "$i" -lt 20 ]; do
    if wpa_cli -i wlan0 status 2>/dev/null | grep -q "wpa_state=COMPLETED"; then
        CONNECTED=1
        break
    fi
    sleep 1
    i=$((i + 1))
done

if [ "$CONNECTED" -eq 1 ]; then
    udhcpc -i wlan0 -n -q -t 10
    exit 0
fi

killall wpa_supplicant 2>/dev/null || true
rm -f /var/run/wpa_supplicant/wlan0
wpa_supplicant -B -i wlan0 -c /etc/wpa_supplicant/ap.conf
sleep 2
ip addr flush dev wlan0
ip addr replace 192.168.4.1/24 dev wlan0
if [ -x /usr/sbin/dnsmasq ]; then start-stop-daemon --start --background --exec /usr/sbin/dnsmasq -- --keep-in-foreground --conf-file=/etc/dnsmasq.conf; fi
"#
        .to_string(),
        NetMode::Static => format!(
            r#"#!/bin/sh
set -e

w=0
while [ ! -d /sys/class/net/wlan0 ] && [ "$w" -lt 15 ]; do
    sleep 1
    w=$((w + 1))
done

ip link set wlan0 up
killall wpa_supplicant dnsmasq udhcpd udhcpc 2>/dev/null || true
rm -f /var/run/wpa_supplicant/wlan0

wpa_supplicant -B -i wlan0 -c /etc/wpa_supplicant/client.conf
i=0
CONNECTED=0
while [ "$i" -lt 20 ]; do
    if wpa_cli -i wlan0 status 2>/dev/null | grep -q "wpa_state=COMPLETED"; then
        CONNECTED=1
        break
    fi
    sleep 1
    i=$((i + 1))
done

if [ "$CONNECTED" -eq 1 ]; then
    ip addr flush dev wlan0
    ip addr add "{}" dev wlan0
    ip route replace default via "{}" dev wlan0
    printf 'nameserver %s\n' "{}" > /etc/resolv.conf
    exit 0
fi

killall wpa_supplicant 2>/dev/null || true
rm -f /var/run/wpa_supplicant/wlan0
wpa_supplicant -B -i wlan0 -c /etc/wpa_supplicant/ap.conf
sleep 2
ip addr flush dev wlan0
ip addr replace 192.168.4.1/24 dev wlan0
if [ -x /usr/sbin/dnsmasq ]; then start-stop-daemon --start --background --exec /usr/sbin/dnsmasq -- --keep-in-foreground --conf-file=/etc/dnsmasq.conf; fi
"#,
            cfg.static_ip, cfg.gateway, cfg.gateway
        ),
    }
}

pub fn build_apkovl(cfg: &BuildConfig) -> Result<std::path::PathBuf> {
    let out_path = cfg.target_dir.join("headless.apkovl.tar.gz");
    let file = File::create(&out_path)
        .with_context(|| format!("Failed to create {}", out_path.display()))?;
    let gz = GzEncoder::new(file, Compression::default());
    let mut tar = Builder::new(gz);

    let lbu_media = if cfg.lbu_media.trim().is_empty() {
        cfg.arch.default_lbu_media()
    } else {
        cfg.lbu_media.trim()
    };

    append_file(&mut tar, "etc/hostname", format!("{}\n", cfg.hostname).as_bytes(), 0o644)?;
    append_symlink(&mut tar, "etc/localtime", "/usr/share/zoneinfo/Europe/Vienna")?;
    append_file(&mut tar, "etc/lbu/lbu.conf", format!("LBU_MEDIA={lbu_media}\n").as_bytes(), 0o644)?;
    append_file(&mut tar, "etc/modules", format!("{}\n", cfg.arch.watchdog_module()).as_bytes(), 0o644)?;
    append_file(&mut tar, "etc/printer.conf", b"PRINTER_MODE=\"AUTO\"\nSTATUS_RECEIPT=\"1\"\n", 0o644)?;
    append_file(&mut tar, "root/.init_pw", format!("root:{}\n", cfg.root_pw).as_bytes(), 0o600)?;

    append_file(
        &mut tar,
        "etc/apk/repositories",
        b"https://dl-cdn.alpinelinux.org/alpine/latest-stable/main\nhttps://dl-cdn.alpinelinux.org/alpine/latest-stable/community\n",
        0o644,
    )?;
    append_file(
        &mut tar,
        "etc/apk/world",
        b"alpine-base\nopenssh\nwpa_supplicant\nsocat\nbusybox-extras\ndnsmasq\n",
        0o644,
    )?;

    append_file(
        &mut tar,
        "etc/network/interfaces",
        b"auto lo\niface lo inet loopback\n\nauto wlan0\niface wlan0 inet manual\n    up /root/wifi-fallback.sh\n",
        0o644,
    )?;

    let client_conf = format!(
        "ctrl_interface=/var/run/wpa_supplicant\nap_scan=1\n\nnetwork={{\n    ssid=\"{}\"\n    psk=\"{}\"\n}}\n",
        cfg.wifi_ssid, cfg.wifi_psk
    );
    append_file(&mut tar, "etc/wpa_supplicant/client.conf", client_conf.as_bytes(), 0o600)?;

    let ap_conf = format!(
        "ctrl_interface=/var/run/wpa_supplicant\nap_scan=2\n\nnetwork={{\n    ssid=\"{}-Setup\"\n    mode=2\n    frequency=2437\n    key_mgmt=WPA-PSK\n    psk=\"{}\"\n}}\n",
        cfg.hostname, cfg.root_pw
    );
    append_file(&mut tar, "etc/wpa_supplicant/ap.conf", ap_conf.as_bytes(), 0o600)?;

    append_file(
        &mut tar,
        "etc/dnsmasq.conf",
        b"port=0\ninterface=wlan0\nuser=root\nbind-dynamic\ndhcp-authoritative\ndhcp-range=192.168.4.10,192.168.4.50,255.255.255.0,24h\ndhcp-option=3,192.168.4.1\ndhcp-leasefile=/tmp/dnsmasq.leases\n",
        0o644,
    )?;

    let wifi_sh = generate_wifi_script(cfg);
    append_file(&mut tar, "root/wifi-fallback.sh", wifi_sh.as_bytes(), 0o755)?;

    append_file(
        &mut tar,
        "root/printer-hotplug.sh",
        include_bytes!("assets/printer-hotplug.sh"),
        0o755,
    )?;
    append_file(
        &mut tar,
        "root/print-watchdog.sh",
        include_bytes!("assets/print-watchdog.sh"),
        0o755,
    )?;
    append_file(&mut tar, "etc/crontabs/root", b"* * * * * /root/print-watchdog.sh\n", 0o600)?;

    let lib_sh = include_str!("assets/printpi-lib.sh").replace("mmcblk0p1", lbu_media);
    append_file(&mut tar, "root/printpi-lib.sh", lib_sh.as_bytes(), 0o755)?;
    append_file(&mut tar, "root/set-ip.sh", include_bytes!("assets/set-ip.sh"), 0o755)?;
    append_file(&mut tar, "root/set-printer.sh", include_bytes!("assets/set-printer.sh"), 0o755)?;

    let setup_sh = include_str!("assets/setup-printer.sh")
        .replace("mmcblk0p1", lbu_media)
        .replace("bcm2835_wdt", cfg.arch.watchdog_module());
    append_file(&mut tar, "root/setup-printer.sh", setup_sh.as_bytes(), 0o755)?;
    append_file(&mut tar, "root/print-wifi-qr.sh", include_bytes!("assets/print-wifi-qr.sh"), 0o755)?;

    let firstboot_sh = include_str!("assets/firstboot-printer").replace("mmcblk0p1", lbu_media);
    append_file(&mut tar, "etc/init.d/firstboot-printer", firstboot_sh.as_bytes(), 0o755)?;

    append_file(&mut tar, "etc/httpd.conf", b"/:root:*\n", 0o600)?;
    append_file(&mut tar, "var/www/index.html", include_bytes!("assets/index.html"), 0o644)?;
    append_file(&mut tar, "var/www/cgi-bin/config.cgi", include_bytes!("assets/config.cgi"), 0o755)?;
    append_file(&mut tar, "etc/init.d/miniweb", include_bytes!("assets/miniweb"), 0o755)?;
    append_file(&mut tar, "etc/init.d/rawprint", include_bytes!("assets/rawprint"), 0o755)?;
    append_file(
        &mut tar,
        "etc/ssh/sshd_config",
        b"PermitRootLogin yes\nPasswordAuthentication yes\nSubsystem sftp /usr/lib/ssh/sftp-server\n",
        0o644,
    )?;

    // OpenRC runlevels
    append_symlink(&mut tar, "etc/runlevels/sysinit/modloop", "/etc/init.d/modloop")?;
    append_symlink(&mut tar, "etc/runlevels/sysinit/hwdrivers", "/etc/init.d/hwdrivers")?;
    append_symlink(&mut tar, "etc/runlevels/sysinit/mdev", "/etc/init.d/mdev")?;
    append_symlink(&mut tar, "etc/runlevels/boot/networking", "/etc/init.d/networking")?;
    append_symlink(&mut tar, "etc/runlevels/default/sshd", "/etc/init.d/sshd")?;
    append_symlink(&mut tar, "etc/runlevels/default/crond", "/etc/init.d/crond")?;
    append_symlink(&mut tar, "etc/runlevels/default/watchdog", "/etc/init.d/watchdog")?;
    append_symlink(&mut tar, "etc/runlevels/default/miniweb", "/etc/init.d/miniweb")?;
    append_symlink(&mut tar, "etc/runlevels/default/firstboot-printer", "/etc/init.d/firstboot-printer")?;
    append_symlink(&mut tar, "etc/runlevels/default/rawprint", "/etc/init.d/rawprint")?;

    let gz = tar.into_inner()?;
    gz.finish()?;

    #[cfg(target_os = "macos")]
    {
        let _ = std::fs::write(cfg.target_dir.join(".metadata_never_index"), b"");
    }

    Ok(out_path)
}

#[allow(dead_code)]
pub fn is_valid_cidr(s: &str) -> bool {
    let Some((ip, prefix)) = s.split_once('/') else {
        return false;
    };
    let Ok(p) = prefix.parse::<u8>() else {
        return false;
    };
    p <= 32 && ip.parse::<std::net::Ipv4Addr>().is_ok()
}

#[allow(dead_code)]
pub fn is_valid_ipv4(s: &str) -> bool {
    s.parse::<std::net::Ipv4Addr>().is_ok()
}

#[allow(dead_code)]
pub fn base_image_exists(dir: &Path) -> bool {
    dir.join("boot/vmlinuz-rpi").exists() || dir.join("boot/vmlinuz-lts").exists()
}
