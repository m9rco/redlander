//! Local Codex CLI & SQLite thread store adapter.

use crate::config::{augmented_path, resolve_binary};
use anyhow::{Context, Result, bail};
use redlander_core::protocol::{
    AgentKind, AgentRuntimeInfo, AgentSession, EntryKind, SessionDetail, SessionStatus,
    SessionStreamEvent, TranscriptEntry,
};
use rusqlite::{Connection, OpenFlags};
use serde_json::Value;
use std::{
    path::{Path, PathBuf},
    process::Stdio,
};
use tokio::{
    io::{AsyncBufReadExt, BufReader},
    process::{Child, Command},
    sync::broadcast,
};

fn codex_home() -> Result<PathBuf> {
    if let Ok(v) = std::env::var("CODEX_HOME")
        && !v.trim().is_empty()
    {
        return Ok(PathBuf::from(v));
    }
    let home = std::env::var("HOME").context("HOME not set")?;
    Ok(PathBuf::from(home).join(".codex"))
}

pub fn detect() -> AgentRuntimeInfo {
    let bin = resolve_binary("codex");
    let version = bin.as_ref().and_then(|p| {
        std::process::Command::new(p)
            .arg("--version")
            .env("PATH", augmented_path())
            .output()
            .ok()
            .filter(|o| o.status.success())
            .map(|o| String::from_utf8_lossy(&o.stdout).trim().to_owned())
    });

    let has_state = codex_home()
        .map(|h| h.join("state_5.sqlite").exists() || h.join("session_index.jsonl").exists())
        .unwrap_or(false);

    AgentRuntimeInfo {
        agent: AgentKind::Codex,
        display_name: "Codex".into(),
        installed: bin.is_some() || has_state,
        controllable: bin.is_some(),
        version,
        detail: bin.map(|p| p.display().to_string()),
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
    let conn = open_ro(&state_db)?;

    // Check which threads have an in-progress turn in thread_history_1.sqlite if present.
    let running_threads = load_running_thread_ids(&home.join("thread_history_1.sqlite"));

    let sql = if include_archived {
        "SELECT id, COALESCE(NULLIF(name,''), NULLIF(title,''), NULLIF(preview,''), first_user_message, id) AS display_title,
                COALESCE(NULLIF(preview,''), first_user_message, title, '') AS preview_text,
                cwd, COALESCE(updated_at_ms, updated_at * 1000) AS ts_ms, model
         FROM threads
         WHERE source NOT LIKE '{\"subagent\":%'
         ORDER BY ts_ms DESC
         LIMIT ?1"
    } else {
        "SELECT id, COALESCE(NULLIF(name,''), NULLIF(title,''), NULLIF(preview,''), first_user_message, id) AS display_title,
                COALESCE(NULLIF(preview,''), first_user_message, title, '') AS preview_text,
                cwd, COALESCE(updated_at_ms, updated_at * 1000) AS ts_ms, model
         FROM threads
         WHERE archived = 0 AND source NOT LIKE '{\"subagent\":%'
         ORDER BY ts_ms DESC
         LIMIT ?1"
    };

    let mut stmt = conn.prepare(sql)?;
    let rows = stmt.query_map([limit as i64], |row| {
        let id: String = row.get(0)?;
        let raw_title: String = row.get(1)?;
        let raw_preview: String = row.get(2)?;
        let cwd: String = row.get(3)?;
        let updated_at_ms: i64 = row.get(4)?;
        let model: Option<String> = row.get(5)?;
        let status = if running_threads.contains(&id) {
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
        })
    })?;

    let mut out = Vec::new();
    for r in rows {
        out.push(r?);
    }
    Ok(out)
}

fn load_running_thread_ids(history_db: &Path) -> std::collections::HashSet<String> {
    let mut set = std::collections::HashSet::new();
    let Ok(conn) = open_ro(history_db) else {
        return set;
    };
    let Ok(mut stmt) = conn.prepare(
        "SELECT DISTINCT thread_id FROM thread_turns WHERE status IN ('in_progress', 'running', 'inProgress')",
    ) else {
        return set;
    };
    if let Ok(rows) = stmt.query_map([], |row| row.get::<_, String>(0)) {
        for id in rows.flatten() {
            set.insert(id);
        }
    }
    set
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
        });
    }
    Ok(sessions)
}

