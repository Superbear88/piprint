mod apk;
mod disks;
mod overlay;

use anyhow::Result;
use apk::TargetArch;
use crossterm::{
    event::{self, Event, KeyCode, KeyEventKind},
    execute,
    terminal::{disable_raw_mode, enable_raw_mode, EnterAlternateScreen, LeaveAlternateScreen},
};
use disks::TargetMount;
use overlay::{BuildConfig, NetMode};
use ratatui::{
    backend::CrosstermBackend,
    layout::{Constraint, Direction, Layout},
    style::{Color, Modifier, Style},
    text::{Line, Span},
    widgets::{Block, Borders, List, ListItem, Paragraph, Wrap},
    Frame, Terminal,
};
use std::{
    io,
    path::PathBuf,
    sync::mpsc::{self, Receiver},
    thread,
    time::Duration,
};

enum WorkerMsg {
    Log(String),
    Done(Result<PathBuf, String>),
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum Field {
    TargetMode,
    DriveOrPath,
    Arch,
    DownloadBase,
    LbuMedia,
    NetMode,
    WifiSsid,
    WifiPsk,
    StaticIp,
    Gateway,
    Hostname,
    RootPw,
    RootPwConfirm,
    ActionBuild,
    ActionEject,
}

struct TuiApp {
    mounts: Vec<TargetMount>,
    selected_mount: usize,
    use_custom_path: bool,
    custom_path: String,

    arch: TargetArch,
    download_base: bool,
    lbu_media: String,

    net_mode: NetMode,
    wifi_ssid: String,
    wifi_psk: String,
    static_ip: String,
    gateway: String,

    hostname: String,
    root_pw: String,
    root_pw_confirm: String,

    focused: Field,
    editing_text: bool,
    is_building: bool,
    logs: Vec<String>,
    last_result: Option<Result<PathBuf, String>>,
    rx: Option<Receiver<WorkerMsg>>,
}

impl Default for TuiApp {
    fn default() -> Self {
        let mounts = disks::discover_targets();
        Self {
            mounts,
            selected_mount: 0,
            use_custom_path: false,
            custom_path: String::new(),
            arch: TargetArch::Aarch64Rpi,
            download_base: true,
            lbu_media: "mmcblk0p1".to_string(),
            net_mode: NetMode::Dhcp,
            wifi_ssid: String::new(),
            wifi_psk: String::new(),
            static_ip: "10.0.0.135/24".to_string(),
            gateway: "10.0.0.138".to_string(),
            hostname: "printpi".to_string(),
            root_pw: String::new(),
            root_pw_confirm: String::new(),
            focused: Field::TargetMode,
            editing_text: false,
            is_building: false,
            logs: vec![
                "Welcome to piprint-tui! Use Up/Down to navigate, Enter/Space to toggle or edit, F5 to install, q to quit."
                    .into(),
            ],
            last_result: None,
            rx: None,
        }
    }
}

impl TuiApp {
    fn visible_fields(&self) -> Vec<Field> {
        let mut fields = vec![
            Field::TargetMode,
            Field::DriveOrPath,
            Field::Arch,
            Field::DownloadBase,
            Field::LbuMedia,
            Field::NetMode,
        ];
        if self.net_mode != NetMode::Ap {
            fields.push(Field::WifiSsid);
            fields.push(Field::WifiPsk);
        }
        if self.net_mode == NetMode::Static {
            fields.push(Field::StaticIp);
            fields.push(Field::Gateway);
        }
        fields.extend([
            Field::Hostname,
            Field::RootPw,
            Field::RootPwConfirm,
            Field::ActionBuild,
            Field::ActionEject,
        ]);
        fields
    }

    fn move_focus(&mut self, delta: isize) {
        let fields = self.visible_fields();
        let pos = fields.iter().position(|&f| f == self.focused).unwrap_or(0);
        let len = fields.len() as isize;
        let next = ((pos as isize + delta).rem_euclid(len)) as usize;
        self.focused = fields[next];
    }

