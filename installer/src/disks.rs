use std::fs;
use std::path::{Path, PathBuf};
use sysinfo::Disks;

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct TargetMount {
    pub label: String,
    pub path: PathBuf,
    pub free_mb: u64,
    pub is_removable_hint: bool,
}

pub fn discover_targets() -> Vec<TargetMount> {
    let mut results = Vec::new();
    let disks = Disks::new_with_refreshed_list();

    for disk in disks.list() {
        let mount = disk.mount_point();
        let mount_str = mount.to_string_lossy();

        // Filter out system root, virtual mounts, and macOS system volume
        if mount == Path::new("/")
            || mount_str == "/Volumes/Macintosh HD"
            || mount_str.starts_with("/System")
            || mount_str.starts_with("/proc")
            || mount_str.starts_with("/sys")
            || mount_str.starts_with("/dev")
            || mount_str.starts_with("/run/user")
            || mount_str.starts_with("/snap")
        {
            continue;
        }

        let is_user_mount = mount_str.starts_with("/Volumes/")
            || mount_str.starts_with("/media/")
            || mount_str.starts_with("/run/media/")
            || mount_str.starts_with("/mnt/");

        if !is_user_mount && !disk.is_removable() {
            continue;
        }

        if !is_writable(mount) {
            continue;
        }

        let name = disk.name().to_string_lossy();
        let fs_type = disk.file_system().to_string_lossy();
        let free_mb = disk.available_space() / (1024 * 1024);

        let label = if name.is_empty() {
            format!("{} ({}, {} MB free)", mount.display(), fs_type, free_mb)
        } else {
            format!(
                "{} [{}] ({}, {} MB free)",
                mount.display(),
                name,
                fs_type,
                free_mb
            )
        };

        results.push(TargetMount {
            label,
            path: mount.to_path_buf(),
            free_mb,
            is_removable_hint: disk.is_removable() || is_user_mount,
        });
    }

    results.sort_by(|a, b| a.path.cmp(&b.path));
    results.dedup_by(|a, b| a.path == b.path);
    results
}

pub fn is_writable(dir: &Path) -> bool {
    if !dir.is_dir() {
        return false;
    }
    let probe = dir.join(".piprint_write_probe");
    match fs::write(&probe, b"ok") {
        Ok(_) => {
            let _ = fs::remove_file(&probe);
            true
        }
        Err(_) => false,
    }
}

pub fn eject_target(path: &Path) -> Result<String, String> {
    #[cfg(target_os = "macos")]
    {
        let out = std::process::Command::new("diskutil")
            .arg("eject")
            .arg(path)
            .output()
            .map_err(|e| format!("Failed to invoke diskutil: {e}"))?;
        if out.status.success() {
            Ok(String::from_utf8_lossy(&out.stdout).trim().to_string())
        } else {
            Err(String::from_utf8_lossy(&out.stderr).trim().to_string())
        }
    }

    #[cfg(target_os = "linux")]
    {
        let out = std::process::Command::new("umount")
            .arg(path)
            .output()
            .map_err(|e| format!("Failed to invoke umount: {e}"))?;
        if out.status.success() {
            Ok(format!("Unmounted {}", path.display()))
        } else {
            Err(String::from_utf8_lossy(&out.stderr).trim().to_string())
        }
    }

    #[cfg(not(any(target_os = "macos", target_os = "linux")))]
    {
        let _ = path;
        Err("Eject is only supported on macOS and Linux.".to_string())
    }
}
