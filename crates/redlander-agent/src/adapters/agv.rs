//! Local Antigravity (AGV) adapter:
//! - Session discovery & live transcript reading via `~/.gemini/antigravity/conversation_summaries.db`
//!   and `~/.gemini/antigravity/brain/<id>/.system_generated/logs/transcript.jsonl`.
//! - Control dispatch via documented Antigravity interfaces:
//!   1. Antigravity ConversationService / `agentapi` (when `ANTIGRAVITY_LS_ADDRESS` & `ANTIGRAVITY_CSRF_TOKEN`
//!      are configured in environment or `~/.config/redlander/agv-bridge.json`),
//!   2. `agy` CLI (when installed or specified via `REDLANDER_AGV_CMD`),
//!   3. `google-antigravity` Python SDK (when installed).

use crate::{
    adapters::codex::{compact_title, truncate_str},
    config::{augmented_path, config_root, home_dir, resolve_binary},
};
use anyhow::{Context, Result, bail};
use redlander_core::protocol::{
    AgentKind, AgentModelOption, AgentQuotaInfo, AgentRuntimeInfo, AgentSession, ContextUsageInfo,
    EntryKind, SessionDetail, SessionStatus, SessionStreamEvent, TranscriptEntry,
};
use rusqlite::{Connection, OpenFlags};
use serde::Deserialize;
use serde_json::{Value, json};
use std::{
    collections::{HashMap, HashSet},
    fs::File,
    io::{BufRead, BufReader as StdBufReader, Read, Seek, SeekFrom},
    path::{Path, PathBuf},
    process::Stdio,
    sync::{Mutex as StdMutex, OnceLock},
    time::{Duration, UNIX_EPOCH},
};
use tokio::{
    io::{AsyncBufReadExt, BufReader},
    process::Command,
    sync::broadcast,
};

#[derive(Clone, Debug, Deserialize)]
struct AgvBridgeConfig {
    ls_address: String,
    csrf_token: String,
}

#[derive(Clone, Debug, Deserialize)]
struct DaemonHubFile {
    #[serde(rename = "httpPort")]
    http_port: u16,
    #[serde(rename = "csrfToken")]
    csrf_token: String,
}

fn agv_home() -> Result<PathBuf> {
    let home = home_dir().context("HOME not set")?;
    Ok(home.join(".gemini").join("antigravity"))
}

fn load_daemon_hub_config() -> Option<AgvBridgeConfig> {
    let daemon_dir = agv_home().ok()?.join("daemon");
    let entries = std::fs::read_dir(daemon_dir).ok()?;
    let mut candidates: Vec<(std::time::SystemTime, PathBuf)> = Vec::new();
    for entry in entries.flatten() {
        let path = entry.path();
        let name = path.file_name().and_then(|n| n.to_str()).unwrap_or("");
        if name.starts_with("hub_") && name.ends_with(".json") {
            let mtime = entry
                .metadata()
                .and_then(|m| m.modified())
                .unwrap_or(std::time::SystemTime::UNIX_EPOCH);
            candidates.push((mtime, path));
        }
    }
    candidates.sort_by_key(|a| std::cmp::Reverse(a.0));
    let mut fallback: Option<AgvBridgeConfig> = None;
    for (_, path) in candidates {
        if let Ok(bytes) = std::fs::read(path)
            && let Ok(hub) = serde_json::from_slice::<DaemonHubFile>(&bytes)
            && hub.http_port > 0
            && !hub.csrf_token.trim().is_empty()
        {
            let cfg = AgvBridgeConfig {
                ls_address: format!("127.0.0.1:{}", hub.http_port),
                csrf_token: hub.csrf_token,
            };
            let addr = std::net::SocketAddr::from(([127, 0, 0, 1], hub.http_port));
            if std::net::TcpStream::connect_timeout(&addr, std::time::Duration::from_millis(150))
                .is_ok()
            {
                return Some(cfg);
            }
            if fallback.is_none() {
                fallback = Some(cfg);
            }
        }
    }
    fallback
}

fn load_bridge_config() -> Option<AgvBridgeConfig> {
    if let (Ok(addr), Ok(token)) = (
        std::env::var("ANTIGRAVITY_LS_ADDRESS"),
        std::env::var("ANTIGRAVITY_CSRF_TOKEN"),
    ) && !addr.trim().is_empty()
        && !token.trim().is_empty()
    {
        return Some(AgvBridgeConfig {
            ls_address: addr,
            csrf_token: token,
        });
    }
    if let Some(hub_cfg) = load_daemon_hub_config() {
        return Some(hub_cfg);
    }
    if let Ok(root) = config_root() {
        let path = root.join("agv-bridge.json");
        if let Ok(bytes) = std::fs::read(path)
            && let Ok(cfg) = serde_json::from_slice::<AgvBridgeConfig>(&bytes)
            && !cfg.ls_address.trim().is_empty()
            && !cfg.csrf_token.trim().is_empty()
        {
            return Some(cfg);
        }
    }
    None
}

fn resolve_agy_cli() -> Option<PathBuf> {
    if let Ok(custom) = std::env::var("REDLANDER_AGV_CMD")
        && !custom.trim().is_empty()
    {
        let p = PathBuf::from(custom);
        if p.is_file() {
            return Some(p);
        }
    }
    resolve_binary("agy")
}

fn has_python_sdk() -> bool {
    // macOS/Linux ship `python3`; Windows usually `python`.
    #[cfg(windows)]
    let python = "python";
    #[cfg(not(windows))]
    let python = "python3";
    std::process::Command::new(python)
        .args(["-c", "import google.antigravity"])
        .env("PATH", augmented_path())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status()
        .map(|s| s.success())
        .unwrap_or(false)
}

