//! Local Antigravity (AGV) adapter:
//! - Session discovery & live transcript reading via `~/.gemini/antigravity/conversation_summaries.db`
//!   and `~/.gemini/antigravity/brain/<id>/.system_generated/logs/transcript.jsonl`.
//! - Control dispatch via documented Antigravity interfaces:
//!   1. Antigravity ConversationService / `agentapi` (when `ANTIGRAVITY_LS_ADDRESS` & `ANTIGRAVITY_CSRF_TOKEN`
//!      are configured in environment or `~/.config/redlander/agv-bridge.json`),
//!   2. `agy` CLI (when installed or specified via `REDLANDER_AGV_CMD`),
//!   3. `google-antigravity` Python SDK (when installed).

use crate::{
    adapters::codex::{compact_title, strip_recommended_prefix, truncate_str},
    config::{augmented_path, config_root, home_dir, resolve_binary},
};
use anyhow::{Context, Result, bail};
use base64::{Engine, engine::general_purpose};
use redlander_core::protocol::{
    AgentInteraction, AgentKind, AgentModelOption, AgentQuotaInfo, AgentRuntimeInfo, AgentSession,
    ContextUsageInfo, EntryKind, InteractionOption, InteractionQuestion, QueuedPrompt,
    SessionDetail, SessionStatus, SessionStreamEvent, TaskStep, TranscriptEntry,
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
                    if has_pending_interaction_fast(&id) {
                        SessionStatus::WaitingInput
                    } else {
                        SessionStatus::Running
                    }
                } else if status_str.contains("ERROR") || status_str.contains("FAILED") {
                    SessionStatus::Error
                } else {
                    SessionStatus::Idle
                }
            } else if status_str.contains("RUNNING") || not_fully_idle != 0 {
                if has_pending_interaction_fast(&id) {
                    SessionStatus::WaitingInput
                } else {
                    SessionStatus::Running
                }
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
            let is_active = !archived
                && matches!(status, SessionStatus::Running | SessionStatus::WaitingInput);
            let queued_count = if is_active {
                list_native_queue(&id).len()
            } else {
                0
            };
            let live_focus = if is_active {
                read_latest_focus_fast(&id)
            } else {
                None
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
                queued_count,
                archived,
                live_focus,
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
            live_focus: if m.running {
                read_latest_focus_fast(id)
            } else {
                None
            },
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
    let mut sig = 0u64;
    if let Ok(path) = transcript_path(session_id)
        && let Ok(meta) = std::fs::metadata(path)
    {
        let mtime = meta
            .modified()
            .ok()
            .and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok())
            .map(|d| d.as_millis() as u64)
            .unwrap_or(0);
        sig ^= (meta.len() << 20) ^ mtime;
    }
    if let Ok(home) = agv_home() {
        let msg_dir = home
            .join("brain")
            .join(session_id)
            .join(".system_generated")
            .join("messages");
        for p in [
            msg_dir.clone(),
            msg_dir.join("read.json"),
            msg_dir.join("undelivered"),
        ] {
            if let Ok(meta) = std::fs::metadata(p) {
                let mtime = meta
                    .modified()
                    .ok()
                    .and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok())
                    .map(|d| d.as_millis() as u64)
                    .unwrap_or(0);
                sig ^= (meta.len() << 12) ^ mtime.rotate_left(7);
            }
        }
    }
    sig
}

fn extract_prompt_from_agv_step_payload(b64: &str) -> Option<String> {
    let bytes = general_purpose::STANDARD.decode(b64.trim()).ok()?;
    // Length-delimited UTF-8 scan for human-readable user prompt strings in protobuf payload.
    let mut best = String::new();
    let mut i = 0usize;
    while i < bytes.len() {
        // Look for protobuf wire-type 2 (length-delimited) field tags (low 3 bits == 2)
        let tag = bytes[i];
        i += 1;
        if (tag & 0x07) != 2 {
            continue;
        }
        // Read varint length
        let mut len: usize = 0;
        let mut shift = 0u32;
        let mut ok_varint = false;
        while i < bytes.len() && shift <= 28 {
            let b = bytes[i];
            i += 1;
            len |= ((b & 0x7f) as usize) << shift;
            if (b & 0x80) == 0 {
                ok_varint = true;
                break;
            }
            shift += 7;
        }
        if !ok_varint || len < 2 || i + len > bytes.len() {
            continue;
        }
        if let Ok(s) = std::str::from_utf8(&bytes[i..i + len]) {
            let trimmed = s.trim();
            let printable = trimmed
                .chars()
                .all(|c| !c.is_control() || c == '\n' || c == '\t');
            if printable && trimmed.chars().count() > best.chars().count() {
                best = trimmed.to_owned();
            }
        }
    }
    (!best.is_empty()).then_some(best)
}

fn parse_agv_native_queue_file(path: &Path) -> Option<QueuedPrompt> {
    let raw = std::fs::read_to_string(path).ok()?;
    let v: Value = serde_json::from_str(&raw).ok()?;
    let sender = v.get("sender").and_then(|x| x.as_str()).unwrap_or("");
    if sender != "system" && sender != "user" {
        return None;
    }
    let id = v
        .get("id")
        .and_then(|x| x.as_str())
        .map(str::to_owned)
        .or_else(|| path.file_stem().map(|s| s.to_string_lossy().into_owned()))?;
    let text = v
        .get("content")
        .and_then(|x| x.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_owned)
        .or_else(|| {
            v.get("stepPayload")
                .and_then(|x| x.as_str())
                .and_then(extract_prompt_from_agv_step_payload)
        })?;
    if text.starts_with("[Notice]")
        || text.starts_with("Task id ")
        || text.starts_with("Background command is still running")
    {
        return None;
    }
    let created_at_ms = v
        .get("timestamp")
        .and_then(|x| x.as_str())
        .map(parse_sqlite_timestamp_ms)
        .filter(|&ms| ms > 0)
        .unwrap_or_else(|| chrono::Utc::now().timestamp_millis());
    Some(QueuedPrompt {
        id,
        prompt: text,
        model: None,
        created_at_ms,
        attachments: Vec::new(),
        source: Some("agv".into()),
        removable: false,
        can_send_now: false,
    })
}

