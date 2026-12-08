//! Local CodeBuddy CLI (`codebuddy` / `cbc`) & JSONL session adapter.

use crate::{
    adapters::codex::{compact_title, truncate_str},
    config::{augmented_path, resolve_binary},
};
use anyhow::{Context, Result, bail};
use redlander_core::protocol::{
    AgentKind, AgentRuntimeInfo, AgentSession, EntryKind, SessionDetail, SessionStatus,
    SessionStreamEvent, TranscriptEntry,
};
use serde_json::Value;
use std::{
    collections::HashSet,
    fs::{self, File},
    io::{BufRead, BufReader as StdBufReader},
    path::{Path, PathBuf},
    process::Stdio,
    time::UNIX_EPOCH,
};
use tokio::{
    io::{AsyncBufReadExt, BufReader},
    process::{Child, Command},
    sync::broadcast,
};

fn codebuddy_home() -> Result<PathBuf> {
    let home = std::env::var("HOME").context("HOME not set")?;
    Ok(PathBuf::from(home).join(".codebuddy"))
}

pub fn detect() -> AgentRuntimeInfo {
    let bin = resolve_binary("codebuddy");
    let version = bin.as_ref().and_then(|p| {
        std::process::Command::new(p)
            .arg("--version")
            .env("PATH", augmented_path())
            .output()
            .ok()
            .filter(|o| o.status.success())
            .map(|o| String::from_utf8_lossy(&o.stdout).trim().to_owned())
    });
    let has_projects = codebuddy_home()
        .map(|h| h.join("projects").is_dir())
        .unwrap_or(false);

    AgentRuntimeInfo {
        agent: AgentKind::Codebuddy,
        display_name: "CodeBuddy".into(),
        installed: bin.is_some() || has_projects,
        controllable: bin.is_some(),
        version,
        detail: bin.map(|p| p.display().to_string()),
    }
}

fn active_ps_session_ids() -> HashSet<String> {
    let mut ids = HashSet::new();
    let Some(bin) = resolve_binary("codebuddy") else {
        return ids;
    };
    let Ok(out) = std::process::Command::new(bin)
        .args(["ps", "--json"])
        .env("PATH", augmented_path())
        .output()
    else {
        return ids;
    };
    if !out.status.success() {
        return ids;
    }
    let Ok(v) = serde_json::from_slice::<Value>(&out.stdout) else {
        return ids;
    };
    if let Some(arr) = v.as_array() {
        for item in arr {
            for k in ["sessionId", "session_id", "id"] {
                if let Some(id) = item.get(k).and_then(|x| x.as_str()) {
                    ids.insert(id.to_owned());
                }
            }
        }
    }
    ids
}

fn find_all_session_files() -> Result<Vec<(PathBuf, i64)>> {
    let projects_dir = codebuddy_home()?.join("projects");
    if !projects_dir.is_dir() {
        return Ok(Vec::new());
    }
    let mut files = Vec::new();
    for proj in fs::read_dir(&projects_dir)? {
        let Ok(proj) = proj else { continue };
        let path = proj.path();
        if !path.is_dir() {
            continue;
        }
        let Ok(entries) = fs::read_dir(&path) else {
            continue;
        };
        for entry in entries.flatten() {
            let p = entry.path();
            if p.extension().and_then(|e| e.to_str()) == Some("jsonl") {
                let mtime_ms = entry
                    .metadata()
                    .ok()
                    .and_then(|m| m.modified().ok())
                    .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
                    .map(|d| d.as_millis() as i64)
                    .unwrap_or(0);
                files.push((p, mtime_ms));
            }
        }
    }
    files.sort_by_key(|a| std::cmp::Reverse(a.1));
    Ok(files)
}