fn read_tail_str(path: &Path, max_bytes: u64) -> Option<String> {
    let mut f = File::open(path).ok()?;
    let len = f.metadata().ok()?.len();
    let start = len.saturating_sub(max_bytes);
    f.seek(SeekFrom::Start(start)).ok()?;
    let mut buf = Vec::with_capacity((len - start) as usize);
    f.read_to_end(&mut buf).ok()?;
    Some(String::from_utf8_lossy(&buf).into_owned())
}

fn read_transcript_telemetry(session_id: &str) -> (Option<String>, Option<ContextUsageInfo>) {
    type TelemetryCacheVal = (u64, u128, Option<String>, Option<ContextUsageInfo>);
    static TELEMETRY_CACHE: OnceLock<StdMutex<HashMap<String, TelemetryCacheVal>>> =
        OnceLock::new();

    let Ok(logs_dir) = agv_home().map(|h| {
        h.join("brain")
            .join(session_id)
            .join(".system_generated")
            .join("logs")
    }) else {
        return (None, None);
    };
    let compact = logs_dir.join("transcript.jsonl");
    let path = if compact.is_file() {
        compact
    } else {
        logs_dir.join("transcript_full.jsonl")
    };
    let Ok(meta) = std::fs::metadata(&path) else {
        return (None, None);
    };
    let file_len = meta.len();
    let mtime_ms = meta
        .modified()
        .ok()
        .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
        .map(|d| d.as_millis())
        .unwrap_or(0);

    let cache = TELEMETRY_CACHE.get_or_init(|| StdMutex::new(HashMap::new()));
    if let Ok(guard) = cache.lock()
        && let Some((clen, cmt, cmodel, cctx)) = guard.get(session_id)
        && *clen == file_len
        && *cmt == mtime_ms
    {
        return (cmodel.clone(), cctx.clone());
    }

    let mut result: (Option<String>, Option<ContextUsageInfo>) = (None, None);
    if let Some(tail) = read_tail_str(&path, 256 * 1024) {
        for line in tail.lines().rev() {
            if !line.contains("\"PLANNER_RESPONSE\"") {
                continue;
            }
            let Ok(v) = serde_json::from_str::<Value>(line) else {
                continue;
            };
            if v.get("type").and_then(|x| x.as_str()) != Some("PLANNER_RESPONSE") {
                continue;
            }
            let model = v.get("model").and_then(|x| x.as_str()).map(str::to_owned);
            let input = v.get("input_tokens").and_then(|x| x.as_u64()).unwrap_or(0);
            let cached = v.get("cache_read_tokens").and_then(|x| x.as_u64());
            let output = v.get("output_tokens").and_then(|x| x.as_u64()).unwrap_or(0);
            let context_total = input + cached.unwrap_or(0) + output;
            let ctx = if context_total > 0 {
                Some(ContextUsageInfo {
                    used_tokens: context_total,
                    max_tokens: Some(1_000_000),
                    total_tokens: Some(context_total),
                    cached_tokens: cached,
                    output_tokens: Some(output),
                    credits_used: None,
                })
            } else {
                None
            };
            if model.is_some() || ctx.is_some() {
                result = (model, ctx);
                break;
            }
        }
    }

    if let Ok(mut guard) = cache.lock() {
        if guard.len() > 512 {
            guard.clear();
        }
        guard.insert(
            session_id.to_owned(),
            (file_len, mtime_ms, result.0.clone(), result.1.clone()),
        );
    }
    result
}

fn load_models() -> (Option<String>, Vec<AgentModelOption>) {
    let mut models = vec![
        AgentModelOption {
            id: "pro".into(),
            display_name: "Pro (Best Reasoning)".into(),
            provider: Some("Antigravity".into()),
            context_window: Some(1_000_000),
            is_default: true,
        },
        AgentModelOption {
            id: "flash".into(),
            display_name: "Flash (Fast Balanced)".into(),
            provider: Some("Antigravity".into()),
            context_window: Some(1_000_000),
            is_default: false,
        },
        AgentModelOption {
            id: "flash_lite".into(),
            display_name: "Flash Lite (Ultra Fast)".into(),
            provider: Some("Antigravity".into()),
            context_window: Some(1_000_000),
            is_default: false,
        },
    ];
    let mut seen: HashSet<String> = models.iter().map(|m| m.id.clone()).collect();

    // Add recently observed model IDs from active transcripts (e.g. gemini-4-neon-xhigh).
    if let Ok(home) = agv_home()
        && let Ok(entries) = std::fs::read_dir(home.join("brain"))
    {
        let mut dirs: Vec<(std::time::SystemTime, String)> = Vec::new();
        for e in entries.flatten() {
            if e.path().is_dir()
                && let Some(id) = e.file_name().to_str()
            {
                let mtime = e
                    .metadata()
                    .and_then(|m| m.modified())
                    .unwrap_or(std::time::SystemTime::UNIX_EPOCH);
                dirs.push((mtime, id.to_owned()));
            }
        }
        dirs.sort_by_key(|a| std::cmp::Reverse(a.0));
        for (_, sid) in dirs.into_iter().take(6) {
            let (m_opt, _) = read_transcript_telemetry(&sid);
            if let Some(m) = m_opt
                && !m.trim().is_empty()
                && seen.insert(m.clone())
            {
                models.push(AgentModelOption {
                    id: m.clone(),
                    display_name: m,
                    provider: Some("Antigravity".into()),
                    context_window: Some(1_000_000),
                    is_default: false,
                });
            }
        }
    }

    (Some("pro".into()), models)
}

