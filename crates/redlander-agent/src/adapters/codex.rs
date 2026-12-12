//! Local Codex CLI & SQLite thread store adapter.

use crate::config::{
    augmented_path, cached_binary_version, home_dir, resolve_binary, tokio_command,
};
use anyhow::{Context, Result, bail};
use base64::{Engine, engine::general_purpose};
use redlander_core::protocol::{
    AgentInteraction, AgentKind, AgentModelOption, AgentQuotaInfo, AgentRuntimeInfo, AgentSession,
    ContextUsageInfo, EntryKind, InteractionOption, InteractionQuestion, QueuedPrompt,
    SessionDetail, SessionStatus, SessionStreamEvent, TranscriptEntry,
};
use rusqlite::{Connection, OpenFlags};
use serde_json::{Value, json};
use std::{
    collections::HashMap,
    fs::{self, File},
    io::{Read, Seek, SeekFrom},
    path::{Path, PathBuf},
    process::Stdio,
    sync::{Mutex as StdMutex, OnceLock},
    time::{Duration, UNIX_EPOCH},
};
use tokio::{
    io::{AsyncBufReadExt, AsyncWriteExt, BufReader},
    process::Child,
    sync::broadcast,
};

fn codex_home() -> Result<PathBuf> {
    if let Ok(v) = std::env::var("CODEX_HOME")
        && !v.trim().is_empty()
    {
        return Ok(PathBuf::from(v));
    }
    let home = home_dir().context("HOME not set")?;
    Ok(home.join(".codex"))
}

fn read_default_model_from_config(home: &Path) -> Option<String> {
    let text = fs::read_to_string(home.join("config.toml")).ok()?;
    for line in text.lines() {
        let trimmed = line.trim();
        if let Some(rest) = trimmed.strip_prefix("model") {
            let rest = rest.trim_start();
            if let Some(val) = rest.strip_prefix('=') {
                let cleaned = val.trim().trim_matches('"').trim_matches('\'').trim();
                if !cleaned.is_empty() {
                    return Some(cleaned.to_owned());
                }
            }
        }
    }
    None
}

pub fn load_models() -> (Option<String>, Vec<AgentModelOption>) {
    let Ok(home) = codex_home() else {
        return (None, Vec::new());
    };
    let default_model = read_default_model_from_config(&home);
    let mut models = Vec::new();

    if let Ok(bytes) = fs::read(home.join("models_cache.json"))
        && let Ok(v) = serde_json::from_slice::<Value>(&bytes)
        && let Some(arr) = v.get("models").and_then(|x| x.as_array())
    {
        for m in arr {
            let vis = m
                .get("visibility")
                .and_then(|x| x.as_str())
                .unwrap_or("list");
            if vis == "hide" {
                continue;
            }
            let Some(slug) = m.get("slug").and_then(|x| x.as_str()) else {
                continue;
            };
            let display_name = m
                .get("display_name")
                .and_then(|x| x.as_str())
                .unwrap_or(slug)
                .to_owned();
            let context_window = m.get("context_window").and_then(|x| x.as_u64());
            models.push(AgentModelOption {
                id: slug.to_owned(),
                display_name,
                provider: Some("OpenAI Codex".into()),
                context_window,
                is_default: default_model.as_deref() == Some(slug),
            });
        }
    }

    if models.is_empty()
        && let Some(ref def) = default_model
    {
        models.push(AgentModelOption {
            id: def.clone(),
            display_name: def.clone(),
            provider: Some("OpenAI Codex".into()),
            context_window: Some(272_000),
            is_default: true,
        });
    }

    (default_model, models)
}

fn format_window_label(minutes: i64) -> String {
    if minutes >= 1440 && minutes % 1440 == 0 {
        format!("{}d", minutes / 1440)
    } else if minutes >= 60 && minutes % 60 == 0 {
        format!("{}h", minutes / 60)
    } else {
        format!("{minutes}m")
    }
}

fn read_tail_string(path: &Path, max_bytes: u64) -> Option<String> {
    let mut f = File::open(path).ok()?;
    let len = f.metadata().ok()?.len();
    let start = len.saturating_sub(max_bytes);
    f.seek(SeekFrom::Start(start)).ok()?;
    let mut buf = Vec::with_capacity((len - start) as usize);
    f.read_to_end(&mut buf).ok()?;
    Some(String::from_utf8_lossy(&buf).into_owned())
}

fn collect_recent_rollout_files(dir: &Path, out: &mut Vec<(i64, PathBuf)>) {
    let Ok(entries) = fs::read_dir(dir) else {
        return;
    };
    for e in entries.flatten() {
        let p = e.path();
        if p.is_dir() {
            collect_recent_rollout_files(&p, out);
        } else if p.extension().and_then(|x| x.to_str()) == Some("jsonl") {
            let mtime = e
                .metadata()
                .ok()
                .and_then(|m| m.modified().ok())
                .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
                .map(|d| d.as_millis() as i64)
                .unwrap_or(0);
            out.push((mtime, p));
        }
    }
}

fn load_quota() -> Option<AgentQuotaInfo> {
    let home = codex_home().ok()?;
    let sessions_dir = home.join("sessions");
    if !sessions_dir.is_dir() {
        return None;
    }
    let mut files = Vec::new();
    collect_recent_rollout_files(&sessions_dir, &mut files);
    files.sort_by_key(|a| std::cmp::Reverse(a.0));

    let mut fallback: Option<AgentQuotaInfo> = None;
    for (mtime, path) in files.into_iter().take(15) {
        let Some(tail) = read_tail_string(&path, 160 * 1024) else {
            continue;
        };
        for line in tail.lines().rev() {
            if !line.contains("\"rate_limits\"") {
                continue;
            }
            let Ok(v) = serde_json::from_str::<Value>(line) else {
                continue;
            };
            let Some(rl) = v.get("payload").and_then(|p| p.get("rate_limits")) else {
                continue;
            };

            let plan_type = rl
                .get("plan_type")
                .and_then(|x| x.as_str())
                .map(str::to_owned);
            let credits = rl.get("credits");
            let has_credits = credits
                .and_then(|c| c.get("has_credits"))
                .and_then(|x| x.as_bool())
                .unwrap_or(false);
            let unlimited = credits
                .and_then(|c| c.get("unlimited"))
                .and_then(|x| x.as_bool())
                .unwrap_or(false);
            let balance = credits
                .and_then(|c| c.get("balance"))
                .and_then(|x| {
                    x.as_f64()
                        .or_else(|| x.as_str().and_then(|s| s.parse::<f64>().ok()))
                })
                .filter(|b| has_credits || *b > 0.0)
                .map(|b| (b * 100.0).round() / 100.0);

            let primary = rl.get("primary").filter(|p| !p.is_null());
            let primary_used = primary
                .and_then(|p| p.get("used_percent"))
                .and_then(|x| x.as_f64());
            let primary_window = primary
                .and_then(|p| p.get("window_minutes"))
                .and_then(|x| x.as_i64())
                .map(format_window_label);
            let primary_reset = primary
                .and_then(|p| p.get("resets_at"))
                .and_then(|x| x.as_i64())
                .map(|s| s * 1000);

            let secondary = rl.get("secondary").filter(|p| !p.is_null());
            let secondary_used = secondary
                .and_then(|p| p.get("used_percent"))
                .and_then(|x| x.as_f64());
            let secondary_window = secondary
                .and_then(|p| p.get("window_minutes"))
                .and_then(|x| x.as_i64())
                .map(format_window_label);
            let secondary_reset = secondary
                .and_then(|p| p.get("resets_at"))
                .and_then(|x| x.as_i64())
                .map(|s| s * 1000);

            let ts_ms = v
                .get("timestamp")
                .and_then(|x| x.as_str())
                .and_then(|s| chrono::DateTime::parse_from_rfc3339(s).ok())
                .map(|dt| dt.timestamp_millis())
                .or(Some(mtime));

            let info = AgentQuotaInfo {
                plan_label: plan_type.map(|p| format!("Codex · {p}")),
                credits_remaining: balance,
                credits_used: None,
                credits_unit: if unlimited {
                    Some("unlimited".into())
                } else {
                    Some("credits".into())
                },
                primary_used_percent: primary_used,
                primary_window_label: primary_window,
                primary_resets_at_ms: primary_reset,
                secondary_used_percent: secondary_used,
                secondary_window_label: secondary_window,
                secondary_resets_at_ms: secondary_reset,
                note: if unlimited {
                    Some("Unlimited plan".into())
                } else {
                    None
                },
                updated_at_ms: ts_ms,
            };

            if primary_used.is_some() || balance.is_some() || unlimited {
                return Some(info);
            }
            if fallback.is_none() && info.plan_label.is_some() {
                fallback = Some(info);
            }
        }
    }
    fallback
}

