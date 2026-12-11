//! Encrypted JSON-RPC session loop for a single connected phone/client.
//!
//! Dispatches incoming RPC requests concurrently so slow disk/agent calls never head-of-line block
//! fast control messages (`ping`, `host.info`, `session.send`, `session.cancel`), and negotiates
//! transparent RFC 1951 deflate compression when advertised by the client.

use crate::adapters::AgentManager;
use anyhow::Result;
use redlander_core::{
    crypto::EncryptedSession,
    protocol::{
        AgentKind, FileChunkParams, FileReadParams, GitDiffParams, GitStatusParams,
        SessionArchiveParams, SessionCreateParams, SessionGetParams, SessionListParams,
        SessionQueueRemoveParams, SessionSendParams, SessionStatus, SessionStreamEvent,
        SessionTargetParams, WireEnvelope,
    },
};
use serde_json::{Value, json};
use std::{
    collections::{HashMap, HashSet},
    sync::Arc,
    time::Duration,
};
use tokio::{
    io::{AsyncRead, AsyncWrite},
    sync::Mutex,
};

#[derive(Clone, Debug)]
struct PollState {
    last_entry_id: Option<String>,
    last_entry_len: usize,
    last_entry_status: Option<String>,
    last_entry_output_len: usize,
    status: SessionStatus,
    used_tokens: u64,
    change_sig: u64,
    queued_ids: Vec<String>,
}

type PollSeenMap = Arc<Mutex<HashMap<(AgentKind, String), PollState>>>;