fn load_quota(bridge_active: bool) -> AgentQuotaInfo {
    AgentQuotaInfo {
        plan_label: Some("Google Antigravity".into()),
        credits_remaining: None,
        credits_used: None,
        credits_unit: None,
        primary_used_percent: None,
        primary_window_label: None,
        primary_resets_at_ms: None,
        secondary_used_percent: None,
        secondary_window_label: None,
        secondary_resets_at_ms: None,
        note: Some(if bridge_active {
            "Daemon bridge active · 1M context window".into()
        } else {
            "Read-only transcript mode".into()
        }),
        updated_at_ms: Some(chrono::Utc::now().timestamp_millis()),
    }
}

fn lookup_project_id_for_cwd(cwd: &str) -> Option<String> {
    if cwd.trim().is_empty() {
        return None;
    }
    let db = agv_home().ok()?.join("conversation_summaries.db");
    let conn = open_ro(&db).ok()?;
    let mut stmt = conn
        .prepare(
            "SELECT project_id, workspace_uris FROM conversation_summaries
             WHERE project_id != '' ORDER BY last_modified_time DESC LIMIT 80",
        )
        .ok()?;
    let target = cwd.trim_end_matches(['/', '\\']).to_lowercase();
    let rows = stmt
        .query_map([], |row| {
            Ok((row.get::<_, String>(0)?, row.get::<_, String>(1)?))
        })
        .ok()?;
    for (project_id, uris) in rows.flatten() {
        let parsed = parse_first_workspace(&uris)
            .trim_end_matches(['/', '\\'])
            .to_lowercase();
        if !parsed.is_empty() && parsed == target {
            return Some(project_id);
        }
    }
    None
}

pub fn detect() -> AgentRuntimeInfo {
    #[cfg(target_os = "macos")]
    let app_installed = Path::new("/Applications/Antigravity.app").exists();
    #[cfg(windows)]
    let app_installed = std::env::var("LOCALAPPDATA")
        .map(|d| {
            PathBuf::from(d)
                .join("Programs")
                .join("Antigravity")
                .join("Antigravity.exe")
                .exists()
        })
        .unwrap_or(false);
    #[cfg(not(any(target_os = "macos", windows)))]
    let app_installed = false;
    let db_exists = agv_home()
        .map(|h| h.join("conversation_summaries.db").exists())
        .unwrap_or(false);
    let bridge = load_bridge_config();
    let agy_cli = resolve_agy_cli();
    let py_sdk = if bridge.is_none() && agy_cli.is_none() {
        has_python_sdk()
    } else {
        false
    };

    let controllable = bridge.is_some() || agy_cli.is_some() || py_sdk;
    let detail = if bridge.is_some() {
        Some("ConversationService / agentapi bridge active".into())
    } else if let Some(ref cli) = agy_cli {
        Some(format!("agy CLI: {}", cli.display()))
    } else if py_sdk {
        Some("google-antigravity Python SDK".into())
    } else if app_installed || db_exists {
        Some(
            "Live transcript watch active; attach sidecar-bridge.sh or install agy for remote send"
                .into(),
        )
    } else {
        None
    };

    let (default_model, available_models) = load_models();
    let quota = Some(load_quota(bridge.is_some()));

    AgentRuntimeInfo {
        agent: AgentKind::Agv,
        display_name: "Antigravity".into(),
        installed: app_installed || db_exists || agy_cli.is_some() || py_sdk,
        controllable,
        version: if app_installed {
            Some(if cfg!(windows) {
                "Antigravity.exe".into()
            } else {
                "Antigravity.app".into()
            })
        } else {
            None
        },
        detail,
        default_model,
        available_models,
        quota,
    }
}

fn open_ro(path: &Path) -> Result<Connection> {
    let conn = Connection::open_with_flags(
        path,
        OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX,
    )?;
    let _ = conn.busy_timeout(std::time::Duration::from_millis(500));
    Ok(conn)
}

fn shared_local_http_client() -> &'static reqwest::Client {
    static CLIENT: OnceLock<reqwest::Client> = OnceLock::new();
    CLIENT.get_or_init(|| {
        reqwest::Client::builder()
            .no_proxy()
            .pool_max_idle_per_host(4)
            .build()
            .unwrap_or_else(|_| reqwest::Client::new())
    })
}

#[derive(Clone, Debug, Default)]
pub struct AgvRemoteConvMeta {
    pub title: String,
    pub summary: String,
    pub archived: bool,
    pub running: bool,
    pub updated_at_ms: i64,
}

fn parse_agv_conv_meta(c: &Value) -> Option<(String, AgvRemoteConvMeta)> {
    let id = c.get("id").and_then(|x| x.as_str())?;
    let ann = c.get("annotations");
    let st = c.get("state");
    let archived = ann
        .and_then(|a| a.get("archived"))
        .and_then(|x| x.as_bool())
        .unwrap_or(false);
    let title = ann
        .and_then(|a| a.get("title"))
        .and_then(|x| x.as_str())
        .unwrap_or("")
        .to_owned();
    let summary = st
        .and_then(|s| s.get("summary"))
        .and_then(|x| x.as_str())
        .unwrap_or("")
        .to_owned();
    let running = st
        .and_then(|s| s.get("runState"))
        .and_then(|x| x.as_str())
        .is_some_and(|r| r.contains("RUNNING"));
    let updated_at_ms = st
        .and_then(|s| s.get("updateTime"))
        .and_then(|x| x.as_str())
        .map(parse_sqlite_timestamp_ms)
        .unwrap_or(0);
    Some((
        id.to_owned(),
        AgvRemoteConvMeta {
            title,
            summary,
            archived,
            running,
            updated_at_ms,
        },
    ))
}