fn read_rollout_context(
    rollout_path: Option<&str>,
    tokens_used_total: Option<i64>,
    model_window_hint: Option<u64>,
) -> Option<ContextUsageInfo> {
    type CacheVal = (u64, u128, Option<ContextUsageInfo>);
    static ROLLOUT_CACHE: OnceLock<StdMutex<HashMap<String, CacheVal>>> = OnceLock::new();

    if let Some(p) = rollout_path
        && !p.trim().is_empty()
    {
        let path_ref = Path::new(p);
        let file_sig = fs::metadata(path_ref).ok().map(|m| {
            let mt = m
                .modified()
                .ok()
                .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
                .map(|d| d.as_millis())
                .unwrap_or(0);
            (m.len(), mt)
        });
        let cache = ROLLOUT_CACHE.get_or_init(|| StdMutex::new(HashMap::new()));
        if let Some((len, mt)) = file_sig
            && let Ok(guard) = cache.lock()
            && let Some((clen, cmt, cached_ctx)) = guard.get(p)
            && *clen == len
            && *cmt == mt
        {
            if let Some(mut ctx) = cached_ctx.clone() {
                if ctx.max_tokens.is_none() {
                    ctx.max_tokens = model_window_hint;
                }
                if ctx.total_tokens.is_none() {
                    ctx.total_tokens = tokens_used_total.filter(|&t| t > 0).map(|t| t as u64);
                }
                return Some(ctx);
            }
            return tokens_used_total
                .filter(|&t| t > 0)
                .map(|t| ContextUsageInfo {
                    used_tokens: 0,
                    max_tokens: model_window_hint,
                    total_tokens: Some(t as u64),
                    cached_tokens: None,
                    output_tokens: None,
                    credits_used: None,
                });
        }

        let mut parsed_ctx: Option<ContextUsageInfo> = None;
        if let Some(tail) = read_tail_string(path_ref, 128 * 1024) {
            for line in tail.lines().rev() {
                if !line.contains("\"token_count\"") {
                    continue;
                }
                let Ok(v) = serde_json::from_str::<Value>(line) else {
                    continue;
                };
                let Some(info) = v.get("payload").and_then(|p| p.get("info")) else {
                    continue;
                };
                let last = info.get("last_token_usage");
                let total = info.get("total_token_usage");
                let used = last
                    .and_then(|u| u.get("total_tokens").or_else(|| u.get("input_tokens")))
                    .and_then(|x| x.as_u64())
                    .unwrap_or(0);
                let max_tokens = info
                    .get("model_context_window")
                    .and_then(|x| x.as_u64())
                    .or(model_window_hint);
                let total_tokens = total
                    .and_then(|u| u.get("total_tokens"))
                    .and_then(|x| x.as_u64())
                    .or_else(|| tokens_used_total.filter(|&t| t > 0).map(|t| t as u64));
                let cached_tokens = last
                    .and_then(|u| u.get("cached_input_tokens"))
                    .and_then(|x| x.as_u64());
                let output_tokens = last
                    .and_then(|u| u.get("output_tokens"))
                    .and_then(|x| x.as_u64());
                if used > 0 || total_tokens.is_some() {
                    parsed_ctx = Some(ContextUsageInfo {
                        used_tokens: used,
                        max_tokens,
                        total_tokens,
                        cached_tokens,
                        output_tokens,
                        credits_used: None,
                    });
                    break;
                }
            }
        }
        if let Some((len, mt)) = file_sig
            && let Ok(mut guard) = cache.lock()
        {
            if guard.len() > 512 {
                guard.clear();
            }
            guard.insert(p.to_owned(), (len, mt, parsed_ctx.clone()));
        }
        if parsed_ctx.is_some() {
            return parsed_ctx;
        }
    }

    tokens_used_total
        .filter(|&t| t > 0)
        .map(|t| ContextUsageInfo {
            used_tokens: 0,
            max_tokens: model_window_hint,
            total_tokens: Some(t as u64),
            cached_tokens: None,
            output_tokens: None,
            credits_used: None,
        })
}