fn summarize_session_file(
    path: &Path,
    mtime_ms: i64,
    running_ids: &HashSet<String>,
    controllable: bool,
) -> Option<AgentSession> {
    let file = File::open(path).ok()?;
    let reader = StdBufReader::new(file);

    let fallback_id = path.file_stem()?.to_string_lossy().into_owned();
    let mut session_id = fallback_id.clone();
    let mut cwd = String::new();
    let mut ai_title: Option<String> = None;
    let mut first_user: Option<String> = None;
    let mut last_preview: Option<String> = None;
    let mut model: Option<String> = None;
    let mut latest_ts = mtime_ms;
    let mut count = 0usize;

    for line in reader.lines().map_while(Result::ok) {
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
        if model.is_none()
            && let Some(m) = v
                .get("providerData")
                .and_then(|p| p.get("model"))
                .and_then(|x| x.as_str())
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
            "message" => {
                let role = v.get("role").and_then(|x| x.as_str()).unwrap_or("");
                let text = extract_cb_content(&v);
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

    let raw_title = ai_title
        .or(first_user)
        .unwrap_or_else(|| fallback_id.clone());
    let raw_preview = last_preview.unwrap_or_else(|| raw_title.clone());
    let status = if running_ids.contains(&session_id) {
        SessionStatus::Running
    } else {
        SessionStatus::Idle
    };

    Some(AgentSession {
        id: session_id,
        agent: AgentKind::Codebuddy,
        title: compact_title(&raw_title, 72),
        preview: compact_title(&raw_preview, 140),
        cwd,
        status,
        model,
        updated_at_ms: latest_ts,
        message_count: count,
        controllable,
        control_hint: if controllable {
            None
        } else {
            Some("codebuddy CLI not found in PATH".into())
        },
    })
}

fn extract_cb_content(v: &Value) -> String {
    if let Some(arr) = v.get("content").and_then(|x| x.as_array()) {
        let parts: Vec<String> = arr
            .iter()
            .filter_map(|item| item.get("text").and_then(|x| x.as_str()).map(str::to_owned))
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

pub fn list_sessions(limit: usize) -> Result<Vec<AgentSession>> {
    let controllable = resolve_binary("codebuddy").is_some();
    let running_ids = active_ps_session_ids();
    let files = find_all_session_files()?;
    let mut out = Vec::new();
    for (path, mtime_ms) in files.into_iter().take(limit.saturating_mul(2)) {
        if out.len() >= limit {
            break;
        }
        if let Some(sess) = summarize_session_file(&path, mtime_ms, &running_ids, controllable) {
            out.push(sess);
        }
    }
    Ok(out)
}

pub fn get_session(session_id: &str, limit: usize) -> Result<SessionDetail> {
    let controllable = resolve_binary("codebuddy").is_some();
    let running_ids = active_ps_session_ids();
    let files = find_all_session_files()?;

    let found = files.into_iter().find(|(p, _)| {
        p.file_stem()
            .and_then(|s| s.to_str())
            .is_some_and(|stem| stem == session_id)
    });

    let Some((path, mtime_ms)) = found else {
        bail!("CodeBuddy session '{session_id}' not found");
    };

    let mut session = summarize_session_file(&path, mtime_ms, &running_ids, controllable)
        .context("failed to read CodeBuddy session metadata")?;

    let file = File::open(&path)?;
    let reader = StdBufReader::new(file);
    let mut all_entries = Vec::new();
    for line in reader.lines().map_while(Result::ok) {
        if let Ok(v) = serde_json::from_str::<Value>(&line)
            && let Some(entry) = parse_cb_line(&v)
        {
            all_entries.push(entry);
        }
    }

    if all_entries.len() > limit {
        let start = all_entries.len() - limit;
        all_entries = all_entries.split_off(start);
    }
    session.message_count = all_entries.len();
    Ok(SessionDetail {
        session,
        entries: all_entries,
    })
}

fn parse_cb_line(v: &Value) -> Option<TranscriptEntry> {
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
        .map(str::to_owned);

    match v.get("type").and_then(|x| x.as_str()).unwrap_or("") {
        "message" => {
            let role = v.get("role").and_then(|x| x.as_str()).unwrap_or("");
            let text = extract_cb_content(v);
            if text.is_empty() {
                return None;
            }
            let kind = match role {
                "user" => EntryKind::User,
                "assistant" => EntryKind::Assistant,
                _ => EntryKind::System,
            };
            Some(TranscriptEntry {
                id,
                kind,
                text,
                tool_name: None,
                tool_args: None,
                tool_output: None,
                status: v.get("status").and_then(|x| x.as_str()).map(str::to_owned),
                timestamp_ms: ts,
                model,
            })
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
            let text = parts.join("\n").trim().to_owned();
            if text.is_empty() {
                return None;
            }
            Some(TranscriptEntry {
                id,
                kind: EntryKind::Thinking,
                text: truncate_str(&text, 2000),
                tool_name: None,
                tool_args: None,
                tool_output: None,
                status: None,
                timestamp_ms: ts,
                model,
            })
        }
        "function_call" => {
            let name = v
                .get("name")
                .and_then(|x| x.as_str())
                .unwrap_or("Tool")
                .to_owned();
            let args = v.get("arguments").map(|a| {
                if let Some(s) = a.as_str() {
                    truncate_str(s, 1500)
                } else {
                    truncate_str(&a.to_string(), 1500)
                }
            });
            Some(TranscriptEntry {
                id,
                kind: EntryKind::ToolCall,
                text: name.clone(),
                tool_name: Some(name),
                tool_args: args,
                tool_output: None,
                status: Some("called".into()),
                timestamp_ms: ts,
                model,
            })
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
            Some(TranscriptEntry {
                id,
                kind: EntryKind::ToolResult,
                text: format!("{name} result"),
                tool_name: Some(name),
                tool_args: None,
                tool_output: output,
                status: v.get("status").and_then(|x| x.as_str()).map(str::to_owned),
                timestamp_ms: ts,
                model,
            })
        }
        _ => None,
    }
}

pub fn spawn_run(
    session_id: Option<&str>,
    cwd: &str,
    prompt: &str,
    model: Option<&str>,
) -> Result<Child> {
    let bin = resolve_binary("codebuddy").context("codebuddy CLI not found in PATH")?;
    let mut cmd = Command::new(bin);
    cmd.env("PATH", augmented_path());
    cmd.stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());

    cmd.args(["-p", "--output-format", "stream-json", "--verbose"]);
    if let Some(m) = model
        && !m.trim().is_empty()
    {
        cmd.args(["--model", m]);
    }
    if let Some(id) = session_id {
        cmd.args(["--resume", id]);
    }
    cmd.arg(prompt);

    if !cwd.trim().is_empty() && Path::new(cwd).is_dir() {
        cmd.current_dir(cwd);
    }

    cmd.spawn().context("failed to spawn codebuddy")
}

pub async fn stream_child(
    mut child: Child,
    initial_session_id: String,
    run_id: String,
    tx: broadcast::Sender<SessionStreamEvent>,
    mut cancel_rx: tokio::sync::oneshot::Receiver<()>,
) -> Result<()> {
    let stdout = child.stdout.take().context("missing codebuddy stdout")?;
    let stderr = child.stderr.take();
    let mut lines = BufReader::new(stdout).lines();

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
                                });
                            }

                            if let Some(entry) = parse_cb_stream_event(&v) {
                                let _ = tx.send(SessionStreamEvent {
                                    agent: AgentKind::Codebuddy,
                                    session_id: current_session_id.clone(),
                                    run_id: Some(run_id.clone()),
                                    event_type: "entry".into(),
                                    entry: Some(entry),
                                    delta_text: None,
                                    status: Some(SessionStatus::Running),
                                    error: None,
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
            }),
            delta_text: None,
            status: Some(SessionStatus::Idle),
            error: None,
        });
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
        });
    }
    Ok(())
}