/// Fetches authoritative live metadata & runState for a single Antigravity conversation.
pub async fn fetch_conversation_meta(session_id: &str) -> Option<AgvRemoteConvMeta> {
    let bridge = load_bridge_config()?;
    let client = shared_local_http_client();
    let url = format!(
        "http://{}/product.v1.ConversationService/GetConversation",
        bridge.ls_address
    );
    let resp = client
        .post(&url)
        .timeout(Duration::from_millis(1200))
        .header("Content-Type", "application/json")
        .header("Connect-Protocol-Version", "1")
        .header("x-antigravity-csrf-token", &bridge.csrf_token)
        .json(&json!({ "conversationId": session_id }))
        .send()
        .await
        .ok()?;
    if !resp.status().is_success() {
        return None;
    }
    let data = resp.json::<Value>().await.ok()?;
    let conv = data.get("conversation").unwrap_or(&data);
    parse_agv_conv_meta(conv).map(|(_, meta)| meta)
}

/// Fetches archived & live metadata for Antigravity conversations from the local daemon hub.
pub async fn fetch_conversation_meta_map() -> HashMap<String, AgvRemoteConvMeta> {
    let mut map = HashMap::new();
    let Some(bridge) = load_bridge_config() else {
        return map;
    };
    let client = shared_local_http_client();
    let url = format!(
        "http://{}/product.v1.ConversationService/ListConversations",
        bridge.ls_address
    );
    let resp = match client
        .post(&url)
        .timeout(Duration::from_millis(1200))
        .header("Content-Type", "application/json")
        .header("Connect-Protocol-Version", "1")
        .header("x-antigravity-csrf-token", &bridge.csrf_token)
        .json(&json!({ "pageSize": 100, "includeArchived": true }))
        .send()
        .await
    {
        Ok(r) if r.status().is_success() => r,
        _ => return map,
    };
    let Ok(data) = resp.json::<Value>().await else {
        return map;
    };
    let Some(convs) = data.get("conversations").and_then(|x| x.as_array()) else {
        return map;
    };
    for c in convs {
        if let Some((id, meta)) = parse_agv_conv_meta(c) {
            map.insert(id, meta);
        }
    }
    map
}

/// Archive or restore an Antigravity conversation via `ConversationService/UpdateConversation`.
pub async fn set_archived(session_id: &str, archived: bool) -> Result<bool> {
    let Some(bridge) = load_bridge_config() else {
        return Ok(false);
    };
    let client = shared_local_http_client();
    let url = format!(
        "http://{}/product.v1.ConversationService/UpdateConversation",
        bridge.ls_address
    );
    let resp = client
        .post(&url)
        .timeout(Duration::from_millis(4000))
        .header("Content-Type", "application/json")
        .header("Connect-Protocol-Version", "1")
        .header("x-antigravity-csrf-token", &bridge.csrf_token)
        .json(&json!({
            "conversationId": session_id,
            "annotations": { "archived": archived }
        }))
        .send()
        .await
        .context("failed to call Antigravity ConversationService/UpdateConversation")?;
    if !resp.status().is_success() {
        let status = resp.status();
        let text = resp.text().await.unwrap_or_default();
        bail!("Antigravity UpdateConversation returned {status}: {text}");
    }
    Ok(true)
}

fn is_controllable_fast() -> bool {
    load_bridge_config().is_some() || resolve_agy_cli().is_some()
}

pub fn list_sessions(
    limit: usize,
    include_archived: bool,
    remote_meta: &HashMap<String, AgvRemoteConvMeta>,
) -> Result<Vec<AgentSession>> {
    let db = agv_home()?.join("conversation_summaries.db");
    let controllable = is_controllable_fast();
    let mut out = Vec::new();
    let mut seen_ids = HashSet::new();

    if db.exists() {
        let conn = open_ro(&db)?;
        let mut stmt = conn.prepare(
            "SELECT conversation_id, title, preview, step_count, last_modified_time, workspace_uris, status, not_fully_idle
             FROM conversation_summaries
             WHERE parent_conversation_id = ''
             ORDER BY last_modified_time DESC
             LIMIT ?1",
        )?;

        let rows = stmt.query_map([(limit.saturating_mul(2).max(100)) as i64], |row| {
            let id: String = row.get(0)?;
            let title: String = row.get(1)?;
            let preview: String = row.get(2)?;
            let step_count: i64 = row.get(3)?;
            let modified: String = row.get(4)?;
            let workspace_uris: String = row.get(5)?;
            let status_str: String = row.get(6)?;
            let not_fully_idle: i64 = row.get(7).unwrap_or(0);

            let cwd = parse_first_workspace(&workspace_uris);
            let rmeta = remote_meta.get(&id);
            let updated_at_ms = parse_sqlite_timestamp_ms(&modified)
                .max(rmeta.map(|m| m.updated_at_ms).unwrap_or(0));
            let archived = rmeta.is_some_and(|m| m.archived);
            // Trust authoritative live `ConversationService` runState when available;
            // SQLite `conversation_summaries.db` often lags with stale `not_fully_idle = 1`.
            let status = if let Some(m) = rmeta {
                if m.running {
                    SessionStatus::Running
                } else if status_str.contains("ERROR") || status_str.contains("FAILED") {
                    SessionStatus::Error
                } else {
                    SessionStatus::Idle
                }
            } else if status_str.contains("RUNNING") || not_fully_idle != 0 {
                SessionStatus::Running
            } else if status_str.contains("ERROR") || status_str.contains("FAILED") {
                SessionStatus::Error
            } else {
                SessionStatus::Idle
            };

            let display_title = if let Some(m) = rmeta.filter(|m| !m.title.trim().is_empty()) {
                m.title.clone()
            } else if !title.trim().is_empty() {
                title
            } else if let Some(m) = rmeta.filter(|m| !m.summary.trim().is_empty()) {
                m.summary.clone()
            } else if !preview.trim().is_empty() {
                preview.clone()
            } else {
                id.clone()
            };

            let (model, context_usage) = if archived && !include_archived {
                (None, None)
            } else {
                read_transcript_telemetry(&id)
            };

            Ok(AgentSession {
                id,
                agent: AgentKind::Agv,
                title: compact_title(&display_title, 72),
                preview: compact_title(&preview, 140),
                cwd,
                status,
                model,
                updated_at_ms,
                message_count: step_count.max(0) as usize,
                controllable,
                control_hint: if controllable {
                    None
                } else {
                    Some("Run deploy/antigravity/sidecar-bridge.sh from Antigravity or install agy/google-antigravity to send messages remotely.".into())
                },
                context_usage,
                source: Some("antigravity".into()),
                queued_count: 0,
                archived,
            })
        })?;

        for r in rows {
            let sess = r?;
            seen_ids.insert(sess.id.clone());
            if !sess.archived || include_archived {
                out.push(sess);
            }
        }
    }

    // Also surface any conversation known to ConversationService (including archived ones
    // that may have been evicted from conversation_summaries.db).
    for (id, m) in remote_meta {
        if seen_ids.contains(id) {
            continue;
        }
        if m.archived && !include_archived {
            continue;
        }
        let display_title = if !m.title.trim().is_empty() {
            m.title.clone()
        } else if !m.summary.trim().is_empty() {
            m.summary.clone()
        } else {
            id.clone()
        };
        let (model, context_usage) = read_transcript_telemetry(id);
        out.push(AgentSession {
            id: id.clone(),
            agent: AgentKind::Agv,
            title: compact_title(&display_title, 72),
            preview: compact_title(&m.summary, 140),
            cwd: String::new(),
            status: if m.running {
                SessionStatus::Running
            } else {
                SessionStatus::Idle
            },
            model,
            updated_at_ms: m.updated_at_ms,
            message_count: 0,
            controllable,
            control_hint: None,
            context_usage,
            source: Some("antigravity".into()),
            queued_count: 0,
            archived: m.archived,
        });
    }

    out.sort_by_key(|a| std::cmp::Reverse(a.updated_at_ms));
    out.truncate(limit);
    Ok(out)
}