pub fn detect() -> AgentRuntimeInfo {
    let bin = resolve_binary("codex");
    let version = bin.as_ref().and_then(|p| cached_binary_version(p, &[]));

    let has_state = codex_home()
        .map(|h| h.join("state_5.sqlite").exists() || h.join("session_index.jsonl").exists())
        .unwrap_or(false);
    let (default_model, available_models) = load_models();
    let quota = load_quota().or_else(|| {
        if bin.is_none() && has_state {
            Some(AgentQuotaInfo {
                plan_label: Some("Codex · Local".into()),
                note: Some("Read-only history (CLI not in PATH)".into()),
                ..AgentQuotaInfo::default()
            })
        } else {
            None
        }
    });

    AgentRuntimeInfo {
        agent: AgentKind::Codex,
        display_name: "Codex".into(),
        installed: bin.is_some() || has_state,
        controllable: bin.is_some(),
        version,
        detail: bin.map(|p| p.display().to_string()),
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

pub fn list_sessions(limit: usize, include_archived: bool) -> Result<Vec<AgentSession>> {
    let home = codex_home()?;
    let state_db = home.join("state_5.sqlite");
    if !state_db.exists() {
        return list_sessions_from_index(&home.join("session_index.jsonl"), limit);
    }

    let controllable = resolve_binary("codex").is_some();
    let (_, models) = load_models();
    let model_windows: std::collections::HashMap<String, u64> = models
        .into_iter()
        .filter_map(|m| m.context_window.map(|w| (m.id, w)))
        .collect();
    let conn = open_ro(&state_db)?;

    // Check which threads have an in-progress turn in thread_history_1.sqlite if present,
    // and read native queued counts from queue_1.sqlite (<0.1ms).
    let running_threads = load_running_thread_ids(&home.join("thread_history_1.sqlite"));
    let native_queue_counts = load_native_queue_counts(&home);

    let sql = if include_archived {
        "SELECT id, COALESCE(NULLIF(name,''), NULLIF(title,''), NULLIF(preview,''), first_user_message, id) AS display_title,
                COALESCE(NULLIF(preview,''), first_user_message, title, '') AS preview_text,
                cwd, COALESCE(updated_at_ms, updated_at * 1000) AS ts_ms, model, rollout_path, tokens_used, archived
         FROM threads
         WHERE source NOT LIKE '{\"subagent\":%'
         ORDER BY ts_ms DESC
         LIMIT ?1"
    } else {
        "SELECT id, COALESCE(NULLIF(name,''), NULLIF(title,''), NULLIF(preview,''), first_user_message, id) AS display_title,
                COALESCE(NULLIF(preview,''), first_user_message, title, '') AS preview_text,
                cwd, COALESCE(updated_at_ms, updated_at * 1000) AS ts_ms, model, rollout_path, tokens_used, archived
         FROM threads
         WHERE archived = 0 AND source NOT LIKE '{\"subagent\":%'
         ORDER BY ts_ms DESC
         LIMIT ?1"
    };

    let mut stmt = conn.prepare(sql)?;
    let now_ms = chrono::Utc::now().timestamp_millis();
    let rows = stmt.query_map([limit as i64], |row| {
        let id: String = row.get(0)?;
        let raw_title: String = row.get(1)?;
        let raw_preview: String = row.get(2)?;
        let cwd: String = row.get(3)?;
        let updated_at_ms: i64 = row.get(4)?;
        let model: Option<String> = row.get(5)?;
        let rollout_path: Option<String> = row.get(6)?;
        let tokens_used: Option<i64> = row.get(7)?;
        let archived: bool = row.get::<_, i64>(8).unwrap_or(0) != 0;
        let recently_active = running_threads.get(&id).is_some_and(|&turn_started_ms| {
            now_ms.saturating_sub(updated_at_ms.max(turn_started_ms)) < 600_000
        });
        let status = if recently_active {
            SessionStatus::Running
        } else {
            SessionStatus::Idle
        };
        let title = compact_title(&raw_title, 72);
        let display_title = if title.is_empty() {
            format!("Codex {}", &id[..id.len().min(8)])
        } else {
            title
        };
        let win_hint = model.as_deref().and_then(|m| model_windows.get(m).copied());
        let context_usage = read_rollout_context(rollout_path.as_deref(), tokens_used, win_hint);
        let queued_count = native_queue_counts.get(&id).copied().unwrap_or(0);

        Ok(AgentSession {
            id,
            agent: AgentKind::Codex,
            title: display_title,
            preview: compact_title(&raw_preview, 140),
            cwd,
            status,
            model,
            updated_at_ms,
            message_count: 0,
            controllable,
            control_hint: if controllable {
                None
            } else {
                Some("codex CLI not found in PATH".into())
            },
            context_usage,
            source: Some("codex".into()),
            queued_count,
            archived,
            live_focus: None,
        })
    })?;

    let mut out = Vec::new();
    for r in rows {
        out.push(r?);
    }
    // Enrich currently-running Codex threads with their live latest action (<1ms).
    let history_db = home.join("thread_history_1.sqlite");
    if out.iter().any(|s| s.status == SessionStatus::Running)
        && let Ok(hconn) = open_ro(&history_db)
    {
        for s in &mut out {
            if s.status == SessionStatus::Running {
                s.live_focus = fetch_latest_thread_action(&hconn, &s.id);
            }
        }
    }
    Ok(out)
}

/// Archive or restore a Codex thread directly in `~/.codex/state_5.sqlite`.
pub fn set_archived(session_id: &str, archived: bool) -> Result<bool> {
    let home = codex_home()?;
    let state_db = home.join("state_5.sqlite");
    if !state_db.exists() {
        return Ok(false);
    }
    let conn = Connection::open_with_flags(
        &state_db,
        OpenFlags::SQLITE_OPEN_READ_WRITE | OpenFlags::SQLITE_OPEN_NO_MUTEX,
    )
    .with_context(|| format!("failed to open Codex state DB {}", state_db.display()))?;
    let _ = conn.busy_timeout(std::time::Duration::from_millis(2000));
    let archived_int: i64 = if archived { 1 } else { 0 };
    let archived_at: Option<i64> = if archived {
        Some(chrono::Utc::now().timestamp())
    } else {
        None
    };
    let updated = conn.execute(
        "UPDATE threads SET archived = ?1, archived_at = ?2 WHERE id = ?3",
        rusqlite::params![archived_int, archived_at, session_id],
    )?;
    Ok(updated > 0)
}

fn load_running_thread_ids(history_db: &Path) -> std::collections::HashMap<String, i64> {
    let mut map = std::collections::HashMap::new();
    let Ok(conn) = open_ro(history_db) else {
        return map;
    };
    let cutoff_secs = chrono::Utc::now().timestamp().saturating_sub(1800);
    let Ok(mut stmt) = conn.prepare(
        "SELECT thread_id, MAX(COALESCE(started_at, 0)) FROM thread_turns
         WHERE status IN ('in_progress', 'running', 'inProgress')
           AND completed_at IS NULL
           AND COALESCE(started_at, 0) >= ?1
         GROUP BY thread_id",
    ) else {
        return map;
    };
    if let Ok(rows) = stmt.query_map([cutoff_secs], |row| {
        Ok((row.get::<_, String>(0)?, row.get::<_, i64>(1)?))
    }) {
        for (id, started_s) in rows.flatten() {
            map.insert(id, started_s.saturating_mul(1000));
        }
    }
    map
}

fn list_sessions_from_index(path: &Path, limit: usize) -> Result<Vec<AgentSession>> {
    if !path.exists() {
        return Ok(Vec::new());
    }
    let controllable = resolve_binary("codex").is_some();
    let content = std::fs::read_to_string(path)?;
    let mut sessions = Vec::new();
    for line in content.lines().rev() {
        if sessions.len() >= limit {
            break;
        }
        let Ok(v) = serde_json::from_str::<Value>(line) else {
            continue;
        };
        let Some(id) = v.get("id").and_then(|x| x.as_str()) else {
            continue;
        };
        let title = v
            .get("thread_name")
            .and_then(|x| x.as_str())
            .unwrap_or(id)
            .to_owned();
        let ts = v
            .get("updated_at")
            .and_then(|x| x.as_str())
            .and_then(|s| chrono::DateTime::parse_from_rfc3339(s).ok())
            .map(|dt| dt.timestamp_millis())
            .unwrap_or(0);
        sessions.push(AgentSession {
            id: id.to_owned(),
            agent: AgentKind::Codex,
            title: compact_title(&title, 72),
            preview: compact_title(&title, 140),
            cwd: String::new(),
            status: SessionStatus::Idle,
            model: None,
            updated_at_ms: ts,
            message_count: 0,
            controllable,
            control_hint: None,
            context_usage: None,
            source: Some("codex".into()),
            queued_count: 0,
            archived: false,
            live_focus: None,
        });
    }
    Ok(sessions)
}

pub fn change_signature(_session_id: &str) -> u64 {
    let Ok(home) = codex_home() else {
        return 0;
    };
    let mut sig = 0u64;
    for name in [
        "thread_history_1.sqlite",
        "thread_history_1.sqlite-wal",
        "state_5.sqlite-wal",
        "queue_1.sqlite",
        "queue_1.sqlite-wal",
    ] {
        if let Ok(meta) = fs::metadata(home.join(name)) {
            let mtime = meta
                .modified()
                .ok()
                .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
                .map(|d| d.as_millis() as u64)
                .unwrap_or(0);
            sig ^= (meta.len() << 16) ^ mtime;
        }
    }
    sig
}

#[derive(Clone, Debug)]
pub struct NativeCodexQueuedItem {
    pub id: String,
    pub prompt: String,
    pub created_at_ms: i64,
    pub data_url_images: Vec<String>,
}

impl NativeCodexQueuedItem {
    pub fn to_queued_prompt(&self, owned_by_external_writer: bool) -> QueuedPrompt {
        let display = if self.data_url_images.is_empty() {
            self.prompt.clone()
        } else if self.prompt.trim().is_empty() {
            format!("📎 {} image(s)", self.data_url_images.len())
        } else {
            format!(
                "{}  📎 {} image(s)",
                self.prompt,
                self.data_url_images.len()
            )
        };
        QueuedPrompt {
            id: self.id.clone(),
            prompt: display,
            model: None,
            created_at_ms: self.created_at_ms,
            attachments: Vec::new(),
            source: Some("codex".into()),
            removable: true,
            can_send_now: !owned_by_external_writer,
        }
    }
}

fn parse_codex_queue_payload(payload_json: &str) -> (String, Vec<String>) {
    let Ok(v) = serde_json::from_str::<Value>(payload_json) else {
        return (payload_json.trim().to_owned(), Vec::new());
    };
    let items = v
        .get("UserInput")
        .and_then(|u| u.get("content"))
        .or_else(|| v.get("content"))
        .or_else(|| v.get("input"))
        .and_then(|x| x.as_array());
    let mut texts = Vec::new();
    let mut images = Vec::new();
    if let Some(arr) = items {
        for item in arr {
            match item.get("type").and_then(|x| x.as_str()).unwrap_or("") {
                "text" => {
                    if let Some(t) = item.get("text").and_then(|x| x.as_str()) {
                        let trimmed = t.trim();
                        if !trimmed.is_empty() {
                            texts.push(trimmed.to_owned());
                        }
                    }
                }
                "image" | "localImage" | "local_image" => {
                    if let Some(u) = item
                        .get("image_url")
                        .or_else(|| item.get("url"))
                        .or_else(|| item.get("path"))
                        .and_then(|x| x.as_str())
                        .map(str::trim)
                        .filter(|s| !s.is_empty())
                    {
                        images.push(u.to_owned());
                    }
                }
                _ => {}
            }
        }
    }
    (texts.join("\n"), images)
}

fn load_native_queue_counts(home: &Path) -> HashMap<String, usize> {
    let mut map = HashMap::new();
    let queue_db = home.join("queue_1.sqlite");
    if !queue_db.is_file() {
        return map;
    }
    let Ok(conn) = open_ro(&queue_db) else {
        return map;
    };
    let Ok(mut stmt) =
        conn.prepare("SELECT thread_id, COUNT(*) FROM queued_items GROUP BY thread_id")
    else {
        return map;
    };
    if let Ok(rows) = stmt.query_map([], |row| {
        Ok((row.get::<_, String>(0)?, row.get::<_, i64>(1)?))
    }) {
        for (tid, count) in rows.flatten() {
            if count > 0 {
                map.insert(tid, count as usize);
            }
        }
    }
    map
}

/// Read native queued submissions for `session_id` directly from `~/.codex/queue_1.sqlite`.
pub fn read_native_queue(session_id: &str) -> Vec<NativeCodexQueuedItem> {
    let trimmed = session_id.trim();
    if trimmed.is_empty() || trimmed.starts_with("pending-") {
        return Vec::new();
    }
    let Ok(home) = codex_home() else {
        return Vec::new();
    };
    let queue_db = home.join("queue_1.sqlite");
    if !queue_db.is_file() {
        return Vec::new();
    }
    let Ok(conn) = open_ro(&queue_db) else {
        return Vec::new();
    };
    let Ok(mut stmt) = conn.prepare(
        "SELECT id, payload_json, created_at_ms
         FROM queued_items
         WHERE thread_id = ?1
         ORDER BY queue_order ASC, created_at_ms ASC",
    ) else {
        return Vec::new();
    };
    let Ok(rows) = stmt.query_map([trimmed], |row| {
        Ok((
            row.get::<_, String>(0)?,
            row.get::<_, String>(1)?,
            row.get::<_, i64>(2)?,
        ))
    }) else {
        return Vec::new();
    };
    let mut out = Vec::new();
    for (id, payload_json, created_at_ms) in rows.flatten() {
        let (prompt, data_url_images) = parse_codex_queue_payload(&payload_json);
        out.push(NativeCodexQueuedItem {
            id,
            prompt,
            created_at_ms,
            data_url_images,
        });
    }
    out
}

pub fn list_native_queue_prompts(session_id: &str) -> Vec<QueuedPrompt> {
    let external_owner = has_active_writer_lock(session_id);
    read_native_queue(session_id)
        .into_iter()
        .map(|item| item.to_queued_prompt(external_owner))
        .collect()
}

/// Decode any data-URL images stored in Codex's `queue_1.sqlite` back into temp files
/// when Redlander drains a queued submission directly via `codex exec resume`.
pub fn materialize_queued_images(session_id: &str, data_urls: &[String]) -> Vec<PathBuf> {
    if data_urls.is_empty() {
        return Vec::new();
    }
    let Ok(root) = crate::config::config_root() else {
        return Vec::new();
    };
    let dir = root.join("uploads").join(format!("codex-q-{session_id}"));
    let _ = fs::create_dir_all(&dir);
    let mut paths = Vec::new();
    for (idx, raw) in data_urls.iter().enumerate() {
        if let Some(rest) = raw.strip_prefix("data:")
            && let Some((meta, b64)) = rest.split_once(";base64,")
            && let Ok(bytes) = general_purpose::STANDARD.decode(b64.trim())
        {
            let ext = match meta.to_ascii_lowercase().as_str() {
                "image/jpeg" | "image/jpg" => "jpg",
                "image/webp" => "webp",
                "image/gif" => "gif",
                _ => "png",
            };
            let dest = dir.join(format!(
                "img-{}-{idx}.{ext}",
                chrono::Utc::now().timestamp_millis()
            ));
            if fs::write(&dest, bytes).is_ok() {
                paths.push(dest);
            }
        } else if Path::new(raw).is_file() {
            paths.push(PathBuf::from(raw));
        }
    }
    paths
}

/// Run one or more official `codex app-server --stdio` JSON-RPC calls (with `experimentalApi: true`).
/// Works seamlessly even while Codex Desktop holds a thread's exclusive writer lock (~125ms).
async fn call_app_server_batch(calls: Vec<(&str, Value)>) -> Result<Vec<Value>> {
    let bin = resolve_binary("codex").context("codex CLI not found in PATH")?;
    let mut cmd = tokio_command(&bin);
    cmd.env("PATH", augmented_path());
    crate::config::apply_proxy_env(&mut cmd);
    cmd.args(["app-server", "--stdio"])
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());

    let mut child = cmd
        .spawn()
        .context("failed to spawn 'codex app-server --stdio'")?;
    let mut stdin = child.stdin.take().context("missing app-server stdin")?;
    let stdout = child.stdout.take().context("missing app-server stdout")?;
    let stderr = child.stderr.take();

    let stderr_handle = tokio::spawn(async move {
        let mut buf = String::new();
        if let Some(err_stream) = stderr {
            let mut r = BufReader::new(err_stream).lines();
            while let Ok(Some(line)) = r.next_line().await {
                if buf.len() < 2048 {
                    buf.push_str(&line);
                    buf.push('\n');
                }
            }
        }
        buf
    });

    let mut lines = BufReader::new(stdout).lines();

    let fut = async {
        // 1. Handshake
        let init_req = json!({
            "jsonrpc": "2.0",
            "id": 1,
            "method": "initialize",
            "params": {
                "clientInfo": {
                    "name": "redlander",
                    "version": env!("CARGO_PKG_VERSION")
                },
                "capabilities": {
                    "experimentalApi": true
                }
            }
        });
        stdin
            .write_all(format!("{init_req}\n").as_bytes())
            .await
            .context("failed to write app-server initialize")?;
        stdin.flush().await?;

        let mut init_ok = false;
        while let Ok(Some(line)) = lines.next_line().await {
            if let Ok(v) = serde_json::from_str::<Value>(&line)
                && v.get("id").and_then(|x| x.as_i64()) == Some(1)
            {
                if let Some(err) = v.get("error") {
                    bail!("codex app-server initialize failed: {err}");
                }
                init_ok = true;
                break;
            }
        }
        if !init_ok {
            bail!("codex app-server closed before initialize response");
        }

        let notif = json!({
            "jsonrpc": "2.0",
            "method": "initialized",
            "params": {}
        });
        stdin.write_all(format!("{notif}\n").as_bytes()).await?;
        stdin.flush().await?;

        // 2. Execute requested RPC calls sequentially on the same server instance
        let mut results = Vec::with_capacity(calls.len());
        for (idx, (method, params)) in calls.into_iter().enumerate() {
            let req_id = (idx as i64) + 2;
            let req = json!({
                "jsonrpc": "2.0",
                "id": req_id,
                "method": method,
                "params": params
            });
            stdin.write_all(format!("{req}\n").as_bytes()).await?;
            stdin.flush().await?;

            let mut got = None;
            while let Ok(Some(line)) = lines.next_line().await {
                if let Ok(v) = serde_json::from_str::<Value>(&line)
                    && v.get("id").and_then(|x| x.as_i64()) == Some(req_id)
                {
                    if let Some(err) = v.get("error") {
                        let msg = err
                            .get("message")
                            .and_then(|x| x.as_str())
                            .map(str::to_owned)
                            .unwrap_or_else(|| err.to_string());
                        bail!("codex {method} failed: {msg}");
                    }
                    got = Some(v.get("result").cloned().unwrap_or(Value::Null));
                    break;
                }
            }
            let res = got.with_context(|| format!("codex app-server closed during {method}"))?;
            results.push(res);
        }

        drop(stdin);
        Ok::<Vec<Value>, anyhow::Error>(results)
    };

    let outcome = tokio::time::timeout(Duration::from_secs(12), fut).await;
    let _ = child.kill().await;
    let _ = child.wait().await;
    let stderr_text = stderr_handle.await.unwrap_or_default();

    match outcome {
        Ok(Ok(vals)) => Ok(vals),
        Ok(Err(err)) => {
            if stderr_text.trim().is_empty() {
                Err(err)
            } else {
                Err(err.context(truncate_str(stderr_text.trim(), 400)))
            }
        }
        Err(_) => bail!("codex app-server queue call timed out"),
    }
}

/// Add a submission directly into Codex's native `queue_1.sqlite` via `thread/queue/add`
/// (supporting both text and `localImage` attachments, even while Codex Desktop holds the lock).
/// Falls back to `codex queue --thread=<id> --message=<prompt>` for text-only if needed.
pub async fn enqueue_native(
    session_id: &str,
    prompt: &str,
    image_paths: &[PathBuf],
) -> Result<Option<String>> {
    let mut input = Vec::new();
    let trimmed = prompt.trim();
    if !trimmed.is_empty() {
        input.push(json!({
            "type": "text",
            "text": trimmed,
            "text_elements": []
        }));
    }
    for path in image_paths {
        input.push(json!({
            "type": "localImage",
            "path": path.display().to_string()
        }));
    }
    anyhow::ensure!(
        !input.is_empty(),
        "cannot enqueue empty message into Codex native queue"
    );

    let params = json!({
        "threadId": session_id,
        "clientUserMessageId": uuid::Uuid::new_v4().to_string(),
        "input": input
    });

    match call_app_server_batch(vec![("thread/queue/add", params)]).await {
        Ok(mut res) => {
            let id = res.pop().and_then(|v| {
                v.get("queuedSubmission")
                    .and_then(|s| s.get("id"))
                    .and_then(|x| x.as_str())
                    .map(str::to_owned)
            });
            Ok(id)
        }
        Err(rpc_err) => {
            if image_paths.is_empty() && !trimmed.is_empty() {
                enqueue_message_cli(session_id, trimmed)
                    .await
                    .map_err(|cli_err| {
                        anyhow::anyhow!("{rpc_err} (codex queue fallback: {cli_err})")
                    })
            } else {
                Err(rpc_err)
            }
        }
    }
}

/// Delete a single queued submission from Codex's native `queue_1.sqlite` via `thread/queue/delete`.
/// Returns `true` if the row was actually deleted (atomic single-winner check).
pub async fn delete_native_queue_item(session_id: &str, queue_id: &str) -> Result<bool> {
    let params = json!({
        "threadId": session_id,
        "queuedSubmissionId": queue_id
    });
    let mut res = call_app_server_batch(vec![("thread/queue/delete", params)]).await?;
    let deleted = res
        .pop()
        .and_then(|v| v.get("deleted").and_then(|x| x.as_bool()))
        .unwrap_or(false);
    Ok(deleted)
}

/// Clear all native queued submissions for `session_id` via a single `codex app-server --stdio` batch.
pub async fn clear_native_queue(session_id: &str) -> Result<usize> {
    let items = read_native_queue(session_id);
    if items.is_empty() {
        return Ok(0);
    }
    let calls: Vec<(&str, Value)> = items
        .iter()
        .map(|it| {
            (
                "thread/queue/delete",
                json!({
                    "threadId": session_id,
                    "queuedSubmissionId": it.id
                }),
            )
        })
        .collect();
    let results = call_app_server_batch(calls).await?;
    let count = results
        .iter()
        .filter(|v| v.get("deleted").and_then(|x| x.as_bool()).unwrap_or(false))
        .count();
    Ok(count)
}

fn is_lock_file_held(path: &Path) -> bool {
    let Ok(file) = File::open(path) else {
        return false;
    };
    match file.try_lock_shared() {
        Ok(()) => {
            let _ = file.unlock();
            false
        }
        Err(std::fs::TryLockError::WouldBlock) => true,
        Err(_) => false,
    }
}

/// Returns `true` when another live Codex process (such as Codex Desktop `app-server` or an
/// active TUI session) currently holds the exclusive writer lock for `session_id`.
pub fn has_active_writer_lock(session_id: &str) -> bool {
    let trimmed = session_id.trim();
    if trimmed.is_empty() || trimmed.starts_with("pending-") {
        return false;
    }
    let Ok(home) = codex_home() else {
        return false;
    };
    let lock_path = home
        .join("thread-writer-locks")
        .join(format!("{trimmed}.lock"));
    is_lock_file_held(&lock_path)
}

/// Deliver a text-only message via `codex queue --thread=<id> --message=<prompt>` CLI fallback.
pub async fn enqueue_message_cli(session_id: &str, prompt: &str) -> Result<Option<String>> {
    let bin = resolve_binary("codex").context("codex CLI not found in PATH")?;
    let mut cmd = tokio_command(&bin);
    cmd.env("PATH", augmented_path());
    crate::config::apply_proxy_env(&mut cmd);
    cmd.stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .arg("queue")
        .arg(format!("--thread={session_id}"))
        .arg(format!("--message={prompt}"));

    let out = cmd
        .output()
        .await
        .context("failed to spawn 'codex queue'")?;
    let stdout = String::from_utf8_lossy(&out.stdout);
    if !out.status.success() {
        let stderr = String::from_utf8_lossy(&out.stderr);
        let detail = if !stderr.trim().is_empty() {
            stderr.trim().to_owned()
        } else if !stdout.trim().is_empty() {
            stdout.trim().to_owned()
        } else {
            format!("codex queue exited with status {}", out.status)
        };
        bail!("{}", truncate_str(&detail, 800));
    }
    // Parse: "Queued message <uuid> for thread <thread_id>."
    let parsed_id = stdout
        .trim()
        .strip_prefix("Queued message ")
        .and_then(|rest| rest.split_whitespace().next())
        .map(str::to_owned);
    Ok(parsed_id)
}

/// Deliver a message to a Codex session owned by a live writer (e.g. Codex Desktop `app-server`).
pub async fn enqueue_message(session_id: &str, prompt: &str) -> Result<()> {
    let _ = enqueue_native(session_id, prompt, &[]).await?;
    Ok(())
}

fn get_session_meta(home: &Path, session_id: &str) -> Option<AgentSession> {
    let state_db = home.join("state_5.sqlite");
    if !state_db.exists() {
        return list_sessions_from_index(&home.join("session_index.jsonl"), 200)
            .ok()?
            .into_iter()
            .find(|s| s.id == session_id);
    }

    let conn = open_ro(&state_db).ok()?;
    let controllable = resolve_binary("codex").is_some();
    let (_, models) = load_models();
    let model_windows: HashMap<String, u64> = models
        .into_iter()
        .filter_map(|m| m.context_window.map(|w| (m.id, w)))
        .collect();
    let running_threads = load_running_thread_ids(&home.join("thread_history_1.sqlite"));
    let now_ms = chrono::Utc::now().timestamp_millis();

    let sql = "SELECT id, COALESCE(NULLIF(name,''), NULLIF(title,''), NULLIF(preview,''), first_user_message, id) AS display_title,
                      COALESCE(NULLIF(preview,''), first_user_message, title, '') AS preview_text,
                      cwd, COALESCE(updated_at_ms, updated_at * 1000) AS ts_ms, model, rollout_path, tokens_used, archived
               FROM threads
               WHERE id = ?1
               LIMIT 1";
    let mut stmt = conn.prepare(sql).ok()?;
    stmt.query_row([session_id], |row| {
        let id: String = row.get(0)?;
        let raw_title: String = row.get(1)?;
        let raw_preview: String = row.get(2)?;
        let cwd: String = row.get(3)?;
        let updated_at_ms: i64 = row.get(4)?;
        let model: Option<String> = row.get(5)?;
        let rollout_path: Option<String> = row.get(6)?;
        let tokens_used: Option<i64> = row.get(7)?;
        let archived: bool = row.get::<_, i64>(8).unwrap_or(0) != 0;
        let recently_active = running_threads.get(&id).is_some_and(|&turn_started_ms| {
            now_ms.saturating_sub(updated_at_ms.max(turn_started_ms)) < 600_000
        });
        let status = if recently_active {
            SessionStatus::Running
        } else {
            SessionStatus::Idle
        };
        let title = compact_title(&raw_title, 72);
        let display_title = if title.is_empty() {
            format!("Codex {}", &id[..id.len().min(8)])
        } else {
            title
        };
        let win_hint = model.as_deref().and_then(|m| model_windows.get(m).copied());
        let context_usage = read_rollout_context(rollout_path.as_deref(), tokens_used, win_hint);

        Ok(AgentSession {
            id,
            agent: AgentKind::Codex,
            title: display_title,
            preview: compact_title(&raw_preview, 140),
            cwd,
            status,
            model,
            updated_at_ms,
            message_count: 0,
            controllable,
            control_hint: if controllable {
                None
            } else {
                Some("codex CLI not found in PATH".into())
            },
            context_usage,
            source: Some("codex".into()),
            queued_count: 0,
            archived,
            live_focus: None,
        })
    })
    .ok()
}

pub fn get_session(session_id: &str, limit: usize) -> Result<SessionDetail> {
    let home = codex_home()?;
    let mut session = get_session_meta(&home, session_id).unwrap_or(AgentSession {
        id: session_id.to_owned(),
        agent: AgentKind::Codex,
        title: session_id.to_owned(),
        preview: String::new(),
        cwd: String::new(),
        status: SessionStatus::Idle,
        model: None,
        updated_at_ms: 0,
        message_count: 0,
        controllable: resolve_binary("codex").is_some(),
        control_hint: None,
        context_usage: None,
        source: Some("codex".into()),
        queued_count: 0,
        archived: false,
        live_focus: None,
    });

    let history_db = home.join("thread_history_1.sqlite");
    let mut entries = Vec::new();
    let mut has_more = false;
    if history_db.exists()
        && let Ok(conn) = open_ro(&history_db)
    {
        // Over-fetch displayable item types so empty reasoning items never shrink the page
        // below `limit` and falsely hide the "Load Earlier Messages" control.
        let raw_cap = limit.saturating_mul(2).saturating_add(50);
        let mut stmt = conn.prepare(
            "SELECT item_id, item_type, item_json, created_at_ms
             FROM (
                 SELECT item_id, item_type, item_json, created_at_ms, rollout_ordinal
                 FROM thread_items
                 WHERE thread_id = ?1
                   AND (
                       item_type = ''
                       OR item_type IN (
                           'userMessage', 'user_message',
                           'agentMessage', 'agent_message',
                           'reasoning',
                           'commandExecution', 'command_execution',
                           'fileChange', 'file_change',
                           'mcpToolCall', 'mcp_tool_call',
                           'webSearch', 'web_search',
                           'collabAgentToolCall',
                           'subAgentActivity', 'sub_agent_activity',
                           'imageGeneration', 'image_generation',
                           'imageView', 'image_view',
                           'plan',
                           'contextCompaction', 'context_compaction',
                           'sleep'
                       )
                   )
                 ORDER BY rollout_ordinal DESC
                 LIMIT ?2
             )
             ORDER BY rollout_ordinal ASC",
        )?;
        let rows = stmt.query_map(rusqlite::params![session_id, raw_cap as i64], |row| {
            Ok((
                row.get::<_, String>(0)?,
                row.get::<_, String>(1)?,
                row.get::<_, String>(2)?,
                row.get::<_, i64>(3)?,
            ))
        })?;

        let mut raw_count = 0usize;
        for row in rows {
            raw_count += 1;
            let (item_id, item_type, item_json, created_at_ms) = row?;
            if let Some(entry) =
                parse_codex_item(session_id, &item_id, &item_type, &item_json, created_at_ms)
            {
                entries.push(entry);
            }
        }
        // Enrich recent Subagent entries with the subagent's latest live action from thread_items.
        let mut subagent_preview_cache: HashMap<String, Option<String>> = HashMap::new();
        for entry in entries.iter_mut().rev().take(20) {
            if entry.tool_name.as_deref() == Some("Subagent")
                && let Some(ref child_tid) = entry.tool_args
                && !child_tid.trim().is_empty()
                && !child_tid.starts_with('{')
            {
                let latest = subagent_preview_cache
                    .entry(child_tid.clone())
                    .or_insert_with(|| fetch_latest_thread_action(&conn, child_tid))
                    .clone();
                if let Some(action) = latest
                    && !entry.text.contains("→")
                {
                    entry.text = format!("{} → {}", entry.text, action);
                }
            }
        }
        if entries.len() > limit {
            has_more = true;
            let start = entries.len() - limit;
            entries = entries.split_off(start);
        } else if raw_count >= raw_cap {
            has_more = true;
        }
    }

    // If the latest entry carries an unanswered question or plan review while idle, mark pending.
    let mut pending_interaction = None;
    if session.status != SessionStatus::Running
        && let Some(last) = entries.last_mut()
        && let Some(ref mut inter) = last.interaction
    {
        inter.pending = true;
        pending_interaction = Some(inter.clone());
        session.status = SessionStatus::WaitingInput;
    }

    let native_queued = list_native_queue_prompts(session_id);
    session.queued_count = native_queued.len();
    session.message_count = entries.len();
    let live_focus = if session.status == SessionStatus::Running {
        entries
            .iter()
            .rev()
            .find(|e| {
                matches!(
                    e.kind,
                    EntryKind::ToolCall | EntryKind::FileChange | EntryKind::Thinking
                )
            })
            .map(|e| match e.tool_name.as_deref() {
                Some(t) if !t.is_empty() => format!("{t}: {}", compact_title(&e.text, 64)),
                _ => compact_title(&e.text, 72),
            })
    } else {
        None
    };
    session.live_focus = live_focus.clone();
    Ok(SessionDetail {
        session,
        entries,
        queued_prompts: native_queued,
        subscribed: false,
        has_more,
        pending_interaction,
        live_focus,
        task_steps: Vec::new(),
    })
}

fn fetch_latest_thread_action(conn: &Connection, thread_id: &str) -> Option<String> {
    let mut stmt = conn
        .prepare(
            "SELECT item_id, item_type, item_json, created_at_ms
             FROM thread_items
             WHERE thread_id = ?1
               AND item_type IN (
                   'mcpToolCall', 'mcp_tool_call',
                   'commandExecution', 'command_execution',
                   'fileChange', 'file_change',
                   'webSearch', 'web_search',
                   'imageGeneration', 'image_generation',
                   'imageView', 'image_view',
                   'agentMessage', 'agent_message',
                   'reasoning'
               )
             ORDER BY rollout_ordinal DESC
             LIMIT 6",
        )
        .ok()?;
    let rows = stmt
        .query_map([thread_id], |row| {
            Ok((
                row.get::<_, String>(0)?,
                row.get::<_, String>(1)?,
                row.get::<_, String>(2)?,
                row.get::<_, i64>(3)?,
            ))
        })
        .ok()?;
    for (iid, itype, ijson, ts) in rows.flatten() {
        if let Some(entry) = parse_codex_item(thread_id, &iid, &itype, &ijson, ts) {
            let label = match entry.tool_name.as_deref() {
                Some(t) if !t.is_empty() => format!("{t}: {}", compact_title(&entry.text, 64)),
                _ => compact_title(&entry.text, 72),
            };
            if !label.trim().is_empty() {
                return Some(label);
            }
        }
    }
    None
}

fn summarize_mcp_args(val: &Value) -> String {
    if let Some(map) = val.as_object() {
        let mut parts = Vec::new();
        for (k, v) in map.iter().take(3) {
            let rendered = match v {
                Value::String(s) => compact_title(s, 36),
                Value::Number(n) => n.to_string(),
                Value::Bool(b) => b.to_string(),
                _ => continue,
            };
            if !rendered.is_empty() {
                parts.push(format!("{k}={rendered}"));
            }
        }
        return parts.join(", ");
    }
    if let Some(s) = val.as_str() {
        return compact_title(s, 80);
    }
    String::new()
}

fn extract_mcp_output_text(val: &Value) -> String {
    if let Some(arr) = val.get("content").and_then(|c| c.as_array()) {
        let texts: Vec<&str> = arr
            .iter()
            .filter_map(|item| item.get("text").and_then(|t| t.as_str()))
            .collect();
        if !texts.is_empty() {
            return truncate_str(&texts.join("\n"), 2500);
        }
    }
    truncate_str(&val.to_string(), 2500)
}

fn host_path_to_file_uri(path: &str) -> String {
    let trimmed = path.trim();
    if trimmed.starts_with("file://")
        || trimmed.starts_with("http://")
        || trimmed.starts_with("https://")
    {
        return trimmed.to_owned();
    }
    let norm = trimmed.replace('\\', "/");
    if norm.starts_with('/') {
        format!("file://{norm}")
    } else {
        format!("file:///{norm}")
    }
}

fn parse_codex_item(
    session_id: &str,
    item_id: &str,
    item_type: &str,
    item_json: &str,
    created_at_ms: i64,
) -> Option<TranscriptEntry> {
    let v: Value = serde_json::from_str(item_json).ok()?;
    let ty = if item_type.is_empty() {
        v.get("type").and_then(|x| x.as_str()).unwrap_or("")
    } else {
        item_type
    };

    match ty {
        "userMessage" | "user_message" => {
            let mut parts = Vec::new();
            if let Some(arr) = v.get("content").and_then(|x| x.as_array()) {
                for item in arr {
                    if let Some(t) = item.get("text").and_then(|x| x.as_str()) {
                        parts.push(t.to_owned());
                    } else if let Some(path) = item.get("path").and_then(|x| x.as_str()) {
                        let norm = path.replace('\\', "/");
                        let uri = if norm.starts_with('/') {
                            format!("file://{norm}")
                        } else {
                            format!("file:///{norm}")
                        };
                        let name = norm.rsplit('/').next().unwrap_or("image");
                        parts.push(format!("![{name}]({uri})"));
                    } else if let Some(url) = item
                        .get("url")
                        .or_else(|| item.get("image_url"))
                        .and_then(|x| x.as_str())
                        && (url.starts_with("http://")
                            || url.starts_with("https://")
                            || url.starts_with("file://"))
                    {
                        parts.push(format!("![image]({url})"));
                    }
                }
            } else if let Some(t) = v.get("text").and_then(|x| x.as_str()) {
                parts.push(t.to_owned());
            }
            let text = parts.join("\n").trim().to_owned();
            if text.is_empty() {
                return None;
            }
            Some(TranscriptEntry {
                id: item_id.to_owned(),
                kind: EntryKind::User,
                text,
                tool_name: None,
                tool_args: None,
                tool_output: None,
                status: None,
                timestamp_ms: Some(created_at_ms),
                model: None,
                interaction: None,
            })
        }
        "agentMessage" | "agent_message" => {
            let text = v
                .get("text")
                .and_then(|x| x.as_str())
                .unwrap_or("")
                .trim()
                .to_owned();
            if text.is_empty() {
                return None;
            }
            let interaction = parse_codex_questions(&v);
            Some(TranscriptEntry {
                id: item_id.to_owned(),
                kind: EntryKind::Assistant,
                text,
                tool_name: None,
                tool_args: None,
                tool_output: None,
                status: v.get("phase").and_then(|x| x.as_str()).map(str::to_owned),
                timestamp_ms: Some(created_at_ms),
                model: None,
                interaction,
            })
        }
        "plan" => {
            let text = v
                .get("text")
                .and_then(|x| x.as_str())
                .unwrap_or("")
                .trim()
                .to_owned();
            if text.is_empty() {
                return None;
            }
            let interaction = Some(AgentInteraction {
                kind: "plan_review".into(),
                title: "Implementation Plan".into(),
                summary: Some(compact_title(&text, 180)),
                artifact_path: None,
                command_detail: None,
                questions: Vec::new(),
                actions: vec![
                    InteractionOption {
                        label: "Proceed with Plan".into(),
                        value: Some("按此方案继续执行".into()),
                        recommended: true,
                    },
                    InteractionOption {
                        label: "Ask for Changes".into(),
                        value: Some(String::new()),
                        recommended: false,
                    },
                ],
                requires_desktop: false,
                pending: false,
            });
            Some(TranscriptEntry {
                id: item_id.to_owned(),
                kind: EntryKind::Assistant,
                text,
                tool_name: Some("Plan".into()),
                tool_args: None,
                tool_output: None,
                status: Some("plan".into()),
                timestamp_ms: Some(created_at_ms),
                model: None,
                interaction,
            })
        }
        "reasoning" => {
            let mut parts = Vec::new();
            for field in ["summary", "content"] {
                if let Some(arr) = v.get(field).and_then(|x| x.as_array()) {
                    for s in arr {
                        if let Some(t) = s.as_str() {
                            parts.push(t.to_owned());
                        } else if let Some(t) = s.get("text").and_then(|x| x.as_str()) {
                            parts.push(t.to_owned());
                        }
                    }
                }
            }
            if let Some(t) = v.get("text").and_then(|x| x.as_str()) {
                parts.push(t.to_owned());
            }
            let text = parts.join("\n").trim().to_owned();
            if text.is_empty() {
                return None;
            }
            Some(TranscriptEntry {
                id: item_id.to_owned(),
                kind: EntryKind::Thinking,
                text: truncate_str(&text, 2000),
                tool_name: None,
                tool_args: None,
                tool_output: None,
                status: None,
                timestamp_ms: Some(created_at_ms),
                model: None,
                interaction: None,
            })
        }
        "commandExecution" | "command_execution" => {
            let cmd = v
                .get("command")
                .and_then(|x| x.as_str())
                .unwrap_or("")
                .to_owned();
            let output = v
                .get("aggregatedOutput")
                .or_else(|| v.get("aggregated_output"))
                .or_else(|| v.get("output"))
                .and_then(|x| x.as_str())
                .map(|s| truncate_str(s, 3000));
            let status = v.get("status").and_then(|x| x.as_str()).map(str::to_owned);
            Some(TranscriptEntry {
                id: item_id.to_owned(),
                kind: EntryKind::ToolCall,
                text: compact_title(&cmd, 120),
                tool_name: Some("Shell".into()),
                tool_args: Some(cmd),
                tool_output: output,
                status,
                timestamp_ms: Some(created_at_ms),
                model: None,
                interaction: None,
            })
        }
        "fileChange" | "file_change" => {
            let mut summary = Vec::new();
            let mut diffs = Vec::new();
            let mut first_path: Option<String> = None;
            if let Some(changes) = v.get("changes").and_then(|x| x.as_array()) {
                for ch in changes {
                    let path = ch.get("path").and_then(|x| x.as_str()).unwrap_or("file");
                    if first_path.is_none() && path != "file" {
                        first_path = Some(path.to_owned());
                    }
                    let kind = ch
                        .get("kind")
                        .and_then(|k| k.get("type").or(Some(k)))
                        .and_then(|x| x.as_str())
                        .unwrap_or("edit");
                    let mut added = 0usize;
                    let mut removed = 0usize;
                    if let Some(diff) = ch.get("diff").and_then(|x| x.as_str()) {
                        for l in diff.lines() {
                            if l.starts_with('+') && !l.starts_with("+++") {
                                added += 1;
                            } else if l.starts_with('-') && !l.starts_with("---") {
                                removed += 1;
                            }
                        }
                        diffs.push(format!("--- {path}\n{}", truncate_str(diff, 1500)));
                    }
                    let stat = if added > 0 || removed > 0 {
                        format!(" (+{added} -{removed})")
                    } else {
                        String::new()
                    };
                    summary.push(format!("[{kind}] {path}{stat}"));
                }
            }
            Some(TranscriptEntry {
                id: item_id.to_owned(),
                kind: EntryKind::FileChange,
                text: if summary.is_empty() {
                    "File changes".into()
                } else {
                    summary.join("\n")
                },
                tool_name: Some("FileChange".into()),
                tool_args: first_path,
                tool_output: if diffs.is_empty() {
                    None
                } else {
                    Some(truncate_str(&diffs.join("\n\n"), 4000))
                },
                status: v.get("status").and_then(|x| x.as_str()).map(str::to_owned),
                timestamp_ms: Some(created_at_ms),
                model: None,
                interaction: None,
            })
        }
        "mcpToolCall" | "mcp_tool_call" => {
            let server = v
                .get("server")
                .and_then(|x| x.as_str())
                .map(str::trim)
                .filter(|s| !s.is_empty());
            let tool = v
                .get("tool")
                .or_else(|| v.get("name"))
                .and_then(|x| x.as_str())
                .unwrap_or("mcp")
                .to_owned();
            let tool_name = match server {
                Some(srv) => format!("MCP · {srv}"),
                None => format!("MCP · {tool}"),
            };
            let arg_summary = v
                .get("arguments")
                .or_else(|| v.get("query"))
                .map(summarize_mcp_args)
                .unwrap_or_default();
            let text = if arg_summary.is_empty() {
                tool.clone()
            } else {
                format!("{tool} ({arg_summary})")
            };
            let args = v
                .get("arguments")
                .or_else(|| v.get("query"))
                .map(|x| truncate_str(&x.to_string(), 1500));
            let output = v
                .get("result")
                .or_else(|| v.get("output"))
                .map(extract_mcp_output_text);
            Some(TranscriptEntry {
                id: item_id.to_owned(),
                kind: EntryKind::ToolCall,
                text,
                tool_name: Some(tool_name),
                tool_args: args,
                tool_output: output,
                status: v.get("status").and_then(|x| x.as_str()).map(str::to_owned),
                timestamp_ms: Some(created_at_ms),
                model: None,
                interaction: None,
            })
        }
        "webSearch" | "web_search" => {
            let query = v
                .get("query")
                .or_else(|| v.get("arguments"))
                .map(summarize_mcp_args)
                .filter(|s| !s.is_empty())
                .unwrap_or_else(|| "Web Search".into());
            let args = v
                .get("arguments")
                .or_else(|| v.get("query"))
                .map(|x| truncate_str(&x.to_string(), 1500));
            let output = v
                .get("result")
                .or_else(|| v.get("output"))
                .map(|x| truncate_str(&x.to_string(), 2500));
            Some(TranscriptEntry {
                id: item_id.to_owned(),
                kind: EntryKind::ToolCall,
                text: query,
                tool_name: Some("WebSearch".into()),
                tool_args: args,
                tool_output: output,
                status: v.get("status").and_then(|x| x.as_str()).map(str::to_owned),
                timestamp_ms: Some(created_at_ms),
                model: None,
                interaction: None,
            })
        }
        "collabAgentToolCall" => {
            let tool = v
                .get("tool")
                .or_else(|| v.get("name"))
                .and_then(|x| x.as_str())
                .unwrap_or("collab")
                .to_owned();
            let prompt_preview = v
                .get("prompt")
                .and_then(|x| x.as_str())
                .map(|s| compact_title(s, 100))
                .filter(|s| !s.is_empty());
            let text = match prompt_preview {
                Some(p) => format!("{tool} · {p}"),
                None => format!("{tool} · coordinating subagents"),
            };
            Some(TranscriptEntry {
                id: item_id.to_owned(),
                kind: EntryKind::ToolCall,
                text,
                tool_name: Some("Subagent".into()),
                tool_args: v.get("prompt").and_then(|x| x.as_str()).map(str::to_owned),
                tool_output: v
                    .get("result")
                    .or_else(|| v.get("output"))
                    .map(|x| truncate_str(&x.to_string(), 1500)),
                status: v.get("status").and_then(|x| x.as_str()).map(str::to_owned),
                timestamp_ms: Some(created_at_ms),
                model: None,
                interaction: None,
            })
        }
        "subAgentActivity" | "sub_agent_activity" => {
            let kind_str = v.get("kind").and_then(|x| x.as_str()).unwrap_or("active");
            let raw_path = v
                .get("agentPath")
                .or_else(|| v.get("agent_path"))
                .and_then(|x| x.as_str())
                .unwrap_or("subagent");
            let short_agent = raw_path
                .trim_start_matches("/root/")
                .trim_start_matches('/');
            let display_agent = if short_agent.is_empty() {
                raw_path
            } else {
                short_agent
            };
            let child_tid = v
                .get("agentThreadId")
                .or_else(|| v.get("agent_thread_id"))
                .and_then(|x| x.as_str())
                .map(str::to_owned);
            Some(TranscriptEntry {
                id: item_id.to_owned(),
                kind: EntryKind::ToolCall,
                text: format!("{display_agent} · {kind_str}"),
                tool_name: Some("Subagent".into()),
                tool_args: child_tid,
                tool_output: None,
                status: Some(kind_str.to_owned()),
                timestamp_ms: Some(created_at_ms),
                model: v.get("model").and_then(|x| x.as_str()).map(str::to_owned),
                interaction: None,
            })
        }
        "imageGeneration" | "image_generation" => {
            let saved_path = v
                .get("savedPath")
                .or_else(|| v.get("saved_path"))
                .or_else(|| v.get("path"))
                .and_then(|x| x.as_str())
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(str::to_owned)
                .or_else(|| {
                    let home = codex_home().ok()?;
                    let candidate = home
                        .join("generated_images")
                        .join(session_id)
                        .join(format!("{item_id}.png"));
                    candidate.is_file().then(|| candidate.display().to_string())
                })?;
            let uri = host_path_to_file_uri(&saved_path);
            let name = saved_path
                .replace('\\', "/")
                .rsplit('/')
                .next()
                .unwrap_or("generated.png")
                .to_owned();
            let prompt_note = v
                .get("revisedPrompt")
                .or_else(|| v.get("revised_prompt"))
                .or_else(|| v.get("prompt"))
                .and_then(|x| x.as_str())
                .map(|s| compact_title(s, 140))
                .filter(|s| !s.is_empty());
            let text = match prompt_note {
                Some(note) => format!("![{name}]({uri})\n\n> {note}"),
                None => format!("![{name}]({uri})"),
            };
            Some(TranscriptEntry {
                id: item_id.to_owned(),
                kind: EntryKind::Assistant,
                text,
                tool_name: Some("ImageGen".into()),
                tool_args: None,
                tool_output: None,
                status: v.get("status").and_then(|x| x.as_str()).map(str::to_owned),
                timestamp_ms: Some(created_at_ms),
                model: Some("imagegen".into()),
                interaction: None,
            })
        }
        "imageView" | "image_view" => {
            let path = v
                .get("path")
                .or_else(|| v.get("image_path"))
                .or_else(|| v.get("file_path"))
                .and_then(|x| x.as_str())
                .map(str::trim)
                .filter(|s| !s.is_empty())?;
            let uri = host_path_to_file_uri(path);
            let name = path
                .replace('\\', "/")
                .rsplit('/')
                .next()
                .unwrap_or("image")
                .to_owned();
            Some(TranscriptEntry {
                id: item_id.to_owned(),
                kind: EntryKind::ToolCall,
                text: format!("![{name}]({uri})"),
                tool_name: Some("ImageView".into()),
                tool_args: Some(path.to_owned()),
                tool_output: None,
                status: Some("viewed".into()),
                timestamp_ms: Some(created_at_ms),
                model: None,
                interaction: None,
            })
        }
        "contextCompaction" | "context_compaction" => Some(TranscriptEntry {
            id: item_id.to_owned(),
            kind: EntryKind::System,
            text: "Context compacted".into(),
            tool_name: None,
            tool_args: None,
            tool_output: None,
            status: Some("completed".into()),
            timestamp_ms: Some(created_at_ms),
            model: None,
            interaction: None,
        }),
        "sleep" => {
            let reason = v
                .get("reason")
                .or_else(|| v.get("message"))
                .and_then(|x| x.as_str())
                .map(|s| compact_title(s, 80))
                .filter(|s| !s.is_empty())
                .unwrap_or_else(|| "Waiting for background task".into());
            Some(TranscriptEntry {
                id: item_id.to_owned(),
                kind: EntryKind::ToolCall,
                text: reason,
                tool_name: Some("Wait".into()),
                tool_args: None,
                tool_output: None,
                status: v.get("status").and_then(|x| x.as_str()).map(str::to_owned),
                timestamp_ms: Some(created_at_ms),
                model: None,
                interaction: None,
            })
        }
        _ => None,
    }
}

fn parse_codex_questions(v: &Value) -> Option<AgentInteraction> {
    let arr = v.get("questions").and_then(|x| x.as_array())?;
    if arr.is_empty() {
        return None;
    }
    let mut questions = Vec::new();
    for item in arr {
        let q_text = item
            .get("title")
            .or_else(|| item.get("question"))
            .and_then(|x| x.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .unwrap_or("Please select an option")
            .to_owned();
        let multi = item
            .get("multiSelect")
            .or_else(|| item.get("is_multi_select"))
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
        title: "Codex Needs Input".into(),
        summary: None,
        artifact_path: None,
        command_detail: None,
        questions,
        actions: Vec::new(),
        requires_desktop: false,
        pending: false,
    })
}

pub fn strip_recommended_prefix(raw: &str) -> (String, bool) {
    let trimmed = raw.trim();
    for prefix in ["(Recommended) ", "(Recommended)", "[Recommended] "] {
        if let Some(rest) = trimmed.strip_prefix(prefix) {
            return (rest.trim().to_owned(), true);
        }
    }
    (trimmed.to_owned(), false)
}

/// Spawn a live Codex run (`exec --json` for new session, `exec resume --json` for existing).
pub fn spawn_run(
    session_id: Option<&str>,
    cwd: &str,
    prompt: &str,
    model: Option<&str>,
    effort: Option<&str>,
    image_paths: &[PathBuf],
) -> Result<Child> {
    let bin = resolve_binary("codex").context("codex CLI not found in PATH")?;
    let mut cmd = tokio_command(&bin);
    cmd.env("PATH", augmented_path());
    crate::config::apply_proxy_env(&mut cmd);
    cmd.stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());

    let resumable_id = session_id.filter(|id| !id.trim().is_empty() && !id.starts_with("pending-"));

    if let Some(id) = resumable_id {
        cmd.args(["exec", "resume", "--json", "--skip-git-repo-check", "--all"]);
        if let Some(m) = model
            && !m.trim().is_empty()
        {
            cmd.args(["-m", m]);
        }
        if let Some(eff) = effort
            && !eff.trim().is_empty()
        {
            cmd.args(["-c", &format!("model_reasoning_effort=\"{}\"", eff.trim())]);
        }
        for img in image_paths {
            cmd.arg("-i").arg(img);
        }
        // `--` prevents variadic `-i <FILE>...` or dash-prefixed prompts from swallowing positional args.
        cmd.arg("--");
        cmd.arg(id);
        cmd.arg(prompt);
    } else {
        cmd.args(["exec", "--json", "--skip-git-repo-check"]);
        if !cwd.trim().is_empty() {
            cmd.args(["-C", cwd]);
        }
        if let Some(m) = model
            && !m.trim().is_empty()
        {
            cmd.args(["-m", m]);
        }
        if let Some(eff) = effort
            && !eff.trim().is_empty()
        {
            cmd.args(["-c", &format!("model_reasoning_effort=\"{}\"", eff.trim())]);
        }
        for img in image_paths {
            cmd.arg("-i").arg(img);
        }
        cmd.arg("--");
        cmd.arg(prompt);
    }

    if !cwd.trim().is_empty() && Path::new(cwd).is_dir() {
        cmd.current_dir(cwd);
    }

    let child = cmd.spawn().context("failed to spawn codex exec")?;
    Ok(child)
}

