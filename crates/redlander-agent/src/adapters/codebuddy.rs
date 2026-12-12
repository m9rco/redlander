//! Local CodeBuddy CLI (`codebuddy` / `cbc`) & WorkBuddy (`~/.workbuddy` + `~/.codebuddy`) adapter.

use crate::{
    adapters::codex::{compact_title, strip_recommended_prefix, truncate_str},
    config::{
        augmented_path, cached_binary_version, home_dir, resolve_binary, std_command, tokio_command,
    },
};
use anyhow::{Context, Result, bail};
use redlander_core::protocol::{
    AgentInteraction, AgentKind, AgentModelOption, AgentQuotaInfo, AgentRuntimeInfo, AgentSession,
    ContextUsageInfo, EntryKind, InteractionOption, InteractionQuestion, QueuedPrompt,
    SessionDetail, SessionStatus, SessionStreamEvent, TaskStep, TranscriptEntry,
};
use rusqlite::{Connection, OpenFlags};
use serde_json::{Value, json};
use std::{
    collections::{HashMap, HashSet, VecDeque},
    fs::{self, File},
    io::{BufRead, BufReader as StdBufReader, Read, Seek, SeekFrom},
    path::{Path, PathBuf},
    process::Stdio,
    sync::{
        Arc, Mutex as StdMutex, OnceLock,
        atomic::{AtomicBool, Ordering},
    },
    time::{Instant, UNIX_EPOCH},
};
use tokio::{
    io::{AsyncBufReadExt, AsyncWriteExt, BufReader},
    process::Child,
    sync::{broadcast, mpsc},
};

fn codebuddy_home() -> Result<PathBuf> {
    let home = home_dir().context("HOME not set")?;
    Ok(home.join(".codebuddy"))
}

fn workbuddy_home() -> Result<PathBuf> {
    let home = home_dir().context("HOME not set")?;
    Ok(home.join(".workbuddy"))
}

fn open_ro(path: &Path) -> Result<Connection> {
    let conn = Connection::open_with_flags(
        path,
        OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX,
    )?;
    let _ = conn.busy_timeout(std::time::Duration::from_millis(500));
    Ok(conn)
}

/// Strip `custom-local:` prefix used inside WorkBuddy DB / JSONL when passing `--model` to CLI.
pub fn normalize_cli_model(raw: &str) -> String {
    let trimmed = raw.trim();
    trimmed
        .strip_prefix("custom-local:")
        .unwrap_or(trimmed)
        .trim()
        .to_owned()
}

fn load_custom_models_from(path: &Path) -> Vec<AgentModelOption> {
    let Ok(bytes) = fs::read(path) else {
        return Vec::new();
    };
    let Ok(Value::Array(items)) = serde_json::from_slice::<Value>(&bytes) else {
        return Vec::new();
    };
    let mut out = Vec::new();
    for item in items {
        let Some(id) = item.get("id").and_then(|x| x.as_str()) else {
            continue;
        };
        let name = item
            .get("name")
            .and_then(|x| x.as_str())
            .filter(|s| !s.trim().is_empty())
            .unwrap_or(id);
        let display_name = if name == id {
            id.to_owned()
        } else {
            format!("{id} ({name})")
        };
        let provider = item
            .get("vendor")
            .and_then(|x| x.as_str())
            .map(str::to_owned);
        let context_window = item
            .get("maxInputTokens")
            .or_else(|| item.get("contextWindow"))
            .and_then(|x| x.as_u64());
        out.push(AgentModelOption {
            id: id.to_owned(),
            display_name,
            provider,
            context_window,
            is_default: false,
        });
    }
    out
}

fn load_builtin_models_from_cache(wb_home: &Path) -> Vec<AgentModelOption> {
    let cache_dir = wb_home.join("cache");
    let Ok(entries) = fs::read_dir(cache_dir) else {
        return Vec::new();
    };
    let mut candidates: Vec<(i64, PathBuf)> = Vec::new();
    for e in entries.flatten() {
        let p = e.path();
        let name = p.file_name().and_then(|n| n.to_str()).unwrap_or("");
        if name.starts_with("acc-product-config-v3-") && name.ends_with(".json") {
            let mtime = e
                .metadata()
                .ok()
                .and_then(|m| m.modified().ok())
                .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
                .map(|d| d.as_secs() as i64)
                .unwrap_or(0);
            candidates.push((mtime, p));
        }
    }
    candidates.sort_by_key(|a| std::cmp::Reverse(a.0));

    let priority_ids = [
        "fast-model",
        "balanced-model",
        "deep-model",
        "hy4std",
        "deepseek-v4.1-flash",
        "glm-5.4",
        "glm-5.3",
        "minimax-m4",
        "kimi-k3",
        "gpt-6-astra",
        "gpt-5.6-sol",
    ];
    let mut out = Vec::new();
    for (_, path) in candidates.into_iter().take(2) {
        let Ok(bytes) = fs::read(&path) else {
            continue;
        };
        let Ok(v) = serde_json::from_slice::<Value>(&bytes) else {
            continue;
        };
        let Some(models) = v.get("models").and_then(|x| x.as_array()) else {
            continue;
        };
        for pid in priority_ids {
            if let Some(m) = models.iter().find(|m| {
                m.get("id")
                    .or_else(|| m.get("modelId"))
                    .and_then(|x| x.as_str())
                    == Some(pid)
            }) {
                let name = m.get("name").and_then(|x| x.as_str()).unwrap_or(pid);
                let display_name = if name == pid {
                    pid.to_owned()
                } else {
                    format!("{name} · {pid}")
                };
                let ctx = m
                    .get("maxInputTokens")
                    .or_else(|| m.get("contextWindow"))
                    .and_then(|x| x.as_u64());
                out.push(AgentModelOption {
                    id: pid.to_owned(),
                    display_name,
                    provider: Some("WorkBuddy".into()),
                    context_window: ctx,
                    is_default: false,
                });
            }
        }
        if !out.is_empty() {
            break;
        }
    }
    out
}

pub fn load_models() -> (Option<String>, Vec<AgentModelOption>) {
    let mut models = Vec::new();
    let mut seen = HashSet::new();

    if let Ok(wb) = workbuddy_home() {
        for m in load_custom_models_from(&wb.join("models.json")) {
            if seen.insert(m.id.clone()) {
                models.push(m);
            }
        }
    }
    if let Ok(cb) = codebuddy_home() {
        for m in load_custom_models_from(&cb.join("models.json")) {
            if seen.insert(m.id.clone()) {
                models.push(m);
            }
        }
    }
    let first_custom = models
        .iter()
        .find(|m| m.id != "local_model" && !m.id.trim().is_empty())
        .or_else(|| models.first())
        .map(|m| m.id.clone());

    if let Ok(wb) = workbuddy_home() {
        for m in load_builtin_models_from_cache(&wb) {
            if seen.insert(m.id.clone()) {
                models.push(m);
            }
        }
    }

    if models.is_empty() {
        for (id, label, ctx) in [
            ("default-model", "Default", 300_000),
            ("fast-model", "Fast", 300_000),
            ("balanced-model", "Balanced", 300_000),
            ("deep-model", "Deep", 300_000),
        ] {
            models.push(AgentModelOption {
                id: id.into(),
                display_name: label.into(),
                provider: Some("CodeBuddy".into()),
                context_window: Some(ctx),
                is_default: false,
            });
        }
    }

    // Prefer first configured custom model (e.g. TokenMao) since it works headless without corporate `/login`.
    let settings_model = codebuddy_home()
        .ok()
        .and_then(|cb| fs::read(cb.join("settings.json")).ok())
        .and_then(|b| serde_json::from_slice::<Value>(&b).ok())
        .and_then(|v| v.get("model").and_then(|x| x.as_str()).map(str::to_owned));

    let default_model = first_custom
        .or(settings_model)
        .or_else(|| models.first().map(|m| m.id.clone()));

    if let Some(ref def) = default_model {
        for m in &mut models {
            if &m.id == def {
                m.is_default = true;
            }
        }
    }

    (default_model, models)
}

fn model_context_window(model_id: Option<&str>) -> Option<u64> {
    let raw = model_id?;
    let clean = normalize_cli_model(raw);
    let (_, models) = load_models();
    models
        .into_iter()
        .find(|m| m.id == clean || m.id == raw)
        .and_then(|m| m.context_window)
}