pub fn get_session(session_id: &str, limit: usize) -> Result<SessionDetail> {
    let home = codex_home()?;
    let sessions = list_sessions(200, true)?;
    let mut session = sessions
        .into_iter()
        .find(|s| s.id == session_id)
        .unwrap_or(AgentSession {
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
        });

    let history_db = home.join("thread_history_1.sqlite");
    let mut entries = Vec::new();
    if history_db.exists()
        && let Ok(conn) = open_ro(&history_db)
    {
        let mut stmt = conn.prepare(
            "SELECT item_id, item_type, item_json, created_at_ms
             FROM (
                 SELECT item_id, item_type, item_json, created_at_ms, rollout_ordinal
                 FROM thread_items
                 WHERE thread_id = ?1
                 ORDER BY rollout_ordinal DESC
                 LIMIT ?2
             )
             ORDER BY rollout_ordinal ASC",
        )?;
        let rows = stmt.query_map(rusqlite::params![session_id, limit as i64], |row| {
            Ok((
                row.get::<_, String>(0)?,
                row.get::<_, String>(1)?,
                row.get::<_, String>(2)?,
                row.get::<_, i64>(3)?,
            ))
        })?;

        for row in rows {
            let (item_id, item_type, item_json, created_at_ms) = row?;
            if let Some(entry) = parse_codex_item(&item_id, &item_type, &item_json, created_at_ms) {
                entries.push(entry);
            }
        }
    }

    session.message_count = entries.len();
    Ok(SessionDetail { session, entries })
}

fn parse_codex_item(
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
            })
        }
        "fileChange" | "file_change" => {
            let mut summary = Vec::new();
            let mut diffs = Vec::new();
            if let Some(changes) = v.get("changes").and_then(|x| x.as_array()) {
                for ch in changes {
                    let path = ch.get("path").and_then(|x| x.as_str()).unwrap_or("file");
                    let kind = ch
                        .get("kind")
                        .and_then(|k| k.get("type").or(Some(k)))
                        .and_then(|x| x.as_str())
                        .unwrap_or("edit");
                    summary.push(format!("[{kind}] {path}"));
                    if let Some(diff) = ch.get("diff").and_then(|x| x.as_str()) {
                        diffs.push(format!("--- {path}\n{}", truncate_str(diff, 1500)));
                    }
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
                tool_args: None,
                tool_output: if diffs.is_empty() {
                    None
                } else {
                    Some(truncate_str(&diffs.join("\n\n"), 4000))
                },
                status: v.get("status").and_then(|x| x.as_str()).map(str::to_owned),
                timestamp_ms: Some(created_at_ms),
                model: None,
            })
        }
        "mcpToolCall" | "mcp_tool_call" | "webSearch" | "web_search" | "collabAgentToolCall" => {
            let name = v
                .get("tool")
                .or_else(|| v.get("name"))
                .and_then(|x| x.as_str())
                .unwrap_or(ty)
                .to_owned();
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
                text: name.clone(),
                tool_name: Some(name),
                tool_args: args,
                tool_output: output,
                status: v.get("status").and_then(|x| x.as_str()).map(str::to_owned),
                timestamp_ms: Some(created_at_ms),
                model: None,
            })
        }
        _ => None,
    }
}

/// Spawn a live Codex run (`exec --json` for new session, `exec resume --json` for existing).
pub fn spawn_run(
    session_id: Option<&str>,
    cwd: &str,
    prompt: &str,
    model: Option<&str>,
) -> Result<Child> {
    let bin = resolve_binary("codex").context("codex CLI not found in PATH")?;
    let mut cmd = Command::new(bin);
    cmd.env("PATH", augmented_path());
    cmd.stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());

    if let Some(id) = session_id {
        cmd.args(["exec", "resume", "--json", "--skip-git-repo-check"]);
        if let Some(m) = model
            && !m.trim().is_empty()
        {
            cmd.args(["-m", m]);
        }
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
) -> Result<()> {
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
                                });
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
                                if let Some(entry) = parse_codex_item(&item_id, item_ty, &item.to_string(), now_ms) {
                                    let _ = tx.send(SessionStreamEvent {
                                        agent: AgentKind::Codex,
                                        session_id: current_session_id.clone(),
                                        run_id: Some(run_id.clone()),
                                        event_type: "entry".into(),
                                        entry: Some(entry),
                                        delta_text: None,
                                        status: Some(SessionStatus::Running),
                                        error: None,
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
                                let _ = tx.send(SessionStreamEvent {
                                    agent: AgentKind::Codex,
                                    session_id: current_session_id.clone(),
                                    run_id: Some(run_id.clone()),
                                    event_type: "error".into(),
                                    entry: None,
                                    delta_text: None,
                                    status: Some(SessionStatus::Error),
                                    error: Some(msg),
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
            }),
            delta_text: None,
            status: Some(SessionStatus::Idle),
            error: None,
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
        });
    } else {
        let err_msg = if stderr_text.trim().is_empty() {
            format!("codex exited with status {status}")
        } else {
            truncate_str(stderr_text.trim(), 1000)
        };
        let _ = tx.send(SessionStreamEvent {
            agent: AgentKind::Codex,
            session_id: current_session_id,
            run_id: Some(run_id),
            event_type: "error".into(),
            entry: None,
            delta_text: None,
            status: Some(SessionStatus::Error),
            error: Some(err_msg),
        });
    }
    Ok(())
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