fn parse_first_workspace(raw: &str) -> String {
    if let Ok(arr) = serde_json::from_str::<Vec<String>>(raw)
        && let Some(first) = arr.first()
    {
        let stripped = first
            .strip_prefix("file://")
            .unwrap_or(first)
            .replace("%3A", ":")
            .replace("%3a", ":")
            .replace("%20", " ");
        // Convert Windows file:///C:/... URIs to C:/...
        if stripped.len() >= 3
            && stripped.starts_with('/')
            && stripped.as_bytes()[1].is_ascii_alphabetic()
            && stripped.as_bytes()[2] == b':'
        {
            return stripped[1..].to_owned();
        }
        return stripped;
    }
    String::new()
}

fn parse_sqlite_timestamp_ms(s: &str) -> i64 {
    if let Ok(dt) = chrono::DateTime::parse_from_rfc3339(s) {
        return dt.timestamp_millis();
    }
    // SQLite Go/Python datetime format: "2026-12-08 01:08:57.523142+00:00"
    let normalized = s.replacen(' ', "T", 1);
    if let Ok(dt) = chrono::DateTime::parse_from_rfc3339(&normalized) {
        return dt.timestamp_millis();
    }
    0
}

pub fn transcript_path(session_id: &str) -> Result<PathBuf> {
    let logs_dir = agv_home()?
        .join("brain")
        .join(session_id)
        .join(".system_generated")
        .join("logs");
    let full = logs_dir.join("transcript_full.jsonl");
    if full.is_file() {
        return Ok(full);
    }
    Ok(logs_dir.join("transcript.jsonl"))
}

pub fn change_signature(session_id: &str) -> u64 {
    let Ok(path) = transcript_path(session_id) else {
        return 0;
    };
    let Ok(meta) = std::fs::metadata(path) else {
        return 0;
    };
    let mtime = meta
        .modified()
        .ok()
        .and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok())
        .map(|d| d.as_millis() as u64)
        .unwrap_or(0);
    (meta.len() << 20) ^ mtime
}