fn load_quota() -> Option<AgentQuotaInfo> {
    let wb = workbuddy_home().ok()?;
    let db = wb.join("workbuddy.db");
    let has_tokenmao = load_custom_models_from(&wb.join("models.json"))
        .iter()
        .any(|m| m.provider.as_deref() == Some("tokenmao"))
        || codebuddy_home()
            .ok()
            .map(|cb| {
                load_custom_models_from(&cb.join("models.json"))
                    .iter()
                    .any(|m| m.provider.as_deref() == Some("tokenmao"))
            })
            .unwrap_or(false);

    let mut total_credits = 0.0_f64;
    let mut recent_30d_credits = 0.0_f64;
    let mut latest_ts: Option<i64> = None;
    let cutoff_30d = chrono::Utc::now().timestamp_millis() - 30 * 86_400_000;

    if db.is_file()
        && let Ok(conn) = open_ro(&db)
        && let Ok(mut stmt) = conn.prepare("SELECT updated_at, credit_json FROM session_usage")
        && let Ok(rows) = stmt.query_map([], |row| {
            Ok((
                row.get::<_, Option<i64>>(0).unwrap_or(None),
                row.get::<_, Option<String>>(1).unwrap_or(None),
            ))
        })
    {
        for (ts_opt, credit_json_opt) in rows.flatten() {
            if let Some(ts) = ts_opt {
                latest_ts = Some(latest_ts.map_or(ts, |cur| cur.max(ts)));
            }
            if let Some(cj) = credit_json_opt {
                let sum = sum_credit_json(&cj);
                total_credits += sum;
                if ts_opt.unwrap_or(0) >= cutoff_30d {
                    recent_30d_credits += sum;
                }
            }
        }
    }

    let plan_label = if has_tokenmao {
        "WorkBuddy · TokenMao"
    } else {
        "CodeBuddy / WorkBuddy"
    };

    let note = if total_credits > 0.0 {
        Some(format!(
            "30d {:.1} cr used · Total {:.1} cr",
            recent_30d_credits, total_credits
        ))
    } else if has_tokenmao {
        Some("Custom TokenMao API models ready".into())
    } else {
        Some("Local CLI / WorkBuddy active".into())
    };

    Some(AgentQuotaInfo {
        plan_label: Some(plan_label.into()),
        credits_remaining: None,
        credits_used: if recent_30d_credits > 0.0 {
            Some((recent_30d_credits * 100.0).round() / 100.0)
        } else if total_credits > 0.0 {
            Some((total_credits * 100.0).round() / 100.0)
        } else {
            None
        },
        credits_unit: Some("credits".into()),
        primary_used_percent: None,
        primary_window_label: None,
        primary_resets_at_ms: None,
        secondary_used_percent: None,
        secondary_window_label: None,
        secondary_resets_at_ms: None,
        note,
        updated_at_ms: latest_ts,
    })
}

fn sum_credit_json(raw: &str) -> f64 {
    let Ok(Value::Object(map)) = serde_json::from_str::<Value>(raw) else {
        return 0.0;
    };
    map.values().filter_map(|v| v.as_f64()).sum()
}

pub fn detect() -> AgentRuntimeInfo {
    let bin = resolve_binary("codebuddy");
    let version = bin
        .as_ref()
        .and_then(|p| cached_binary_version(p, &[("CODEBUDDY_SKIP_GIT_BASH_CHECK", "1")]));
    let has_cb_projects = codebuddy_home()
        .map(|h| h.join("projects").is_dir())
        .unwrap_or(false);
    let has_wb = workbuddy_home()
        .map(|h| h.join("workbuddy.db").is_file() || h.join("projects").is_dir())
        .unwrap_or(false);
    let (default_model, available_models) = load_models();
    let quota = load_quota();

    let detail = match (&bin, has_wb) {
        (Some(p), true) => Some(format!("WorkBuddy + CLI ({})", p.display())),
        (Some(p), false) => Some(p.display().to_string()),
        (None, true) => Some("WorkBuddy DB (CLI not in PATH)".into()),
        (None, false) => None,
    };

    AgentRuntimeInfo {
        agent: AgentKind::Codebuddy,
        display_name: "CodeBuddy".into(),
        installed: bin.is_some() || has_cb_projects || has_wb,
        controllable: bin.is_some(),
        version,
        detail,
        default_model,
        available_models,
        quota,
    }
}

/// Non-blocking cached `codebuddy ps --json` lookup.
/// Spawning the Node.js CLI takes ~1.2s, so we refresh asynchronously in a background thread
/// at most every 20 seconds and return the cached set immediately (<0.01ms).
fn active_ps_session_ids() -> HashSet<String> {
    static CACHE: OnceLock<StdMutex<(Option<Instant>, HashSet<String>)>> = OnceLock::new();
    static REFRESHING: AtomicBool = AtomicBool::new(false);

    let lock = CACHE.get_or_init(|| StdMutex::new((None, HashSet::new())));
    let (snapshot, needs_refresh) = {
        let guard = lock.lock().unwrap_or_else(|e| e.into_inner());
        let stale = guard
            .0
            .is_none_or(|t| t.elapsed() >= std::time::Duration::from_secs(20));
        (guard.1.clone(), stale)
    };

    if needs_refresh
        && REFRESHING
            .compare_exchange(false, true, Ordering::AcqRel, Ordering::Relaxed)
            .is_ok()
    {
        std::thread::spawn(move || {
            let mut ids = HashSet::new();
            if let Some(bin) = resolve_binary("codebuddy")
                && let Ok(out) = std_command(&bin)
                    .args(["ps", "--json"])
                    .env("PATH", augmented_path())
                    .env("CODEBUDDY_SKIP_GIT_BASH_CHECK", "1")
                    .output()
                && out.status.success()
                && let Ok(v) = serde_json::from_slice::<Value>(&out.stdout)
                && let Some(arr) = v.as_array()
            {
                for item in arr {
                    for k in ["sessionId", "session_id", "id"] {
                        if let Some(id) = item.get(k).and_then(|x| x.as_str()) {
                            ids.insert(id.to_owned());
                        }
                    }
                }
            }
            if let Ok(mut guard) = lock.lock() {
                *guard = (Some(Instant::now()), ids);
            }
            REFRESHING.store(false, Ordering::Release);
        });
    }

    snapshot
}

fn read_head_and_tail_lines(path: &Path, head_bytes: usize, tail_bytes: u64) -> Vec<String> {
    let Ok(mut file) = File::open(path) else {
        return Vec::new();
    };
    let Ok(len) = file.metadata().map(|m| m.len()) else {
        return Vec::new();
    };
    // Small files: read cleanly in one pass.
    if len <= (head_bytes as u64 + tail_bytes) {
        let mut buf = Vec::with_capacity(len as usize);
        if file.read_to_end(&mut buf).is_err() {
            return Vec::new();
        }
        return String::from_utf8_lossy(&buf)
            .lines()
            .map(str::to_owned)
            .collect();
    }

    let mut lines = Vec::new();
    if head_bytes > 0 {
        let mut head = vec![0u8; head_bytes];
        if let Ok(n) = file.read(&mut head) {
            head.truncate(n);
            let s = String::from_utf8_lossy(&head);
            // Drop potentially cut trailing partial line.
            let mut it = s.lines().peekable();
            while let Some(l) = it.next() {
                if it.peek().is_some() {
                    lines.push(l.to_owned());
                }
            }
        }
    }
    if tail_bytes > 0
        && file
            .seek(SeekFrom::Start(len.saturating_sub(tail_bytes)))
            .is_ok()
    {
        let mut tail = Vec::with_capacity(tail_bytes as usize);
        if file.read_to_end(&mut tail).is_ok() {
            let s = String::from_utf8_lossy(&tail);
            // Skip first potentially cut partial line when seeking mid-file.
            for l in s.lines().skip(1) {
                lines.push(l.to_owned());
            }
        }
    }
    lines
}

pub fn change_signature(session_id: &str) -> u64 {
    let Some(entry) = find_session_file(session_id) else {
        return 0;
    };
    let len = fs::metadata(&entry.path).map(|m| m.len()).unwrap_or(0);
    (len << 20) ^ (entry.mtime_ms as u64)
}

#[derive(Clone, Debug)]
struct SessionFileEntry {
    path: PathBuf,
    mtime_ms: i64,
    is_workbuddy: bool,
}