pub async fn serve_connection<S>(
    session: EncryptedSession<S>,
    manager: Arc<AgentManager>,
    route_label: &str,
) -> Result<()>
where
    S: AsyncRead + AsyncWrite + Unpin + Send + 'static,
{
    let EncryptedSession {
        mut reader,
        writer,
        peer_fingerprint,
        ..
    } = session;

    eprintln!("redlander-agent: E2E client authenticated ({peer_fingerprint}, via {route_label})");

    let writer = Arc::new(Mutex::new(writer));
    let subscriptions: Arc<Mutex<HashSet<(AgentKind, String)>>> =
        Arc::new(Mutex::new(HashSet::new()));
    let poll_seen: PollSeenMap = Arc::new(Mutex::new(HashMap::new()));

    // Task 1: Forward real-time broadcast events from active runs to this client.
    let mut events_rx = manager.subscribe_events();
    let writer_ev = writer.clone();
    let subs_ev = subscriptions.clone();
    let forward_task = tokio::spawn(async move {
        while let Ok(ev) = events_rx.recv().await {
            let should_send = {
                let mut subs = subs_ev.lock().await;
                if ev.event_type == "session.bound" {
                    subs.insert((ev.agent, ev.session_id.clone()));
                }
                subs.contains(&(ev.agent, ev.session_id.clone()))
                    || ev.event_type == "session.bound"
                    || ev.session_id.starts_with("pending-")
            };
            if should_send && let Ok(env) = WireEnvelope::event("session.event", &ev) {
                let mut w = writer_ev.lock().await;
                if w.write_json(&env).await.is_err() {
                    break;
                }
            }
        }
    });

    // Task 2: Lightweight transcript watcher for subscribed sessions running externally (e.g. desktop AGV/Codex).
    // Uses a fast metadata fingerprint (`mtime + file_len`) so idle sessions incur near-zero CPU/disk I/O.
    let writer_poll = writer.clone();
    let subs_poll = subscriptions.clone();
    let seen_poll = poll_seen.clone();
    let mgr_poll = manager.clone();
    let watch_task = tokio::spawn(async move {
        let mut ticker = tokio::time::interval(Duration::from_secs(1));
        loop {
            ticker.tick().await;
            let targets: Vec<(AgentKind, String)> =
                subs_poll.lock().await.iter().cloned().collect();
            for (agent, sid) in targets {
                if sid.starts_with("pending-") {
                    continue;
                }
                let change_sig = mgr_poll.session_change_signature(agent, &sid).await;
                if let Some(prev_state) = seen_poll.lock().await.get(&(agent, sid.clone())).cloned()
                    && prev_state.change_sig != 0
                    && change_sig == prev_state.change_sig
                    && prev_state.status != SessionStatus::Running
                    && prev_state.queued_ids.is_empty()
                {
                    continue;
                }
                if let Ok(detail) = mgr_poll.get_session(agent, &sid, 200).await {
                    let cur_status = detail.session.status;
                    let cur_used = detail
                        .session
                        .context_usage
                        .as_ref()
                        .map(|c| c.used_tokens)
                        .unwrap_or(0);
                    let cur_last_id = detail.entries.last().map(|e| e.id.clone());
                    let cur_last_len = detail.entries.last().map(|e| e.text.len()).unwrap_or(0);
                    let cur_last_status = detail.entries.last().and_then(|e| e.status.clone());
                    let cur_last_output_len = detail
                        .entries
                        .last()
                        .and_then(|e| e.tool_output.as_ref())
                        .map(|s| s.len())
                        .unwrap_or(0);
                    let cur_queued_ids: Vec<String> =
                        detail.queued_prompts.iter().map(|q| q.id.clone()).collect();
                    let next_state = PollState {
                        last_entry_id: cur_last_id.clone(),
                        last_entry_len: cur_last_len,
                        last_entry_status: cur_last_status,
                        last_entry_output_len: cur_last_output_len,
                        status: cur_status,
                        used_tokens: cur_used,
                        change_sig,
                        queued_ids: cur_queued_ids.clone(),
                    };
                    let prev = {
                        let mut map = seen_poll.lock().await;
                        let p = map.get(&(agent, sid.clone())).cloned();
                        map.insert((agent, sid.clone()), next_state);
                        p
                    };
                    if let Some(prev_state) = prev {
                        // Diff by last seen entry ID (works reliably even when total history > 200 entries!).
                        let mut to_emit: Vec<&redlander_core::protocol::TranscriptEntry> =
                            Vec::new();
                        if let Some(ref prev_id) = prev_state.last_entry_id {
                            if let Some(pos) = detail.entries.iter().rposition(|e| &e.id == prev_id)
                            {
                                let last_e = &detail.entries[pos];
                                let last_out_len =
                                    last_e.tool_output.as_ref().map(|s| s.len()).unwrap_or(0);
                                if last_e.text.len() != prev_state.last_entry_len
                                    || last_e.status != prev_state.last_entry_status
                                    || last_out_len != prev_state.last_entry_output_len
                                {
                                    to_emit.push(last_e);
                                }
                                for entry in &detail.entries[(pos + 1)..] {
                                    to_emit.push(entry);
                                }
                            } else if !detail.entries.is_empty() {
                                // More than 200 entries arrived since last poll; emit the latest tail.
                                let start = detail.entries.len().saturating_sub(12);
                                for entry in &detail.entries[start..] {
                                    to_emit.push(entry);
                                }
                            }
                        } else {
                            let start = detail.entries.len().saturating_sub(12);
                            for entry in &detail.entries[start..] {
                                to_emit.push(entry);
                            }
                        }

                        let transitioned_to_idle = prev_state.status == SessionStatus::Running
                            && cur_status == SessionStatus::Idle;

                        if cur_queued_ids != prev_state.queued_ids {
                            let ev = SessionStreamEvent {
                                agent,
                                session_id: sid.clone(),
                                run_id: None,
                                event_type: "queue.updated".into(),
                                entry: None,
                                delta_text: None,
                                status: Some(cur_status),
                                error: None,
                                context_usage: detail.session.context_usage.clone(),
                                queued_prompts: Some(detail.queued_prompts.clone()),
                            };
                            if let Ok(env) = WireEnvelope::event("session.event", &ev) {
                                let mut w = writer_poll.lock().await;
                                if w.write_json(&env).await.is_err() {
                                    return;
                                }
                            }
                        }

                        if !to_emit.is_empty() {
                            for entry in to_emit {
                                let ev = SessionStreamEvent {
                                    agent,
                                    session_id: sid.clone(),
                                    run_id: None,
                                    event_type: "entry".into(),
                                    entry: Some(entry.clone()),
                                    delta_text: None,
                                    status: Some(cur_status),
                                    error: None,
                                    context_usage: detail.session.context_usage.clone(),
                                    queued_prompts: None,
                                };
                                if let Ok(env) = WireEnvelope::event("session.event", &ev) {
                                    let mut w = writer_poll.lock().await;
                                    if w.write_json(&env).await.is_err() {
                                        return;
                                    }
                                }
                            }
                            if transitioned_to_idle {
                                let ev = SessionStreamEvent {
                                    agent,
                                    session_id: sid.clone(),
                                    run_id: None,
                                    event_type: "completed".into(),
                                    entry: None,
                                    delta_text: None,
                                    status: Some(SessionStatus::Idle),
                                    error: None,
                                    context_usage: detail.session.context_usage.clone(),
                                    queued_prompts: None,
                                };
                                if let Ok(env) = WireEnvelope::event("session.event", &ev) {
                                    let mut w = writer_poll.lock().await;
                                    if w.write_json(&env).await.is_err() {
                                        return;
                                    }
                                }
                            }
                        } else if transitioned_to_idle {
                            let ev = SessionStreamEvent {
                                agent,
                                session_id: sid.clone(),
                                run_id: None,
                                event_type: "completed".into(),
                                entry: None,
                                delta_text: None,
                                status: Some(SessionStatus::Idle),
                                error: None,
                                context_usage: detail.session.context_usage.clone(),
                                queued_prompts: None,
                            };
                            if let Ok(env) = WireEnvelope::event("session.event", &ev) {
                                let mut w = writer_poll.lock().await;
                                if w.write_json(&env).await.is_err() {
                                    return;
                                }
                            }
                        } else if cur_status != prev_state.status
                            || cur_used != prev_state.used_tokens
                        {
                            let ev = SessionStreamEvent {
                                agent,
                                session_id: sid.clone(),
                                run_id: None,
                                event_type: "status".into(),
                                entry: None,
                                delta_text: None,
                                status: Some(cur_status),
                                error: None,
                                context_usage: detail.session.context_usage.clone(),
                                queued_prompts: None,
                            };
                            if let Ok(env) = WireEnvelope::event("session.event", &ev) {
                                let mut w = writer_poll.lock().await;
                                if w.write_json(&env).await.is_err() {
                                    return;
                                }
                            }
                        }
                    }
                }
            }
        }
    });

    // Main loop: read encrypted RPC requests and dispatch them CONCURRENTLY so fast RPCs never stall behind slow ones.
    loop {
        let envelope: WireEnvelope = match reader.read_json().await {
            Ok(env) => env,
            Err(_) => break,
        };

        let WireEnvelope::Request { id, method, params } = envelope else {
            continue;
        };

        // Negotiate transparent RFC 1951 raw-DEFLATE compression based on client `caps`.
        // LAN clients omit `"deflate"` from `caps` so high-speed Wi-Fi skips compression CPU.
        if let Some(caps) = params.get("caps").and_then(|c| c.as_array()) {
            let wants_deflate = caps.iter().any(|c| c.as_str() == Some("deflate"));
            writer.lock().await.set_compression(wants_deflate);
        }

        let mgr = manager.clone();
        let subs = subscriptions.clone();
        let seen = poll_seen.clone();
        let writer_req = writer.clone();

        tokio::spawn(async move {
            let (response, skip_compression) =
                dispatch(&mgr, &subs, &seen, id, &method, params).await;
            let mut w = writer_req.lock().await;
            if skip_compression {
                let _ = w.write_json_uncompressed(&response).await;
            } else {
                let _ = w.write_json(&response).await;
            }
        });
    }

    forward_task.abort();
    watch_task.abort();
    eprintln!("redlander-agent: E2E client disconnected ({peer_fingerprint}, via {route_label})");
    Ok(())
}

