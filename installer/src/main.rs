mod apk;
mod disks;
mod overlay;

use apk::TargetArch;
use disks::TargetMount;
use eframe::egui;
use overlay::{BuildConfig, NetMode};
use std::path::PathBuf;
use std::sync::mpsc::{self, Receiver};
use std::thread;

enum WorkerMsg {
    Log(String),
    Done(Result<PathBuf, String>),
}

struct InstallerApp {
    mounts: Vec<TargetMount>,
    selected_mount_idx: Option<usize>,
    custom_path: String,
    use_custom_path: bool,

    arch: TargetArch,
    download_base: bool,
    lbu_media: String,

    net_mode: NetMode,
    wifi_ssid: String,
    wifi_psk: String,
    show_wifi_psk: bool,
    static_ip: String,
    gateway: String,

    root_pw: String,
    root_pw_confirm: String,
    show_root_pw: bool,
    hostname: String,

    is_building: bool,
    logs: Vec<String>,
    last_result: Option<Result<PathBuf, String>>,
    rx: Option<Receiver<WorkerMsg>>,
}

impl Default for InstallerApp {
    fn default() -> Self {
        let mounts = disks::discover_targets();
        let selected_mount_idx = if mounts.is_empty() { None } else { Some(0) };
        Self {
            mounts,
            selected_mount_idx,
            custom_path: String::new(),
            use_custom_path: false,
            arch: TargetArch::Aarch64Rpi,
            download_base: true,
            lbu_media: "mmcblk0p1".to_string(),
            net_mode: NetMode::Dhcp,
            wifi_ssid: String::new(),
            wifi_psk: String::new(),
            show_wifi_psk: false,
            static_ip: "10.0.0.135/24".to_string(),
            gateway: "10.0.0.138".to_string(),
            root_pw: String::new(),
            root_pw_confirm: String::new(),
            show_root_pw: false,
            hostname: "printpi".to_string(),
            is_building: false,
            logs: vec!["Ready. Select SD card / USB target and configure Wi-Fi & credentials.".into()],
            last_result: None,
            rx: None,
        }
    }
}

impl InstallerApp {
    fn effective_target_dir(&self) -> Option<PathBuf> {
        if self.use_custom_path {
            let p = PathBuf::from(self.custom_path.trim());
            if p.is_dir() {
                Some(p)
            } else {
                None
            }
        } else {
            self.selected_mount_idx
                .and_then(|idx| self.mounts.get(idx))
                .map(|m| m.path.clone())
        }
    }

    fn validation_error(&self) -> Option<String> {
        let Some(dir) = self.effective_target_dir() else {
            return Some("Select a valid writable SD card / USB mount directory.".into());
        };
        if !dir.is_dir() {
            return Some(format!("Target {} does not exist.", dir.display()));
        }
        if self.net_mode != NetMode::Ap {
            if self.wifi_ssid.trim().is_empty() {
                return Some("POS Wi-Fi SSID must not be empty.".into());
            }
            if self.wifi_psk.len() < 8 {
                return Some("POS Wi-Fi password must be at least 8 characters (WPA2).".into());
            }
        }
        if self.net_mode == NetMode::Static {
            if !overlay::is_valid_cidr(self.static_ip.trim()) {
                return Some("Static IP must use CIDR format (e.g. 10.0.0.135/24).".into());
            }
            if !overlay::is_valid_ipv4(self.gateway.trim()) {
                return Some("Gateway must be a valid IPv4 address (e.g. 10.0.0.138).".into());
            }
        }
        if self.root_pw.len() < 8 {
            return Some("Root password must be at least 8 characters (required for WPA2 Setup AP).".into());
        }
        if self.root_pw != self.root_pw_confirm {
            return Some("Root passwords do not match.".into());
        }
        if self.hostname.trim().is_empty() {
            return Some("Hostname must not be empty.".into());
        }
        None
    }