fn scan_projects_dir(base: &Path, is_workbuddy: bool, out: &mut Vec<SessionFileEntry>) {
    let projects_dir = base.join("projects");
    let Ok(projs) = fs::read_dir(&projects_dir) else {
        return;
    };
    for proj in projs.flatten() {
        let path = proj.path();
        if !path.is_dir() {
            continue;
        }
        let Ok(entries) = fs::read_dir(&path) else {
            continue;
        };
        for entry in entries.flatten() {
            let p = entry.path();
            if p.extension().and_then(|e| e.to_str()) != Some("jsonl") {
                continue;
            }
            let Ok(meta) = entry.metadata() else {
                continue;
            };
            // Skip 0-byte stub JSONL files that produce broken empty UUID rows.
            if meta.len() == 0 {
                continue;
            }
            let mtime_ms = meta
                .modified()
                .ok()
                .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
                .map(|d| d.as_millis() as i64)
                .unwrap_or(0);
            out.push(SessionFileEntry {
                path: p,
                mtime_ms,
                is_workbuddy,
            });
        }
    }
}

fn find_all_session_files() -> Vec<SessionFileEntry> {
    let mut files = Vec::new();
    if let Ok(wb) = workbuddy_home() {
        scan_projects_dir(&wb, true, &mut files);
    }
    if let Ok(cb) = codebuddy_home() {
        scan_projects_dir(&cb, false, &mut files);
    }
    files.sort_by_key(|a| std::cmp::Reverse(a.mtime_ms));
    files
}

#[derive(Clone, Debug)]
struct WorkBuddyDbMeta {
    id: String,
    cwd: String,
    title: String,
    status: SessionStatus,
    model: Option<String>,
    updated_at_ms: i64,
    context_usage: Option<ContextUsageInfo>,
    archived: bool,
}

fn load_workbuddy_db_sessions(
    limit: usize,
    include_archived: bool,
) -> HashMap<String, WorkBuddyDbMeta> {
    let mut map = HashMap::new();
    let Ok(wb) = workbuddy_home() else {
        return map;
    };
    let db = wb.join("workbuddy.db");
    if !db.is_file() {
        return map;
    }
    let Ok(conn) = open_ro(&db) else {
        return map;
    };

    let sql = if include_archived {
        "
        SELECT s.id,
               COALESCE(s.cwd, ''),
               COALESCE(NULLIF(s.custom_title, ''), NULLIF(s.title, ''), ''),
               COALESCE(s.status, ''),
               s.model,
               COALESCE(s.last_activity_at, s.updated_at, 0),
               s.context_window,
               u.used,
               u.size,
               u.credit_json,
               COALESCE(s.deleted_at, 0)
        FROM sessions s
        LEFT JOIN session_usage u ON u.session_id = s.id
        ORDER BY COALESCE(s.last_activity_at, s.updated_at, 0) DESC
        LIMIT ?1
        "
    } else {
        "
        SELECT s.id,
               COALESCE(s.cwd, ''),
               COALESCE(NULLIF(s.custom_title, ''), NULLIF(s.title, ''), ''),
               COALESCE(s.status, ''),
               s.model,
               COALESCE(s.last_activity_at, s.updated_at, 0),
               s.context_window,
               u.used,
               u.size,
               u.credit_json,
               COALESCE(s.deleted_at, 0)
        FROM sessions s
        LEFT JOIN session_usage u ON u.session_id = s.id
        WHERE s.deleted_at IS NULL OR s.deleted_at <= 0
        ORDER BY COALESCE(s.last_activity_at, s.updated_at, 0) DESC
        LIMIT ?1
        "
    };
    let Ok(mut stmt) = conn.prepare(sql) else {
        return map;
    };
    let Ok(rows) = stmt.query_map([limit as i64], |row| {
        let id: String = row.get(0)?;
        let cwd: String = row.get(1)?;
        let title: String = row.get(2)?;
        let status_str: String = row.get(3)?;
        let model: Option<String> = row.get(4)?;
        let updated_at_ms: i64 = row.get(5)?;
        let sess_ctx_win: Option<i64> = row.get(6)?;
        let used: Option<i64> = row.get(7)?;
        let size: Option<i64> = row.get(8)?;
        let credit_json: Option<String> = row.get(9)?;
        let deleted_at: i64 = row.get::<_, i64>(10).unwrap_or(0);

        let status = match status_str.to_lowercase().as_str() {
            "working" | "running" | "in_progress" => SessionStatus::Running,
            "error" | "failed" => SessionStatus::Error,
            _ => SessionStatus::Idle,
        };
        let credits_used = credit_json
            .as_deref()
            .map(sum_credit_json)
            .filter(|c| *c > 0.0)
            .map(|c| (c * 100.0).round() / 100.0);

        let max_tokens = size
            .filter(|&s| s > 0)
            .or_else(|| sess_ctx_win.filter(|&s| s > 0))
            .map(|s| s as u64)
            .or_else(|| model_context_window(model.as_deref()));

        let context_usage = used.filter(|&u| u > 0).map(|u| ContextUsageInfo {
            used_tokens: u as u64,
            max_tokens,
            total_tokens: None,
            cached_tokens: None,
            output_tokens: None,
            credits_used,
        });

        Ok(WorkBuddyDbMeta {
            id,
            cwd,
            title,
            status,
            model,
            updated_at_ms,
            context_usage,
            archived: deleted_at > 0,
        })
    }) else {
        return map;
    };

    for meta in rows.flatten() {
        map.insert(meta.id.clone(), meta);
    }
    map
}

fn clean_cb_user_text(raw: &str) -> String {
    let mut s = raw.to_owned();
    // Strip `<system-reminder ...>...</system-reminder>` blocks injected by WorkBuddy/CodeBuddy.
    while let Some(start) = s.find("<system-reminder") {
        if let Some(end_rel) = s[start..].find("</system-reminder>") {
            let end = start + end_rel + "</system-reminder>".len();
            s.replace_range(start..end, "");
        } else {
            s.truncate(start);
            break;
        }
    }
    // Strip `<command-message>...</command-message>` wrappers while preserving args.
    if let Some(args_start) = s.find("<command-args>")
        && let Some(args_end_rel) = s[args_start + 14..].find("</command-args>")
    {
        let args = s[args_start + 14..args_start + 14 + args_end_rel].trim();
        let cmd_name = s
            .find("<command-name>")
            .and_then(|cs| {
                s[cs + 14..]
                    .find("</command-name>")
                    .map(|ce| s[cs + 14..cs + 14 + ce].trim())
            })
            .unwrap_or("");
        if !args.is_empty() {
            return if cmd_name.is_empty() {
                args.to_owned()
            } else {
                format!("{cmd_name} {args}")
            };
        }
    }
    s.trim().to_owned()
}

