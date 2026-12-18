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
        AgentInteraction, AgentKind, FileChunkParams, FileReadParams, GitDiffParams,
        GitStatusParams, SessionArchiveParams, SessionCreateParams, SessionDetail,
        SessionGetParams, SessionListParams, SessionQueueRemoveParams, SessionSendParams,
        SessionStatus, SessionStreamEvent, SessionTargetParams, TaskStep, TranscriptEntry,
        WireEnvelope,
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

#[derive(Clone, Debug, PartialEq, Eq)]
struct EntryFingerprint {
    id: String,
    text_len: usize,
    status: Option<String>,
    output_len: usize,
    has_interaction: bool,
}

impl EntryFingerprint {
    fn from_entry(e: &TranscriptEntry) -> Self {
        Self {
            id: e.id.clone(),
            text_len: e.text.len(),
            status: e.status.clone(),
            output_len: e.tool_output.as_ref().map(|s| s.len()).unwrap_or(0),
            has_interaction: e.interaction.is_some(),
        }
    }
}

#[derive(Clone, Debug)]
struct PollState {
    tail_fps: Vec<EntryFingerprint>,
    status: SessionStatus,
    used_tokens: u64,
    change_sig: u64,
    queued_ids: Vec<String>,
    pending_interaction: Option<AgentInteraction>,
    live_focus: Option<String>,
    task_steps: Vec<TaskStep>,
}