/// Consume stdout/stderr JSONL stream from a spawned `codex exec --json` process and emit events.
pub async fn stream_child(
    mut child: Child,
    initial_session_id: String,
    run_id: String,
    tx: broadcast::Sender<SessionStreamEvent>,
    mut cancel_rx: tokio::sync::oneshot::Receiver<()>,
    fallback_queue_prompt: Option<String>,
) -> Result<bool> {
    let stdout = child.stdout.take().context("missing codex stdout")?;
    let stderr = child.stderr.take();
    let mut lines = BufReader::new(stdout).lines();

    let mut current_session_id = initial_session_id;
    let _ = tx.send(SessionStreamEvent {
        agent: AgentKind::Codex,
        session_id: current_session_id.clone(),
        run_id: Some(run_id.clone()),
        event_type: "status".into(),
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

    // Drain stderr in background so child never blocks on pipe buffer.
    let stderr_handle = tokio::spawn(async move {
        let mut buf = String::new();
        if let Some(err_stream) = stderr {
            let mut r = BufReader::new(err_stream).lines();
            while let Ok(Some(line)) = r.next_line().await {
                if buf.len() < 4096 {
                    buf.push_str(&line);
                    buf.push('\n');
                }
            }
        }
        buf
    });

    let mut cancelled = false;
    let mut latest_context: Option<ContextUsageInfo> = None;

    loop {
        tokio::select! {
            _ = &mut cancel_rx => {
                cancelled = true;
                let _ = child.kill().await;
                break;
            }
            line = lines.next_line() => {
                match line {
                    Ok(Some(raw)) => {
                        let trimmed = raw.trim();
                        if trimmed.is_empty() {
                            continue;
                        }
                        if let Ok(v) = serde_json::from_str::<Value>(trimmed) {
                            let ev_type = v.get("type").and_then(|x| x.as_str()).unwrap_or("");
                            if ev_type == "thread.started"
                                && let Some(tid) = v.get("thread_id").and_then(|x| x.as_str())
                            {
                                current_session_id = tid.to_owned();
                                let _ = tx.send(SessionStreamEvent {
                                    agent: AgentKind::Codex,
                                    session_id: current_session_id.clone(),
                                    run_id: Some(run_id.clone()),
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
                                continue;
                            }

                            if ev_type == "turn.completed"
                                && let Some(usage) = v.get("usage")
                            {
                                let input = usage.get("input_tokens").and_then(|x| x.as_u64()).unwrap_or(0);
                                let cached = usage.get("cached_input_tokens").and_then(|x| x.as_u64());
                                let output = usage.get("output_tokens").and_then(|x| x.as_u64()).unwrap_or(0);
                                if input > 0 || output > 0 {
                                    let ctx = ContextUsageInfo {
                                        used_tokens: input + output,
                                        max_tokens: None,
                                        total_tokens: Some(input + output),
                                        cached_tokens: cached,
                                        output_tokens: Some(output),
                                        credits_used: None,
                                    };
                                    latest_context = Some(ctx.clone());
                                    let _ = tx.send(SessionStreamEvent {
                                        agent: AgentKind::Codex,
                                        session_id: current_session_id.clone(),
                                        run_id: Some(run_id.clone()),
                                        event_type: "usage".into(),
                                        entry: None,
                                        delta_text: None,
                                        status: Some(SessionStatus::Running),
                                        error: None,
                                        context_usage: Some(ctx),
                                        queued_prompts: None,
                                        pending_interaction: None,
                                        live_focus: None,
                                        task_steps: None,
                                    });
                                }
                                continue;
                            }

                            if matches!(ev_type, "item.completed" | "item.updated" | "item.started")
                                && let Some(item) = v.get("item")
                            {
                                let item_id = item
                                    .get("id")
                                    .and_then(|x| x.as_str())
                                    .unwrap_or("live")
                                    .to_owned();
                                let item_ty = item
                                    .get("type")
                                    .and_then(|x| x.as_str())
                                    .unwrap_or("");
                                let now_ms = chrono::Utc::now().timestamp_millis();
                                if let Some(entry) = parse_codex_item(
                                    &current_session_id,
                                    &item_id,
                                    item_ty,
                                    &item.to_string(),
                                    now_ms,
                                ) {
                                    let _ = tx.send(SessionStreamEvent {
                                        agent: AgentKind::Codex,
                                        session_id: current_session_id.clone(),
                                        run_id: Some(run_id.clone()),
                                        event_type: "entry".into(),
                                        entry: Some(entry),
                                        delta_text: None,
                                        status: Some(SessionStatus::Running),
                                        error: None,
                                        context_usage: latest_context.clone(),
                                        queued_prompts: None,
                                        pending_interaction: None,
                                        live_focus: None,
                                        task_steps: None,
                                    });
                                }
                                continue;
                            }

                            if ev_type == "turn.failed" || ev_type == "error" {
                                let msg = v
                                    .get("error")
                                    .and_then(|e| e.get("message").or(Some(e)))
                                    .and_then(|x| x.as_str())
                                    .or_else(|| v.get("message").and_then(|x| x.as_str()))
                                    .unwrap_or("Codex run failed")
                                    .to_owned();
                                // Transient reconnect notices emitted by `codex exec --json` are non-fatal.
                                if ev_type == "error"
                                    && msg.trim().to_ascii_lowercase().starts_with("reconnecting")
                                {
                                    continue;
                                }
                                let _ = tx.send(SessionStreamEvent {
                                    agent: AgentKind::Codex,
                                    session_id: current_session_id.clone(),
                                    run_id: Some(run_id.clone()),
                                    event_type: "error".into(),
                                    entry: None,
                                    delta_text: None,
                                    status: Some(SessionStatus::Error),
                                    error: Some(msg),
                                    context_usage: latest_context.clone(),
                                    queued_prompts: None,
                                    pending_interaction: None,
                                    live_focus: None,
                                    task_steps: None,
                                });
                            }
                        } else {
                            let _ = tx.send(SessionStreamEvent {
                                agent: AgentKind::Codex,
                                session_id: current_session_id.clone(),
                                run_id: Some(run_id.clone()),
                                event_type: "delta".into(),
                                entry: None,
                                delta_text: Some(format!("{trimmed}\n")),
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
                    Ok(None) => break,
                    Err(err) => bail!(err),
                }
            }
        }
    }

    let status = child.wait().await?;
    let stderr_text = stderr_handle.await.unwrap_or_default();

    if cancelled {
        let _ = tx.send(SessionStreamEvent {
            agent: AgentKind::Codex,
            session_id: current_session_id,
            run_id: Some(run_id),
            event_type: "completed".into(),
            entry: Some(TranscriptEntry {
                id: uuid::Uuid::new_v4().to_string(),
                kind: EntryKind::System,
                text: "Run cancelled by user".into(),
                tool_name: None,
                tool_args: None,
                tool_output: None,
                status: Some("cancelled".into()),
                timestamp_ms: Some(chrono::Utc::now().timestamp_millis()),
                model: None,
                interaction: None,
            }),
            delta_text: None,
            status: Some(SessionStatus::Idle),
            error: None,
            context_usage: latest_context,
            queued_prompts: None,
            pending_interaction: None,
            live_focus: None,
            task_steps: None,
        });
    } else if status.success() {
        let _ = tx.send(SessionStreamEvent {
            agent: AgentKind::Codex,
            session_id: current_session_id,
            run_id: Some(run_id),
            event_type: "completed".into(),
            entry: None,
            delta_text: None,
            status: Some(SessionStatus::Idle),
            error: None,
            context_usage: latest_context,
            queued_prompts: None,
            pending_interaction: None,
            live_focus: None,
            task_steps: None,
        });
    } else {
        let lower_err = stderr_text.to_ascii_lowercase();
        let is_writer_conflict = lower_err.contains("already has an active writer")
            || lower_err.contains("thread-store conflict");
        if is_writer_conflict
            && !current_session_id.starts_with("pending-")
            && let Some(ref queue_prompt) = fallback_queue_prompt
        {
            eprintln!(
                "redlander-agent: codex thread {current_session_id} has active writer; falling back to 'codex queue'"
            );
            match enqueue_message(&current_session_id, queue_prompt).await {
                Ok(()) => {
                    let _ = tx.send(SessionStreamEvent {
                        agent: AgentKind::Codex,
                        session_id: current_session_id,
                        run_id: Some(run_id),
                        event_type: "status".into(),
                        entry: None,
                        delta_text: None,
                        status: Some(SessionStatus::Running),
                        error: None,
                        context_usage: latest_context,
                        queued_prompts: None,
                        pending_interaction: None,
                        live_focus: None,
                        task_steps: None,
                    });
                    return Ok(false);
                }
                Err(queue_err) => {
                    eprintln!(
                        "redlander-agent: codex queue fallback failed ({current_session_id}): {queue_err}"
                    );
                }
            }
        }
        let err_msg = if stderr_text.trim().is_empty() {
            format!("codex exited with status {status}")
        } else {
            truncate_str(stderr_text.trim(), 1000)
        };
        eprintln!("redlander-agent: codex exec failed ({current_session_id}): {err_msg}");
        let _ = tx.send(SessionStreamEvent {
            agent: AgentKind::Codex,
            session_id: current_session_id,
            run_id: Some(run_id),
            event_type: "error".into(),
            entry: None,
            delta_text: None,
            status: Some(SessionStatus::Error),
            error: Some(err_msg),
            context_usage: latest_context,
            queued_prompts: None,
            pending_interaction: None,
            live_focus: None,
            task_steps: None,
        });
    }
    Ok(cancelled)
}

pub fn compact_title(text: &str, max_chars: usize) -> String {
    let single = text.split_whitespace().collect::<Vec<_>>().join(" ");
    let mut out = String::new();
    for (idx, ch) in single.chars().enumerate() {
        if idx >= max_chars {
            out.push('…');
            break;
        }
        out.push(ch);
    }
    out
}

pub fn truncate_str(text: &str, max_chars: usize) -> String {
    let mut out = String::new();
    for (idx, ch) in text.chars().enumerate() {
        if idx >= max_chars {
            out.push_str("\n…[truncated]");
            break;
        }
        out.push(ch);
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn detects_exclusive_writer_lock_file() {
        let dir =
            std::env::temp_dir().join(format!("redlander-lock-test-{}", uuid::Uuid::new_v4()));
        fs::create_dir_all(&dir).unwrap();
        let lock_path = dir.join("test-thread.lock");
        let holder = fs::OpenOptions::new()
            .create(true)
            .read(true)
            .write(true)
            .truncate(false)
            .open(&lock_path)
            .unwrap();
        holder.lock().unwrap();
        assert!(is_lock_file_held(&lock_path));
        holder.unlock().unwrap();
        assert!(!is_lock_file_held(&lock_path));
        drop(holder);
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn parses_image_generation_and_image_view_items() {
        let gen_json = r#"{"type":"imageGeneration","id":"exec-1","status":"completed","savedPath":"/tmp/gen-1.png","revisedPrompt":"Eggy Party honeycomb panel"}"#;
        let gen_entry = parse_codex_item("thread-1", "exec-1", "imageGeneration", gen_json, 1234)
            .expect("imageGeneration should parse");
        assert_eq!(gen_entry.kind, EntryKind::Assistant);
        assert!(
            gen_entry
                .text
                .contains("![gen-1.png](file:///tmp/gen-1.png)")
        );
        assert!(gen_entry.text.contains("Eggy Party honeycomb panel"));

        let view_json = r#"{"type":"imageView","id":"exec-2","path":"/tmp/aov/check.jpg"}"#;
        let view_entry = parse_codex_item("thread-1", "exec-2", "imageView", view_json, 1235)
            .expect("imageView should parse");
        assert_eq!(view_entry.kind, EntryKind::ToolCall);
        assert_eq!(view_entry.tool_name.as_deref(), Some("ImageView"));
        assert_eq!(view_entry.text, "![check.jpg](file:///tmp/aov/check.jpg)");

        let mcp_json = r#"{"type":"mcpToolCall","id":"exec-3","server":"codebase-memory-mcp","tool":"search_code","status":"completed","arguments":{"project":"aov","pattern":"hud_"}}"#;
        let mcp_entry = parse_codex_item("thread-1", "exec-3", "mcpToolCall", mcp_json, 1236)
            .expect("mcpToolCall should parse");
        assert_eq!(
            mcp_entry.tool_name.as_deref(),
            Some("MCP · codebase-memory-mcp")
        );
        assert!(mcp_entry.text.contains("search_code"));
        assert!(mcp_entry.text.contains("pattern=hud_"));

        let sub_json = r#"{"type":"subAgentActivity","id":"call-4","kind":"interacted","agentThreadId":"child-1","agentPath":"/root/pig_lifetime"}"#;
        let sub_entry = parse_codex_item("thread-1", "call-4", "subAgentActivity", sub_json, 1237)
            .expect("subAgentActivity should parse");
        assert_eq!(sub_entry.tool_name.as_deref(), Some("Subagent"));
        assert_eq!(sub_entry.text, "pig_lifetime · interacted");

        let q_json = r#"{"type":"agentMessage","id":"call-5","text":"Choose mode","questions":[{"title":"Mode?","options":["(Recommended) Fast","Safe"]}]}"#;
        let q_entry = parse_codex_item("thread-1", "call-5", "agentMessage", q_json, 1238)
            .expect("agentMessage with questions should parse");
        let inter = q_entry.interaction.expect("interaction should be present");
        assert_eq!(inter.kind, "question");
        assert_eq!(inter.questions.len(), 1);
        assert_eq!(inter.questions[0].options.len(), 2);
        assert!(inter.questions[0].options[0].recommended);
        assert_eq!(inter.questions[0].options[0].label, "Fast");
    }

    #[test]
    fn parses_native_queue_payload_text_and_images() {
        let payload = r#"{"UserInput":{"content":[{"type":"text","text":"follow up fix","text_elements":[]},{"type":"image","image_url":"data:image/png;base64,iVBORw0KGgo="}],"client_id":"abc"}}"#;
        let (text, imgs) = parse_codex_queue_payload(payload);
        assert_eq!(text, "follow up fix");
        assert_eq!(imgs.len(), 1);
        assert!(imgs[0].starts_with("data:image/png;base64,"));

        let item = NativeCodexQueuedItem {
            id: "q-1".into(),
            prompt: text,
            created_at_ms: 12345,
            data_url_images: imgs,
        };
        let qp = item.to_queued_prompt(true);
        assert_eq!(qp.source.as_deref(), Some("codex"));
        assert!(qp.removable);
        assert!(!qp.can_send_now);
        assert!(qp.prompt.contains("follow up fix"));
        assert!(qp.prompt.contains("1 image(s)"));
    }
}