fn parse_cb_stream_event(v: &Value) -> Option<TranscriptEntry> {
    if let Some(entry) = parse_cb_line(v) {
        return Some(entry);
    }
    let now_ms = chrono::Utc::now().timestamp_millis();
    match v.get("type").and_then(|x| x.as_str()).unwrap_or("") {
        "assistant" => {
            let msg = v.get("message")?;
            let text = extract_cb_content(msg);
            if text.is_empty() {
                return None;
            }
            Some(TranscriptEntry {
                id: msg
                    .get("id")
                    .and_then(|x| x.as_str())
                    .map(str::to_owned)
                    .unwrap_or_else(|| uuid::Uuid::new_v4().to_string()),
                kind: EntryKind::Assistant,
                text,
                tool_name: None,
                tool_args: None,
                tool_output: None,
                status: None,
                timestamp_ms: Some(now_ms),
                model: msg.get("model").and_then(|x| x.as_str()).map(str::to_owned),
            })
        }
        "result" => {
            let text = v
                .get("result")
                .and_then(|x| x.as_str())
                .unwrap_or("")
                .trim();
            if text.is_empty() {
                return None;
            }
            Some(TranscriptEntry {
                id: uuid::Uuid::new_v4().to_string(),
                kind: EntryKind::Assistant,
                text: text.to_owned(),
                tool_name: None,
                tool_args: None,
                tool_output: None,
                status: Some("completed".into()),
                timestamp_ms: Some(now_ms),
                model: None,
            })
        }
        _ => None,
    }
}