impl PollState {
    fn from_detail(detail: &SessionDetail, change_sig: u64) -> Self {
        let tail_start = detail.entries.len().saturating_sub(16);
        let tail_fps = detail.entries[tail_start..]
            .iter()
            .map(EntryFingerprint::from_entry)
            .collect();
        let used_tokens = detail
            .session
            .context_usage
            .as_ref()
            .map(|c| c.used_tokens)
            .unwrap_or(0);
        Self {
            tail_fps,
            status: detail.session.status,
            used_tokens,
            change_sig,
            queued_ids: detail.queued_prompts.iter().map(|q| q.id.clone()).collect(),
            pending_interaction: detail.pending_interaction.clone(),
            live_focus: detail.live_focus.clone(),
            task_steps: detail.task_steps.clone(),
        }
    }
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
    let seen_ev = poll_seen.clone();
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
                drop(w);
                // Keep `watch_task`'s `poll_seen` synchronized with any queue/status events
                // pushed directly via `events_tx`, so when an agent drains a native queue
                // within <500ms, the watcher sees `prev_state.queued_ids != next_state.queued_ids`
                // and reliably emits `queue.updated([])` to clear the client UI.
                if ev.queued_prompts.is_some() || ev.status.is_some() {
                    let mut map = seen_ev.lock().await;
                    if let Some(st) = map.get_mut(&(ev.agent, ev.session_id.clone())) {
                        if let Some(ref qp) = ev.queued_prompts {
                            st.queued_ids = qp.iter().map(|q| q.id.clone()).collect();
                            st.change_sig = 0;
                        }
                        if let Some(status) = ev.status
                            && matches!(
                                ev.event_type.as_str(),
                                "status" | "completed" | "queue.updated"
                            )
                        {
                            st.status = status;
                        }
                    }
                }
            }
        }
    });

    // Task 2: Adaptive 500ms live transcript, diff, interaction, progress & queue watcher.
    // Polls at 500ms while active/running/queued for desktop-like responsiveness, and 1.2s when idle
    // (with fast metadata `change_signature` pre-check so idle sessions use near-zero CPU/I/O).
    let writer_poll = writer.clone();
    let subs_poll = subscriptions.clone();
    let seen_poll = poll_seen.clone();
    let mgr_poll = manager.clone();
    let watch_task = tokio::spawn(async move {
        loop {
            let any_active = {
                let map = seen_poll.lock().await;
                map.values().any(|st| {
                    st.status == SessionStatus::Running
                        || st.status == SessionStatus::WaitingInput
                        || !st.queued_ids.is_empty()
                })
            };
            tokio::time::sleep(Duration::from_millis(if any_active { 500 } else { 1200 })).await;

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
                    && prev_state.status != SessionStatus::WaitingInput
                    && prev_state.queued_ids.is_empty()
                {
                    continue;
                }
                if let Ok(detail) = mgr_poll.get_session(agent, &sid, 200).await {
                    let cur_status = detail.session.status;
                    let next_state = PollState::from_detail(&detail, change_sig);
                    let prev = {
                        let mut map = seen_poll.lock().await;
                        let p = map.get(&(agent, sid.clone())).cloned();
                        map.insert((agent, sid.clone()), next_state.clone());
                        p
                    };
                    if let Some(prev_state) = prev {
                        // Diff the last 16 entries (catches parallel tool completions, outputs, and new entries!)
                        let mut to_emit: Vec<&TranscriptEntry> = Vec::new();
                        let prev_by_id: HashMap<&str, &EntryFingerprint> = prev_state
                            .tail_fps
                            .iter()
                            .map(|fp| (fp.id.as_str(), fp))
                            .collect();

                        if let Some(last_prev_id) =
                            prev_state.tail_fps.last().map(|f| f.id.as_str())
                        {
                            if let Some(anchor_pos) =
                                detail.entries.iter().rposition(|e| e.id == last_prev_id)
                            {
                                let scan_start = anchor_pos.saturating_sub(15);
                                for entry in &detail.entries[scan_start..=anchor_pos] {
                                    let cur_fp = EntryFingerprint::from_entry(entry);
                                    if let Some(old_fp) = prev_by_id.get(entry.id.as_str())
                                        && *old_fp != &cur_fp
                                    {
                                        to_emit.push(entry);
                                    }
                                }
                                for entry in &detail.entries[(anchor_pos + 1)..] {
                                    to_emit.push(entry);
                                }
                            } else if !detail.entries.is_empty() {
                                let start = detail.entries.len().saturating_sub(12);
                                for entry in &detail.entries[start..] {
                                    to_emit.push(entry);
                                }
                            }
                        } else if !detail.entries.is_empty() {
                            let start = detail.entries.len().saturating_sub(12);
                            for entry in &detail.entries[start..] {
                                to_emit.push(entry);
                            }
                        }

                        let transitioned_to_idle = prev_state.status == SessionStatus::Running
                            && cur_status == SessionStatus::Idle;

                        if next_state.queued_ids != prev_state.queued_ids {
                            let mut ev = SessionStreamEvent::simple(agent, &sid, "queue.updated");
                            ev.status = Some(cur_status);
                            ev.context_usage = detail.session.context_usage.clone();
                            ev.queued_prompts = Some(detail.queued_prompts.clone());
                            if let Ok(env) = WireEnvelope::event("session.event", &ev) {
                                let mut w = writer_poll.lock().await;
                                if w.write_json(&env).await.is_err() {
                                    return;
                                }
                            }
                        }

                        if next_state.pending_interaction != prev_state.pending_interaction {
                            let mut ev =
                                SessionStreamEvent::simple(agent, &sid, "interaction.updated");
                            ev.status = Some(cur_status);
                            ev.context_usage = detail.session.context_usage.clone();
                            ev.pending_interaction = detail.pending_interaction.clone();
                            if let Ok(env) = WireEnvelope::event("session.event", &ev) {
                                let mut w = writer_poll.lock().await;
                                if w.write_json(&env).await.is_err() {
                                    return;
                                }
                            }
                        }

                        if next_state.live_focus != prev_state.live_focus
                            || next_state.task_steps != prev_state.task_steps
                        {
                            let mut ev =
                                SessionStreamEvent::simple(agent, &sid, "progress.updated");
                            ev.status = Some(cur_status);
                            ev.context_usage = detail.session.context_usage.clone();
                            ev.live_focus = detail.live_focus.clone();
                            ev.task_steps = Some(detail.task_steps.clone());
                            if let Ok(env) = WireEnvelope::event("session.event", &ev) {
                                let mut w = writer_poll.lock().await;
                                if w.write_json(&env).await.is_err() {
                                    return;
                                }
                            }
                        }

                        if !to_emit.is_empty() {
                            for entry in to_emit {
                                let mut ev = SessionStreamEvent::simple(agent, &sid, "entry");
                                ev.entry = Some(entry.clone());
                                ev.status = Some(cur_status);
                                ev.context_usage = detail.session.context_usage.clone();
                                if let Ok(env) = WireEnvelope::event("session.event", &ev) {
                                    let mut w = writer_poll.lock().await;
                                    if w.write_json(&env).await.is_err() {
                                        return;
                                    }
                                }
                            }
                            if transitioned_to_idle {
                                let mut ev = SessionStreamEvent::simple(agent, &sid, "completed");
                                ev.status = Some(SessionStatus::Idle);
                                ev.context_usage = detail.session.context_usage.clone();
                                if let Ok(env) = WireEnvelope::event("session.event", &ev) {
                                    let mut w = writer_poll.lock().await;
                                    if w.write_json(&env).await.is_err() {
                                        return;
                                    }
                                }
                            }
                        } else if transitioned_to_idle {
                            let mut ev = SessionStreamEvent::simple(agent, &sid, "completed");
                            ev.status = Some(SessionStatus::Idle);
                            ev.context_usage = detail.session.context_usage.clone();
                            if let Ok(env) = WireEnvelope::event("session.event", &ev) {
                                let mut w = writer_poll.lock().await;
                                if w.write_json(&env).await.is_err() {
                                    return;
                                }
                            }
                        } else if cur_status != prev_state.status
                            || next_state.used_tokens != prev_state.used_tokens
                        {
                            let mut ev = SessionStreamEvent::simple(agent, &sid, "status");
                            ev.status = Some(cur_status);
                            ev.context_usage = detail.session.context_usage.clone();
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
                if p.subscribe {
                    subscriptions
                        .lock()
                        .await
                        .insert((p.agent, p.session_id.clone()));
                    detail.subscribed = true;
                }
                poll_seen.lock().await.insert(
                    (p.agent, p.session_id),
                    PollState::from_detail(&detail, sig),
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
                    poll_seen.lock().await.insert(
                        (p.agent, p.session_id),
                        PollState::from_detail(&detail, sig),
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
                        tail_fps: Vec::new(),
                        status: SessionStatus::Running,
                        used_tokens: 0,
                        change_sig: 0,
                        queued_ids: Vec::new(),
                        pending_interaction: None,
                        live_focus: None,
                        task_steps: Vec::new(),
                    },
                );
                Ok(serde_json::to_value(res)?)
            }

            "session.send" => {
                let p: SessionSendParams = serde_json::from_value(params)?;
                let target_key = (p.agent, p.session_id.clone());
                subscriptions.lock().await.insert(target_key.clone());
                let res = manager.send_message(p).await?;
                if let Some(st) = poll_seen.lock().await.get_mut(&target_key) {
                    if !res.queued {
                        st.status = SessionStatus::Running;
                    }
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
                let target_key = (p.agent, p.session_id.clone());
                subscriptions.lock().await.insert(target_key.clone());
                let res = manager.send_message(p).await?;
                if let Some(st) = poll_seen.lock().await.get_mut(&target_key) {
                    st.change_sig = 0;
                }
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
