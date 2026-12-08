//! Persistent host identity, authorized phone keys, and paired center configuration.

use anyhow::{Context, Result};
use base64::{Engine, engine::general_purpose};
use redlander_core::crypto::{
    IdentityKey, fingerprint_from_public, format_public_key, parse_public_key,
};
use serde::{Deserialize, Serialize};
use std::{
    fs::{self, OpenOptions},
    io::Write,
    os::unix::fs::{OpenOptionsExt, PermissionsExt},
    path::{Path, PathBuf},
};

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct AuthorizedPhone {
    pub public_key: String,
    pub fingerprint: String,
    pub label: String,
    pub added_at_secs: u64,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct PairedHostConfig {
    pub center: String,
    pub port: u16,
    pub scheme: String,
    pub host_id: String,
    pub token: String,
    pub name: String,
    pub user: String,
    pub pin: String,
}

impl PairedHostConfig {
    pub fn ws_url(&self, route: &str) -> String {
        format!("{}://{}:{}{}", self.scheme, self.center, self.port, route)
    }
}

pub fn config_root() -> Result<PathBuf> {
    if let Ok(custom) = std::env::var("REDLANDER_CONFIG_DIR")
        && !custom.trim().is_empty()
    {
        return Ok(PathBuf::from(custom));
    }
    let home = std::env::var("HOME").context("HOME environment variable is not set")?;
    Ok(PathBuf::from(home).join(".config").join("redlander"))
}

pub fn ensure_private_dir(dir: &Path) -> Result<()> {
    fs::create_dir_all(dir)?;
    fs::set_permissions(dir, fs::Permissions::from_mode(0o700))?;
    Ok(())
}

fn write_private_file(path: &Path, bytes: &[u8]) -> Result<()> {
    if let Some(parent) = path.parent() {
        ensure_private_dir(parent)?;
    }
    let tmp = path.with_extension("tmp");
    let mut file = OpenOptions::new()
        .create(true)
        .truncate(true)
        .write(true)
        .mode(0o600)
        .open(&tmp)?;
    file.write_all(bytes)?;
    file.sync_all()?;
    fs::rename(tmp, path)?;
    Ok(())
}

/// Load or generate the persistent Ed25519 host identity keypair.
pub fn load_or_create_host_identity() -> Result<IdentityKey> {
    let root = config_root()?;
    ensure_private_dir(&root)?;
    let path = root.join("host_ed25519");
    if path.exists() {
        let content = fs::read_to_string(&path).context("failed to read host_ed25519")?;
        let raw = general_purpose::STANDARD
            .decode(content.trim())
            .context("invalid base64 in host_ed25519")?;
        anyhow::ensure!(raw.len() == 32, "host_ed25519 must contain 32-byte seed");
        let mut seed = [0u8; 32];
        seed.copy_from_slice(&raw);
        return Ok(IdentityKey::from_seed(seed));
    }
    let key = IdentityKey::generate();
    let encoded = general_purpose::STANDARD.encode(key.seed_bytes());
    write_private_file(&path, format!("{encoded}\n").as_bytes())?;
    Ok(key)
}

pub fn authorized_phones_path() -> Result<PathBuf> {
    Ok(config_root()?.join("authorized_phones.json"))
}

pub fn load_authorized_phones() -> Result<Vec<AuthorizedPhone>> {
    let path = authorized_phones_path()?;
    match fs::read(&path) {
        Ok(bytes) => Ok(serde_json::from_slice(&bytes)?),
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => Ok(Vec::new()),
        Err(err) => Err(err.into()),
    }
}

pub fn add_authorized_phone(public_key_line: &str, label: &str) -> Result<AuthorizedPhone> {
    let pub_bytes = parse_public_key(public_key_line)?;
    let normalized = format_public_key(&pub_bytes);
    let fingerprint = fingerprint_from_public(&pub_bytes);

    let mut phones = load_authorized_phones()?;
    if let Some(existing) = phones.iter_mut().find(|p| p.public_key == normalized) {
        if !label.is_empty() {
            existing.label = label.to_owned();
        }
        let cloned = existing.clone();
        write_private_file(
            &authorized_phones_path()?,
            &serde_json::to_vec_pretty(&phones)?,
        )?;
        return Ok(cloned);
    }

    let entry = AuthorizedPhone {
        public_key: normalized,
        fingerprint,
        label: if label.is_empty() {
            "iPhone".to_owned()
        } else {
            label.to_owned()
        },
        added_at_secs: redlander_core::pairing::now_secs(),
    };
    phones.push(entry.clone());
    write_private_file(
        &authorized_phones_path()?,
        &serde_json::to_vec_pretty(&phones)?,
    )?;
    Ok(entry)
}

pub fn is_phone_authorized(pub_bytes: &[u8; 32]) -> bool {
    let target = format_public_key(pub_bytes);
    load_authorized_phones()
        .map(|phones| phones.iter().any(|p| p.public_key == target))
        .unwrap_or(false)
}

pub fn save_paired_config(config: &PairedHostConfig) -> Result<PathBuf> {
    let safe_center: String = config
        .center
        .chars()
        .map(|c| {
            if c.is_ascii_alphanumeric() || matches!(c, '.' | '-' | '_') {
                c
            } else {
                '_'
            }
        })
        .collect();
    let dir = config_root()?
        .join("paired")
        .join(format!("{safe_center}-{}", config.port));
    ensure_private_dir(&dir)?;
    let path = dir.join("host.json");
    write_private_file(&path, &serde_json::to_vec_pretty(config)?)?;
    Ok(path)
}

pub fn load_paired_config(path: &Path) -> Result<PairedHostConfig> {
    let bytes = fs::read(path).with_context(|| format!("failed to read {}", path.display()))?;
    Ok(serde_json::from_slice(&bytes)?)
}

pub fn default_host_name() -> String {
    if let Ok(out) = std::process::Command::new("scutil")
        .args(["--get", "ComputerName"])
        .output()
        && out.status.success()
    {
        let s = String::from_utf8_lossy(&out.stdout).trim().to_owned();
        if !s.is_empty() {
            return s;
        }
    }
    if let Ok(out) = std::process::Command::new("hostname").arg("-s").output()
        && out.status.success()
    {
        let s = String::from_utf8_lossy(&out.stdout).trim().to_owned();
        if !s.is_empty() {
            return s;
        }
    }
    "Mac".to_owned()
}

pub fn current_user() -> String {
    std::env::var("USER")
        .or_else(|_| std::env::var("LOGNAME"))
        .unwrap_or_else(|_| "user".to_owned())
}

/// Build an augmented PATH so LaunchAgent background daemons find Homebrew, Volta, Cargo, and local bins.
pub fn augmented_path() -> String {
    let home = std::env::var("HOME").unwrap_or_default();
    let mut parts = vec![
        format!("{home}/.volta/bin"),
        format!("{home}/.local/bin"),
        format!("{home}/.cargo/bin"),
        format!("{home}/.gemini/antigravity/bin"),
        "/opt/homebrew/bin".to_owned(),
        "/usr/local/bin".to_owned(),
        "/usr/bin".to_owned(),
        "/bin".to_owned(),
    ];
    if let Ok(existing) = std::env::var("PATH") {
        for p in existing.split(':') {
            if !p.is_empty() && !parts.iter().any(|x| x == p) {
                parts.push(p.to_owned());
            }
        }
    }
    parts.join(":")
}

pub fn resolve_binary(name: &str) -> Option<PathBuf> {
    for dir in augmented_path().split(':') {
        let candidate = Path::new(dir).join(name);
        if candidate.is_file() {
            return Some(candidate);
        }
    }
    None
}
