use anyhow::{anyhow, Context, Result};
use flate2::read::MultiGzDecoder;
use std::collections::{HashMap, HashSet, VecDeque};
use std::fs::{self, File};
use std::io::{self, Read};
use std::path::Path;
use tar::Archive;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum TargetArch {
    Aarch64Rpi,
    X86_64Generic,
}

impl TargetArch {
    pub fn label(&self) -> &'static str {
        match self {
            TargetArch::Aarch64Rpi => "aarch64 (Raspberry Pi Zero 2 W / Pi 3 / 4 / 5)",
            TargetArch::X86_64Generic => "x86_64 (64-bit Mini-PC / Thin Client / USB)",
        }
    }

    pub fn alpine_arch(&self) -> &'static str {
        match self {
            TargetArch::Aarch64Rpi => "aarch64",
            TargetArch::X86_64Generic => "x86_64",
        }
    }

    pub fn default_lbu_media(&self) -> &'static str {
        match self {
            TargetArch::Aarch64Rpi => "mmcblk0p1",
            TargetArch::X86_64Generic => "sda1",
        }
    }

    pub fn watchdog_module(&self) -> &'static str {
        match self {
            TargetArch::Aarch64Rpi => "bcm2835_wdt",
            TargetArch::X86_64Generic => "softdog",
        }
    }
}

#[derive(Default, Clone)]
struct ApkMeta {
    version: String,
    deps: Vec<String>,
}

fn strip_version_constraint(token: &str) -> &str {
    token
        .split(['=', '<', '>', '~'])
        .next()
        .unwrap_or(token)
        .trim()
}

/// Downloads APKINDEX.tar.gz and resolves `socat`, `busybox-extras`, and all transitive dependencies.
pub fn download_offline_apks<F>(
    target_dir: &Path,
    arch: TargetArch,
    mut log: F,
) -> Result<Vec<String>>
where
    F: FnMut(&str),
{
    let cache_dir = target_dir.join("cache");
    fs::create_dir_all(&cache_dir).context("Failed to create cache/ directory")?;

    let base_url = format!(
        "https://dl-cdn.alpinelinux.org/alpine/latest-stable/main/{}",
        arch.alpine_arch()
    );
    let index_url = format!("{base_url}/APKINDEX.tar.gz");
    log(&format!("Fetching {index_url} ..."));

    let resp = ureq::get(&index_url)
        .call()
        .with_context(|| format!("HTTP GET failed for {index_url}"))?;
    let mut index_bytes = Vec::new();
    resp.into_reader().read_to_end(&mut index_bytes)?;

    let index_path = cache_dir.join("APKINDEX.tar.gz");
    fs::write(&index_path, &index_bytes)?;

    let gz = MultiGzDecoder::new(&index_bytes[..]);
    let mut archive = Archive::new(gz);
    let mut index_text = String::new();

    for entry in archive.entries()? {
        let mut entry = entry?;
        if entry.path()?.to_string_lossy() == "APKINDEX" {
            entry.read_to_string(&mut index_text)?;
            break;
        }
    }

    if index_text.is_empty() {
        return Err(anyhow!("APKINDEX entry missing inside APKINDEX.tar.gz"));
    }

    let mut packages: HashMap<String, ApkMeta> = HashMap::new();
    let mut provides: HashMap<String, String> = HashMap::new();

    for block in index_text.trim().split("\n\n") {
        let mut pkg_name = None;
        let mut meta = ApkMeta::default();
        let mut prov_list = Vec::new();

        for line in block.lines() {
            if let Some((k, v)) = line.split_once(':') {
                match k {
                    "P" => pkg_name = Some(v.to_string()),
                    "V" => meta.version = v.to_string(),
                    "D" => {
                        meta.deps = v
                            .split_whitespace()
                            .filter(|d| !d.starts_with('!'))
                            .map(|d| strip_version_constraint(d).to_string())
                            .collect();
                    }
                    "p" => {
                        prov_list = v
                            .split_whitespace()
                            .map(|p| strip_version_constraint(p).to_string())
                            .collect();
                    }
                    _ => {}
                }
            }
        }

        if let Some(name) = pkg_name {
            provides.entry(name.clone()).or_insert_with(|| name.clone());
            for p in prov_list {
                provides.entry(p).or_insert_with(|| name.clone());
            }
            packages.insert(name, meta);
        }
    }

    let mut queue = VecDeque::from(["socat".to_string(), "busybox-extras".to_string(), "dnsmasq".to_string()]);
    let mut resolved = HashSet::new();

    while let Some(cur) = queue.pop_front() {
        let Some(real_pkg) = provides.get(&cur).cloned() else {
            continue;
        };
        if resolved.contains(&real_pkg) {
            continue;
        }
        let Some(meta) = packages.get(&real_pkg) else {
            continue;
        };
        resolved.insert(real_pkg.clone());
        for dep in &meta.deps {
            if !resolved.contains(dep) {
                queue.push_back(dep.clone());
            }
        }
    }

    let mut sorted_pkgs: Vec<String> = resolved.into_iter().collect();
    sorted_pkgs.sort();

    let mut downloaded_files = Vec::new();
    for pkg in &sorted_pkgs {
        let ver = &packages[pkg].version;
        let filename = format!("{pkg}-{ver}.apk");
        let pkg_url = format!("{base_url}/{filename}");
        log(&format!("Downloading {filename} ..."));

        let r = ureq::get(&pkg_url)
            .call()
            .with_context(|| format!("Failed to download {pkg_url}"))?;
        let mut out = File::create(cache_dir.join(&filename))?;
        io::copy(&mut r.into_reader(), &mut out)?;
        downloaded_files.push(filename);
    }

    Ok(downloaded_files)
}

/// Downloads and extracts the latest Alpine Linux base release tarball for the chosen architecture.
pub fn download_and_extract_base<F>(
    target_dir: &Path,
    arch: TargetArch,
    mut log: F,
) -> Result<String>
where
    F: FnMut(&str),
{
    let rel_url = format!(
        "https://dl-cdn.alpinelinux.org/alpine/latest-stable/releases/{}",
        arch.alpine_arch()
    );
    let yaml_url = format!("{rel_url}/latest-releases.yaml");
    log(&format!("Checking {yaml_url} ..."));

    let yaml = ureq::get(&yaml_url)
        .call()
        .with_context(|| format!("Failed to fetch {yaml_url}"))?
        .into_string()?;

    let prefix = match arch {
        TargetArch::Aarch64Rpi => "alpine-rpi-",
        TargetArch::X86_64Generic => "alpine-netboot-",
    };

    let tarball_name = yaml
        .lines()
        .filter_map(|line| line.trim().strip_prefix("file:"))
        .map(str::trim)
        .find(|f| f.starts_with(prefix) && f.ends_with(".tar.gz"))
        .map(str::to_string)
        .ok_or_else(|| anyhow!("Could not find {prefix}*.tar.gz in latest-releases.yaml"))?;

    let tar_url = format!("{rel_url}/{tarball_name}");
    log(&format!("Downloading base image {tarball_name} ..."));

    let resp = ureq::get(&tar_url)
        .call()
        .with_context(|| format!("Failed to download {tar_url}"))?;
    let gz = MultiGzDecoder::new(resp.into_reader());
    let mut archive = Archive::new(gz);

    log(&format!("Extracting {tarball_name} to {} ...", target_dir.display()));
    for entry in archive.entries()? {
        let mut entry = entry?;
        entry.unpack_in(target_dir)?;
    }

    Ok(tarball_name)
}