    fn start_build(&mut self, ctx: &egui::Context) {
        let Some(target_dir) = self.effective_target_dir() else {
            return;
        };
        if !disks::is_writable(&target_dir) {
            self.logs.push(format!("[ERR] Target {} is not writable.", target_dir.display()));
            return;
        }

        let cfg = BuildConfig {
            target_dir,
            arch: self.arch,
            download_base: self.download_base,
            wifi_ssid: self.wifi_ssid.trim().to_string(),
            wifi_psk: self.wifi_psk.clone(),
            root_pw: self.root_pw.clone(),
            hostname: self.hostname.trim().to_string(),
            net_mode: self.net_mode,
            static_ip: self.static_ip.trim().to_string(),
            gateway: self.gateway.trim().to_string(),
            lbu_media: self.lbu_media.trim().to_string(),
        };

        self.is_building = true;
        self.last_result = None;
        self.logs.clear();
        self.logs.push(format!(
            "=== Building Alpine Printserver ({}) on {} ===",
            cfg.arch.alpine_arch(),
            cfg.target_dir.display()
        ));

        let (tx, rx) = mpsc::channel();
        self.rx = Some(rx);
        let repaint_ctx = ctx.clone();

        thread::spawn(move || {
            let send_log = |msg: &str| {
                let _ = tx.send(WorkerMsg::Log(msg.to_string()));
                repaint_ctx.request_repaint();
            };

            let copy_dir_all = |src: &std::path::Path, dst: &std::path::Path| -> anyhow::Result<()> {
                let mut stack = vec![(src.to_path_buf(), dst.to_path_buf())];
                while let Some((cur_src, cur_dst)) = stack.pop() {
                    std::fs::create_dir_all(&cur_dst)?;
                    for entry in std::fs::read_dir(&cur_src)? {
                        let entry = entry?;
                        let ty = entry.file_type()?;
                        let target_path = cur_dst.join(entry.file_name());
                        if ty.is_dir() {
                            stack.push((entry.path(), target_path));
                        } else {
                            std::fs::copy(entry.path(), &target_path)?;
                        }
                    }
                }
                Ok(())
            };

            let run = || -> anyhow::Result<PathBuf> {
                let stage_dir = std::env::temp_dir().join(format!("piprint-stage-{}", std::process::id()));
                let _ = std::fs::remove_dir_all(&stage_dir);
                std::fs::create_dir_all(&stage_dir)?;

                let res = (|| -> anyhow::Result<PathBuf> {
                    if cfg.download_base && !overlay::base_image_exists(&cfg.target_dir) {
                        let tarball =
                            apk::download_and_extract_base(&stage_dir, cfg.arch, |m| send_log(m))?;
                        send_log(&format!("[OK] Extracted base image in temp: {tarball}"));
                    } else if cfg.download_base {
                        send_log("[INFO] Alpine base kernel already present on target, skipping download.");
                    }

                    let apks = apk::download_offline_apks(&stage_dir, cfg.arch, |m| send_log(m))?;
                    send_log(&format!(
                        "[OK] Cached {} offline APK packages in temp.",
                        apks.len()
                    ));

                    send_log("Assembling headless.apkovl.tar.gz overlay in temp ...");
                    let mut stage_cfg = cfg.clone();
                    stage_cfg.target_dir = stage_dir.clone();
                    let _ = overlay::build_apkovl(&stage_cfg)?;

                    send_log(&format!("Copying staged files to {} ...", cfg.target_dir.display()));
                    copy_dir_all(&stage_dir, &cfg.target_dir)?;

                    let final_ovl = cfg.target_dir.join("headless.apkovl.tar.gz");
                    send_log(&format!("[OK] Built & copied {}", final_ovl.display()));
                    Ok(final_ovl)
                })();

                let _ = std::fs::remove_dir_all(&stage_dir);
                res
            };

            let res = run().map_err(|e| format!("{e:#}"));
    // macOS AppleDouble-Metadatendateien (._*) auf FAT32 bereinigen
    for dir in [cfg.target_dir.clone(), cfg.target_dir.join("cache")] {
        if let Ok(entries) = std::fs::read_dir(&dir) {
            for entry in entries.flatten() {
                if let Some(name) = entry.file_name().to_str() {
                    if name.starts_with("._") {
                        let _ = std::fs::remove_file(entry.path());
                    }
                }
            }
        }
    }
            let _ = tx.send(WorkerMsg::Done(res));
            repaint_ctx.request_repaint();
        });
    }
}