fn get_session_meta(
    session_id: &str,
    remote_meta: &HashMap<String, AgvRemoteConvMeta>,
) -> Option<AgentSession> {
    let controllable = is_controllable_fast();
    let rmeta = remote_meta.get(session_id);
    let db = agv_home().ok()?.join("conversation_summaries.db");
    if db.exists()
        && let Ok(conn) = open_ro(&db)
        && let Ok(mut stmt) = conn.prepare(
            "SELECT conversation_id, title, preview, step_count, last_modified_time, workspace_uris, status, not_fully_idle
             FROM conversation_summaries
             WHERE conversation_id = ?1
             LIMIT 1",
        )
        && let Ok(sess) = stmt.query_row([session_id], |row| {
            let id: String = row.get(0)?;
            let title: String = row.get(1)?;
            let preview: String = row.get(2)?;
            let step_count: i64 = row.get(3)?;
            let modified: String = row.get(4)?;
            let workspace_uris: String = row.get(5)?;
            let status_str: String = row.get(6)?;
            let not_fully_idle: i64 = row.get(7).unwrap_or(0);

            let cwd = parse_first_workspace(&workspace_uris);
            let updated_at_ms = parse_sqlite_timestamp_ms(&modified)
                .max(rmeta.map(|m| m.updated_at_ms).unwrap_or(0));
            let archived = rmeta.is_some_and(|m| m.archived);
            let status = if let Some(m) = rmeta {
                if m.running {
                    SessionStatus::Running
                } else if status_str.contains("ERROR") || status_str.contains("FAILED") {
                    SessionStatus::Error
                } else {
                    SessionStatus::Idle
                }
            } else if status_str.contains("RUNNING") || not_fully_idle != 0 {
                SessionStatus::Running
            } else if status_str.contains("ERROR") || status_str.contains("FAILED") {
                SessionStatus::Error
            } else {
                SessionStatus::Idle
            };

            let display_title = if let Some(m) = rmeta.filter(|m| !m.title.trim().is_empty()) {
                m.title.clone()
            } else if !title.trim().is_empty() {
                title
            } else if let Some(m) = rmeta.filter(|m| !m.summary.trim().is_empty()) {
                m.summary.clone()
            } else if !preview.trim().is_empty() {
                preview.clone()
            } else {
                id.clone()
            };
            let (model, context_usage) = read_transcript_telemetry(&id);

            Ok(AgentSession {
                id,
                agent: AgentKind::Agv,
                title: compact_title(&display_title, 72),
                preview: compact_title(&preview, 140),
                cwd,
                status,
                model,
                updated_at_ms,
                message_count: step_count.max(0) as usize,
                controllable,
                control_hint: if controllable {
                    None
                } else {
                    Some("Run deploy/antigravity/sidecar-bridge.sh from Antigravity or install agy/google-antigravity to send messages remotely.".into())
                },
                context_usage,
                source: Some("antigravity".into()),
                queued_count: 0,
                archived,
            })
        })
    {
        return Some(sess);
    }

    rmeta.map(|m| {
        let display_title = if !m.title.trim().is_empty() {
            m.title.clone()
        } else if !m.summary.trim().is_empty() {
            m.summary.clone()
        } else {
            session_id.to_owned()
        };
        let (model, context_usage) = read_transcript_telemetry(session_id);
        AgentSession {
            id: session_id.to_owned(),
            agent: AgentKind::Agv,
            title: compact_title(&display_title, 72),
            preview: compact_title(&m.summary, 140),
            cwd: String::new(),
            status: if m.running {
                SessionStatus::Running
            } else {
                SessionStatus::Idle
            },
            model,
            updated_at_ms: m.updated_at_ms,
            message_count: 0,
            controllable,
            control_hint: None,
            context_usage,
            source: Some("antigravity".into()),
            queued_count: 0,
            archived: m.archived,
        }
    })
}

pub fn get_session(
    session_id: &str,
    limit: usize,
    remote_meta: &HashMap<String, AgvRemoteConvMeta>,
) -> Result<SessionDetail> {
    let controllable = is_controllable_fast();
    let mut session = get_session_meta(session_id, remote_meta).unwrap_or(AgentSession {
        id: session_id.to_owned(),
        agent: AgentKind::Agv,
        title: session_id.to_owned(),
        preview: String::new(),
        cwd: String::new(),
        status: SessionStatus::Idle,
        model: None,
        updated_at_ms: 0,
        message_count: 0,
        controllable,
        control_hint: None,
        context_usage: None,
        source: Some("antigravity".into()),
        queued_count: 0,
        archived: remote_meta.get(session_id).is_some_and(|m| m.archived),
    });

    if session.model.is_none() || session.context_usage.is_none() {
        let (m, ctx) = read_transcript_telemetry(session_id);
        if session.model.is_none() {
            session.model = m;
        }
        if session.context_usage.is_none() {
            session.context_usage = ctx;
        }
    }

    let path = transcript_path(session_id)?;
    let mut entries = Vec::new();
    if path.exists() && limit > 0 {
        let mut file = File::open(&path)?;
        let file_len = file.metadata().map(|m| m.len()).unwrap_or(0);
        let tail_window: u64 = 2 * 1024 * 1024;
        if limit <= 200 && file_len > tail_window {
            // Fast tail read for 2s live polling on multi-MB transcripts.
            let _ = file.seek(SeekFrom::Start(file_len - tail_window));
            let mut reader = StdBufReader::new(file);
            let mut discard = String::new();
            let _ = reader.read_line(&mut discard);
            for line in reader.lines().map_while(Result::ok) {
                if let Ok(v) = serde_json::from_str::<Value>(&line) {
                    entries.extend(parse_agv_step(&v));
                }
            }
        } else {
            let reader = StdBufReader::new(file);
            for line in reader.lines().map_while(Result::ok) {
                if let Ok(v) = serde_json::from_str::<Value>(&line) {
                    entries.extend(parse_agv_step(&v));
                }
            }
        }
    }

    let has_more = entries.len() > limit;
    if has_more {
        let start = entries.len() - limit;
        entries = entries.split_off(start);
    }
    session.message_count = entries.len();
    Ok(SessionDetail {
        session,
        entries,
        queued_prompts: Vec::new(),
        subscribed: false,
        has_more,
    })
}