/// Read Antigravity's native unread/undelivered incoming user & system message queue from
/// `~/.gemini/antigravity/brain/<session_id>/.system_generated/messages/`.
pub fn list_native_queue(session_id: &str) -> Vec<QueuedPrompt> {
    let Ok(home) = agv_home() else {
        return Vec::new();
    };
    let msg_dir = home
        .join("brain")
        .join(session_id)
        .join(".system_generated")
        .join("messages");
    if !msg_dir.is_dir() {
        return Vec::new();
    }

    let read_ids: HashSet<String> = std::fs::read_to_string(msg_dir.join("read.json"))
        .ok()
        .and_then(|s| serde_json::from_str::<HashMap<String, bool>>(&s).ok())
        .map(|m| {
            m.into_iter()
                .filter_map(|(k, is_read)| is_read.then_some(k))
                .collect()
        })
        .unwrap_or_default();

    let mut seen = HashSet::new();
    let mut out = Vec::new();

    // 1. Always inspect messages/undelivered/ (still respecting read.json if already marked read)
    let undelivered_dir = msg_dir.join("undelivered");
    if let Ok(entries) = std::fs::read_dir(&undelivered_dir) {
        for entry in entries.flatten() {
            let p = entry.path();
            if p.extension().and_then(|e| e.to_str()) != Some("json") {
                continue;
            }
            if let Some(stem) = p.file_stem().and_then(|s| s.to_str())
                && read_ids.contains(stem)
            {
                continue;
            }
            if let Some(qp) = parse_agv_native_queue_file(&p)
                && !read_ids.contains(&qp.id)
                && seen.insert(qp.id.clone())
            {
                out.push(qp);
            }
        }
    }

    // 2. Inspect messages/*.json not yet marked read in read.json
    if let Ok(entries) = std::fs::read_dir(&msg_dir) {
        for entry in entries.flatten() {
            let p = entry.path();
            if p.extension().and_then(|e| e.to_str()) != Some("json") {
                continue;
            }
            let Some(stem) = p.file_stem().and_then(|s| s.to_str()) else {
                continue;
            };
            if stem == "read" || read_ids.contains(stem) {
                continue;
            }
            if let Some(qp) = parse_agv_native_queue_file(&p)
                && !read_ids.contains(&qp.id)
                && seen.insert(qp.id.clone())
            {
                out.push(qp);
            }
        }
    }

    out.sort_by_key(|q| q.created_at_ms);
    out
}

fn normalize_prompt_for_match(raw: &str) -> String {
    let mut s = raw.trim();
    if let Some(idx) = s.find("\n\n[Attached files saved on host:") {
        s = s[..idx].trim();
    }
    if let Some(idx) = s.find("\n\n📎 ") {
        s = s[..idx].trim();
    }
    s.split_whitespace().collect::<Vec<_>>().join(" ")
}