fn summarize_session_file(
    entry: &SessionFileEntry,
    running_ids: &HashSet<String>,
    wb_meta: Option<&WorkBuddyDbMeta>,
    controllable: bool,
) -> Option<AgentSession> {
    // Fast bounded read: WorkBuddy DB already supplies title/cwd/model/context, so only read 16 KiB tail for preview;
    // standalone .codebuddy JSONL reads head 12 KiB + tail 24 KiB instead of scanning multi-MB transcripts.
    let sampled_lines = if wb_meta.is_some() {
        read_head_and_tail_lines(&entry.path, 0, 16 * 1024)
    } else {
        read_head_and_tail_lines(&entry.path, 12 * 1024, 24 * 1024)
    };

    let fallback_id = entry.path.file_stem()?.to_string_lossy().into_owned();
    let mut session_id = fallback_id.clone();
    let mut cwd = wb_meta.map(|m| m.cwd.clone()).unwrap_or_default();
    let mut ai_title: Option<String> = wb_meta
        .map(|m| m.title.clone())
        .filter(|t| !t.trim().is_empty());
    let mut topic_title: Option<String> = None;
    let mut summary_title: Option<String> = None;
    let mut first_user: Option<String> = None;
    let mut last_preview: Option<String> = None;
    let mut model: Option<String> = wb_meta.and_then(|m| m.model.clone());
    let mut latest_ts = entry
        .mtime_ms
        .max(wb_meta.map(|m| m.updated_at_ms).unwrap_or(0));
    let mut count = 0usize;
    let mut context_used: Option<u64> = None;

    for line in sampled_lines {
        let Ok(v) = serde_json::from_str::<Value>(&line) else {
            continue;
        };
        if let Some(sid) = v.get("sessionId").and_then(|x| x.as_str()) {
            session_id = sid.to_owned();
        }
        if cwd.is_empty()
            && let Some(c) = v.get("cwd").and_then(|x| x.as_str())
        {
            cwd = c.to_owned();
        }
        if let Some(ts) = v.get("timestamp").and_then(|x| x.as_i64())
            && ts > latest_ts
        {
            latest_ts = ts;
        }
        if let Some(m) = v
            .get("providerData")
            .and_then(|p| p.get("model"))
            .and_then(|x| x.as_str())
            && !m.trim().is_empty()
        {
            model = Some(m.to_owned());
        }

        match v.get("type").and_then(|x| x.as_str()).unwrap_or("") {
            "ai-title" => {
                if let Some(t) = v.get("aiTitle").and_then(|x| x.as_str())
                    && !t.trim().is_empty()
                {
                    ai_title = Some(t.to_owned());
                }
            }
            "topic" => {
                if let Some(t) = v.get("topic").and_then(|x| x.as_str())
                    && !t.trim().is_empty()
                {
                    topic_title = Some(t.to_owned());
                }
            }
            "summary" => {
                if let Some(t) = v.get("summary").and_then(|x| x.as_str())
                    && !t.trim().is_empty()
                {
                    summary_title = Some(t.to_owned());
                }
            }
            "context-usage" => {
                if let Some(tok) = v.get("contextTokens").and_then(|x| x.as_u64()) {
                    context_used = Some(tok);
                }
            }
            "message" => {
                let role = v.get("role").and_then(|x| x.as_str()).unwrap_or("");
                let raw_text = extract_cb_content(&v);
                let text = if role == "user" {
                    clean_cb_user_text(&raw_text)
                } else {
                    raw_text
                };
                if !text.is_empty() {
                    count += 1;
                    if role == "user" && first_user.is_none() {
                        first_user = Some(text.clone());
                    }
                    last_preview = Some(text);
                }
            }
            "function_call" | "function_call_result" => {
                count += 1;
            }
            _ => {}
        }
    }

    // Skip truly empty / stub sessions that have no messages and no DB record.
    if count == 0 && wb_meta.is_none() {
        return None;
    }

    let raw_title = ai_title
        .or(topic_title)
        .or(summary_title)
        .or(first_user)
        .unwrap_or_else(|| fallback_id.clone());
    let raw_preview = last_preview.unwrap_or_else(|| raw_title.clone());
    let now_ms = chrono::Utc::now().timestamp_millis();
    let status = if running_ids.contains(&session_id) {
        SessionStatus::Running
    } else if let Some(m) = wb_meta {
        // Guard against stale WorkBuddy DB 'working' status after a killed/crashed run.
        if m.status == SessionStatus::Running && now_ms.saturating_sub(latest_ts) > 600_000 {
            SessionStatus::Idle
        } else {
            m.status
        }
    } else {
        SessionStatus::Idle
    };

    let clean_model = model.map(|m| normalize_cli_model(&m));
    let mut context_usage = wb_meta.and_then(|m| m.context_usage.clone());
    if let Some(used) = context_used {
        let max_tok = context_usage
            .as_ref()
            .and_then(|c| c.max_tokens)
            .or_else(|| model_context_window(clean_model.as_deref()));
        let credits_used = context_usage.as_ref().and_then(|c| c.credits_used);
        context_usage = Some(ContextUsageInfo {
            used_tokens: used,
            max_tokens: max_tok,
            total_tokens: None,
            cached_tokens: None,
            output_tokens: None,
            credits_used,
        });
    }

    Some(AgentSession {
        id: session_id,
        agent: AgentKind::Codebuddy,
        title: compact_title(&raw_title, 72),
        preview: compact_title(&raw_preview, 140),
        cwd,
        status,
        model: clean_model,
        updated_at_ms: latest_ts,
        message_count: count,
        controllable,
        control_hint: if controllable {
            None
        } else {
            Some("codebuddy CLI not found in PATH".into())
        },
        context_usage,
        source: Some(if entry.is_workbuddy {
            "workbuddy".into()
        } else {
            "codebuddy".into()
        }),
        queued_count: 0,
        archived: wb_meta.is_some_and(|m| m.archived),
        live_focus: None,
    })
}

fn extract_cb_content(v: &Value) -> String {
    if let Some(arr) = v.get("content").and_then(|x| x.as_array()) {
        let parts: Vec<String> = arr
            .iter()
            .filter_map(|item| {
                if item.get("type").and_then(|x| x.as_str()) == Some("thinking") {
                    return None;
                }
                item.get("text").and_then(|x| x.as_str()).map(str::to_owned)
            })
            .collect();
        return parts.join("\n").trim().to_owned();
    }
    if let Some(s) = v.get("content").and_then(|x| x.as_str()) {
        return s.trim().to_owned();
    }
    if let Some(s) = v.get("text").and_then(|x| x.as_str()) {
        return s.trim().to_owned();
    }
    String::new()
}

pub fn list_sessions(limit: usize, include_archived: bool) -> Result<Vec<AgentSession>> {
    let controllable = resolve_binary("codebuddy").is_some();
    let running_ids = active_ps_session_ids();
    // Always load all rows so JSONL files whose WorkBuddy row is soft-deleted are properly marked archived.
    let wb_meta_map = load_workbuddy_db_sessions(limit.saturating_mul(3).max(80), true);
    let files = find_all_session_files();

    let mut by_id: HashMap<String, AgentSession> = HashMap::new();
    for file_entry in files.into_iter().take(limit.saturating_mul(4).max(120)) {
        let stem = file_entry
            .path
            .file_stem()
            .and_then(|s| s.to_str())
            .unwrap_or("");
        let wb_meta = wb_meta_map.get(stem);
        if let Some(sess) = summarize_session_file(&file_entry, &running_ids, wb_meta, controllable)
        {
            if sess.archived && !include_archived {
                continue;
            }
            match by_id.get(&sess.id) {
                Some(existing) if existing.updated_at_ms >= sess.updated_at_ms => {}
                _ => {
                    by_id.insert(sess.id.clone(), sess);
                }
            }
        }
    }

    // Also include active (or archived when requested) WorkBuddy DB sessions whose JSONL wasn't in the top scan window.
    for (id, meta) in wb_meta_map {
        if by_id.contains_key(&id) || meta.title.trim().is_empty() {
            continue;
        }
        if meta.archived && !include_archived {
            continue;
        }
        let clean_model = meta.model.as_deref().map(normalize_cli_model);
        by_id.insert(
            id.clone(),
            AgentSession {
                id,
                agent: AgentKind::Codebuddy,
                title: compact_title(&meta.title, 72),
                preview: compact_title(&meta.title, 140),
                cwd: meta.cwd,
                status: meta.status,
                model: clean_model,
                updated_at_ms: meta.updated_at_ms,
                message_count: 0,
                controllable,
                control_hint: if controllable {
                    None
                } else {
                    Some("codebuddy CLI not found in PATH".into())
                },
                context_usage: meta.context_usage,
                source: Some("workbuddy".into()),
                queued_count: 0,
                archived: meta.archived,
                live_focus: None,
            },
        );
    }

    let mut out: Vec<AgentSession> = by_id.into_values().collect();
    out.sort_by_key(|s| std::cmp::Reverse(s.updated_at_ms));
    out.truncate(limit);
    Ok(out)
}

/// Archive or restore a WorkBuddy session by toggling `deleted_at` in `~/.workbuddy/workbuddy.db`.
pub fn set_archived(session_id: &str, archived: bool) -> Result<bool> {
    let Ok(wb) = workbuddy_home() else {
        return Ok(false);
    };
    let db = wb.join("workbuddy.db");
    if !db.is_file() {
        return Ok(false);
    }
    let conn = Connection::open_with_flags(
        &db,
        OpenFlags::SQLITE_OPEN_READ_WRITE | OpenFlags::SQLITE_OPEN_NO_MUTEX,
    )
    .with_context(|| format!("failed to open WorkBuddy DB {}", db.display()))?;
    let _ = conn.busy_timeout(std::time::Duration::from_millis(2000));
    let deleted_at: Option<i64> = if archived {
        Some(chrono::Utc::now().timestamp_millis())
    } else {
        None
    };
    let updated = conn.execute(
        "UPDATE sessions SET deleted_at = ?1 WHERE id = ?2",
        rusqlite::params![deleted_at, session_id],
    )?;
    Ok(updated > 0)
}

fn find_session_file(session_id: &str) -> Option<SessionFileEntry> {
    find_all_session_files().into_iter().find(|f| {
        f.path
            .file_stem()
            .and_then(|s| s.to_str())
            .is_some_and(|stem| stem == session_id)
    })
}