    fn effective_target_dir(&self) -> Option<PathBuf> {
        if self.use_custom_path {
            let p = PathBuf::from(self.custom_path.trim());
            if p.is_dir() {
                Some(p)
            } else {
                None
            }
        } else {
            self.mounts.get(self.selected_mount).map(|m| m.path.clone())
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

    fn active_text_mut(&mut self) -> Option<&mut String> {
        match self.focused {
            Field::DriveOrPath if self.use_custom_path => Some(&mut self.custom_path),
            Field::LbuMedia => Some(&mut self.lbu_media),
            Field::WifiSsid => Some(&mut self.wifi_ssid),
            Field::WifiPsk => Some(&mut self.wifi_psk),
            Field::StaticIp => Some(&mut self.static_ip),
            Field::Gateway => Some(&mut self.gateway),
            Field::Hostname => Some(&mut self.hostname),
            Field::RootPw => Some(&mut self.root_pw),
            Field::RootPwConfirm => Some(&mut self.root_pw_confirm),
            _ => None,
        }
    }

    fn start_build(&mut self) {
        if self.is_building {
            return;
        }
        if let Some(err) = self.validation_error() {
            self.logs.push(format!("[ERR] {err}"));
            return;
        }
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

        thread::spawn(move || {
            let send_log = |msg: &str| {
                let _ = tx.send(WorkerMsg::Log(msg.to_string()));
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
            let _ = tx.send(WorkerMsg::Done(res));
        });
    }

    fn trigger_eject(&mut self) {
        let Some(dir) = self.effective_target_dir() else {
            self.logs.push("[ERR] No target drive selected.".into());
            return;
        };
        match disks::eject_target(&dir) {
            Ok(msg) => self.logs.push(format!("[OK] {msg}")),
            Err(err) => self.logs.push(format!("[ERR] {err}")),
        }
        self.mounts = disks::discover_targets();
        if self.selected_mount >= self.mounts.len() {
            self.selected_mount = 0;
        }
    }

    fn handle_key(&mut self, code: KeyCode) -> bool {
        if self.editing_text {
            match code {
                KeyCode::Enter | KeyCode::Esc => {
                    self.editing_text = false;
                }
                KeyCode::Backspace => {
                    if let Some(s) = self.active_text_mut() {
                        s.pop();
                    }
                }
                KeyCode::Char(c) => {
                    if let Some(s) = self.active_text_mut() {
                        s.push(c);
                    }
                }
                _ => {}
            }
            return false;
        }

        match code {
            KeyCode::Char('q') | KeyCode::Esc => return true,
            KeyCode::Down | KeyCode::Tab => self.move_focus(1),
            KeyCode::Up | KeyCode::BackTab => self.move_focus(-1),
            KeyCode::Char('r') | KeyCode::F(2) => {
                self.mounts = disks::discover_targets();
                self.selected_mount = 0;
                self.logs.push("[INFO] Refreshed mounted drives.".into());
            }
            KeyCode::F(5) => self.start_build(),
            KeyCode::Left | KeyCode::Right | KeyCode::Char(' ') | KeyCode::Enter => match self.focused {
                Field::TargetMode => {
                    self.use_custom_path = !self.use_custom_path;
                }
                Field::DriveOrPath => {
                    if self.use_custom_path {
                        self.editing_text = true;
                    } else if !self.mounts.is_empty() {
                        let len = self.mounts.len();
                        if code == KeyCode::Left {
                            self.selected_mount = (self.selected_mount + len - 1) % len;
                        } else {
                            self.selected_mount = (self.selected_mount + 1) % len;
                        }
                    }
                }
                Field::Arch => {
                    self.arch = match self.arch {
                        TargetArch::Aarch64Rpi => TargetArch::X86_64Generic,
                        TargetArch::X86_64Generic => TargetArch::Aarch64Rpi,
                    };
                    self.lbu_media = self.arch.default_lbu_media().to_string();
                }
                Field::DownloadBase => {
                    self.download_base = !self.download_base;
                }
                Field::NetMode => {
                    self.net_mode = match (self.net_mode, code == KeyCode::Left) {
                        (NetMode::Dhcp, false) => NetMode::Static,
                        (NetMode::Static, false) => NetMode::Ap,
                        (NetMode::Ap, false) => NetMode::Dhcp,
                        (NetMode::Dhcp, true) => NetMode::Ap,
                        (NetMode::Static, true) => NetMode::Dhcp,
                        (NetMode::Ap, true) => NetMode::Static,
                    };
                }
                Field::ActionBuild => self.start_build(),
                Field::ActionEject => self.trigger_eject(),
                _ => {
                    if self.active_text_mut().is_some() {
                        self.editing_text = true;
                    }
                }
            },
            _ => {}
        }
        false
    }
}

fn mask_secret(s: &str) -> String {
    if s.is_empty() {
        "<empty>".to_string()
    } else {
        "*".repeat(s.len())
    }
}

fn render_ui(f: &mut Frame, app: &TuiApp) {
    let chunks = Layout::default()
        .direction(Direction::Vertical)
        .margin(1)
        .constraints([
            Constraint::Length(3),
            Constraint::Min(15),
            Constraint::Length(3),
            Constraint::Length(9),
        ])
        .split(f.area());

    let header = Paragraph::new(vec![
        Line::from(Span::styled(
            " Alpine Headless Raw Printserver — Terminal Installer (TUI) ",
            Style::default().fg(Color::Cyan).add_modifier(Modifier::BOLD),
        )),
        Line::from(Span::styled(
            " 100% Offline Boot | Port 9100 | BusyBox Web UI | ESC/POS, Star, ZPL & EPL",
            Style::default().fg(Color::Gray),
        )),
    ])
    .block(Block::default().borders(Borders::ALL));
    f.render_widget(header, chunks[0]);

    let drive_value = if app.use_custom_path {
        if app.custom_path.is_empty() {
            "<press Enter to type path>".to_string()
        } else {
            app.custom_path.clone()
        }
    } else if let Some(m) = app.mounts.get(app.selected_mount) {
        format!("{} ({}/{})", m.label, app.selected_mount + 1, app.mounts.len())
    } else {
        "No removable drive found (press 'r' to refresh or switch Target Mode)".to_string()
    };

    let mut rows: Vec<(Field, &str, String)> = vec![
        (
            Field::TargetMode,
            "Target Selection Mode",
            if app.use_custom_path {
                "[Custom Directory Path]".into()
            } else {
                "[Auto-Detected Removable Drive]".into()
            },
        ),
        (Field::DriveOrPath, "Target Mount / Path", drive_value),
        (Field::Arch, "Target Architecture", app.arch.label().to_string()),
        (
            Field::DownloadBase,
            "Download Alpine Base",
            if app.download_base { "[x] Yes (download & extract)" } else { "[ ] No (overlay + cache only)" }.into(),
        ),
        (Field::LbuMedia, "LBU Boot Partition", app.lbu_media.clone()),
        (Field::NetMode, "Wi-Fi / Network Mode", app.net_mode.label().to_string()),
    ];

    if app.net_mode != NetMode::Ap {
        rows.push((
            Field::WifiSsid,
            "POS Wi-Fi SSID",
            if app.wifi_ssid.is_empty() { "<required>".into() } else { app.wifi_ssid.clone() },
        ));
        rows.push((Field::WifiPsk, "POS Wi-Fi Password", mask_secret(&app.wifi_psk)));
    }
    if app.net_mode == NetMode::Static {
        rows.push((Field::StaticIp, "Static IP (CIDR)", app.static_ip.clone()));
        rows.push((Field::Gateway, "Default Gateway & DNS", app.gateway.clone()));
    }

    rows.extend([
        (Field::Hostname, "Hostname", app.hostname.clone()),
        (Field::RootPw, "Root Password (min 8)", mask_secret(&app.root_pw)),
        (Field::RootPwConfirm, "Confirm Root Password", mask_secret(&app.root_pw_confirm)),
        (
            Field::ActionBuild,
            "Action: Install",
            if app.is_building {
                "Building... please wait".into()
            } else {
                "[ Press Enter or F5 to Install Printserver ]".into()
            },
        ),
        (
            Field::ActionEject,
            "Action: Eject",
            "[ Press Enter to Eject / Unmount Target ]".into(),
        ),
    ]);

    let items: Vec<ListItem> = rows
        .into_iter()
        .map(|(field, label, val)| {
            let is_focused = field == app.focused;
            let prefix = if is_focused {
                if app.editing_text { "✎ " } else { "▶ " }
            } else {
                "  "
            };
            let style = if is_focused {
                Style::default().fg(Color::Yellow).add_modifier(Modifier::BOLD)
            } else {
                Style::default().fg(Color::White)
            };
            let edit_suffix = if is_focused && app.editing_text { " ▏ (Enter to confirm)" } else { "" };
            ListItem::new(Line::from(vec![
                Span::styled(format!("{prefix}{label:<24}: "), style),
                Span::styled(format!("{val}{edit_suffix}"), style),
            ]))
        })
        .collect();

    let form = List::new(items).block(
        Block::default()
            .borders(Borders::ALL)
            .title(" Configuration (Up/Down: Move | Enter/Space: Edit/Toggle | r: Refresh | F5: Install | q: Quit) "),
    );
    f.render_widget(form, chunks[1]);

    let (status_text, status_color) = if app.is_building {
        ("Downloading & assembling overlay in background...".to_string(), Color::Cyan)
    } else if let Some(Ok(p)) = &app.last_result {
        (format!("✓ Ready! Built {} & offline APK cache.", p.display()), Color::Green)
    } else if let Some(Err(e)) = &app.last_result {
        (format!("✗ Build failed: {e}"), Color::Red)
    } else if let Some(err) = app.validation_error() {
        (format!("⚠ {err}"), Color::LightRed)
    } else {
        ("✓ Configuration valid — press F5 or select 'Action: Install'.".to_string(), Color::Green)
    };

    let status_bar = Paragraph::new(status_text)
        .style(Style::default().fg(status_color))
        .block(Block::default().borders(Borders::ALL).title(" Status "));
    f.render_widget(status_bar, chunks[2]);

    let log_lines: Vec<Line> = app
        .logs
        .iter()
        .rev()
        .take(6)
        .rev()
        .map(|l| Line::from(l.as_str()))
        .collect();
    let log_box = Paragraph::new(log_lines)
        .wrap(Wrap { trim: false })
        .block(Block::default().borders(Borders::ALL).title(" Build Log "));
    f.render_widget(log_box, chunks[3]);
}

fn main() -> Result<()> {
    enable_raw_mode()?;
    let mut stdout = io::stdout();
    execute!(stdout, EnterAlternateScreen)?;
    let backend = CrosstermBackend::new(stdout);
    let mut terminal = Terminal::new(backend)?;

    let mut app = TuiApp::default();

    loop {
        if let Some(rx) = &app.rx {
            while let Ok(msg) = rx.try_recv() {
                match msg {
                    WorkerMsg::Log(line) => app.logs.push(line),
                    WorkerMsg::Done(res) => {
                        app.is_building = false;
                        app.last_result = Some(res);
                    }
                }
            }
        }

        terminal.draw(|f| render_ui(f, &app))?;

        if event::poll(Duration::from_millis(100))? {
            if let Event::Key(key) = event::read()? {
                if key.kind == KeyEventKind::Press && app.handle_key(key.code) {
                    break;
                }
            }
        }
    }

    disable_raw_mode()?;
    execute!(terminal.backend_mut(), LeaveAlternateScreen)?;
    terminal.show_cursor()?;
    Ok(())
}