/// Drop any AGV native inbox item that has already landed in `transcript.jsonl` as a
/// `User` entry (e.g. while `read.json` lags slightly behind transcript writes).
fn filter_delivered_queue_items(queued: &mut Vec<QueuedPrompt>, entries: &[TranscriptEntry]) {
    if queued.is_empty() || entries.is_empty() {
        return;
    }
    let recent_users: Vec<(String, Option<i64>)> = entries
        .iter()
        .rev()
        .filter(|e| e.kind == EntryKind::User)
        .take(8)
        .map(|e| (normalize_prompt_for_match(&e.text), e.timestamp_ms))
        .filter(|(t, _)| !t.is_empty())
        .collect();
    if recent_users.is_empty() {
        return;
    }
    queued.retain(|qp| {
        let q_norm = normalize_prompt_for_match(&qp.prompt);
        if q_norm.is_empty() {
            return true;
        }
        !recent_users.iter().any(|(u_norm, u_ts)| {
            *u_norm == q_norm && u_ts.is_none_or(|ts| ts >= qp.created_at_ms.saturating_sub(2_000))
        })
    });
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
                    if has_pending_interaction_fast(&id) {
                        SessionStatus::WaitingInput
                    } else {
                        SessionStatus::Running
                    }
                } else if status_str.contains("ERROR") || status_str.contains("FAILED") {
                    SessionStatus::Error
                } else {
                    SessionStatus::Idle
                }
            } else if status_str.contains("RUNNING") || not_fully_idle != 0 {
                if has_pending_interaction_fast(&id) {
                    SessionStatus::WaitingInput
                } else {
                    SessionStatus::Running
                }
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
                live_focus: None,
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
            live_focus: None,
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
        live_focus: None,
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
    let mut entries: Vec<TranscriptEntry> = Vec::new();
    let mut last_planner_calls: Vec<(String, Value)> = Vec::new();
    let mut pending_tool_entry_indices: Vec<Option<usize>> = Vec::new();
    let mut results_after_last_planner: usize = 0;
    let mut user_after_last_planner = false;
    let mut last_step_ts_ms: i64 = 0;
    let mut live_focus: Option<String> = None;
    let mut task_steps: Vec<TaskStep> = Vec::new();

    let mut process_line = |line: &str| {
        let Ok(v) = serde_json::from_str::<Value>(line) else {
            return;
        };
        if let Some(ts) = v
            .get("created_at")
            .and_then(|x| x.as_str())
            .and_then(|s| chrono::DateTime::parse_from_rfc3339(s).ok())
            .map(|dt| dt.timestamp_millis())
        {
            last_step_ts_ms = last_step_ts_ms.max(ts);
        }
        let step_type = v.get("type").and_then(|x| x.as_str()).unwrap_or("");
        match step_type {
            "PLANNER_RESPONSE" => {
                last_planner_calls.clear();
                pending_tool_entry_indices.clear();
                results_after_last_planner = 0;
                user_after_last_planner = false;
                if let Some(calls) = v.get("tool_calls").and_then(|x| x.as_array()) {
                    for call in calls {
                        let name = call
                            .get("name")
                            .and_then(|x| x.as_str())
                            .unwrap_or("tool")
                            .to_owned();
                        let args = call
                            .get("arguments")
                            .or_else(|| call.get("args"))
                            .cloned()
                            .unwrap_or(Value::Null);
                        if name == "update_focus"
                            && let Some(f) = arg_str(&args, "focus")
                        {
                            live_focus = Some(f);
                        } else if name == "update_steps" {
                            let parsed = parse_agv_task_steps(&args);
                            if !parsed.is_empty() {
                                if let Some(active) =
                                    parsed.iter().find(|s| s.status == "in_progress")
                                    && live_focus.is_none()
                                {
                                    live_focus = Some(active.title.clone());
                                }
                                task_steps = parsed;
                            }
                        }
                        last_planner_calls.push((name, args));
                    }
                }
                let parsed = parse_agv_step(&v, &mut pending_tool_entry_indices, entries.len());
                entries.extend(parsed);
            }
            "GENERIC" => {
                let result_idx = results_after_last_planner;
                results_after_last_planner = results_after_last_planner.saturating_add(1);
                let cleaned = v
                    .get("content")
                    .and_then(|x| x.as_str())
                    .map(strip_agv_tool_boilerplate)
                    .unwrap_or_default();
                let is_err = cleaned.starts_with("Encountered error")
                    || (cleaned.contains("Command exited with code ")
                        && !cleaned.contains("Command exited with code 0"));

                if let Some(slot) = pending_tool_entry_indices.get(result_idx).copied() {
                    if let Some(entry_idx) = slot
                        && let Some(target_entry) = entries.get_mut(entry_idx)
                    {
                        target_entry.status =
                            Some(if is_err { "error" } else { "completed" }.into());
                        if !cleaned.is_empty() {
                            if target_entry.kind == EntryKind::FileChange {
                                if is_err {
                                    let prev = target_entry.tool_output.take().unwrap_or_default();
                                    target_entry.tool_output = Some(truncate_str(
                                        &format!("{prev}\n\n[error]\n{cleaned}"),
                                        4000,
                                    ));
                                }
                            } else {
                                target_entry.tool_output = Some(truncate_str(&cleaned, 3000));
                            }
                        }
                    }
                    // Paired (or silent meta tool result like update_focus/update_steps): no orphan card.
                    return;
                }
                entries.extend(parse_agv_step(
                    &v,
                    &mut pending_tool_entry_indices,
                    entries.len(),
                ));
            }
            "USER_INPUT" => {
                user_after_last_planner = true;
                entries.extend(parse_agv_step(
                    &v,
                    &mut pending_tool_entry_indices,
                    entries.len(),
                ));
            }
            "SYSTEM_MESSAGE"
                if v.get("content")
                    .and_then(|x| x.as_str())
                    .and_then(extract_remote_user_message)
                    .is_some() =>
            {
                user_after_last_planner = true;
                entries.extend(parse_agv_step(
                    &v,
                    &mut pending_tool_entry_indices,
                    entries.len(),
                ));
            }
            _ => {
                entries.extend(parse_agv_step(
                    &v,
                    &mut pending_tool_entry_indices,
                    entries.len(),
                ));
            }
        }
    };

    if path.exists() && limit > 0 {
        let mut file = File::open(&path)?;
        let file_len = file.metadata().map(|m| m.len()).unwrap_or(0);
        let tail_window: u64 = 2 * 1024 * 1024;
        if limit <= 200 && file_len > tail_window {
            // Fast tail read for 1s live polling on multi-MB transcripts.
            let _ = file.seek(SeekFrom::Start(file_len - tail_window));
            let mut reader = StdBufReader::new(file);
            let mut discard = String::new();
            let _ = reader.read_line(&mut discard);
            for line in reader.lines().map_while(Result::ok) {
                process_line(&line);
            }
        } else {
            let reader = StdBufReader::new(file);
            for line in reader.lines().map_while(Result::ok) {
                process_line(&line);
            }
        }
    }

    let mut pending_interaction: Option<AgentInteraction> = None;
    let now_ms = chrono::Utc::now().timestamp_millis();
    let stalled_ms = if last_step_ts_ms > 0 {
        now_ms.saturating_sub(last_step_ts_ms)
    } else {
        0
    };

    if !user_after_last_planner && last_planner_calls.len() > results_after_last_planner {
        let unreturned = &last_planner_calls[results_after_last_planner..];
        if let Some((_, q_args)) = unreturned.iter().find(|(n, _)| n == "ask_question") {
            if let Some(mut inter) = build_agv_question_interaction(q_args) {
                let blocks_desktop = session.status == SessionStatus::Running
                    || session.status == SessionStatus::WaitingInput;
                inter.pending = true;
                inter.requires_desktop = blocks_desktop;
                if let Some(entry) = entries
                    .iter_mut()
                    .rev()
                    .take(6)
                    .find(|e| e.interaction.as_ref().is_some_and(|i| i.kind == "question"))
                    && let Some(ref mut e_inter) = entry.interaction
                {
                    e_inter.pending = true;
                    e_inter.requires_desktop = blocks_desktop;
                }
                pending_interaction = Some(inter);
                session.status = SessionStatus::WaitingInput;
            }
        } else if (session.status == SessionStatus::Running
            || session.status == SessionStatus::WaitingInput)
            && stalled_ms >= agv_stall_threshold_ms(unreturned)
        {
            let inter = build_agv_desktop_approval_interaction(unreturned);
            pending_interaction = Some(inter);
            session.status = SessionStatus::WaitingInput;
        }
    }

    // Also surface unanswered RequestFeedback plan/artifact reviews at the tail of an idle turn.
    // (`ask_question` is already surfaced above while unreturned; do not resurface answered questions.)
    if pending_interaction.is_none()
        && !user_after_last_planner
        && session.status != SessionStatus::Running
        && let Some(last_inter_idx) = entries
            .iter()
            .enumerate()
            .rev()
            .take(6)
            .find(|(_, e)| {
                e.interaction
                    .as_ref()
                    .is_some_and(|i| i.kind == "plan_review")
            })
            .map(|(idx, _)| idx)
        && !entries[(last_inter_idx + 1)..]
            .iter()
            .any(|e| e.kind == EntryKind::User)
        && let Some(ref mut inter) = entries[last_inter_idx].interaction
    {
        inter.pending = true;
        pending_interaction = Some(inter.clone());
        session.status = SessionStatus::WaitingInput;
    }

    let has_more = entries.len() > limit;
    if has_more {
        let start = entries.len() - limit;
        entries = entries.split_off(start);
    }
    let mut native_queued = list_native_queue(session_id);
    filter_delivered_queue_items(&mut native_queued, &entries);
    session.queued_count = native_queued.len();
    session.message_count = entries.len();
    let effective_focus = if session.status == SessionStatus::Running
        || session.status == SessionStatus::WaitingInput
    {
        live_focus
    } else {
        None
    };
    session.live_focus = effective_focus.clone();
    Ok(SessionDetail {
        session,
        entries,
        queued_prompts: native_queued,
        subscribed: false,
        has_more,
        pending_interaction,
        live_focus: effective_focus,
        task_steps,
    })
}