pub fn get_session(session_id: &str, limit: usize) -> Result<SessionDetail> {
    let controllable = resolve_binary("codebuddy").is_some();
    let running_ids = active_ps_session_ids();
    let wb_meta_map = load_workbuddy_db_sessions(200, true);
    let wb_meta = wb_meta_map.get(session_id);

    let Some(file_entry) = find_session_file(session_id) else {
        if let Some(meta) = wb_meta {
            let clean_model = meta.model.as_deref().map(normalize_cli_model);
            return Ok(SessionDetail {
                session: AgentSession {
                    id: session_id.to_owned(),
                    agent: AgentKind::Codebuddy,
                    title: compact_title(&meta.title, 72),
                    preview: compact_title(&meta.title, 140),
                    cwd: meta.cwd.clone(),
                    status: meta.status,
                    model: clean_model,
                    updated_at_ms: meta.updated_at_ms,
                    message_count: 0,
                    controllable,
                    control_hint: None,
                    context_usage: meta.context_usage.clone(),
                    source: Some("workbuddy".into()),
                    queued_count: 0,
                    archived: meta.archived,
                    live_focus: None,
                },
                entries: Vec::new(),
                queued_prompts: Vec::new(),
                subscribed: false,
                has_more: false,
                pending_interaction: None,
                live_focus: None,
                task_steps: Vec::new(),
            });
        }
        bail!("CodeBuddy session '{session_id}' not found");
    };

    let mut session = summarize_session_file(&file_entry, &running_ids, wb_meta, controllable)
        .context("failed to read CodeBuddy session metadata")?;

    let file = File::open(&file_entry.path)?;
    let reader = StdBufReader::new(file);
    let mut all_entries = Vec::new();
    let mut task_steps: Vec<TaskStep> = Vec::new();
    for line in reader.lines().map_while(Result::ok) {
        if let Ok(v) = serde_json::from_str::<Value>(&line) {
            if v.get("type").and_then(|x| x.as_str()) == Some("function_call") {
                let fname = v.get("name").and_then(|x| x.as_str()).unwrap_or("");
                if let Some(steps) = parse_cb_todo_steps(fname, v.get("arguments")) {
                    task_steps = steps;
                }
            }
            all_entries.extend(parse_cb_line(&v));
        }
    }

    let mut pending_interaction = None;
    if session.status != SessionStatus::Running
        && let Some(last) = all_entries.last_mut()
        && let Some(ref mut inter) = last.interaction
    {
        inter.pending = true;
        pending_interaction = Some(inter.clone());
        session.status = SessionStatus::WaitingInput;
    }

    let has_more = all_entries.len() > limit;
    if has_more {
        let start = all_entries.len() - limit;
        all_entries = all_entries.split_off(start);
    }
    session.message_count = all_entries.len();
    let live_focus = if session.status == SessionStatus::Running {
        task_steps
            .iter()
            .find(|s| s.status == "in_progress")
            .map(|s| s.title.clone())
    } else {
        None
    };
    session.live_focus = live_focus.clone();
    Ok(SessionDetail {
        session,
        entries: all_entries,
        queued_prompts: Vec::new(),
        subscribed: false,
        has_more,
        pending_interaction,
        live_focus,
        task_steps,
    })
}

fn parse_cb_line(v: &Value) -> Vec<TranscriptEntry> {
    let mut out = Vec::new();
    let id = v
        .get("id")
        .and_then(|x| x.as_str())
        .map(str::to_owned)
        .unwrap_or_else(|| uuid::Uuid::new_v4().to_string());
    let ts = v.get("timestamp").and_then(|x| x.as_i64());
    let model = v
        .get("providerData")
        .and_then(|p| p.get("model"))
        .and_then(|x| x.as_str())
        .map(normalize_cli_model);

    match v.get("type").and_then(|x| x.as_str()).unwrap_or("") {
        "message" => {
            let role = v.get("role").and_then(|x| x.as_str()).unwrap_or("");
            let raw_text = extract_cb_content(v);
            let text = if role == "user" {
                clean_cb_user_text(&raw_text)
            } else {
                raw_text
            };
            if text.is_empty() {
                return out;
            }
            let kind = match role {
                "user" => EntryKind::User,
                "assistant" => EntryKind::Assistant,
                _ => EntryKind::System,
            };
            out.push(TranscriptEntry {
                id,
                kind,
                text,
                tool_name: None,
                tool_args: None,
                tool_output: None,
                status: v.get("status").and_then(|x| x.as_str()).map(str::to_owned),
                timestamp_ms: ts,
                model,
                interaction: None,
            });
        }
        "reasoning" => {
            let mut parts = Vec::new();
            if let Some(arr) = v.get("rawContent").and_then(|x| x.as_array()) {
                for item in arr {
                    if let Some(t) = item.get("text").and_then(|x| x.as_str()) {
                        parts.push(t.to_owned());
                    }
                }
            }
            if parts.is_empty()
                && let Some(t) = v
                    .get("providerData")
                    .and_then(|p| p.get("reasoning"))
                    .and_then(|x| x.as_str())
            {
                parts.push(t.to_owned());
            }
            let text = parts.join("\n").trim().to_owned();
            if !text.is_empty() {
                out.push(TranscriptEntry {
                    id,
                    kind: EntryKind::Thinking,
                    text: truncate_str(&text, 2000),
                    tool_name: None,
                    tool_args: None,
                    tool_output: None,
                    status: None,
                    timestamp_ms: ts,
                    model,
                    interaction: None,
                });
            }
        }
        "function_call" => {
            let name = v
                .get("name")
                .and_then(|x| x.as_str())
                .unwrap_or("Tool")
                .to_owned();
            if let Some(inter) = parse_cb_interaction(&name, v.get("arguments")) {
                let body = inter
                    .summary
                    .clone()
                    .or_else(|| {
                        let q = inter
                            .questions
                            .iter()
                            .enumerate()
                            .map(|(i, q)| format!("{}. {}", i + 1, q.question))
                            .collect::<Vec<_>>()
                            .join("\n");
                        (!q.is_empty()).then_some(q)
                    })
                    .unwrap_or_else(|| inter.title.clone());
                out.push(TranscriptEntry {
                    id,
                    kind: EntryKind::Assistant,
                    text: body,
                    tool_name: Some(name),
                    tool_args: None,
                    tool_output: None,
                    status: Some("waiting_input".into()),
                    timestamp_ms: ts,
                    model,
                    interaction: Some(inter),
                });
                return out;
            }
            if let Some(fc) =
                parse_cb_file_change(&id, &name, v.get("arguments"), ts, model.clone())
            {
                out.push(fc);
                return out;
            }
            let args = v
                .get("providerData")
                .and_then(|p| p.get("argumentsDisplayText"))
                .and_then(|x| x.as_str())
                .map(|s| truncate_str(s, 1500))
                .or_else(|| {
                    v.get("arguments").map(|a| {
                        if let Some(s) = a.as_str() {
                            truncate_str(s, 1500)
                        } else {
                            truncate_str(&a.to_string(), 1500)
                        }
                    })
                });
            let label = args
                .as_deref()
                .map(|a| compact_title(a, 100))
                .filter(|s| !s.is_empty())
                .unwrap_or_else(|| name.clone());
            out.push(TranscriptEntry {
                id,
                kind: EntryKind::ToolCall,
                text: label,
                tool_name: Some(name),
                tool_args: args,
                tool_output: None,
                status: Some("called".into()),
                timestamp_ms: ts,
                model,
                interaction: None,
            });
        }
        "function_call_result" => {
            let name = v
                .get("name")
                .and_then(|x| x.as_str())
                .unwrap_or("Tool")
                .to_owned();
            let output = v
                .get("output")
                .and_then(|o| o.get("text").or(Some(o)))
                .map(|x| {
                    if let Some(s) = x.as_str() {
                        truncate_str(s, 3000)
                    } else {
                        truncate_str(&x.to_string(), 3000)
                    }
                });
            out.push(TranscriptEntry {
                id,
                kind: EntryKind::ToolResult,
                text: format!("{name} result"),
                tool_name: Some(name),
                tool_args: None,
                tool_output: output,
                status: v.get("status").and_then(|x| x.as_str()).map(str::to_owned),
                timestamp_ms: ts,
                model,
                interaction: None,
            });
        }
        _ => {}
    }
    out
}