impl eframe::App for InstallerApp {
    fn update(&mut self, ctx: &egui::Context, _frame: &mut eframe::Frame) {
        if let Some(rx) = &self.rx {
            while let Ok(msg) = rx.try_recv() {
                match msg {
                    WorkerMsg::Log(line) => self.logs.push(line),
                    WorkerMsg::Done(res) => {
                        self.is_building = false;
                        self.last_result = Some(res);
                    }
                }
            }
        }

        egui::CentralPanel::default().show(ctx, |ui| {
            egui::ScrollArea::vertical().show(ui, |ui| {
                ui.heading("Alpine Headless Raw Printserver — SD / USB Installer");
                ui.label(
                    egui::RichText::new("100% Offline Boot • Raw TCP Port 9100 • BusyBox Web UI • Auto ESC/POS, Star, ZPL & EPL")
                        .small()
                        .color(egui::Color32::LIGHT_BLUE),
                );
                ui.add_space(8.0);

                // 1. Target Drive & Architecture
                ui.group(|ui| {
                    ui.set_width(ui.available_width());
                    ui.strong("1. Target Drive & Hardware Architecture");
                    ui.add_space(4.0);

                    ui.horizontal(|ui| {
                        ui.checkbox(&mut self.use_custom_path, "Custom folder");
                        if !self.use_custom_path {
                            if ui.button("↻ Refresh Drives").clicked() {
                                self.mounts = disks::discover_targets();
                                self.selected_mount_idx = if self.mounts.is_empty() { None } else { Some(0) };
                            }
                        }
                    });

                    if self.use_custom_path {
                        ui.horizontal(|ui| {
                            ui.add(
                                egui::TextEdit::singleline(&mut self.custom_path)
                                    .hint_text("/Volumes/BOOT or /media/sdcard")
                                    .desired_width(380.0),
                            );

                        });
                    } else if self.mounts.is_empty() {
                        ui.colored_label(
                            egui::Color32::from_rgb(180, 95, 0),
                            "No removable FAT32 mount found under /Volumes, /media, or /mnt. Insert SD card or enable 'Custom folder'.",
                        );
                    } else {
                        let current_label = self
                            .selected_mount_idx
                            .and_then(|i| self.mounts.get(i))
                            .map(|m| m.label.as_str())
                            .unwrap_or("Select drive...");
                        egui::ComboBox::from_id_salt("drive_combo")
                            .width(460.0)
                            .selected_text(current_label)
                            .show_ui(ui, |ui| {
                                for (idx, m) in self.mounts.iter().enumerate() {
                                    ui.selectable_value(&mut self.selected_mount_idx, Some(idx), &m.label);
                                }
                            });
                    }

                    ui.add_space(4.0);
                    ui.horizontal(|ui| {
                        ui.label("Target Architecture:");
                        egui::ComboBox::from_id_salt("arch_combo")
                            .width(340.0)
                            .selected_text(self.arch.label())
                            .show_ui(ui, |ui| {
                                if ui
                                    .selectable_value(&mut self.arch, TargetArch::Aarch64Rpi, TargetArch::Aarch64Rpi.label())
                                    .clicked()
                                {
                                    self.lbu_media = TargetArch::Aarch64Rpi.default_lbu_media().to_string();
                                }
                                if ui
                                    .selectable_value(&mut self.arch, TargetArch::X86_64Generic, TargetArch::X86_64Generic.label())
                                    .clicked()
                                {
                                    self.lbu_media = TargetArch::X86_64Generic.default_lbu_media().to_string();
                                }
                            });
                    });

                    ui.horizontal(|ui| {
                        ui.checkbox(&mut self.download_base, "Download & extract Alpine Linux base system");
                        ui.label("LBU Partition:");
                        ui.add(egui::TextEdit::singleline(&mut self.lbu_media).desired_width(95.0));
                    });
                });

                ui.add_space(6.0);

                // 2. Wi-Fi & Network Configuration
                ui.group(|ui| {
                    ui.set_width(ui.available_width());
                    ui.strong("2. Wi-Fi & Network Mode (wlan0)");
                    ui.add_space(4.0);

                    egui::ComboBox::from_id_salt("net_mode_combo")
                        .width(460.0)
                        .selected_text(self.net_mode.label())
                        .show_ui(ui, |ui| {
                            ui.selectable_value(&mut self.net_mode, NetMode::Dhcp, NetMode::Dhcp.label());
                            ui.selectable_value(&mut self.net_mode, NetMode::Static, NetMode::Static.label());
                            ui.selectable_value(&mut self.net_mode, NetMode::Ap, NetMode::Ap.label());
                        });

                    if self.net_mode != NetMode::Ap {
                        ui.add_space(4.0);
                        egui::Grid::new("wifi_grid").num_columns(2).spacing([10.0, 6.0]).show(ui, |ui| {
                            ui.label("POS Wi-Fi SSID:");
                            ui.add(egui::TextEdit::singleline(&mut self.wifi_ssid).desired_width(280.0));
                            ui.end_row();

                            ui.label("POS Wi-Fi Password:");
                            ui.horizontal(|ui| {
                                ui.add(
                                    egui::TextEdit::singleline(&mut self.wifi_psk)
                                        .password(!self.show_wifi_psk)
                                        .desired_width(235.0),
                                );
                                ui.checkbox(&mut self.show_wifi_psk, "Show");
                            });
                            ui.end_row();
                        });
                    } else {
                        ui.add_space(4.0);
                        ui.label(
                            egui::RichText::new(format!(
                                "Standalone Hotspot '{}-Setup' on 192.168.4.1/24 (WPA2 password = Root Password).",
                                if self.hostname.trim().is_empty() { "printpi" } else { self.hostname.trim() }
                            ))
                            .small()
                            .color(egui::Color32::LIGHT_GRAY),
                        );
                    }

                    if self.net_mode == NetMode::Static {
                        ui.add_space(4.0);
                        egui::Grid::new("static_grid").num_columns(2).spacing([10.0, 6.0]).show(ui, |ui| {
                            ui.label("Static IP (CIDR):");
                            ui.add(egui::TextEdit::singleline(&mut self.static_ip).desired_width(280.0));
                            ui.end_row();

                            ui.label("Gateway & DNS:");
                            ui.add(egui::TextEdit::singleline(&mut self.gateway).desired_width(280.0));
                            ui.end_row();
                        });
                    }
                });

                ui.add_space(6.0);

                // 3. Device Credentials
                ui.group(|ui| {
                    ui.set_width(ui.available_width());
                    ui.strong("3. Hostname & Root Credentials (SSH, Web UI & Setup AP)");
                    ui.add_space(4.0);

                    egui::Grid::new("creds_grid").num_columns(2).spacing([10.0, 6.0]).show(ui, |ui| {
                        ui.label("Hostname:");
                        ui.add(egui::TextEdit::singleline(&mut self.hostname).desired_width(280.0));
                        ui.end_row();

                        ui.label("Root Password:");
                        ui.horizontal(|ui| {
                            ui.add(
                                egui::TextEdit::singleline(&mut self.root_pw)
                                    .password(!self.show_root_pw)
                                    .hint_text("min. 8 characters")
                                    .desired_width(235.0),
                            );
                            ui.checkbox(&mut self.show_root_pw, "Show");
                        });
                        ui.end_row();

                        ui.label("Confirm Password:");
                        ui.add(
                            egui::TextEdit::singleline(&mut self.root_pw_confirm)
                                .password(!self.show_root_pw)
                                .desired_width(280.0),
                        );
                        ui.end_row();
                    });
                });

                ui.add_space(8.0);

                // Action Bar
                let validation = self.validation_error();
                if let Some(err) = &validation {
                    ui.colored_label(egui::Color32::from_rgb(248, 113, 113), format!("⚠ {err}"));
                    ui.add_space(4.0);
                }

                ui.horizontal(|ui| {
                    let can_build = !self.is_building && validation.is_none();
                    if ui
                        .add_enabled(
                            can_build,
                            egui::Button::new(egui::RichText::new("  Install Printserver to Target  ").strong()),
                        )
                        .clicked()
                    {
                        self.start_build(ctx);
                    }

                    if self.is_building {
                        ui.spinner();
                        ui.label("Downloading & building overlay...");
                    }

                    if let Some(Ok(_)) = &self.last_result {
                        if let Some(dir) = self.effective_target_dir() {
                            if ui.button("⏏ Eject / Unmount Target").clicked() {
                                match disks::eject_target(&dir) {
                                    Ok(msg) => self.logs.push(format!("[OK] {msg}")),
                                    Err(err) => self.logs.push(format!("[ERR] {err}")),
                                }
                                self.mounts = disks::discover_targets();
                            }
                        }
                    }
                });

                if let Some(Ok(path)) = &self.last_result {
                    ui.add_space(4.0);
                    ui.colored_label(
                        egui::Color32::from_rgb(52, 211, 153),
                        format!("✓ Ready! Written {} and offline APK cache.", path.display()),
                    );
                } else if let Some(Err(err)) = &self.last_result {
                    ui.add_space(4.0);
                    ui.colored_label(egui::Color32::from_rgb(248, 113, 113), format!("✗ Build failed: {err}"));
                }

                ui.add_space(8.0);
                ui.strong("Build Log");
                egui::Frame::dark_canvas(ui.style()).show(ui, |ui| {
                    ui.set_width(ui.available_width());
                    egui::ScrollArea::vertical()
                        .max_height(150.0)
                        .stick_to_bottom(true)
                        .show(ui, |ui| {
                            for line in &self.logs {
                                ui.monospace(line);
                            }
                        });
                });
            });
        });
    }
}

fn main() -> eframe::Result<()> {
    let options = eframe::NativeOptions {
        viewport: egui::ViewportBuilder::default()
            .with_inner_size([620.0, 690.0])
            .with_min_inner_size([540.0, 580.0]),
        ..Default::default()
    };
    eframe::run_native(
        "Alpine Printserver Installer",
        options,
        Box::new(|_cc| Ok(Box::new(InstallerApp::default()))),
    )
}