pub fn parse_agv_step(v: &Value) -> Vec<TranscriptEntry> {
    let mut out = Vec::new();
    let step_idx = v
        .get("step_index")
        .and_then(|x| x.as_i64())
        .unwrap_or_default();
    let ts_ms = v
        .get("created_at")
        .and_then(|x| x.as_str())
        .and_then(|s| chrono::DateTime::parse_from_rfc3339(s).ok())
        .map(|dt| dt.timestamp_millis());
    let model = v.get("model").and_then(|x| x.as_str()).map(str::to_owned);
    let status = v.get("status").and_then(|x| x.as_str()).map(str::to_owned);

    match v.get("type").and_then(|x| x.as_str()).unwrap_or("") {
        "USER_INPUT" => {
            let mut parts = Vec::new();
            if let Some(raw) = v.get("content").and_then(|x| x.as_str()) {
                let cleaned = clean_user_request_xml(raw);
                if !cleaned.is_empty() {
                    parts.push(cleaned);
                }
            }
            if let Some(media) = v.get("media").and_then(|x| x.as_array()) {
                for m in media {
                    if let Some(uri) = m
                        .get("uri")
                        .or_else(|| m.get("path"))
                        .or_else(|| m.get("file_path"))
                        .and_then(|x| x.as_str())
                    {
                        let norm = uri.replace('\\', "/");
                        let url = if norm.starts_with("file://")
                            || norm.starts_with("http://")
                            || norm.starts_with("https://")
                        {
                            norm
                        } else if norm.starts_with('/') {
                            format!("file://{norm}")
                        } else {
                            format!("file:///{norm}")
                        };
                        let name = url.rsplit('/').next().unwrap_or("media");
                        parts.push(format!("![{name}]({url})"));
                    }
                }
            }
            let combined = parts.join("\n\n");
            if !combined.is_empty() {
                out.push(TranscriptEntry {
                    id: format!("agv-step-{step_idx}-user"),
                    kind: EntryKind::User,
                    text: combined,
                    tool_name: None,
                    tool_args: None,
                    tool_output: None,
                    status,
                    timestamp_ms: ts_ms,
                    model: None,
                });
            }
        }
        "PLANNER_RESPONSE" => {
            if let Some(thinking) = v.get("thinking").and_then(|x| x.as_str())
                && !thinking.trim().is_empty()
            {
                out.push(TranscriptEntry {
                    id: format!("agv-step-{step_idx}-think"),
                    kind: EntryKind::Thinking,
                    text: truncate_str(thinking.trim(), 2000),
                    tool_name: None,
                    tool_args: None,
                    tool_output: None,
                    status: status.clone(),
                    timestamp_ms: ts_ms,
                    model: model.clone(),
                });
            }

            for field in ["response", "content", "text", "message"] {
                if let Some(resp) = v.get(field).and_then(|x| x.as_str())
                    && !resp.trim().is_empty()
                {
                    out.push(TranscriptEntry {
                        id: format!("agv-step-{step_idx}-assistant"),
                        kind: EntryKind::Assistant,
                        text: resp.trim().to_owned(),
                        tool_name: None,
                        tool_args: None,
                        tool_output: None,
                        status: status.clone(),
                        timestamp_ms: ts_ms,
                        model: model.clone(),
                    });
                    break;
                }
            }

            if let Some(calls) = v.get("tool_calls").and_then(|x| x.as_array()) {
                for (i, call) in calls.iter().enumerate() {
                    let name = call
                        .get("name")
                        .and_then(|x| x.as_str())
                        .unwrap_or("tool")
                        .to_owned();
                    let args = call
                        .get("arguments")
                        .or_else(|| call.get("args"))
                        .map(|a| truncate_str(&a.to_string(), 1500));
                    out.push(TranscriptEntry {
                        id: format!("agv-step-{step_idx}-tool-{i}"),
                        kind: EntryKind::ToolCall,
                        text: name.clone(),
                        tool_name: Some(name),
                        tool_args: args,
                        tool_output: None,
                        status: status.clone(),
                        timestamp_ms: ts_ms,
                        model: model.clone(),
                    });
                }
            }
        }
        "SYSTEM_MESSAGE" => {
            if let Some(raw) = v.get("content").and_then(|x| x.as_str())
                && let Some(msg) = extract_remote_user_message(raw)
            {
                out.push(TranscriptEntry {
                    id: format!("agv-step-{step_idx}-remote-user"),
                    kind: EntryKind::User,
                    text: msg,
                    tool_name: None,
                    tool_args: None,
                    tool_output: None,
                    status,
                    timestamp_ms: ts_ms,
                    model: None,
                });
            }
        }
        "GENERIC" => {
            if let Some(content) = v.get("content").and_then(|x| x.as_str()) {
                let cleaned = strip_agv_tool_boilerplate(content);
                if !cleaned.is_empty() {
                    out.push(TranscriptEntry {
                        id: format!("agv-step-{step_idx}-result"),
                        kind: EntryKind::ToolResult,
                        text: compact_title(&cleaned, 120),
                        tool_name: Some("Output".into()),
                        tool_args: None,
                        tool_output: Some(truncate_str(&cleaned, 2500)),
                        status,
                        timestamp_ms: ts_ms,
                        model: None,
                    });
                }
            }
        }
        _ => {}
    }
    out
}

fn extract_remote_user_message(raw: &str) -> Option<String> {
    // Parse messages sent via `agentapi send-message` (sender=system ... content=...)
    let idx = raw.find(" content=")?;
    let rest = &raw[idx + 9..];
    let body = rest
        .split("</SYSTEM_MESSAGE>")
        .next()
        .unwrap_or(rest)
        .trim();
    if body.is_empty()
        || body.starts_with("[Notice]")
        || body.starts_with("Task id ")
        || body.starts_with("Background command is still running")
    {
        return None;
    }
    Some(body.to_owned())
}

fn strip_agv_tool_boilerplate(raw: &str) -> String {
    let lines: Vec<&str> = raw
        .lines()
        .map(str::trim)
        .filter(|l| {
            !l.is_empty()
                && !l.starts_with("Created At:")
                && !l.starts_with("Completed At:")
                && *l != "OK"
        })
        .collect();
    lines.join("\n")
}

fn clean_user_request_xml(raw: &str) -> String {
    if let Some(start) = raw.find("<USER_REQUEST>")
        && let Some(end) = raw[start + 14..].find("</USER_REQUEST>")
    {
        return raw[start + 14..start + 14 + end].trim().to_owned();
    }
    raw.trim().to_owned()
}