fn parse_cb_interaction(name: &str, raw_args: Option<&Value>) -> Option<AgentInteraction> {
    let lower = name.to_ascii_lowercase();
    let parsed_args = raw_args.map(|a| {
        if let Some(s) = a.as_str() {
            serde_json::from_str::<Value>(s).unwrap_or_else(|_| a.clone())
        } else {
            a.clone()
        }
    });
    if lower.contains("askuserquestion")
        || lower.contains("askuserforstructuredinput")
        || lower == "ask_user_question"
        || lower == "ask_question"
    {
        let args = parsed_args.as_ref()?;
        let arr = args.get("questions").and_then(|x| x.as_array())?;
        let mut questions = Vec::new();
        for item in arr {
            let q_text = item
                .get("question")
                .or_else(|| item.get("header"))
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
        if !questions.is_empty() {
            return Some(AgentInteraction {
                kind: "question".into(),
                title: "CodeBuddy Question".into(),
                summary: None,
                artifact_path: None,
                command_detail: None,
                questions,
                actions: Vec::new(),
                requires_desktop: false,
                pending: false,
            });
        }
    }
    if lower == "exitplanmode" || lower == "exit_plan_mode" {
        let summary = parsed_args
            .as_ref()
            .and_then(|a| a.get("plan").and_then(|x| x.as_str()))
            .map(|s| compact_title(s, 180));
        return Some(AgentInteraction {
            kind: "plan_review".into(),
            title: "Plan Ready to Proceed".into(),
            summary,
            artifact_path: None,
            command_detail: None,
            questions: Vec::new(),
            actions: vec![
                InteractionOption {
                    label: "Approve & Proceed".into(),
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
        });
    }
    None
}

/// Handle to pipe follow-up user turns directly into a live `codebuddy --input-format stream-json`
/// process so CodeBuddy's native session loop queues & executes them sequentially without respawning.
#[derive(Clone)]
pub struct LiveCodebuddyInput {
    tx: mpsc::UnboundedSender<(QueuedPrompt, String)>,
    pending: Arc<StdMutex<VecDeque<QueuedPrompt>>>,
}

impl LiveCodebuddyInput {
    pub fn enqueue(
        &self,
        display_prompt: String,
        effective_prompt: String,
        model: Option<String>,
    ) -> Result<QueuedPrompt> {
        let item = QueuedPrompt {
            id: uuid::Uuid::new_v4().to_string(),
            prompt: display_prompt,
            model,
            created_at_ms: chrono::Utc::now().timestamp_millis(),
            attachments: Vec::new(),
            source: Some("codebuddy".into()),
            removable: false,
            can_send_now: false,
        };
        if let Ok(mut q) = self.pending.lock() {
            q.push_back(item.clone());
        }
        if self.tx.send((item.clone(), effective_prompt)).is_err() {
            if let Ok(mut q) = self.pending.lock() {
                q.retain(|x| x.id != item.id);
            }
            bail!("live CodeBuddy stdin channel closed");
        }
        Ok(item)
    }

    pub fn pending_items(&self) -> Vec<QueuedPrompt> {
        self.pending
            .lock()
            .map(|q| q.iter().cloned().collect())
            .unwrap_or_default()
    }
}

pub struct SpawnedCodebuddyRun {
    pub child: Child,
    pub live_input: LiveCodebuddyInput,
    pub live_rx: mpsc::UnboundedReceiver<(QueuedPrompt, String)>,
}

fn parse_cb_todo_steps(name: &str, raw_args: Option<&Value>) -> Option<Vec<TaskStep>> {
    let lower = name.to_ascii_lowercase();
    if lower != "todowrite" && lower != "todo_write" {
        return None;
    }
    let parsed = raw_args.map(|a| {
        if let Some(s) = a.as_str() {
            serde_json::from_str::<Value>(s).unwrap_or_else(|_| a.clone())
        } else {
            a.clone()
        }
    })?;
    let arr = parsed.get("todos").and_then(|x| x.as_array())?;
    let mut out = Vec::new();
    for item in arr {
        let title = item
            .get("content")
            .or_else(|| item.get("title"))
            .and_then(|x| x.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty());
        let raw_st = item
            .get("status")
            .and_then(|x| x.as_str())
            .unwrap_or("pending");
        let status = match raw_st {
            "completed" | "done" => "done",
            "in_progress" | "inProgress" | "active" => "in_progress",
            "failed" => "failed",
            "cancelled" | "skipped" => "skipped",
            _ => "pending",
        };
        if let Some(t) = title {
            out.push(TaskStep {
                title: t.to_owned(),
                status: status.to_owned(),
            });
        }
    }
    (!out.is_empty()).then_some(out)
}

fn parse_cb_file_change(
    id: &str,
    name: &str,
    raw_args: Option<&Value>,
    ts: Option<i64>,
    model: Option<String>,
) -> Option<TranscriptEntry> {
    let lower = name.to_ascii_lowercase();
    if !matches!(lower.as_str(), "edit" | "write" | "replace_in_file") {
        return None;
    }
    let parsed = raw_args.map(|a| {
        if let Some(s) = a.as_str() {
            serde_json::from_str::<Value>(s).unwrap_or_else(|_| a.clone())
        } else {
            a.clone()
        }
    })?;
    let path = parsed
        .get("file_path")
        .or_else(|| parsed.get("path"))
        .and_then(|x| x.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty())?
        .to_owned();
    let short_name = path.replace('\\', "/");
    let display = short_name
        .rsplit('/')
        .take(2)
        .collect::<Vec<_>>()
        .into_iter()
        .rev()
        .collect::<Vec<_>>()
        .join("/");

    if lower == "write" {
        let content = parsed.get("content").and_then(|x| x.as_str()).unwrap_or("");
        let lines = content.lines().count();
        let mut diff = format!("--- /dev/null\n+++ {path}\n@@ -0,0 +1,{lines} @@\n");
        for l in content.lines().take(80) {
            diff.push('+');
            diff.push_str(l);
            diff.push('\n');
        }
        return Some(TranscriptEntry {
            id: id.to_owned(),
            kind: EntryKind::FileChange,
            text: format!("[write] {display} (+{lines})"),
            tool_name: Some("Write".into()),
            tool_args: Some(path),
            tool_output: Some(truncate_str(&diff, 4000)),
            status: Some("completed".into()),
            timestamp_ms: ts,
            model,
            interaction: None,
        });
    }

    let old = parsed
        .get("old_string")
        .or_else(|| parsed.get("old_str"))
        .and_then(|x| x.as_str())
        .unwrap_or("");
    let new = parsed
        .get("new_string")
        .or_else(|| parsed.get("new_str"))
        .and_then(|x| x.as_str())
        .unwrap_or("");
    let mut added = 0usize;
    let mut removed = 0usize;
    let mut diff = format!("--- {path}\n+++ {path}\n@@ edit @@\n");
    for l in old.lines() {
        removed += 1;
        if diff.len() < 3500 {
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
    Some(TranscriptEntry {
        id: id.to_owned(),
        kind: EntryKind::FileChange,
        text: format!("[edit] {display} (+{added} -{removed})"),
        tool_name: Some("Edit".into()),
        tool_args: Some(path),
        tool_output: Some(truncate_str(&diff, 4000)),
        status: Some("completed".into()),
        timestamp_ms: ts,
        model,
        interaction: None,
    })
}

pub fn spawn_run(
    session_id: Option<&str>,
    cwd: &str,
    model: Option<&str>,
    effort: Option<&str>,
    permission_mode: Option<&str>,
    extra_dirs: &[PathBuf],
) -> Result<SpawnedCodebuddyRun> {
    let bin = resolve_binary("codebuddy").context("codebuddy CLI not found in PATH")?;
    let mut cmd = tokio_command(&bin);
    cmd.env("PATH", augmented_path());
    crate::config::apply_proxy_env(&mut cmd);
    cmd.env("CODEBUDDY_SKIP_GIT_BASH_CHECK", "1");
    cmd.stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());

    // Determine whether this session lives in ~/.workbuddy so `--resume` finds it cleanly.
    let mut use_workbuddy_dir = false;
    let mut session_model: Option<String> = None;
    if let Some(sid) = session_id {
        if let Some(f) = find_session_file(sid) {
            use_workbuddy_dir = f.is_workbuddy;
        } else if load_workbuddy_db_sessions(200, true).contains_key(sid) {
            use_workbuddy_dir = true;
        }
        if let Ok(detail) = get_session(sid, 1) {
            session_model = detail.session.model;
        }
    } else if workbuddy_home()
        .map(|wb| wb.join("models.json").is_file() || wb.join("workbuddy.db").is_file())
        .unwrap_or(false)
        && !codebuddy_home()
            .map(|cb| cb.join("models.json").is_file())
            .unwrap_or(false)
    {
        use_workbuddy_dir = true;
    }

    if use_workbuddy_dir && let Ok(wb) = workbuddy_home() {
        cmd.env("CODEBUDDY_CONFIG_DIR", &wb);
        cmd.env("WORKBUDDY_CONFIG_DIR", &wb);
    }

    // Use native `--input-format stream-json --output-format stream-json` so follow-up messages
    // pipe directly into CodeBuddy's live session queue without respawning a separate process.
    cmd.args([
        "-p",
        "--input-format",
        "stream-json",
        "--output-format",
        "stream-json",
        "--verbose",
        "-y",
    ]);

    // Grant read access to any staged Redlander upload directories.
    if !extra_dirs.is_empty() {
        cmd.arg("--add-dir");
        for dir in extra_dirs {
            cmd.arg(dir);
        }
    }

    // Resolve model: explicit override > session's existing custom model > configured default custom model.
    let chosen_model = model
        .map(normalize_cli_model)
        .filter(|m| !m.is_empty())
        .or_else(|| {
            session_model
                .map(|m| normalize_cli_model(&m))
                .filter(|m| !m.is_empty())
        })
        .or_else(|| load_models().0);

    if let Some(m) = chosen_model
        && !m.is_empty()
    {
        cmd.args(["--model", &m]);
    }
    if let Some(eff) = effort
        && !eff.trim().is_empty()
    {
        cmd.args(["--effort", eff.trim()]);
    }
    if let Some(pm) = permission_mode
        && !pm.trim().is_empty()
    {
        cmd.args(["--permission-mode", pm.trim()]);
    }
    if let Some(id) = session_id {
        cmd.args(["--resume", id]);
    }

    if !cwd.trim().is_empty() && Path::new(cwd).is_dir() {
        cmd.current_dir(cwd);
    }

    let child = cmd.spawn().context("failed to spawn codebuddy")?;
    let (tx, rx) = mpsc::unbounded_channel();
    let handle = LiveCodebuddyInput {
        tx,
        pending: Arc::new(StdMutex::new(VecDeque::new())),
    };
    Ok(SpawnedCodebuddyRun {
        child,
        live_input: handle,
        live_rx: rx,
    })
}

async fn write_cb_user_turn(stdin: &mut tokio::process::ChildStdin, prompt: &str) -> Result<()> {
    let payload = json!({
        "type": "user",
        "message": {
            "role": "user",
            "content": prompt
        }
    });
    stdin.write_all(format!("{payload}\n").as_bytes()).await?;
    stdin.flush().await?;
    Ok(())
}

pub async fn stream_child(
    run: SpawnedCodebuddyRun,
    initial_prompt: String,
    initial_session_id: String,
    run_id: String,
    tx: broadcast::Sender<SessionStreamEvent>,
    mut cancel_rx: tokio::sync::oneshot::Receiver<()>,
) -> Result<bool> {
    let SpawnedCodebuddyRun {
        mut child,
        live_input,
        mut live_rx,
    } = run;
    let mut child_stdin = child.stdin.take();
    let stdout = child.stdout.take().context("missing codebuddy stdout")?;
    let stderr = child.stderr.take();
    let mut lines = BufReader::new(stdout).lines();

    let mut in_flight_turns: usize = 0;
    if let Some(ref mut stdin) = child_stdin {
        write_cb_user_turn(stdin, &initial_prompt)
            .await
            .context("failed to write initial prompt to codebuddy stdin")?;
        in_flight_turns = 1;
    }

    let mut current_session_id = initial_session_id;
    let _ = tx.send(SessionStreamEvent {
        agent: AgentKind::Codebuddy,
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
    let mut reported_error = false;
    let mut last_assistant_text = String::new();
    let mut latest_context: Option<ContextUsageInfo> = None;

    loop {
        tokio::select! {
            _ = &mut cancel_rx => {
                cancelled = true;
                drop(child_stdin.take());
                let _ = child.kill().await;
                break;
            }
            maybe_queued = live_rx.recv(), if child_stdin.is_some() => {
                if let Some((_item, effective_prompt)) = maybe_queued
                    && let Some(ref mut stdin) = child_stdin
                    && write_cb_user_turn(stdin, &effective_prompt).await.is_ok()
                {
                    in_flight_turns = in_flight_turns.saturating_add(1);
                }
            }
            line = lines.next_line() => {
                match line {
                    Ok(Some(raw)) => {
                        let trimmed = raw.trim();
                        if trimmed.is_empty() {
                            continue;
                        }
                        if let Ok(v) = serde_json::from_str::<Value>(trimmed) {
                            if let Some(sid) = v.get("session_id").or_else(|| v.get("sessionId")).and_then(|x| x.as_str())
                                && sid != current_session_id
                            {
                                current_session_id = sid.to_owned();
                                let _ = tx.send(SessionStreamEvent {
                                    agent: AgentKind::Codebuddy,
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
                            }

                            if let Some(ctx) = extract_stream_context_usage(&v) {
                                latest_context = Some(ctx.clone());
                                let _ = tx.send(SessionStreamEvent {
                                    agent: AgentKind::Codebuddy,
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

                            let ev_ty = v.get("type").and_then(|x| x.as_str()).unwrap_or("");

                            // Surface top-level stream-json `error` events explicitly.
                            if ev_ty == "error"
                                && let Some(err_msg) = v.get("error").and_then(|x| x.as_str())
                            {
                                reported_error = true;
                                let _ = tx.send(SessionStreamEvent {
                                    agent: AgentKind::Codebuddy,
                                    session_id: current_session_id.clone(),
                                    run_id: Some(run_id.clone()),
                                    event_type: "error".into(),
                                    entry: None,
                                    delta_text: None,
                                    status: Some(SessionStatus::Error),
                                    error: Some(err_msg.to_owned()),
                                    context_usage: latest_context.clone(),
                                    queued_prompts: None,
                                    pending_interaction: None,
                                    live_focus: None,
                                    task_steps: None,
                                });
                                child_stdin = None;
                                continue;
                            }

                            // Surface structured `result` errors explicitly (e.g. auth required / quota exceeded).
                            if ev_ty == "result" {
                                // Drain any buffered live_rx inputs that arrived right before `result`.
                                while let Ok((_item, eff)) = live_rx.try_recv() {
                                    if let Some(ref mut stdin) = child_stdin
                                        && write_cb_user_turn(stdin, &eff).await.is_ok()
                                    {
                                        in_flight_turns = in_flight_turns.saturating_add(1);
                                    }
                                }
                                in_flight_turns = in_flight_turns.saturating_sub(1);

                                if v.get("is_error").and_then(|x| x.as_bool()).unwrap_or(false) {
                                    let err_msg = v
                                        .get("errors")
                                        .and_then(|e| e.as_array())
                                        .map(|arr| {
                                            arr.iter()
                                                .filter_map(|x| x.as_str())
                                                .collect::<Vec<_>>()
                                                .join("\n")
                                        })
                                        .filter(|s| !s.trim().is_empty())
                                        .or_else(|| {
                                            v.get("result")
                                                .and_then(|x| x.as_str())
                                                .map(str::to_owned)
                                        })
                                        .unwrap_or_else(|| "CodeBuddy execution failed".into());
                                    reported_error = true;
                                    let _ = tx.send(SessionStreamEvent {
                                        agent: AgentKind::Codebuddy,
                                        session_id: current_session_id.clone(),
                                        run_id: Some(run_id.clone()),
                                        event_type: "error".into(),
                                        entry: None,
                                        delta_text: None,
                                        status: Some(SessionStatus::Error),
                                        error: Some(err_msg),
                                        context_usage: latest_context.clone(),
                                        queued_prompts: None,
                                        pending_interaction: None,
                                        live_focus: None,
                                        task_steps: None,
                                    });
                                    child_stdin = None;
                                    continue;
                                }

                                for entry in parse_cb_stream_events(&v, &mut last_assistant_text) {
                                    let _ = tx.send(SessionStreamEvent {
                                        agent: AgentKind::Codebuddy,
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

                                if in_flight_turns > 0 {
                                    // Next natively-queued turn is starting inside CodeBuddy!
                                    let popped = live_input
                                        .pending
                                        .lock()
                                        .ok()
                                        .and_then(|mut q| q.pop_front());
                                    let remaining = live_input.pending_items();
                                    let _ = tx.send(SessionStreamEvent {
                                        agent: AgentKind::Codebuddy,
                                        session_id: current_session_id.clone(),
                                        run_id: Some(run_id.clone()),
                                        event_type: "queue.updated".into(),
                                        entry: None,
                                        delta_text: None,
                                        status: Some(SessionStatus::Running),
                                        error: None,
                                        context_usage: latest_context.clone(),
                                        queued_prompts: Some(remaining),
                                        pending_interaction: None,
                                        live_focus: None,
                                        task_steps: None,
                                    });
                                    if let Some(next_item) = popped {
                                        let _ = tx.send(SessionStreamEvent {
                                            agent: AgentKind::Codebuddy,
                                            session_id: current_session_id.clone(),
                                            run_id: Some(run_id.clone()),
                                            event_type: "entry".into(),
                                            entry: Some(crate::adapters::user_entry(&next_item.prompt)),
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
                                    last_assistant_text.clear();
                                } else {
                                    // All turns done -> close stdin cleanly so CodeBuddy exits gracefully.
                                    child_stdin = None;
                                }
                                continue;
                            }

                            for entry in parse_cb_stream_events(&v, &mut last_assistant_text) {
                                let _ = tx.send(SessionStreamEvent {
                                    agent: AgentKind::Codebuddy,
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
                        } else {
                            let _ = tx.send(SessionStreamEvent {
                                agent: AgentKind::Codebuddy,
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
            agent: AgentKind::Codebuddy,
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
    } else if reported_error {
        // Error event already sent from structured stream-json `result`.
    } else if status.success() {
        let _ = tx.send(SessionStreamEvent {
            agent: AgentKind::Codebuddy,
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
        let err_msg = if stderr_text.trim().is_empty() {
            format!("codebuddy exited with status {status}")
        } else {
            truncate_str(stderr_text.trim(), 1000)
        };
        let _ = tx.send(SessionStreamEvent {
            agent: AgentKind::Codebuddy,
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

fn extract_stream_context_usage(v: &Value) -> Option<ContextUsageInfo> {
    let meta = v.get("_meta");
    let ctx_used = meta
        .and_then(|m| m.get("codebuddy.ai/contextUsed"))
        .and_then(|x| x.as_u64());
    let usage = v.get("usage").or_else(|| {
        meta.and_then(|m| m.get("codebuddy.ai/turnUsage"))
            .and_then(|t| t.get("total"))
            .and_then(|t| t.get("usage"))
    });
    let input = usage
        .and_then(|u| u.get("input_tokens"))
        .and_then(|x| x.as_u64())
        .unwrap_or(0);
    let output = usage
        .and_then(|u| u.get("output_tokens"))
        .and_then(|x| x.as_u64());
    let cached = usage
        .and_then(|u| u.get("cache_read_input_tokens"))
        .and_then(|x| x.as_u64());

    let max_tokens = v
        .get("modelUsage")
        .and_then(|m| m.as_object())
        .and_then(|obj| obj.values().next())
        .and_then(|m| m.get("contextWindow"))
        .and_then(|x| x.as_u64());

    let used_tokens = ctx_used.unwrap_or(input);
    if used_tokens == 0 && max_tokens.is_none() {
        return None;
    }
    Some(ContextUsageInfo {
        used_tokens,
        max_tokens,
        total_tokens: Some(used_tokens + output.unwrap_or(0)),
        cached_tokens: cached,
        output_tokens: output,
        credits_used: None,
    })
}

fn parse_cb_stream_events(v: &Value, last_assistant_text: &mut String) -> Vec<TranscriptEntry> {
    let legacy = parse_cb_line(v);
    if !legacy.is_empty() {
        return legacy;
    }

    let mut out = Vec::new();
    let now_ms = chrono::Utc::now().timestamp_millis();
    match v.get("type").and_then(|x| x.as_str()).unwrap_or("") {
        "assistant" => {
            let Some(msg) = v.get("message") else {
                return out;
            };
            let base_id = v
                .get("uuid")
                .or_else(|| msg.get("id"))
                .and_then(|x| x.as_str())
                .map(str::to_owned)
                .unwrap_or_else(|| uuid::Uuid::new_v4().to_string());
            let model = msg
                .get("model")
                .and_then(|x| x.as_str())
                .map(normalize_cli_model);

            if let Some(arr) = msg.get("content").and_then(|x| x.as_array()) {
                for (i, block) in arr.iter().enumerate() {
                    match block.get("type").and_then(|x| x.as_str()).unwrap_or("") {
                        "thinking" => {
                            let txt = block
                                .get("thinking")
                                .or_else(|| block.get("text"))
                                .and_then(|x| x.as_str())
                                .unwrap_or("")
                                .trim();
                            if !txt.is_empty() {
                                out.push(TranscriptEntry {
                                    id: format!("{base_id}-think-{i}"),
                                    kind: EntryKind::Thinking,
                                    text: truncate_str(txt, 2000),
                                    tool_name: None,
                                    tool_args: None,
                                    tool_output: None,
                                    status: None,
                                    timestamp_ms: Some(now_ms),
                                    model: model.clone(),
                                    interaction: None,
                                });
                            }
                        }
                        "tool_use" => {
                            let name = block
                                .get("name")
                                .and_then(|x| x.as_str())
                                .unwrap_or("Tool")
                                .to_owned();
                            let args = block
                                .get("input")
                                .map(|a| truncate_str(&a.to_string(), 1500));
                            let label = args
                                .as_deref()
                                .map(|a| compact_title(a, 100))
                                .filter(|s| !s.is_empty())
                                .unwrap_or_else(|| name.clone());
                            out.push(TranscriptEntry {
                                id: block
                                    .get("id")
                                    .and_then(|x| x.as_str())
                                    .map(str::to_owned)
                                    .unwrap_or_else(|| format!("{base_id}-tool-{i}")),
                                kind: EntryKind::ToolCall,
                                text: label,
                                tool_name: Some(name),
                                tool_args: args,
                                tool_output: None,
                                status: Some("running".into()),
                                timestamp_ms: Some(now_ms),
                                model: model.clone(),
                                interaction: None,
                            });
                        }
                        "text" | "output_text" => {
                            let txt = block
                                .get("text")
                                .and_then(|x| x.as_str())
                                .unwrap_or("")
                                .trim();
                            if !txt.is_empty() {
                                *last_assistant_text = txt.to_owned();
                                out.push(TranscriptEntry {
                                    id: format!("{base_id}-text-{i}"),
                                    kind: EntryKind::Assistant,
                                    text: txt.to_owned(),
                                    tool_name: None,
                                    tool_args: None,
                                    tool_output: None,
                                    status: None,
                                    timestamp_ms: Some(now_ms),
                                    model: model.clone(),
                                    interaction: None,
                                });
                            }
                        }
                        _ => {}
                    }
                }
            }
        }
        "user" => {
            if let Some(arr) = v
                .get("message")
                .and_then(|m| m.get("content"))
                .and_then(|x| x.as_array())
            {
                for (i, block) in arr.iter().enumerate() {
                    if block.get("type").and_then(|x| x.as_str()) == Some("tool_result") {
                        let output = block
                            .get("content")
                            .map(|c| {
                                if let Some(s) = c.as_str() {
                                    truncate_str(s, 2500)
                                } else {
                                    truncate_str(&c.to_string(), 2500)
                                }
                            })
                            .unwrap_or_default();
                        let is_err = block
                            .get("is_error")
                            .and_then(|x| x.as_bool())
                            .unwrap_or(false);
                        out.push(TranscriptEntry {
                            id: format!("cb-toolres-{now_ms}-{i}"),
                            kind: EntryKind::ToolResult,
                            text: compact_title(&output, 100),
                            tool_name: Some("ToolResult".into()),
                            tool_args: None,
                            tool_output: Some(output),
                            status: Some(if is_err { "error" } else { "completed" }.into()),
                            timestamp_ms: Some(now_ms),
                            model: None,
                            interaction: None,
                        });
                    }
                }
            }
        }
        "result" => {
            let text = v
                .get("result")
                .and_then(|x| x.as_str())
                .unwrap_or("")
                .trim();
            if !text.is_empty() && text != last_assistant_text.trim() {
                *last_assistant_text = text.to_owned();
                out.push(TranscriptEntry {
                    id: v
                        .get("uuid")
                        .and_then(|x| x.as_str())
                        .map(str::to_owned)
                        .unwrap_or_else(|| uuid::Uuid::new_v4().to_string()),
                    kind: EntryKind::Assistant,
                    text: text.to_owned(),
                    tool_name: None,
                    tool_args: None,
                    tool_output: None,
                    status: Some("completed".into()),
                    timestamp_ms: Some(now_ms),
                    model: None,
                    interaction: None,
                });
            }
        }
        _ => {}
    }
    out
}
