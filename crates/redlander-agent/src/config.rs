//! Persistent host identity, authorized phone keys, and paired center configuration.

use anyhow::{Context, Result};
use base64::{Engine, engine::general_purpose};
use redlander_core::crypto::{
    IdentityKey, fingerprint_from_public, format_public_key, parse_public_key,
};
use serde::{Deserialize, Serialize};
#[cfg(unix)]
use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};
use std::{
    collections::HashMap,
    fs::{self, OpenOptions},
    io::Write,
    path::{Path, PathBuf},
    sync::{Mutex, OnceLock},
    time::{Duration, Instant, UNIX_EPOCH},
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

/// Cross-platform user home directory (Windows: `%USERPROFILE%`; Unix: `$HOME`).
pub fn home_dir() -> Option<PathBuf> {
    #[cfg(windows)]
    {
        for var in ["USERPROFILE", "HOME"] {
            if let Ok(v) = std::env::var(var)
                && !v.trim().is_empty()
            {
                return Some(PathBuf::from(v));
            }
        }
        return None;
    }
    #[cfg(not(windows))]
    {
        std::env::var("HOME")
            .ok()
            .filter(|v| !v.trim().is_empty())
            .map(PathBuf::from)
    }
}

pub fn config_root() -> Result<PathBuf> {
    if let Ok(custom) = std::env::var("REDLANDER_CONFIG_DIR")
        && !custom.trim().is_empty()
    {
        return Ok(PathBuf::from(custom));
    }
    let home = home_dir().context("cannot determine user home directory")?;
    let base = if cfg!(windows) {
        std::env::var("APPDATA")
            .map(PathBuf::from)
            .unwrap_or_else(|_| home.join("AppData").join("Roaming"))
    } else {
        home.join(".config")
    };
    Ok(base.join("redlander"))
}

pub fn ensure_private_dir(dir: &Path) -> Result<()> {
    fs::create_dir_all(dir)?;
    #[cfg(unix)]
    fs::set_permissions(dir, fs::Permissions::from_mode(0o700))?;
    Ok(())
}

fn write_private_file(path: &Path, bytes: &[u8]) -> Result<()> {
    if let Some(parent) = path.parent() {
        ensure_private_dir(parent)?;
    }
    let tmp = path.with_extension("tmp");
    #[cfg(unix)]
    let mut file = OpenOptions::new()
        .create(true)
        .truncate(true)
        .write(true)
        .mode(0o600)
        .open(&tmp)?;
    #[cfg(not(unix))]
    let mut file = OpenOptions::new()
        .create(true)
        .truncate(true)
        .write(true)
        .open(&tmp)?;
    file.write_all(bytes)?;
    file.sync_all()?;
    drop(file);
    #[cfg(windows)]
    let _ = fs::remove_file(path);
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
    #[cfg(not(windows))]
    {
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
    #[cfg(windows)]
    {
        if let Ok(name) = std::env::var("COMPUTERNAME")
            && !name.trim().is_empty()
        {
            return name.trim().to_owned();
        }
        "Windows".to_owned()
    }
}

pub fn current_user() -> String {
    #[cfg(not(windows))]
    {
        std::env::var("USER")
            .or_else(|_| std::env::var("LOGNAME"))
            .unwrap_or_else(|_| "user".to_owned())
    }
    #[cfg(windows)]
    {
        std::env::var("USERNAME").unwrap_or_else(|_| "user".to_owned())
    }
}

/// Build an augmented PATH so background daemons find Homebrew, Volta, Cargo, local bins,
/// npm globals, and system install dirs (macOS/Linux vs Windows separators differ).
pub fn augmented_path() -> String {
    let mut parts: Vec<String> = Vec::new();

    #[cfg(not(windows))]
    {
        let home = std::env::var("HOME").unwrap_or_default();
        parts.extend([
            format!("{home}/.volta/bin"),
            format!("{home}/.local/bin"),
            format!("{home}/.cargo/bin"),
            format!("{home}/.gemini/antigravity/bin"),
            "/opt/homebrew/bin".to_owned(),
            "/usr/local/bin".to_owned(),
            "/usr/bin".to_owned(),
            "/bin".to_owned(),
        ]);
    }

    #[cfg(windows)]
    {
        let profile = std::env::var("USERPROFILE").unwrap_or_default();
        let appdata = std::env::var("APPDATA").unwrap_or_default();
        let local = std::env::var("LOCALAPPDATA").unwrap_or_default();
        let system_root = std::env::var("SystemRoot").unwrap_or_else(|_| "C:\\Windows".into());
        parts.extend([
            format!("{profile}\\.local\\bin"),
            format!("{profile}\\.cargo\\bin"),
            format!("{profile}\\sdk\\cargo\\bin"),
            format!("{profile}\\sdk\\node"),
            format!("{profile}\\.volta\\bin"),
            format!("{profile}\\.gemini\\antigravity\\bin"),
            format!("{appdata}\\npm"),
            format!("{local}\\Programs\\Python\\Python313\\Scripts"),
            format!("{system_root}\\System32"),
            system_root.clone(),
            format!("{system_root}\\System32\\Wbem"),
        ]);
        if let Ok(pf) = std::env::var("ProgramFiles") {
            parts.push(format!("{pf}\\Git\\cmd"));
            parts.push(pf);
        }
    }

    let sep = if cfg!(windows) { ";" } else { ":" };
    if let Ok(existing) = std::env::var("PATH") {
        for p in existing.split(sep) {
            if !p.is_empty() && !parts.iter().any(|x| x == p) {
                parts.push(p.to_owned());
            }
        }
    }
    parts.join(sep)
}

/// Tokenize a single Windows batch command line into unquoted tokens.
#[cfg(any(windows, test))]
fn split_windows_bat_tokens(line: &str) -> Vec<String> {
    let mut tokens = Vec::new();
    let mut current = String::new();
    let mut in_quotes = false;
    for ch in line.chars() {
        match ch {
            '"' => {
                in_quotes = !in_quotes;
            }
            c if c.is_whitespace() && !in_quotes => {
                if !current.is_empty() {
                    tokens.push(std::mem::take(&mut current));
                }
            }
            c => current.push(c),
        }
    }
    if !current.is_empty() {
        tokens.push(current);
    }
    tokens
}

#[cfg(any(windows, test))]
fn expand_bat_dp0(token: &str, bat_dir: &Path) -> String {
    let mut base = bat_dir.to_string_lossy().into_owned();
    if !base.ends_with('\\') && !base.ends_with('/') {
        base.push('\\');
    }
    let trimmed_base = base.trim_end_matches(['\\', '/']);
    token
        .replace("%~dp0", &base)
        .replace("%~DP0", &base)
        .replace("%dp0%\\", &base)
        .replace("%DP0%\\", &base)
        .replace("%dp0%", trimmed_base)
        .replace("%DP0%", trimmed_base)
}

/// Unwrap simple Windows `.bat` / `.cmd` shims (such as Antigravity's `agentapi.bat`
/// or npm-generated `codex.cmd` / `codebuddy.cmd`) into the underlying native executable
/// and fixed prefix arguments so callers can invoke `CreateProcessW` directly instead of
/// `cmd.exe /C`, which truncates command lines at the first newline (`\n`) and mangles
/// shell metacharacters (`&`, `|`, `<`, `>`, `%`, `^`, `"`).
#[cfg(any(windows, test))]
pub(crate) fn parse_windows_bat_shim_content(
    content: &str,
    bat_dir: &Path,
) -> Option<(PathBuf, Vec<String>)> {
    for raw_line in content.lines().rev() {
        let line = raw_line.trim();
        if line.is_empty() {
            continue;
        }
        let Some(without_splat_raw) = line.strip_suffix("%*") else {
            continue;
        };
        // Standard npm `cmd-shim` lines look like:
        //   endLocal & goto #_undefined_# 2>NUL || title %COMSPEC% & "%_prog%" "%dp0%\...\cli.js" %*
        let candidate = without_splat_raw
            .rsplit(" & ")
            .next()
            .unwrap_or(without_splat_raw)
            .trim();
        let lower = candidate.to_ascii_lowercase();
        if candidate.is_empty()
            || lower.starts_with("@echo")
            || lower.starts_with("echo ")
            || lower.starts_with("rem ")
            || lower.starts_with("::")
            || lower.starts_with("setlocal")
            || lower.starts_with("endlocal")
            || lower.starts_with("goto ")
            || lower.starts_with("if ")
            || lower.starts_with("set ")
            || lower.starts_with('@')
        {
            continue;
        }
        let mut tokens = split_windows_bat_tokens(candidate);
        if tokens.is_empty() {
            continue;
        }
        if tokens[0].eq_ignore_ascii_case("call") {
            tokens.remove(0);
            if tokens.is_empty() {
                continue;
            }
        }
        let first = expand_bat_dp0(&tokens[0], bat_dir);
        let first_lower = first.to_ascii_lowercase();

        // 1. Direct `.exe` wrapper (e.g. `"C:\...\language_server.exe" agentapi %*`).
        if first_lower.ends_with(".exe") {
            let prefix_args = tokens[1..]
                .iter()
                .map(|t| expand_bat_dp0(t, bat_dir))
                .collect();
            return Some((PathBuf::from(first), prefix_args));
        }

        // 2. Standard npm `.cmd` shim (e.g. `"%_prog%" "%dp0%\node_modules\...\codex.js" %*`).
        if (first_lower == "%_prog%" || first_lower == "node" || first_lower == "node.exe")
            && tokens.len() >= 2
        {
            let prefix_args: Vec<String> = tokens[1..]
                .iter()
                .map(|t| expand_bat_dp0(t, bat_dir))
                .collect();
            if prefix_args
                .last()
                .map(|s| {
                    let sl = s.to_ascii_lowercase();
                    sl.ends_with(".js") || sl.ends_with(".cjs") || sl.ends_with(".mjs")
                })
                .unwrap_or(false)
            {
                let local_node = bat_dir.join("node.exe");
                let node_exe = if local_node.is_file() {
                    local_node
                } else {
                    resolve_binary("node").unwrap_or_else(|| PathBuf::from("node.exe"))
                };
                return Some((node_exe, prefix_args));
            }
        }
    }
    None
}

#[cfg(windows)]
fn resolve_windows_bat_shim(bin: &Path) -> Option<(PathBuf, Vec<String>)> {
    let content = fs::read_to_string(bin).ok()?;
    let bat_dir = bin.parent()?;
    let (exe, prefix_args) = parse_windows_bat_shim_content(&content, bat_dir)?;
    let exe_ok = exe.is_file()
        || (exe.components().count() == 1 && resolve_binary(&exe.to_string_lossy()).is_some());
    if !exe_ok {
        return None;
    }
    if let Some(script) = prefix_args.last() {
        let sl = script.to_ascii_lowercase();
        if (sl.ends_with(".js") || sl.ends_with(".cjs") || sl.ends_with(".mjs"))
            && !Path::new(script).is_file()
        {
            return None;
        }
    }
    Some((exe, prefix_args))
}

#[cfg(windows)]
pub fn std_command(bin: &Path) -> std::process::Command {
    use std::os::windows::process::CommandExt;
    const CREATE_NO_WINDOW: u32 = 0x0800_0000;
    let ext = bin
        .extension()
        .and_then(|e| e.to_str())
        .map(|s| s.to_ascii_lowercase());
    let mut cmd = if matches!(ext.as_deref(), Some("cmd" | "bat")) {
        if let Some((exe, prefix_args)) = resolve_windows_bat_shim(bin) {
            let mut c = std::process::Command::new(exe);
            c.args(prefix_args);
            c
        } else {
            let mut c = std::process::Command::new("cmd.exe");
            c.arg("/C").arg(bin);
            c
        }
    } else {
        std::process::Command::new(bin)
    };
    cmd.creation_flags(CREATE_NO_WINDOW);
    cmd
}

#[cfg(not(windows))]
pub fn std_command(bin: &Path) -> std::process::Command {
    std::process::Command::new(bin)
}

#[cfg(windows)]
pub fn tokio_command(bin: &Path) -> tokio::process::Command {
    const CREATE_NO_WINDOW: u32 = 0x0800_0000;
    let ext = bin
        .extension()
        .and_then(|e| e.to_str())
        .map(|s| s.to_ascii_lowercase());
    let mut cmd = if matches!(ext.as_deref(), Some("cmd" | "bat")) {
        if let Some((exe, prefix_args)) = resolve_windows_bat_shim(bin) {
            let mut c = tokio::process::Command::new(exe);
            c.args(prefix_args);
            c
        } else {
            let mut c = tokio::process::Command::new("cmd.exe");
            c.arg("/C").arg(bin);
            c
        }
    } else {
        tokio::process::Command::new(bin)
    };
    cmd.creation_flags(CREATE_NO_WINDOW);
    cmd
}

#[cfg(not(windows))]
pub fn tokio_command(bin: &Path) -> tokio::process::Command {
    tokio::process::Command::new(bin)
}

#[cfg(not(windows))]
pub fn resolve_binary(name: &str) -> Option<PathBuf> {
    for dir in augmented_path().split(':') {
        let candidate = Path::new(dir).join(name);
        if candidate.is_file() {
            return Some(candidate);
        }
    }
    #[cfg(target_os = "macos")]
    if name == "codex" {
        let bundled = PathBuf::from(
            "/Applications/ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex",
        );
        if bundled.is_file() {
            return Some(bundled);
        }
    }
    None
}

#[cfg(windows)]
pub fn resolve_binary(name: &str) -> Option<PathBuf> {
    let pathext = std::env::var("PATHEXT")
        .ok()
        .filter(|v| !v.trim().is_empty())
        .unwrap_or_else(|| ".EXE;.CMD;.BAT;.COM".to_owned());
    let extensions: Vec<String> = pathext
        .split(';')
        .map(|e| e.trim().to_string())
        .filter(|e| !e.is_empty())
        .collect();

    for dir in augmented_path().split(';') {
        if dir.trim().is_empty() {
            continue;
        }
        let dir = Path::new(dir);
        for ext in &extensions {
            let candidate = dir.join(format!("{name}{ext}"));
            if candidate.is_file() {
                return Some(candidate);
            }
        }
        let plain = dir.join(name);
        if plain.is_file() {
            return Some(plain);
        }
    }

    // Fallback for Microsoft Store packaged Codex Desktop (`WindowsApps\OpenAI.Codex_*\app\resources\codex.exe`).
    if name.eq_ignore_ascii_case("codex") {
        let pf = std::env::var("ProgramFiles").unwrap_or_else(|_| "C:\\Program Files".into());
        let win_apps = Path::new(&pf).join("WindowsApps");
        if let Ok(entries) = std::fs::read_dir(&win_apps) {
            let mut candidates: Vec<PathBuf> = entries
                .flatten()
                .filter_map(|e| {
                    let fname = e.file_name().to_string_lossy().into_owned();
                    if fname.starts_with("OpenAI.Codex_") {
                        let exe = e.path().join("app").join("resources").join("codex.exe");
                        if exe.is_file() {
                            return Some(exe);
                        }
                    }
                    None
                })
                .collect();
            candidates.sort();
            if let Some(newest) = candidates.pop() {
                return Some(newest);
            }
        }
    }
    None
}

/// Discovers the active OS HTTP/HTTPS proxy URL when background daemons (LaunchAgent / Scheduled Task)
/// do not inherit interactive shell `http_proxy` / `https_proxy` variables.
pub fn detect_system_proxy() -> Option<String> {
    for var in ["https_proxy", "HTTPS_PROXY", "http_proxy", "HTTP_PROXY"] {
        if let Ok(val) = std::env::var(var)
            && !val.trim().is_empty()
        {
            return Some(val.trim().to_owned());
        }
    }

    #[cfg(target_os = "macos")]
    {
        if let Ok(out) = std::process::Command::new("scutil").arg("--proxy").output()
            && out.status.success()
        {
            let text = String::from_utf8_lossy(&out.stdout);
            let mut https_en = false;
            let mut https_host = String::new();
            let mut https_port = String::new();
            let mut http_en = false;
            let mut http_host = String::new();
            let mut http_port = String::new();
            for line in text.lines() {
                let trimmed = line.trim();
                if let Some((k, v)) = trimmed.split_once(':') {
                    let key = k.trim();
                    let val = v.trim();
                    match key {
                        "HTTPSEnable" => https_en = val == "1",
                        "HTTPSProxy" => https_host = val.to_owned(),
                        "HTTPSPort" => https_port = val.to_owned(),
                        "HTTPEnable" => http_en = val == "1",
                        "HTTPProxy" => http_host = val.to_owned(),
                        "HTTPPort" => http_port = val.to_owned(),
                        _ => {}
                    }
                }
            }
            if https_en && !https_host.is_empty() && !https_port.is_empty() {
                return Some(format!("http://{https_host}:{https_port}"));
            }
            if http_en && !http_host.is_empty() && !http_port.is_empty() {
                return Some(format!("http://{http_host}:{http_port}"));
            }
        }
    }

    #[cfg(windows)]
    {
        if let Ok(out) = std::process::Command::new("reg.exe")
            .args([
                "query",
                r"HKCU\Software\Microsoft\Windows\CurrentVersion\Internet Settings",
            ])
            .output()
            && out.status.success()
        {
            let text = String::from_utf8_lossy(&out.stdout);
            let mut enabled = false;
            let mut server = String::new();
            for line in text.lines() {
                let parts: Vec<&str> = line.split_whitespace().collect();
                if parts.len() >= 3 {
                    if parts[0].eq_ignore_ascii_case("ProxyEnable") {
                        enabled = parts[2].eq_ignore_ascii_case("0x1") || parts[2] == "1";
                    } else if parts[0].eq_ignore_ascii_case("ProxyServer") {
                        server = parts[2..].join(" ");
                    }
                }
            }
            if enabled && !server.trim().is_empty() {
                let raw = server.trim();
                let picked = if raw.contains('=') {
                    raw.split(';')
                        .find_map(|entry| {
                            let (k, v) = entry.split_once('=')?;
                            if k.eq_ignore_ascii_case("https") {
                                Some(v.trim())
                            } else {
                                None
                            }
                        })
                        .or_else(|| {
                            raw.split(';')
                                .find_map(|entry| entry.split_once('=').map(|(_, v)| v.trim()))
                        })
                        .unwrap_or(raw)
                } else {
                    raw
                };
                if picked.contains("://") {
                    return Some(picked.to_owned());
                }
                return Some(format!("http://{picked}"));
            }
        }
    }

    None
}

/// Cached `<bin> --version` lookup keyed by `(path, file_size, mtime_ms)` with 10-minute TTL.
/// Eliminates repeated 80ms–1000ms subprocess spawns (especially Windows Node/Electron CLIs)
/// during `host.info` refreshes while automatically invalidating if the binary is updated on disk.
pub fn cached_binary_version(bin: &Path, extra_env: &[(&str, &str)]) -> Option<String> {
    type CacheEntry = (u64, u128, Instant, Option<String>);
    static VERSION_CACHE: OnceLock<Mutex<HashMap<PathBuf, CacheEntry>>> = OnceLock::new();

    let (file_len, mtime_ms) = fs::metadata(bin)
        .ok()
        .map(|m| {
            let mt = m
                .modified()
                .ok()
                .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
                .map(|d| d.as_millis())
                .unwrap_or(0);
            (m.len(), mt)
        })
        .unwrap_or((0, 0));

    let cache = VERSION_CACHE.get_or_init(|| Mutex::new(HashMap::new()));
    if let Ok(guard) = cache.lock()
        && let Some((cached_len, cached_mt, cached_at, cached_ver)) = guard.get(bin)
        && *cached_len == file_len
        && *cached_mt == mtime_ms
        && cached_at.elapsed() < Duration::from_secs(600)
    {
        return cached_ver.clone();
    }

    let mut cmd = std_command(bin);
    cmd.arg("--version").env("PATH", augmented_path());
    for (k, v) in extra_env {
        cmd.env(k, v);
    }
    let version = cmd
        .output()
        .ok()
        .filter(|o| o.status.success())
        .map(|o| String::from_utf8_lossy(&o.stdout).trim().to_owned())
        .filter(|s| !s.is_empty());

    if let Ok(mut guard) = cache.lock() {
        guard.insert(
            bin.to_path_buf(),
            (file_len, mtime_ms, Instant::now(), version.clone()),
        );
    }
    version
}

/// Applies detected system proxy variables to spawned agent CLI subprocesses (`codex`, `codebuddy`)
/// when not already present in the daemon environment.
pub fn apply_proxy_env(cmd: &mut tokio::process::Command) {
    if let Some(proxy) = detect_system_proxy() {
        for var in ["http_proxy", "https_proxy", "HTTP_PROXY", "HTTPS_PROXY"] {
            if std::env::var(var)
                .map(|v| v.trim().is_empty())
                .unwrap_or(true)
            {
                cmd.env(var, &proxy);
            }
        }
        for var in ["no_proxy", "NO_PROXY"] {
            if std::env::var(var)
                .map(|v| v.trim().is_empty())
                .unwrap_or(true)
            {
                cmd.env(var, "localhost,127.0.0.1,::1,*.local");
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn unwraps_antigravity_agentapi_bat() {
        let bat = "@echo off\r\n\"C:\\Users\\local_wnh8t7z\\AppData\\Local\\Programs\\antigravity\\resources\\bin\\language_server.exe\" agentapi %*\r\n";
        let (exe, args) = parse_windows_bat_shim_content(
            bat,
            Path::new("C:\\Users\\u\\.gemini\\antigravity\\bin"),
        )
        .expect("should unwrap agentapi.bat");
        assert_eq!(
            exe,
            PathBuf::from(
                "C:\\Users\\local_wnh8t7z\\AppData\\Local\\Programs\\antigravity\\resources\\bin\\language_server.exe"
            )
        );
        assert_eq!(args, vec!["agentapi"]);
    }

    #[test]
    fn unwraps_npm_cmd_shim() {
        let cmd = "@ECHO off\r\nGOTO start\r\n:find_dp0\r\nSET dp0=%~dp0\r\nEXIT /b\r\n:start\r\nSETLOCAL\r\nCALL :find_dp0\r\nendLocal & goto #_undefined_# 2>NUL || title %COMSPEC% & \"%_prog%\"  \"%dp0%\\node_modules\\@openai\\codex\\bin\\codex.js\" %*\r\n";
        let (_exe, args) =
            parse_windows_bat_shim_content(cmd, Path::new("C:\\Users\\u\\AppData\\Roaming\\npm"))
                .expect("should unwrap npm cmd shim");
        assert_eq!(
            args,
            vec![
                "C:\\Users\\u\\AppData\\Roaming\\npm\\node_modules\\@openai\\codex\\bin\\codex.js"
            ]
        );
    }
}