fn unwrap_json_val(v: &Value) -> Value {
    if let Some(s) = v.as_str() {
        let trimmed = s.trim();
        let looks_json = (trimmed.starts_with('{') && trimmed.ends_with('}'))
            || (trimmed.starts_with('[') && trimmed.ends_with(']'))
            || (trimmed.starts_with('"') && trimmed.ends_with('"'));
        if looks_json && let Ok(parsed) = serde_json::from_str::<Value>(trimmed) {
            return parsed;
        }
    }
    v.clone()
}

fn arg_str(args: &Value, key: &str) -> Option<String> {
    let raw = args.get(key)?;
    match unwrap_json_val(raw) {
        Value::String(s) => {
            let t = s.trim();
            (!t.is_empty()).then(|| t.to_owned())
        }
        Value::Bool(b) => Some(b.to_string()),
        Value::Number(n) => Some(n.to_string()),
        _ => None,
    }
}

fn build_agv_question_interaction(args: &Value) -> Option<AgentInteraction> {
    let raw_q = args.get("questions")?;
    let parsed_q = unwrap_json_val(raw_q);
    let arr = parsed_q.as_array()?;
    let mut questions = Vec::new();
    for item in arr {
        let q_text = item
            .get("question")
            .or_else(|| item.get("title"))
            .and_then(|x| x.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .unwrap_or("Please choose an option")
            .to_owned();
        let multi = item
            .get("is_multi_select")
            .or_else(|| item.get("multiSelect"))
            .and_then(|x| x.as_bool())
            .unwrap_or(false);
        let mut options = Vec::new();
        if let Some(opts) = item.get("options").and_then(|x| x.as_array()) {
            for opt in opts {
                let raw = opt
                    .as_str()
                    .or_else(|| opt.get("label").and_then(|x| x.as_str()))
                    .map(str::trim)
                    .unwrap_or("");
                if raw.is_empty() {
                    continue;
                }
                let (label, recommended) = strip_recommended_prefix(raw);
                options.push(InteractionOption {
                    label,
                    value: Some(raw.to_owned()),
                    recommended,
                });
            }
        }
        questions.push(InteractionQuestion {
            question: q_text,
            multi_select: multi,
            options,
        });
    }
    if questions.is_empty() {
        return None;
    }
    Some(AgentInteraction {
        kind: "question".into(),
        title: "Antigravity Question".into(),
        summary: None,
        artifact_path: None,
        command_detail: None,
        questions,
        actions: Vec::new(),
        requires_desktop: false,
        pending: false,
    })
}

fn build_agv_artifact_review_interaction(args: &Value) -> Option<AgentInteraction> {
    let raw_meta = args.get("ArtifactMetadata")?;
    let meta = unwrap_json_val(raw_meta);
    let req_fb = meta
        .get("RequestFeedback")
        .and_then(|v| v.as_bool().or_else(|| v.as_str().map(|s| s == "true")))
        .unwrap_or(false);
    if !req_fb {
        return None;
    }
    let path = arg_str(args, "Path");
    let summary = meta
        .get("Summary")
        .and_then(|x| x.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_owned);
    Some(AgentInteraction {
        kind: "plan_review".into(),
        title: "Review Plan & Proceed".into(),
        summary,
        artifact_path: path,
        command_detail: None,
        questions: Vec::new(),
        actions: vec![
            InteractionOption {
                label: "Proceed".into(),
                value: Some("proceed".into()),
                recommended: true,
            },
            InteractionOption {
                label: "Request Changes".into(),
                value: Some(String::new()),
                recommended: false,
            },
        ],
        requires_desktop: false,
        pending: false,
    })
}

fn describe_agv_tool_call(name: &str, args: &Value) -> String {
    match name {
        "run_command" => arg_str(args, "toolSummary")
            .or_else(|| arg_str(args, "CommandLine").map(|c| compact_title(&c, 96)))
            .unwrap_or_else(|| "run_command".into()),
        "read_file" | "write_file" | "edit_file" => {
            arg_str(args, "Path").unwrap_or_else(|| name.to_owned())
        }
        "search_web" => arg_str(args, "query")
            .map(|q| compact_title(&q, 96))
            .unwrap_or_else(|| "web search".into()),
        "call_mcp_tool" => match (arg_str(args, "ServerName"), arg_str(args, "ToolName")) {
            (Some(s), Some(t)) => format!("{s} / {t}"),
            (None, Some(t)) => t,
            (Some(s), None) => s,
            (None, None) => "mcp tool".into(),
        },
        "read_resource" => arg_str(args, "Uri").unwrap_or_else(|| "read_resource".into()),
        "list_resources" => arg_str(args, "ServerName").unwrap_or_else(|| "list_resources".into()),
        "update_focus" => arg_str(args, "focus").unwrap_or_else(|| "update_focus".into()),
        "update_steps" => {
            if let Some(raw) = args.get("steps")
                && let Some(arr) = unwrap_json_val(raw).as_array()
                && let Some(active) = arr
                    .iter()
                    .find(|s| s.get("status").and_then(|x| x.as_str()) == Some("in_progress"))
                    .and_then(|s| s.get("title").and_then(|x| x.as_str()))
            {
                return active.to_owned();
            }
            "update_steps".into()
        }
        "invoke_subagent" => arg_str(args, "Role")
            .or_else(|| arg_str(args, "TypeName"))
            .unwrap_or_else(|| "subagent".into()),
        _ => name.to_owned(),
    }
}

fn build_agv_desktop_approval_interaction(unreturned: &[(String, Value)]) -> AgentInteraction {
    let mut lines = Vec::new();
    let mut first_path: Option<String> = None;
    let mut first_cmd: Option<String> = None;
    for (name, args) in unreturned.iter().take(4) {
        if first_path.is_none()
            && let Some(p) = arg_str(args, "Path")
        {
            first_path = Some(p);
        }
        if first_cmd.is_none()
            && let Some(c) = arg_str(args, "CommandLine")
        {
            first_cmd = Some(truncate_str(&c, 360));
        }
        lines.push(format!("• {name}: {}", describe_agv_tool_call(name, args)));
    }
    let first_name = unreturned
        .first()
        .map(|(n, _)| n.as_str())
        .unwrap_or("tool");
    let count = unreturned.len();
    let title = if count == 1 {
        format!("Waiting Approval · {first_name}")
    } else {
        format!("Waiting Approval · {count} pending actions")
    };
    AgentInteraction {
        kind: "desktop_approval".into(),
        title,
        summary: Some(lines.join("\n")),
        artifact_path: first_path,
        command_detail: first_cmd,
        questions: Vec::new(),
        // Antigravity blocks mid-tool-call until Allow/Deny is clicked in Desktop UI;
        // sending chat messages (`proceed` / `skip`) via `agentapi send-message` only
        // appends unremovable entries into `.system_generated/messages/undelivered/`.
        actions: Vec::new(),
        requires_desktop: true,
        pending: true,
    }
}

/// Minimum quiet duration before an unreturned AGV tool call is surfaced as waiting for desktop approval.
/// Explicit sandbox-bypass commands and pure fast local I/O batches trip quickly (6s);
/// mixed batches containing slow network/shell tools (e.g. `read_file` + `search_web`) wait 15s
/// to avoid flashing false approval prompts during ordinary searches; pure shell/subagent calls get 25s.
fn agv_stall_threshold_ms(unreturned: &[(String, Value)]) -> i64 {
    let is_fast_local_gate = |(name, _args): &(String, Value)| {
        matches!(
            name.as_str(),
            "read_file"
                | "write_file"
                | "edit_file"
                | "replace_file_content"
                | "multi_replace_file_content"
                | "delete_file"
                | "browser"
        )
    };
    let any_bypass_cmd = unreturned.iter().any(|(name, args)| {
        name == "run_command"
            && arg_str(args, "BypassSandbox").is_some_and(|v| v.eq_ignore_ascii_case("true"))
    });
    if any_bypass_cmd {
        return 6_000;
    }
    if !unreturned.is_empty() && unreturned.iter().all(is_fast_local_gate) {
        return 6_000;
    }
    if unreturned.iter().any(is_fast_local_gate) {
        return 15_000;
    }
    25_000
}

/// Fast tail check used by `list_sessions` to flag WaitingInput AGV sessions in <0.1ms.
fn has_pending_interaction_fast(session_id: &str) -> bool {
    let Ok(path) = transcript_path(session_id) else {
        return false;
    };
    let Some(tail) = read_tail_str(&path, 24 * 1024) else {
        return false;
    };
    let mut last_calls: Vec<(String, Value)> = Vec::new();
    let mut results_after = 0usize;
    let mut last_ts_ms: i64 = 0;
    for line in tail.lines() {
        let Ok(v) = serde_json::from_str::<Value>(line) else {
            continue;
        };
        if let Some(ts) = v
            .get("created_at")
            .and_then(|x| x.as_str())
            .and_then(|s| chrono::DateTime::parse_from_rfc3339(s).ok())
            .map(|dt| dt.timestamp_millis())
        {
            last_ts_ms = last_ts_ms.max(ts);
        }
        match v.get("type").and_then(|x| x.as_str()).unwrap_or("") {
            "PLANNER_RESPONSE" => {
                last_calls.clear();
                results_after = 0;
                if let Some(calls) = v.get("tool_calls").and_then(|x| x.as_array()) {
                    for c in calls {
                        let name = c
                            .get("name")
                            .and_then(|x| x.as_str())
                            .unwrap_or("tool")
                            .to_owned();
                        let args = c
                            .get("arguments")
                            .or_else(|| c.get("args"))
                            .cloned()
                            .unwrap_or(Value::Null);
                        last_calls.push((name, args));
                    }
                }
            }
            "GENERIC" => {
                results_after = results_after.saturating_add(1);
            }
            "USER_INPUT" => {
                last_calls.clear();
                results_after = 0;
            }
            _ => {}
        }
    }
    if last_calls.len() <= results_after {
        return false;
    }
    let unreturned = &last_calls[results_after..];
    if unreturned.iter().any(|(n, _)| n == "ask_question") {
        return true;
    }
    let now_ms = chrono::Utc::now().timestamp_millis();
    last_ts_ms > 0 && now_ms.saturating_sub(last_ts_ms) >= agv_stall_threshold_ms(unreturned)
}

fn parse_agv_task_steps(args: &Value) -> Vec<TaskStep> {
    let Some(raw) = args.get("steps") else {
        return Vec::new();
    };
    let parsed = unwrap_json_val(raw);
    let Some(arr) = parsed.as_array() else {
        return Vec::new();
    };
    let mut out = Vec::new();
    for item in arr {
        let title = item
            .get("title")
            .and_then(|x| x.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty());
        let status = item
            .get("status")
            .and_then(|x| x.as_str())
            .map(str::trim)
            .unwrap_or("pending");
        if let Some(t) = title {
            out.push(TaskStep {
                title: t.to_owned(),
                status: status.to_owned(),
            });
        }
    }
    out
}

/// Fast tail scan to extract the latest `update_focus` label for running AGV sessions in `list_sessions`.
fn read_latest_focus_fast(session_id: &str) -> Option<String> {
    let path = transcript_path(session_id).ok()?;
    let tail = read_tail_str(&path, 64 * 1024)?;
    for line in tail.lines().rev() {
        if !line.contains("\"update_focus\"") && !line.contains("\"update_steps\"") {
            continue;
        }
        let Ok(v) = serde_json::from_str::<Value>(line) else {
            continue;
        };
        if let Some(calls) = v.get("tool_calls").and_then(|x| x.as_array()) {
            for call in calls.iter().rev() {
                let name = call.get("name").and_then(|x| x.as_str()).unwrap_or("");
                let args = call
                    .get("arguments")
                    .or_else(|| call.get("args"))
                    .unwrap_or(&Value::Null);
                if name == "update_focus"
                    && let Some(f) = arg_str(args, "focus")
                {
                    return Some(f);
                }
                if name == "update_steps" {
                    let steps = parse_agv_task_steps(args);
                    if let Some(active) = steps.into_iter().find(|s| s.status == "in_progress") {
                        return Some(active.title);
                    }
                }
            }
        }
    }
    None
}

/// Build a unified diff string (`- old` / `+ new`) and `(added, removed)` line counts from AGV `edit_file` / `write_file`.
fn build_agv_file_change_entry(
    id: String,
    name: &str,
    raw_args: &Value,
    status: Option<String>,
    ts_ms: Option<i64>,
    model: Option<String>,
) -> Option<TranscriptEntry> {
    let path = arg_str(raw_args, "Path")?;
    let short_name = path.replace('\\', "/");
    let display_path = short_name
        .rsplit('/')
        .take(2)
        .collect::<Vec<_>>()
        .into_iter()
        .rev()
        .collect::<Vec<_>>()
        .join("/");

    if name == "write_file" {
        let content = arg_str(raw_args, "Content").unwrap_or_default();
        let line_count = content.lines().count();
        let mut diff = format!("--- /dev/null\n+++ {path}\n@@ -0,0 +1,{line_count} @@\n");
        for l in content.lines().take(80) {
            diff.push('+');
            diff.push_str(l);
            diff.push('\n');
        }
        if line_count > 80 {
            diff.push_str(&format!("… (+{} more lines)\n", line_count - 80));
        }
        return Some(TranscriptEntry {
            id,
            kind: EntryKind::FileChange,
            text: format!("[write] {display_path} (+{line_count})"),
            tool_name: Some("Write".into()),
            tool_args: Some(path),
            tool_output: Some(truncate_str(&diff, 4000)),
            status,
            timestamp_ms: ts_ms,
            model,
            interaction: None,
        });
    }

    // edit_file: supports either `Edits` array or single `Target` / `Replacement`
    let mut pairs: Vec<(String, String)> = Vec::new();
    if let Some(raw_edits) = raw_args.get("Edits") {
        let parsed = unwrap_json_val(raw_edits);
        if let Some(arr) = parsed.as_array() {
            for e in arr {
                let target = e
                    .get("Target")
                    .and_then(|x| x.as_str())
                    .unwrap_or("")
                    .to_owned();
                let repl = e
                    .get("Replacement")
                    .and_then(|x| x.as_str())
                    .unwrap_or("")
                    .to_owned();
                if !target.is_empty() || !repl.is_empty() {
                    pairs.push((target, repl));
                }
            }
        }
    }
    if pairs.is_empty() {
        let target = arg_str(raw_args, "Target").unwrap_or_default();
        let repl = arg_str(raw_args, "Replacement").unwrap_or_default();
        if !target.is_empty() || !repl.is_empty() {
            pairs.push((target, repl));
        }
    }

    let mut added = 0usize;
    let mut removed = 0usize;
    let mut diff = format!("--- {path}\n+++ {path}\n");
    for (idx, (old, new)) in pairs.iter().enumerate() {
        diff.push_str(&format!("@@ edit {} @@\n", idx + 1));
        for l in old.lines() {
            removed += 1;
            if diff.len() < 3600 {
                diff.push('-');
                diff.push_str(l);
                diff.push('\n');
            }
        }
        for l in new.lines() {
            added += 1;
            if diff.len() < 3800 {
                diff.push('+');
                diff.push_str(l);
                diff.push('\n');
            }
        }
    }

    Some(TranscriptEntry {
        id,
        kind: EntryKind::FileChange,
        text: format!("[edit] {display_path} (+{added} -{removed})"),
        tool_name: Some("Edit".into()),
        tool_args: Some(path),
        tool_output: Some(truncate_str(&diff, 4000)),
        status,
        timestamp_ms: ts_ms,
        model,
        interaction: None,
    })
}

pub fn parse_agv_step(
    v: &Value,
    pending_tool_indices: &mut Vec<Option<usize>>,
    base_entry_len: usize,
) -> Vec<TranscriptEntry> {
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
                    interaction: None,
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
                    interaction: None,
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
                        interaction: None,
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
                    let raw_args = call
                        .get("arguments")
                        .or_else(|| call.get("args"))
                        .cloned()
                        .unwrap_or(Value::Null);

                    if name == "update_focus" || name == "update_steps" {
                        pending_tool_indices.push(None);
                        continue;
                    }

                    if name == "ask_question"
                        && let Some(inter) = build_agv_question_interaction(&raw_args)
                    {
                        let q_summary = inter
                            .questions
                            .iter()
                            .enumerate()
                            .map(|(qi, q)| format!("{}. {}", qi + 1, q.question))
                            .collect::<Vec<_>>()
                            .join("\n");
                        out.push(TranscriptEntry {
                            id: format!("agv-step-{step_idx}-ask-{i}"),
                            kind: EntryKind::Assistant,
                            text: q_summary,
                            tool_name: Some("Question".into()),
                            tool_args: None,
                            tool_output: None,
                            status: status.clone(),
                            timestamp_ms: ts_ms,
                            model: model.clone(),
                            interaction: Some(inter),
                        });
                        pending_tool_indices.push(None);
                        continue;
                    }

                    if matches!(name.as_str(), "write_file" | "edit_file")
                        && let Some(inter) = build_agv_artifact_review_interaction(&raw_args)
                    {
                        let mut body = inter
                            .summary
                            .clone()
                            .unwrap_or_else(|| "Artifact ready for review.".into());
                        if let Some(ref p) = inter.artifact_path {
                            let norm = p.replace('\\', "/");
                            let uri = if norm.starts_with('/') {
                                format!("file://{norm}")
                            } else {
                                format!("file:///{norm}")
                            };
                            let fname = norm.rsplit('/').next().unwrap_or("artifact.md");
                            body.push_str(&format!("\n\n[{fname}]({uri})"));
                        }
                        out.push(TranscriptEntry {
                            id: format!("agv-step-{step_idx}-artifact-{i}"),
                            kind: EntryKind::Assistant,
                            text: body,
                            tool_name: Some("PlanReview".into()),
                            tool_args: None,
                            tool_output: None,
                            status: status.clone(),
                            timestamp_ms: ts_ms,
                            model: model.clone(),
                            interaction: Some(inter),
                        });
                        pending_tool_indices.push(None);
                        continue;
                    }

                    if matches!(name.as_str(), "write_file" | "edit_file")
                        && let Some(fc_entry) = build_agv_file_change_entry(
                            format!("agv-step-{step_idx}-tool-{i}"),
                            &name,
                            &raw_args,
                            Some("running".into()),
                            ts_ms,
                            model.clone(),
                        )
                    {
                        let idx = base_entry_len + out.len();
                        out.push(fc_entry);
                        pending_tool_indices.push(Some(idx));
                        continue;
                    }

                    let (friendly_tool, summary_text, clean_args) = match name.as_str() {
                        "run_command" => {
                            let cmd_line = arg_str(&raw_args, "CommandLine");
                            let sum = arg_str(&raw_args, "toolSummary")
                                .or_else(|| cmd_line.as_deref().map(|c| compact_title(c, 96)))
                                .unwrap_or_else(|| "run_command".into());
                            (
                                "Shell".to_owned(),
                                sum,
                                cmd_line.map(|c| truncate_str(&c, 1500)),
                            )
                        }
                        "read_file" => {
                            let p = arg_str(&raw_args, "Path").unwrap_or_else(|| "file".into());
                            let short = p.replace('\\', "/");
                            let fname = short.rsplit('/').next().unwrap_or(&p);
                            let range = match (
                                arg_str(&raw_args, "StartLine"),
                                arg_str(&raw_args, "EndLine"),
                            ) {
                                (Some(s), Some(e)) => format!(" (L{s}-L{e})"),
                                (Some(s), None) => format!(" (L{s}+)"),
                                _ => String::new(),
                            };
                            ("Read".to_owned(), format!("{fname}{range}"), Some(p))
                        }
                        "search_web" => (
                            "WebSearch".to_owned(),
                            arg_str(&raw_args, "query").unwrap_or_else(|| "Web Search".into()),
                            arg_str(&raw_args, "query"),
                        ),
                        "invoke_subagent" => (
                            "Subagent".to_owned(),
                            describe_agv_tool_call(&name, &raw_args),
                            arg_str(&raw_args, "Prompt").map(|s| truncate_str(&s, 800)),
                        ),
                        _ => (
                            name.clone(),
                            describe_agv_tool_call(&name, &raw_args),
                            (!raw_args.is_null())
                                .then(|| truncate_str(&raw_args.to_string(), 1200)),
                        ),
                    };

                    let idx = base_entry_len + out.len();
                    out.push(TranscriptEntry {
                        id: format!("agv-step-{step_idx}-tool-{i}"),
                        kind: EntryKind::ToolCall,
                        text: summary_text,
                        tool_name: Some(friendly_tool),
                        tool_args: clean_args,
                        tool_output: None,
                        status: Some("running".into()),
                        timestamp_ms: ts_ms,
                        model: model.clone(),
                        interaction: None,
                    });
                    pending_tool_indices.push(Some(idx));
                }
            }
        }
        "ERROR_MESSAGE" => {
            let err_text = v
                .get("error")
                .or_else(|| v.get("content"))
                .or_else(|| v.get("message"))
                .and_then(|x| x.as_str())
                .map(str::trim)
                .filter(|s| !s.is_empty());
            if let Some(err) = err_text {
                out.push(TranscriptEntry {
                    id: format!("agv-step-{step_idx}-error"),
                    kind: EntryKind::Error,
                    text: truncate_str(err, 600),
                    tool_name: None,
                    tool_args: None,
                    tool_output: None,
                    status,
                    timestamp_ms: ts_ms,
                    model,
                    interaction: None,
                });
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
                    interaction: None,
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
                        interaction: None,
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
            pending_interaction: None,
            live_focus: None,
            task_steps: None,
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
                        pending_interaction: None,
                        live_focus: None,
                        task_steps: None,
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
                pending_interaction: None,
                live_focus: None,
                task_steps: None,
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
    let mut cmd = {
        const CREATE_NO_WINDOW: u32 = 0x0800_0000;
        let exe = bin_dir.join("agentapi.exe");
        let bat = bin_dir.join("agentapi.bat");
        if exe.is_file() {
            crate::config::tokio_command(&exe)
        } else if bat.is_file() {
            // `tokio_command` unwraps `agentapi.bat` directly into `language_server.exe agentapi`
            // so Windows `CreateProcessW` passes multi-line prompts verbatim without `cmd.exe` truncation.
            crate::config::tokio_command(&bat)
        } else if let Some(ls_exe) = std::env::var("LOCALAPPDATA")
            .ok()
            .into_iter()
            .flat_map(|d| {
                let base = PathBuf::from(d).join("Programs");
                [
                    base.join("antigravity")
                        .join("resources")
                        .join("bin")
                        .join("language_server.exe"),
                    base.join("Antigravity")
                        .join("resources")
                        .join("bin")
                        .join("language_server.exe"),
                ]
            })
            .find(|p| p.is_file())
        {
            let mut c = Command::new(ls_exe);
            c.arg("agentapi");
            c.creation_flags(CREATE_NO_WINDOW);
            c
        } else {
            bail!("Antigravity agentapi helper not found at {}", bat.display());
        }
    };
    #[cfg(not(windows))]
    let mut cmd = {
        let agentapi = bin_dir.join("agentapi");
        anyhow::ensure!(
            agentapi.is_file(),
            "Antigravity agentapi helper not found at {}",
            agentapi.display()
        );
        Command::new(&agentapi)
    };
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

    // Do NOT unconditionally broadcast `status: Running` here: if the conversation is already
    // busy or blocked on a desktop approval (`WaitingInput`), `agentapi send-message` only queues
    // the message into `.system_generated/messages/undelivered/` and must not overwrite `WaitingInput`.
    // Callers (`AgentManager::send_message` / `dispatch_send_now`) emit `entry` + `Running` when idle
    // or `queue.updated` when queued.
    let _ = (tx, run_id);
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn mk_queue(id: &str, prompt: &str, created_at_ms: i64) -> QueuedPrompt {
        QueuedPrompt {
            id: id.into(),
            prompt: prompt.into(),
            model: None,
            created_at_ms,
            attachments: Vec::new(),
            source: Some("agv".into()),
            removable: false,
            can_send_now: false,
        }
    }

    fn mk_user_entry(id: &str, text: &str, ts_ms: i64) -> TranscriptEntry {
        TranscriptEntry {
            id: id.into(),
            kind: EntryKind::User,
            text: text.into(),
            tool_name: None,
            tool_args: None,
            tool_output: None,
            status: Some("sent".into()),
            timestamp_ms: Some(ts_ms),
            model: None,
            interaction: None,
        }
    }

    #[test]
    fn delivered_queue_item_is_filtered_when_user_entry_appears() {
        let mut queued = vec![
            mk_queue("q1", "同塔再试的时候就触摸不到弹弓了", 10_000),
            mk_queue("q2", "第二条真正排队中的消息", 12_000),
        ];
        let entries = vec![mk_user_entry(
            "u1",
            "同塔再试的时候就触摸不到弹弓了",
            10_250,
        )];
        filter_delivered_queue_items(&mut queued, &entries);
        assert_eq!(queued.len(), 1);
        assert_eq!(queued[0].id, "q2");
    }

    #[test]
    fn repeated_prompt_sent_later_is_not_filtered_by_earlier_turn() {
        let mut queued = vec![mk_queue("q2", "proceed", 20_000)];
        let entries = vec![mk_user_entry("u1", "proceed", 10_000)];
        filter_delivered_queue_items(&mut queued, &entries);
        assert_eq!(queued.len(), 1);
        assert_eq!(queued[0].id, "q2");
    }

    #[test]
    fn desktop_approval_has_no_queue_spam_actions_and_describes_search_web() {
        let unreturned = vec![
            (
                "read_file".to_owned(),
                json!({"Path": "/Users/marcopu/.agents/skills/aihot/SKILL.md"}),
            ),
            (
                "search_web".to_owned(),
                json!({"query": "OpenAI Skydive release 2026"}),
            ),
        ];
        let inter = build_agv_desktop_approval_interaction(&unreturned);
        assert_eq!(inter.kind, "desktop_approval");
        assert!(inter.requires_desktop);
        assert!(inter.pending);
        assert!(inter.actions.is_empty());
        assert_eq!(
            inter.artifact_path.as_deref(),
            Some("/Users/marcopu/.agents/skills/aihot/SKILL.md")
        );
        let summary = inter.summary.unwrap_or_default();
        assert!(summary.contains("read_file: /Users/marcopu/.agents/skills/aihot/SKILL.md"));
        assert!(summary.contains("search_web: OpenAI Skydive release 2026"));
        assert!(!summary.contains("search_web: search_web"));
    }

    #[test]
    fn stall_thresholds_distinguish_fast_mixed_and_slow_batches() {
        let pure_read = vec![("read_file".to_owned(), json!({"Path": "/tmp/a"}))];
        assert_eq!(agv_stall_threshold_ms(&pure_read), 6_000);

        let bypass_cmd = vec![(
            "run_command".to_owned(),
            json!({"CommandLine": "sudo true", "BypassSandbox": true}),
        )];
        assert_eq!(agv_stall_threshold_ms(&bypass_cmd), 6_000);

        let mixed_batch = vec![
            ("read_file".to_owned(), json!({"Path": "/tmp/a"})),
            ("search_web".to_owned(), json!({"query": "rust"})),
        ];
        assert_eq!(agv_stall_threshold_ms(&mixed_batch), 15_000);

        let pure_search = vec![("search_web".to_owned(), json!({"query": "rust"}))];
        assert_eq!(agv_stall_threshold_ms(&pure_search), 25_000);
    }
}