/// Dispatch a new Antigravity conversation via ConversationService or agy CLI.
pub async fn create_conversation(
    cwd: &str,
    prompt: &str,
    model: Option<&str>,
    title: Option<&str>,
    tx: broadcast::Sender<SessionStreamEvent>,
    run_id: String,
) -> Result<String> {
    if let Some(bridge) = load_bridge_config() {
        let client = shared_local_http_client();
        let url = format!(
            "http://{}/product.v1.ConversationService/CreateConversation",
            bridge.ls_address
        );
        let mut body = json!({
            "prompt": [{"text": prompt}],
            "tags": ["redlander"]
        });
        if let Some(pid) = lookup_project_id_for_cwd(cwd) {
            body["projectId"] = json!(pid);
        }
        if let Some(m) = model
            && !m.trim().is_empty()
        {
            body["model"] = json!(m);
        }
        if let Some(t) = title
            && !t.trim().is_empty()
        {
            body["title"] = json!(t);
        }
        let resp = client
            .post(&url)
            .timeout(Duration::from_millis(15_000))
            .header("Content-Type", "application/json")
            .header("Connect-Protocol-Version", "1")
            .header("x-antigravity-csrf-token", &bridge.csrf_token)
            .json(&body)
            .send()
            .await
            .context("failed to call Antigravity ConversationService/CreateConversation")?;

        if !resp.status().is_success() {
            let status = resp.status();
            let text = resp.text().await.unwrap_or_default();
            bail!("Antigravity ConversationService returned {status}: {text}");
        }
        let data: Value = resp.json().await?;
        let id = data
            .get("conversation")
            .and_then(|c| c.get("id"))
            .and_then(|x| x.as_str())
            .context("missing conversation.id in CreateConversation response")?
            .to_owned();

        let _ = tx.send(SessionStreamEvent {
            agent: AgentKind::Agv,
            session_id: id.clone(),
            run_id: Some(run_id),
            event_type: "session.bound".into(),
            entry: None,
            delta_text: None,
            status: Some(SessionStatus::Running),
            error: None,
            context_usage: None,
            queued_prompts: None,
        });
        return Ok(id);
    }

    if let Some(cli) = resolve_agy_cli() {
        let session_id = format!("agy-{}", uuid::Uuid::new_v4());
        let mut child = Command::new(cli)
            .arg(prompt)
            .env("PATH", augmented_path())
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .context("failed to spawn agy CLI")?;
        let sid = session_id.clone();
        tokio::spawn(async move {
            if let Some(stdout) = child.stdout.take() {
                let mut r = BufReader::new(stdout).lines();
                while let Ok(Some(line)) = r.next_line().await {
                    let _ = tx.send(SessionStreamEvent {
                        agent: AgentKind::Agv,
                        session_id: sid.clone(),
                        run_id: Some(run_id.clone()),
                        event_type: "delta".into(),
                        entry: None,
                        delta_text: Some(format!("{line}\n")),
                        status: Some(SessionStatus::Running),
                        error: None,
                        context_usage: None,
                        queued_prompts: None,
                    });
                }
            }
            let _ = child.wait().await;
            let _ = tx.send(SessionStreamEvent {
                agent: AgentKind::Agv,
                session_id: sid,
                run_id: Some(run_id),
                event_type: "completed".into(),
                entry: None,
                delta_text: None,
                status: Some(SessionStatus::Idle),
                error: None,
                context_usage: None,
                queued_prompts: None,
            });
        });
        return Ok(session_id);
    }

    bail!(
        "Antigravity remote write bridge is not attached. Start redlander-agent via deploy/antigravity/sidecar-bridge.sh (exporting ANTIGRAVITY_LS_ADDRESS & ANTIGRAVITY_CSRF_TOKEN) or install `agy` CLI."
    );
}

/// Send a follow-up message to an existing Antigravity conversation via `agentapi`.
pub async fn send_message(
    session_id: &str,
    prompt: &str,
    _model: Option<&str>,
    tx: broadcast::Sender<SessionStreamEvent>,
    run_id: String,
) -> Result<()> {
    let Some(bridge) = load_bridge_config() else {
        bail!("Antigravity daemon is not running or bridge is not configured.");
    };

    let bin_dir = agv_home()?.join("bin");
    #[cfg(windows)]
    let agentapi = {
        let bat = bin_dir.join("agentapi.bat");
        if bat.is_file() {
            bat
        } else {
            bin_dir.join("agentapi.exe")
        }
    };
    #[cfg(not(windows))]
    let agentapi = bin_dir.join("agentapi");
    anyhow::ensure!(
        agentapi.is_file(),
        "Antigravity agentapi helper not found at {}",
        agentapi.display()
    );

    #[cfg(windows)]
    let mut cmd = {
        let mut c = Command::new("cmd.exe");
        c.arg("/C").arg(&agentapi);
        c
    };
    #[cfg(not(windows))]
    let mut cmd = Command::new(&agentapi);
    cmd.env("ANTIGRAVITY_LS_ADDRESS", &bridge.ls_address)
        .env("ANTIGRAVITY_CSRF_TOKEN", &bridge.csrf_token)
        .arg("send-message")
        .arg(session_id)
        .arg(prompt);

    let out = cmd.output().await.context("failed to execute agentapi")?;
    if !out.status.success() {
        let stderr = String::from_utf8_lossy(&out.stderr);
        let stdout = String::from_utf8_lossy(&out.stdout);
        bail!("agentapi send-message failed: {stderr} {stdout}");
    }

    let _ = tx.send(SessionStreamEvent {
        agent: AgentKind::Agv,
        session_id: session_id.to_owned(),
        run_id: Some(run_id),
        event_type: "status".into(),
        entry: None,
        delta_text: None,
        status: Some(SessionStatus::Running),
        error: None,
        context_usage: None,
        queued_prompts: None,
    });
    Ok(())
}