async fn dispatch(
    manager: &Arc<AgentManager>,
    subscriptions: &Arc<Mutex<HashSet<(AgentKind, String)>>>,
    poll_seen: &PollSeenMap,
    id: String,
    method: &str,
    params: Value,
) -> (WireEnvelope, bool) {
    let mut skip_compression = method == "file.read_chunk";
    let result: Result<Value> = async {
        match method {
            "ping" => Ok(json!({
                "ts": chrono::Utc::now().timestamp_millis(),
                "host": crate::config::default_host_name(),
                "caps": [
                    "deflate",
                    "concurrent_rpc",
                    "ring_chacha20",
                    "file_read",
                    "file_chunk",
                    "thumbnails",
                    "session_archive",
                    "git_inspector"
                ],
            })),

            "host.info" => {
                let refresh = params
                    .get("refresh")
                    .and_then(|v| v.as_bool())
                    .unwrap_or(false);
                Ok(serde_json::to_value(
                    manager.host_overview_cached(refresh).await,
                )?)
            }

            "workspaces.list" => Ok(json!({
                "workspaces": manager.list_workspaces().await?,
            })),

            "sessions.list" => {
                let p: SessionListParams = if params.is_null() {
                    serde_json::from_value(json!({}))?
                } else {
                    serde_json::from_value(params)?
                };
                let sessions = manager
                    .list_sessions(p.agent, p.limit, p.include_archived, p.max_age_days)
                    .await?;
                Ok(json!({ "sessions": sessions }))
            }

            "session.get" => {
                let p: SessionGetParams = serde_json::from_value(params)?;
                let sig = manager
                    .session_change_signature(p.agent, &p.session_id)
                    .await;
                let mut detail = manager.get_session(p.agent, &p.session_id, p.limit).await?;
                let used = detail
                    .session
                    .context_usage
                    .as_ref()
                    .map(|c| c.used_tokens)
                    .unwrap_or(0);
                if p.subscribe {
                    subscriptions
                        .lock()
                        .await
                        .insert((p.agent, p.session_id.clone()));
                    detail.subscribed = true;
                }
                poll_seen.lock().await.insert(
                    (p.agent, p.session_id),
                    PollState {
                        last_entry_id: detail.entries.last().map(|e| e.id.clone()),
                        last_entry_len: detail.entries.last().map(|e| e.text.len()).unwrap_or(0),
                        last_entry_status: detail.entries.last().and_then(|e| e.status.clone()),
                        last_entry_output_len: detail
                            .entries
                            .last()
                            .and_then(|e| e.tool_output.as_ref())
                            .map(|s| s.len())
                            .unwrap_or(0),
                        status: detail.session.status,
                        used_tokens: used,
                        change_sig: sig,
                        queued_ids: detail.queued_prompts.iter().map(|q| q.id.clone()).collect(),
                    },
                );
                Ok(serde_json::to_value(detail)?)
            }

            "session.subscribe" => {
                let p: SessionTargetParams = serde_json::from_value(params)?;
                subscriptions
                    .lock()
                    .await
                    .insert((p.agent, p.session_id.clone()));
                let already_seeded = poll_seen
                    .lock()
                    .await
                    .contains_key(&(p.agent, p.session_id.clone()));
                if !already_seeded
                    && let Ok(detail) = manager.get_session(p.agent, &p.session_id, 200).await
                {
                    let sig = manager
                        .session_change_signature(p.agent, &p.session_id)
                        .await;
                    let used = detail
                        .session
                        .context_usage
                        .as_ref()
                        .map(|c| c.used_tokens)
                        .unwrap_or(0);
                    poll_seen.lock().await.insert(
                        (p.agent, p.session_id),
                        PollState {
                            last_entry_id: detail.entries.last().map(|e| e.id.clone()),
                            last_entry_len: detail
                                .entries
                                .last()
                                .map(|e| e.text.len())
                                .unwrap_or(0),
                            last_entry_status: detail.entries.last().and_then(|e| e.status.clone()),
                            last_entry_output_len: detail
                                .entries
                                .last()
                                .and_then(|e| e.tool_output.as_ref())
                                .map(|s| s.len())
                                .unwrap_or(0),
                            status: detail.session.status,
                            used_tokens: used,
                            change_sig: sig,
                            queued_ids: detail
                                .queued_prompts
                                .iter()
                                .map(|q| q.id.clone())
                                .collect(),
                        },
                    );
                }
                Ok(json!({ "subscribed": true }))
            }

            "session.unsubscribe" => {
                let p: SessionTargetParams = serde_json::from_value(params)?;
                subscriptions
                    .lock()
                    .await
                    .remove(&(p.agent, p.session_id.clone()));
                poll_seen.lock().await.remove(&(p.agent, p.session_id));
                Ok(json!({ "subscribed": false }))
            }

            "session.create" => {
                let p: SessionCreateParams = serde_json::from_value(params)?;
                let res = manager.create_session(p.clone()).await?;
                let key = (p.agent, res.session_id.clone());
                subscriptions.lock().await.insert(key.clone());
                poll_seen.lock().await.insert(
                    key,
                    PollState {
                        last_entry_id: None,
                        last_entry_len: 0,
                        last_entry_status: None,
                        last_entry_output_len: 0,
                        status: SessionStatus::Running,
                        used_tokens: 0,
                        change_sig: 0,
                        queued_ids: Vec::new(),
                    },
                );
                Ok(serde_json::to_value(res)?)
            }

            "session.send" => {
                let p: SessionSendParams = serde_json::from_value(params)?;
                let target_key = (p.agent, p.session_id.clone());
                subscriptions.lock().await.insert(target_key.clone());
                let res = manager.send_message(p).await?;
                if !res.queued
                    && let Some(st) = poll_seen.lock().await.get_mut(&target_key)
                {
                    st.status = SessionStatus::Running;
                    st.change_sig = 0;
                }
                Ok(serde_json::to_value(res)?)
            }

            "session.cancel" => {
                let p: SessionTargetParams = serde_json::from_value(params)?;
                let cancelled = manager.cancel_run(p.agent, &p.session_id).await?;
                Ok(json!({ "cancelled": cancelled }))
            }

            "session.queue.add" => {
                let mut p: SessionSendParams = serde_json::from_value(params)?;
                p.queue_if_busy = true;
                subscriptions
                    .lock()
                    .await
                    .insert((p.agent, p.session_id.clone()));
                let res = manager.send_message(p).await?;
                Ok(serde_json::to_value(res)?)
            }

            "session.queue.remove" => {
                let p: SessionQueueRemoveParams = serde_json::from_value(params)?;
                let queued_prompts = manager
                    .remove_queued_prompt(p.agent, &p.session_id, &p.queue_id)
                    .await;
                Ok(json!({ "queued_prompts": queued_prompts }))
            }

            "session.queue.clear" => {
                let p: SessionTargetParams = serde_json::from_value(params)?;
                manager.clear_queue(p.agent, &p.session_id).await;
                Ok(json!({ "queued_prompts": [] }))
            }

            "session.queue.send_now" => {
                let p: SessionQueueRemoveParams = serde_json::from_value(params)?;
                let target_key = (p.agent, p.session_id.clone());
                subscriptions.lock().await.insert(target_key.clone());
                let res = manager
                    .send_queued_now(p.agent, &p.session_id, &p.queue_id)
                    .await?;
                if let Some(st) = poll_seen.lock().await.get_mut(&target_key) {
                    st.status = SessionStatus::Running;
                    st.change_sig = 0;
                }
                Ok(serde_json::to_value(res)?)
            }

            "session.set_archived" => {
                let p: SessionArchiveParams = serde_json::from_value(params)?;
                let archived = manager
                    .set_session_archived(p.agent, &p.session_id, p.archived)
                    .await?;
                Ok(json!({
                    "agent": p.agent,
                    "session_id": p.session_id,
                    "archived": archived,
                }))
            }

            "file.read" => {
                let p: FileReadParams = serde_json::from_value(params)?;
                let res = manager.read_file(p).await?;
                if res.is_binary || res.data_base64.is_some() {
                    skip_compression = true;
                }
                Ok(serde_json::to_value(res)?)
            }

            "file.read_chunk" => {
                let p: FileChunkParams = serde_json::from_value(params)?;
                let res = manager.read_file_chunk(p).await?;
                Ok(serde_json::to_value(res)?)
            }

            "git.status" => {
                let p: GitStatusParams = serde_json::from_value(params)?;
                let res = manager.git_status(&p.cwd).await?;
                Ok(serde_json::to_value(res)?)
            }

            "git.diff" => {
                let p: GitDiffParams = serde_json::from_value(params)?;
                let res = manager.git_diff(p).await?;
                Ok(serde_json::to_value(res)?)
            }

            other => anyhow::bail!("unknown RPC method '{other}'"),
        }
    }
    .await;

    let env = match result {
        Ok(val) => WireEnvelope::Response {
            id,
            ok: true,
            result: Some(val),
            error: None,
        },
        Err(err) => WireEnvelope::err_response(id, err.to_string()),
    };
    (env, skip_compression)
}
