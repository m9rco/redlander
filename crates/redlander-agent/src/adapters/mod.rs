//! Unified multi-agent manager coordinating Codex, Antigravity (AGV), and CodeBuddy.

pub mod agv;
pub mod codebuddy;
pub mod codex;

use crate::config::{config_root, current_user, default_host_name, home_dir, std_command};
use anyhow::{Context, Result, bail};
use base64::{Engine, engine::general_purpose};
use redlander_core::protocol::{
    AgentKind, AgentSession, AttachmentPayload, EntryKind, FileChunkParams, FileChunkResult,
    FileDirEntry, FileReadParams, FileReadResult, GitCommitSummary, GitDiffParams, GitDiffResult,
    GitFileChange, GitStatusResult, HostOverview, QueuedPrompt, SessionCreateParams, SessionDetail,
    SessionRunResult, SessionSendParams, SessionStatus, SessionStreamEvent, TranscriptEntry,
};
use sha2::{Digest, Sha256};
use std::{
    collections::{HashMap, HashSet, VecDeque},
    path::PathBuf,
    sync::Arc,
    time::{Duration, Instant},
};
use tokio::sync::{Mutex, broadcast, oneshot};

pub struct AgentManager {
    started_at: Instant,
    fingerprint: String,
    lan_endpoints: Vec<String>,
    events_tx: broadcast::Sender<SessionStreamEvent>,
    active_runs: Mutex<HashMap<(AgentKind, String), oneshot::Sender<()>>>,
    live_codebuddy_inputs: Mutex<HashMap<String, codebuddy::LiveCodebuddyInput>>,
    cancelled_runs: Mutex<HashMap<(AgentKind, String), i64>>,
    prompt_queues: Mutex<HashMap<(AgentKind, String), VecDeque<QueuedPrompt>>>,
    queue_drainers: Mutex<HashSet<(AgentKind, String)>>,
    overview_cache: Mutex<Option<(Instant, HostOverview)>>,
    workspaces_cache: Mutex<Option<(Instant, Vec<String>)>>,
}

impl AgentManager {
    pub fn new(fingerprint: String) -> Arc<Self> {
        Self::with_lan_endpoints(fingerprint, Vec::new())
    }

    pub fn with_lan_endpoints(fingerprint: String, lan_endpoints: Vec<String>) -> Arc<Self> {
        let (events_tx, _) = broadcast::channel(512);
        let restored_queues = load_persisted_queues();
        let pending_keys: Vec<(AgentKind, String)> = restored_queues
            .iter()
            .filter(|(_, q)| !q.is_empty())
            .map(|(k, _)| k.clone())
            .collect();
        let mgr = Arc::new(Self {
            started_at: Instant::now(),
            fingerprint,
            lan_endpoints,
            events_tx,
            active_runs: Mutex::new(HashMap::new()),
            live_codebuddy_inputs: Mutex::new(HashMap::new()),
            cancelled_runs: Mutex::new(HashMap::new()),
            prompt_queues: Mutex::new(restored_queues),
            queue_drainers: Mutex::new(HashSet::new()),
            overview_cache: Mutex::new(None),
            workspaces_cache: Mutex::new(None),
        });
        if !pending_keys.is_empty() && tokio::runtime::Handle::try_current().is_ok() {
            for (agent, sid) in pending_keys {
                mgr.spawn_queue_drainer(agent, sid);
            }
        }
        mgr
    }

    pub fn subscribe_events(&self) -> broadcast::Receiver<SessionStreamEvent> {
        self.events_tx.subscribe()
    }

    pub fn host_overview(&self) -> HostOverview {
        let (codex_info, agv_info, cb_info) = std::thread::scope(|s| {
            let h1 = s.spawn(codex::detect);
            let h2 = s.spawn(agv::detect);
            let h3 = s.spawn(codebuddy::detect);
            (
                h1.join().unwrap_or_else(|_| codex::detect()),
                h2.join().unwrap_or_else(|_| agv::detect()),
                h3.join().unwrap_or_else(|_| codebuddy::detect()),
            )
        });
        HostOverview {
            host_name: default_host_name(),
            user: current_user(),
            os: std::env::consts::OS.to_owned(),
            arch: std::env::consts::ARCH.to_owned(),
            agent_version: env!("CARGO_PKG_VERSION").to_owned(),
            fingerprint: self.fingerprint.clone(),
            uptime_secs: self.started_at.elapsed().as_secs(),
            agents: vec![codex_info, agv_info, cb_info],
            lan_endpoints: self.lan_endpoints.clone(),
        }
    }

    /// Returns a cached HostOverview (60s TTL) without blocking the Tokio runtime.
    pub async fn host_overview_cached(&self, force_refresh: bool) -> HostOverview {
        if !force_refresh
            && let Some((ts, mut cached)) = self.overview_cache.lock().await.clone()
            && ts.elapsed() < Duration::from_secs(60)
        {
            cached.uptime_secs = self.started_at.elapsed().as_secs();
            return cached;
        }
        let fp = self.fingerprint.clone();
        let lan = self.lan_endpoints.clone();
        let uptime = self.started_at.elapsed().as_secs();
        let fresh = tokio::task::spawn_blocking(move || {
            let (codex_info, agv_info, cb_info) = std::thread::scope(|s| {
                let h1 = s.spawn(codex::detect);
                let h2 = s.spawn(agv::detect);
                let h3 = s.spawn(codebuddy::detect);
                (
                    h1.join().unwrap_or_else(|_| codex::detect()),
                    h2.join().unwrap_or_else(|_| agv::detect()),
                    h3.join().unwrap_or_else(|_| codebuddy::detect()),
                )
            });
            HostOverview {
                host_name: default_host_name(),
                user: current_user(),
                os: std::env::consts::OS.to_owned(),
                arch: std::env::consts::ARCH.to_owned(),
                agent_version: env!("CARGO_PKG_VERSION").to_owned(),
                fingerprint: fp,
                uptime_secs: uptime,
                agents: vec![codex_info, agv_info, cb_info],
                lan_endpoints: lan,
            }
        })
        .await
        .unwrap_or_else(|_| self.host_overview());

        *self.overview_cache.lock().await = Some((Instant::now(), fresh.clone()));
        fresh
    }

    pub async fn session_change_signature(&self, agent: AgentKind, session_id: &str) -> u64 {
        let sid = session_id.to_owned();
        tokio::task::spawn_blocking(move || match agent {
            AgentKind::Codex => codex::change_signature(&sid),
            AgentKind::Agv => agv::change_signature(&sid),
            AgentKind::Codebuddy => codebuddy::change_signature(&sid),
        })
        .await
        .unwrap_or(0)
    }

    pub async fn list_sessions(
        &self,
        filter_agent: Option<AgentKind>,
        limit: usize,
        include_archived: bool,
        max_age_days: Option<u32>,
    ) -> Result<Vec<AgentSession>> {
        let limit = limit.clamp(1, 200);
        let running_keys: HashSet<(AgentKind, String)> =
            self.active_runs.lock().await.keys().cloned().collect();
        let cancelled_map: HashMap<(AgentKind, String), i64> =
            self.cancelled_runs.lock().await.clone();
        let queue_counts: HashMap<(AgentKind, String), usize> = {
            let qs = self.prompt_queues.lock().await;
            qs.iter()
                .filter(|(_, q)| !q.is_empty())
                .map(|(k, q)| (k.clone(), q.len()))
                .collect()
        };
        let live_cb_counts: HashMap<String, usize> = {
            let inputs = self.live_codebuddy_inputs.lock().await;
            inputs
                .iter()
                .map(|(sid, handle)| (sid.clone(), handle.pending_items().len()))
                .filter(|(_, n)| *n > 0)
                .collect()
        };

        let agv_remote_meta = if filter_agent.is_none() || filter_agent == Some(AgentKind::Agv) {
            agv::fetch_conversation_meta_map().await
        } else {
            HashMap::new()
        };
        let local_archived = load_local_archived_set();

        let mut all = tokio::task::spawn_blocking(move || {
            std::thread::scope(|s| {
                let h_codex = if filter_agent.is_none() || filter_agent == Some(AgentKind::Codex) {
                    Some(s.spawn(move || codex::list_sessions(limit, include_archived).ok()))
                } else {
                    None
                };
                let agv_meta_ref = &agv_remote_meta;
                let h_agv = if filter_agent.is_none() || filter_agent == Some(AgentKind::Agv) {
                    Some(s.spawn(move || {
                        agv::list_sessions(limit, include_archived, agv_meta_ref).ok()
                    }))
                } else {
                    None
                };
                let h_cb = if filter_agent.is_none() || filter_agent == Some(AgentKind::Codebuddy) {
                    Some(s.spawn(move || codebuddy::list_sessions(limit, include_archived).ok()))
                } else {
                    None
                };
                let mut out = Vec::new();
                if let Some(h) = h_codex
                    && let Ok(Some(list)) = h.join()
                {
                    out.extend(list);
                }
                if let Some(h) = h_agv
                    && let Ok(Some(list)) = h.join()
                {
                    out.extend(list);
                }
                if let Some(h) = h_cb
                    && let Ok(Some(list)) = h.join()
                {
                    out.extend(list);
                }
                out
            })
        })
        .await?;

        for sess in &mut all {
            let key = (sess.agent, sess.id.clone());
            let actively_managed = running_keys.contains(&key);
            if actively_managed {
                sess.status = SessionStatus::Running;
            }
            let fallback_q = queue_counts.get(&key).copied().unwrap_or(0);
            let live_cb_q = if sess.agent == AgentKind::Codebuddy {
                live_cb_counts.get(&sess.id).copied().unwrap_or(0)
            } else {
                0
            };
            sess.queued_count = sess
                .queued_count
                .saturating_add(fallback_q)
                .saturating_add(live_cb_q);
            if local_archived.contains(&archive_store_key(sess.agent, &sess.id)) {
                sess.archived = true;
            }
            // Archived or recently-cancelled sessions without an actively managed Redlander process
            // must not stay stuck in Running due to stale SQLite inProgress turns.
            if !actively_managed && sess.status == SessionStatus::Running {
                let recently_cancelled = cancelled_map
                    .get(&key)
                    .is_some_and(|&ts| sess.updated_at_ms <= ts + 5_000);
                if sess.archived || recently_cancelled {
                    sess.status = SessionStatus::Idle;
                }
            }
        }
        if !include_archived {
            all.retain(|s| !s.archived);
        }
        if let Some(days) = max_age_days
            && days > 0
        {
            let cutoff_ms = chrono::Utc::now().timestamp_millis() - (days as i64) * 86_400_000;
            all.retain(|s| {
                s.status == SessionStatus::Running
                    || s.queued_count > 0
                    || (include_archived && s.archived)
                    || s.updated_at_ms >= cutoff_ms
            });
        }
        all.sort_by_key(|a| std::cmp::Reverse(a.updated_at_ms));
        // Opportunistically warm workspaces cache when listing across all agents.
        if filter_agent.is_none() {
            let ws = extract_workspaces(&all);
            *self.workspaces_cache.lock().await = Some((Instant::now(), ws));
        }
        all.truncate(limit);
        Ok(all)
    }

    /// Archive or restore a session across Codex, Antigravity, CodeBuddy/WorkBuddy,
    /// plus Redlander's local fallback archive set.
    pub async fn set_session_archived(
        &self,
        agent: AgentKind,
        session_id: &str,
        archived: bool,
    ) -> Result<bool> {
        let sid = session_id.to_owned();
        let native_updated = match agent {
            AgentKind::Codex => {
                let s = sid.clone();
                tokio::task::spawn_blocking(move || codex::set_archived(&s, archived)).await??
            }
            AgentKind::Agv => agv::set_archived(&sid, archived).await?,
            AgentKind::Codebuddy => {
                let s = sid.clone();
                tokio::task::spawn_blocking(move || codebuddy::set_archived(&s, archived)).await??
            }
        };

        // Keep local fallback archive set in sync:
        // - Always clear local mark when restoring (`archived == false`)
        // - Record local mark when archiving if the native store did not have a DB row
        if !archived || !native_updated {
            update_local_archived_set(agent, session_id, archived)?;
        }

        // Archiving a session should automatically stop any active run & clear queued prompts.
        if archived {
            let _ = self.cancel_run(agent, session_id).await;
            self.clear_queue(agent, session_id).await;
        }
        Ok(archived)
    }

    pub async fn read_file(&self, params: FileReadParams) -> Result<FileReadResult> {
        tokio::task::spawn_blocking(move || read_host_file(params)).await?
    }

    pub async fn read_file_chunk(&self, params: FileChunkParams) -> Result<FileChunkResult> {
        tokio::task::spawn_blocking(move || read_host_file_chunk(params)).await?
    }

    pub async fn git_status(&self, cwd: &str) -> Result<GitStatusResult> {
        let dir = cwd.to_owned();
        tokio::task::spawn_blocking(move || run_git_status(&dir)).await?
    }

    pub async fn git_diff(&self, params: GitDiffParams) -> Result<GitDiffResult> {
        tokio::task::spawn_blocking(move || run_git_diff(params)).await?
    }

    pub async fn get_session(
        &self,
        agent: AgentKind,
        session_id: &str,
        limit: usize,
    ) -> Result<SessionDetail> {
        let sid = session_id.to_owned();
        let limit = limit.clamp(1, 2000);
        let is_running = self
            .active_runs
            .lock()
            .await
            .contains_key(&(agent, sid.clone()));
        let cancelled_ts = self
            .cancelled_runs
            .lock()
            .await
            .get(&(agent, sid.clone()))
            .copied();
        let fallback_queued: Vec<QueuedPrompt> = self
            .prompt_queues
            .lock()
            .await
            .get(&(agent, sid.clone()))
            .map(|q| q.iter().cloned().collect())
            .unwrap_or_default();
        let live_cb_queued: Vec<QueuedPrompt> = if agent == AgentKind::Codebuddy {
            self.live_codebuddy_inputs
                .lock()
                .await
                .get(&sid)
                .map(|h| h.pending_items())
                .unwrap_or_default()
        } else {
            Vec::new()
        };

        let agv_meta = if agent == AgentKind::Agv {
            let mut map = HashMap::new();
            if let Some(single) = agv::fetch_conversation_meta(&sid).await {
                map.insert(sid.clone(), single);
            } else {
                map = agv::fetch_conversation_meta_map().await;
            }
            map
        } else {
            HashMap::new()
        };
        let local_archived = load_local_archived_set();

        let mut detail = tokio::task::spawn_blocking(move || match agent {
            AgentKind::Codex => codex::get_session(&sid, limit),
            AgentKind::Agv => agv::get_session(&sid, limit, &agv_meta),
            AgentKind::Codebuddy => codebuddy::get_session(&sid, limit),
        })
        .await??;

        if is_running {
            detail.session.status = SessionStatus::Running;
        }
        if !live_cb_queued.is_empty() {
            detail.queued_prompts.extend(live_cb_queued);
        }
        if !fallback_queued.is_empty() {
            detail.queued_prompts.extend(fallback_queued);
        }
        detail.session.queued_count = detail.queued_prompts.len();
        if local_archived.contains(&archive_store_key(agent, session_id)) {
            detail.session.archived = true;
        }
        if !is_running && detail.session.status == SessionStatus::Running {
            let recently_cancelled =
                cancelled_ts.is_some_and(|ts| detail.session.updated_at_ms <= ts + 5_000);
            if detail.session.archived || recently_cancelled {
                detail.session.status = SessionStatus::Idle;
            }
        }
        Ok(detail)
    }

    pub async fn list_workspaces(&self) -> Result<Vec<String>> {
        if let Some((ts, cached)) = self.workspaces_cache.lock().await.clone()
            && ts.elapsed() < Duration::from_secs(15)
        {
            return Ok(cached);
        }
        let sessions = self.list_sessions(None, 80, false, Some(30)).await?;
        let out = extract_workspaces(&sessions);
        *self.workspaces_cache.lock().await = Some((Instant::now(), out.clone()));
        Ok(out)
    }

    async fn merged_queue(&self, agent: AgentKind, session_id: &str) -> Vec<QueuedPrompt> {
        let sid = session_id.to_owned();
        let mut items = match agent {
            AgentKind::Codex => {
                tokio::task::spawn_blocking(move || codex::list_native_queue_prompts(&sid))
                    .await
                    .unwrap_or_default()
            }
            AgentKind::Agv => tokio::task::spawn_blocking(move || agv::list_native_queue(&sid))
                .await
                .unwrap_or_default(),
            AgentKind::Codebuddy => self
                .live_codebuddy_inputs
                .lock()
                .await
                .get(&sid)
                .map(|h| h.pending_items())
                .unwrap_or_default(),
        };
        let fallback: Vec<QueuedPrompt> = self
            .prompt_queues
            .lock()
            .await
            .get(&(agent, session_id.to_owned()))
            .map(|q| q.iter().cloned().collect())
            .unwrap_or_default();
        items.extend(fallback);
        items
    }

    async fn broadcast_queue(&self, agent: AgentKind, session_id: &str) {
        let items = self.merged_queue(agent, session_id).await;
        let _ = self.events_tx.send(SessionStreamEvent {
            agent,
            session_id: session_id.to_owned(),
            run_id: None,
            event_type: "queue.updated".into(),
            entry: None,
            delta_text: None,
            status: None,
            error: None,
            context_usage: None,
            queued_prompts: Some(items),
            pending_interaction: None,
            live_focus: None,
            task_steps: None,
        });
    }

    async fn is_session_busy(&self, agent: AgentKind, session_id: &str) -> bool {
        if self
            .active_runs
            .lock()
            .await
            .contains_key(&(agent, session_id.to_owned()))
        {
            return true;
        }
        match agent {
            AgentKind::Agv => {
                if let Some(meta) = agv::fetch_conversation_meta(session_id).await {
                    return meta.running;
                }
                if let Ok(detail) = self.get_session(agent, session_id, 1).await {
                    return detail.session.status == SessionStatus::Running
                        || detail
                            .pending_interaction
                            .as_ref()
                            .is_some_and(|i| i.requires_desktop);
                }
                false
            }
            AgentKind::Codex | AgentKind::Codebuddy => self
                .get_session(agent, session_id, 1)
                .await
                .map(|d| d.session.status == SessionStatus::Running)
                .unwrap_or(false),
        }
    }

    pub async fn remove_queued_prompt(
        &self,
        agent: AgentKind,
        session_id: &str,
        queue_id: &str,
    ) -> Vec<QueuedPrompt> {
        if agent == AgentKind::Codex {
            let _ = codex::delete_native_queue_item(session_id, queue_id).await;
        }
        {
            let mut qs = self.prompt_queues.lock().await;
            if let Some(q) = qs.get_mut(&(agent, session_id.to_owned())) {
                q.retain(|p| p.id != queue_id);
                if q.is_empty() {
                    qs.remove(&(agent, session_id.to_owned()));
                }
                save_persisted_queues(&qs);
            }
        }
        let items = self.merged_queue(agent, session_id).await;
        self.broadcast_queue(agent, session_id).await;
        items
    }

    pub async fn clear_queue(&self, agent: AgentKind, session_id: &str) {
        if agent == AgentKind::Codex {
            let _ = codex::clear_native_queue(session_id).await;
        }
        {
            let mut qs = self.prompt_queues.lock().await;
            if qs.remove(&(agent, session_id.to_owned())).is_some() {
                save_persisted_queues(&qs);
            }
        }
        self.broadcast_queue(agent, session_id).await;
    }

    pub async fn send_queued_now(
        self: &Arc<Self>,
        agent: AgentKind,
        session_id: &str,
        queue_id: &str,
    ) -> Result<SessionRunResult> {
        // 1. Check Codex native queue (`~/.codex/queue_1.sqlite`) first.
        if agent == AgentKind::Codex {
            let sid_clone = session_id.to_owned();
            let native_items =
                tokio::task::spawn_blocking(move || codex::read_native_queue(&sid_clone))
                    .await
                    .unwrap_or_default();
            if let Some(native_item) = native_items.into_iter().find(|it| it.id == queue_id) {
                if codex::has_active_writer_lock(session_id) {
                    bail!(
                        "Codex Desktop currently owns this thread and will run the native queued message automatically."
                    );
                }
                let deleted = codex::delete_native_queue_item(session_id, queue_id).await?;
                if !deleted {
                    bail!("queued message was already dequeued by Codex");
                }
                self.broadcast_queue(agent, session_id).await;
                let imgs =
                    codex::materialize_queued_images(session_id, &native_item.data_url_images);
                return self
                    .dispatch_codex_direct(
                        session_id,
                        None,
                        native_item.prompt.clone(),
                        native_item.to_queued_prompt(false).prompt,
                        None,
                        imgs,
                    )
                    .await;
            }
        }

        // 2. Fallback local queue (e.g. externally-running WorkBuddy Desktop).
        let popped = {
            let mut qs = self.prompt_queues.lock().await;
            let mut found = None;
            if let Some(q) = qs.get_mut(&(agent, session_id.to_owned()))
                && let Some(pos) = q.iter().position(|p| p.id == queue_id)
            {
                found = q.remove(pos);
                if q.is_empty() {
                    qs.remove(&(agent, session_id.to_owned()));
                }
            }
            save_persisted_queues(&qs);
            found
        };
        let Some(item) = popped else {
            bail!("queued message '{queue_id}' not found");
        };
        self.broadcast_queue(agent, session_id).await;
        self.dispatch_send_now(SessionSendParams {
            agent,
            session_id: session_id.to_owned(),
            prompt: item.prompt,
            cwd: None,
            model: item.model,
            effort: None,
            permission_mode: None,
            queue_if_busy: false,
            attachments: item.attachments,
        })
        .await
    }

    fn spawn_queue_drainer(self: &Arc<Self>, agent: AgentKind, session_id: String) {
        let mgr = self.clone();
        tokio::spawn(async move {
            let key = (agent, session_id.clone());
            {
                let mut drainers = mgr.queue_drainers.lock().await;
                if !drainers.insert(key.clone()) {
                    return;
                }
            }
            let mut ticker = tokio::time::interval(Duration::from_secs(2));
            loop {
                ticker.tick().await;
                let has_items = mgr
                    .prompt_queues
                    .lock()
                    .await
                    .get(&key)
                    .is_some_and(|q| !q.is_empty());
                if !has_items {
                    break;
                }
                if !mgr.is_session_busy(agent, &session_id).await {
                    let next = {
                        let mut qs = mgr.prompt_queues.lock().await;
                        let item = qs.get_mut(&key).and_then(|q| q.pop_front());
                        if qs.get(&key).is_some_and(|q| q.is_empty()) {
                            qs.remove(&key);
                        }
                        save_persisted_queues(&qs);
                        item
                    };
                    mgr.broadcast_queue(agent, &session_id).await;
                    if let Some(item) = next {
                        if let Err(err) = mgr
                            .dispatch_send_now(SessionSendParams {
                                agent,
                                session_id: session_id.clone(),
                                prompt: item.prompt,
                                cwd: None,
                                model: item.model,
                                effort: None,
                                permission_mode: None,
                                queue_if_busy: false,
                                attachments: item.attachments,
                            })
                            .await
                        {
                            eprintln!(
                                "redlander-agent: queued prompt dispatch failed ({}:{session_id}): {err}",
                                agent.as_str()
                            );
                        }
                        // Give the agent a moment to transition to Running before polling again.
                        tokio::time::sleep(Duration::from_secs(3)).await;
                    }
                }
            }
            mgr.queue_drainers.lock().await.remove(&key);
        });
    }

    async fn drain_next_after_run(self: &Arc<Self>, agent: AgentKind, session_id: String) {
        // 1. For Codex sessions owned by Redlander (`codex exec`), drain the head item from
        // Codex's native `queue_1.sqlite` only if Codex Desktop hasn't taken ownership.
        if agent == AgentKind::Codex && !codex::has_active_writer_lock(&session_id) {
            let sid_clone = session_id.clone();
            let native_items =
                tokio::task::spawn_blocking(move || codex::read_native_queue(&sid_clone))
                    .await
                    .unwrap_or_default();
            if let Some(head) = native_items.into_iter().next() {
                // Atomic single-winner delete via `thread/queue/delete` prevents double execution.
                if codex::delete_native_queue_item(&session_id, &head.id)
                    .await
                    .unwrap_or(false)
                {
                    self.broadcast_queue(AgentKind::Codex, &session_id).await;
                    let imgs = codex::materialize_queued_images(&session_id, &head.data_url_images);
                    let display = head.to_queued_prompt(false).prompt;
                    let _ = self
                        .dispatch_codex_direct(&session_id, None, head.prompt, display, None, imgs)
                        .await;
                    return;
                }
            }
        }

        // 2. Drain any remaining fallback queue items (e.g. external WorkBuddy Desktop).
        let next = {
            let mut qs = self.prompt_queues.lock().await;
            let item = qs
                .get_mut(&(agent, session_id.clone()))
                .and_then(|q| q.pop_front());
            if qs
                .get(&(agent, session_id.clone()))
                .is_some_and(|q| q.is_empty())
            {
                qs.remove(&(agent, session_id.clone()));
            }
            save_persisted_queues(&qs);
            item
        };
        if let Some(item) = next {
            self.broadcast_queue(agent, &session_id).await;
            let _ = self
                .dispatch_send_now(SessionSendParams {
                    agent,
                    session_id,
                    prompt: item.prompt,
                    cwd: None,
                    model: item.model,
                    effort: None,
                    permission_mode: None,
                    queue_if_busy: false,
                    attachments: item.attachments,
                })
                .await;
        }
    }

    pub async fn create_session(
        self: &Arc<Self>,
        params: SessionCreateParams,
    ) -> Result<SessionRunResult> {
        let run_id = uuid::Uuid::new_v4().to_string();
        let raw_prompt = params.prompt.trim();
        anyhow::ensure!(
            !raw_prompt.is_empty() || !params.attachments.is_empty(),
            "prompt and attachments cannot both be empty"
        );
        let staged = stage_attachments(&run_id, &params.attachments)?;
        let effective_prompt = augment_prompt_with_attachments(raw_prompt, &staged);
        let display_prompt = display_prompt_with_attachments(raw_prompt, &staged);
        let image_paths: Vec<PathBuf> = staged
            .iter()
            .filter(|a| a.is_image)
            .map(|a| a.path.clone())
            .collect();
        let upload_dirs: Vec<PathBuf> = staged
            .first()
            .and_then(|a| a.path.parent().map(PathBuf::from))
            .into_iter()
            .collect();

        match params.agent {
            AgentKind::Codex => {
                let pending_id = format!("pending-{run_id}");
                let child = codex::spawn_run(
                    None,
                    &params.cwd,
                    &effective_prompt,
                    params.model.as_deref(),
                    params.effort.as_deref(),
                    &image_paths,
                )?;
                let (cancel_tx, cancel_rx) = oneshot::channel();
                self.active_runs
                    .lock()
                    .await
                    .insert((AgentKind::Codex, pending_id.clone()), cancel_tx);

                let _ = self.events_tx.send(SessionStreamEvent {
                    agent: AgentKind::Codex,
                    session_id: pending_id.clone(),
                    run_id: Some(run_id.clone()),
                    event_type: "entry".into(),
                    entry: Some(user_entry(&display_prompt)),
                    delta_text: None,
                    status: Some(SessionStatus::Running),
                    error: None,
                    context_usage: None,
                    queued_prompts: None,
                    pending_interaction: None,
                    live_focus: None,
                    task_steps: None,
                });

                let mgr = self.clone();
                let pid = pending_id.clone();
                let rid = run_id.clone();
                let mut bind_rx = self.events_tx.subscribe();
                tokio::spawn(async move {
                    let bound_id = Arc::new(Mutex::new(pid.clone()));
                    let mgr_bind = mgr.clone();
                    let pid_bind = pid.clone();
                    let rid_bind = rid.clone();
                    let bound_id_w = bound_id.clone();
                    let binder = tokio::spawn(async move {
                        while let Ok(ev) = bind_rx.recv().await {
                            if ev.event_type == "session.bound"
                                && ev.agent == AgentKind::Codex
                                && ev.run_id.as_deref() == Some(rid_bind.as_str())
                                && ev.session_id != pid_bind
                            {
                                *bound_id_w.lock().await = ev.session_id.clone();
                                mgr_bind
                                    .rekey_active_session(
                                        AgentKind::Codex,
                                        &pid_bind,
                                        &ev.session_id,
                                    )
                                    .await;
                                break;
                            }
                        }
                    });
                    let cancelled = codex::stream_child(
                        child,
                        pid.clone(),
                        rid,
                        mgr.events_tx.clone(),
                        cancel_rx,
                        None,
                    )
                    .await
                    .unwrap_or(false);
                    binder.abort();
                    let final_id = bound_id.lock().await.clone();
                    {
                        let mut runs = mgr.active_runs.lock().await;
                        runs.remove(&(AgentKind::Codex, pid));
                        runs.remove(&(AgentKind::Codex, final_id.clone()));
                    }
                    if !cancelled {
                        mgr.drain_next_after_run(AgentKind::Codex, final_id).await;
                    }
                });

                Ok(SessionRunResult {
                    session_id: pending_id,
                    run_id,
                    queued: false,
                    queue_id: None,
                    queue_length: 0,
                })
            }

            AgentKind::Codebuddy => {
                let pending_id = format!("pending-{run_id}");
                let spawned = codebuddy::spawn_run(
                    None,
                    &params.cwd,
                    params.model.as_deref(),
                    params.effort.as_deref(),
                    params.permission_mode.as_deref(),
                    &upload_dirs,
                )?;
                let (cancel_tx, cancel_rx) = oneshot::channel();
                self.active_runs
                    .lock()
                    .await
                    .insert((AgentKind::Codebuddy, pending_id.clone()), cancel_tx);
                self.live_codebuddy_inputs
                    .lock()
                    .await
                    .insert(pending_id.clone(), spawned.live_input.clone());

                let _ = self.events_tx.send(SessionStreamEvent {
                    agent: AgentKind::Codebuddy,
                    session_id: pending_id.clone(),
                    run_id: Some(run_id.clone()),
                    event_type: "entry".into(),
                    entry: Some(user_entry(&display_prompt)),
                    delta_text: None,
                    status: Some(SessionStatus::Running),
                    error: None,
                    context_usage: None,
                    queued_prompts: None,
                    pending_interaction: None,
                    live_focus: None,
                    task_steps: None,
                });

                let mgr = self.clone();
                let pid = pending_id.clone();
                let rid = run_id.clone();
                let initial_prompt = effective_prompt.clone();
                let mut bind_rx = self.events_tx.subscribe();
                tokio::spawn(async move {
                    let bound_id = Arc::new(Mutex::new(pid.clone()));
                    let mgr_bind = mgr.clone();
                    let pid_bind = pid.clone();
                    let rid_bind = rid.clone();
                    let bound_id_w = bound_id.clone();
                    let binder = tokio::spawn(async move {
                        while let Ok(ev) = bind_rx.recv().await {
                            if ev.event_type == "session.bound"
                                && ev.agent == AgentKind::Codebuddy
                                && ev.run_id.as_deref() == Some(rid_bind.as_str())
                                && ev.session_id != pid_bind
                            {
                                *bound_id_w.lock().await = ev.session_id.clone();
                                mgr_bind
                                    .rekey_active_session(
                                        AgentKind::Codebuddy,
                                        &pid_bind,
                                        &ev.session_id,
                                    )
                                    .await;
                                break;
                            }
                        }
                    });
                    let cancelled = codebuddy::stream_child(
                        spawned,
                        initial_prompt,
                        pid.clone(),
                        rid,
                        mgr.events_tx.clone(),
                        cancel_rx,
                    )
                    .await
                    .unwrap_or(false);
                    binder.abort();
                    let final_id = bound_id.lock().await.clone();
                    {
                        let mut runs = mgr.active_runs.lock().await;
                        runs.remove(&(AgentKind::Codebuddy, pid.clone()));
                        runs.remove(&(AgentKind::Codebuddy, final_id.clone()));
                    }
                    {
                        let mut inputs = mgr.live_codebuddy_inputs.lock().await;
                        inputs.remove(&pid);
                        inputs.remove(&final_id);
                    }
                    if !cancelled {
                        mgr.drain_next_after_run(AgentKind::Codebuddy, final_id)
                            .await;
                    }
                });

                Ok(SessionRunResult {
                    session_id: pending_id,
                    run_id,
                    queued: false,
                    queue_id: None,
                    queue_length: 0,
                })
            }

            AgentKind::Agv => {
                let sid = agv::create_conversation(
                    &params.cwd,
                    &effective_prompt,
                    params.model.as_deref(),
                    None,
                    self.events_tx.clone(),
                    run_id.clone(),
                )
                .await?;
                Ok(SessionRunResult {
                    session_id: sid,
                    run_id,
                    queued: false,
                    queue_id: None,
                    queue_length: 0,
                })
            }
        }
    }

    pub async fn send_message(
        self: &Arc<Self>,
        params: SessionSendParams,
    ) -> Result<SessionRunResult> {
        let prompt = params.prompt.trim();
        anyhow::ensure!(
            !prompt.is_empty() || !params.attachments.is_empty(),
            "prompt and attachments cannot both be empty"
        );

        match params.agent {
            // 1. Codex: ALWAYS use Codex's native `queue_1.sqlite` (`thread/queue/add`) whenever
            // the thread is busy OR owned by Codex Desktop's exclusive writer lock, so Desktop and
            // Redlander share the exact same native queue (including image attachments!).
            AgentKind::Codex => {
                let is_locked = codex::has_active_writer_lock(&params.session_id);
                let is_busy = is_locked
                    || (params.queue_if_busy
                        && self
                            .is_session_busy(AgentKind::Codex, &params.session_id)
                            .await);
                if is_busy && !params.session_id.starts_with("pending-") {
                    let run_id = uuid::Uuid::new_v4().to_string();
                    let staged = stage_attachments(&params.session_id, &params.attachments)?;
                    let effective_prompt = augment_prompt_with_attachments(prompt, &staged);
                    let display_prompt = display_prompt_with_attachments(prompt, &staged);
                    let image_paths: Vec<PathBuf> = staged
                        .iter()
                        .filter(|a| a.is_image)
                        .map(|a| a.path.clone())
                        .collect();

                    self.cancelled_runs
                        .lock()
                        .await
                        .remove(&(AgentKind::Codex, params.session_id.clone()));

                    let native_id =
                        codex::enqueue_native(&params.session_id, &effective_prompt, &image_paths)
                            .await?;
                    let items = self
                        .merged_queue(AgentKind::Codex, &params.session_id)
                        .await;

                    let still_in_queue = native_id
                        .as_deref()
                        .is_some_and(|nid| items.iter().any(|it| it.id == nid))
                        || (!items.is_empty()
                            && self
                                .is_session_busy(AgentKind::Codex, &params.session_id)
                                .await);

                    if still_in_queue {
                        self.broadcast_queue(AgentKind::Codex, &params.session_id)
                            .await;
                        let qid = native_id.unwrap_or_else(|| run_id.clone());
                        return Ok(SessionRunResult {
                            session_id: params.session_id,
                            run_id: qid.clone(),
                            queued: true,
                            queue_id: Some(qid),
                            queue_length: items.len(),
                        });
                    }
                    if !items.is_empty() {
                        self.broadcast_queue(AgentKind::Codex, &params.session_id)
                            .await;
                    }

                    // Codex Desktop was idle and dequeued the submission instantaneously!
                    let _ = self.events_tx.send(SessionStreamEvent {
                        agent: AgentKind::Codex,
                        session_id: params.session_id.clone(),
                        run_id: Some(run_id.clone()),
                        event_type: "entry".into(),
                        entry: Some(user_entry(&display_prompt)),
                        delta_text: None,
                        status: Some(SessionStatus::Running),
                        error: None,
                        context_usage: None,
                        queued_prompts: None,
                        pending_interaction: None,
                        live_focus: None,
                        task_steps: None,
                    });
                    return Ok(SessionRunResult {
                        session_id: params.session_id,
                        run_id,
                        queued: false,
                        queue_id: None,
                        queue_length: items.len(),
                    });
                }
                self.dispatch_send_now(params).await
            }

            // 2. Antigravity (AGV): ALWAYS deliver directly via `agentapi send-message` into
            // Antigravity's own native message inbox (`.system_generated/messages/`). Never hold
            // AGV messages in Redlander's private queue!
            AgentKind::Agv => {
                let was_busy = self
                    .is_session_busy(AgentKind::Agv, &params.session_id)
                    .await;
                let run_id = uuid::Uuid::new_v4().to_string();
                let staged = stage_attachments(&params.session_id, &params.attachments)?;
                let effective_prompt = augment_prompt_with_attachments(prompt, &staged);
                let display_prompt = display_prompt_with_attachments(prompt, &staged);

                self.cancelled_runs
                    .lock()
                    .await
                    .remove(&(AgentKind::Agv, params.session_id.clone()));

                agv::send_message(
                    &params.session_id,
                    &effective_prompt,
                    params.model.as_deref(),
                    self.events_tx.clone(),
                    run_id.clone(),
                )
                .await?;

                // Only treat the newly delivered message as queued when AGV was already mid-turn.
                // When the session was idle/waiting, `agentapi send-message` writes to
                // `.system_generated/messages/` for ~100-300ms before AGV wakes up and marks
                // `read.json`; broadcasting that transient inbox file as a queue item causes
                // normal chat messages to erroneously appear in the queue drawer.
                if was_busy {
                    let items = self.merged_queue(AgentKind::Agv, &params.session_id).await;
                    if !items.is_empty() {
                        self.broadcast_queue(AgentKind::Agv, &params.session_id)
                            .await;
                        let qid = items
                            .last()
                            .map(|it| it.id.clone())
                            .unwrap_or_else(|| run_id.clone());
                        return Ok(SessionRunResult {
                            session_id: params.session_id,
                            run_id: qid.clone(),
                            queued: true,
                            queue_id: Some(qid),
                            queue_length: items.len(),
                        });
                    }
                }

                let _ = self.events_tx.send(SessionStreamEvent {
                    agent: AgentKind::Agv,
                    session_id: params.session_id.clone(),
                    run_id: Some(run_id.clone()),
                    event_type: "entry".into(),
                    entry: Some(user_entry(&display_prompt)),
                    delta_text: None,
                    status: Some(SessionStatus::Running),
                    error: None,
                    context_usage: None,
                    queued_prompts: None,
                    pending_interaction: None,
                    live_focus: None,
                    task_steps: None,
                });
                Ok(SessionRunResult {
                    session_id: params.session_id,
                    run_id,
                    queued: false,
                    queue_id: None,
                    queue_length: 0,
                })
            }

            // 3. CodeBuddy / WorkBuddy: Pipe directly into the live `codebuddy --input-format stream-json`
            // process's native stdin queue when Redlander owns the process; only fall back to local
            // queue if an external WorkBuddy Desktop run is currently busy.
            AgentKind::Codebuddy => {
                let live_handle = self
                    .live_codebuddy_inputs
                    .lock()
                    .await
                    .get(&params.session_id)
                    .cloned();
                if let Some(handle) = live_handle {
                    let staged = stage_attachments(&params.session_id, &params.attachments)?;
                    let effective_prompt = augment_prompt_with_attachments(prompt, &staged);
                    let display_prompt = display_prompt_with_attachments(prompt, &staged);
                    if let Ok(item) =
                        handle.enqueue(display_prompt, effective_prompt, params.model.clone())
                    {
                        let items = self
                            .merged_queue(AgentKind::Codebuddy, &params.session_id)
                            .await;
                        self.broadcast_queue(AgentKind::Codebuddy, &params.session_id)
                            .await;
                        return Ok(SessionRunResult {
                            session_id: params.session_id,
                            run_id: item.id.clone(),
                            queued: true,
                            queue_id: Some(item.id),
                            queue_length: items.len(),
                        });
                    }
                }

                if params.queue_if_busy
                    && self
                        .is_session_busy(AgentKind::Codebuddy, &params.session_id)
                        .await
                {
                    let queue_id = uuid::Uuid::new_v4().to_string();
                    let item = QueuedPrompt {
                        id: queue_id.clone(),
                        prompt: if prompt.is_empty() {
                            format!("📎 {} file(s)", params.attachments.len())
                        } else {
                            prompt.to_owned()
                        },
                        model: params.model.clone(),
                        created_at_ms: chrono::Utc::now().timestamp_millis(),
                        attachments: params.attachments.clone(),
                        source: Some("redlander".into()),
                        removable: true,
                        can_send_now: true,
                    };
                    let qlen = {
                        let mut qs = self.prompt_queues.lock().await;
                        let q = qs
                            .entry((AgentKind::Codebuddy, params.session_id.clone()))
                            .or_default();
                        q.push_back(item);
                        let len = q.len();
                        save_persisted_queues(&qs);
                        len
                    };
                    self.broadcast_queue(AgentKind::Codebuddy, &params.session_id)
                        .await;
                    self.spawn_queue_drainer(AgentKind::Codebuddy, params.session_id.clone());
                    return Ok(SessionRunResult {
                        session_id: params.session_id,
                        run_id: queue_id.clone(),
                        queued: true,
                        queue_id: Some(queue_id),
                        queue_length: qlen,
                    });
                }

                self.dispatch_send_now(params).await
            }
        }
    }

    fn dispatch_codex_direct<'a>(
        self: &'a Arc<Self>,
        session_id: &'a str,
        cwd_opt: Option<String>,
        effective_prompt: String,
        display_prompt: String,
        model: Option<String>,
        image_paths: Vec<PathBuf>,
    ) -> std::pin::Pin<Box<dyn std::future::Future<Output = Result<SessionRunResult>> + Send + 'a>>
    {
        Box::pin(async move {
            let run_id = uuid::Uuid::new_v4().to_string();
            let cwd = match cwd_opt {
                Some(c) if !c.trim().is_empty() => c,
                _ => self
                    .get_session(AgentKind::Codex, session_id, 1)
                    .await
                    .map(|d| d.session.cwd)
                    .unwrap_or_default(),
            };
            self.cancelled_runs
                .lock()
                .await
                .remove(&(AgentKind::Codex, session_id.to_owned()));

            let _ = self.events_tx.send(SessionStreamEvent {
                agent: AgentKind::Codex,
                session_id: session_id.to_owned(),
                run_id: Some(run_id.clone()),
                event_type: "entry".into(),
                entry: Some(user_entry(&display_prompt)),
                delta_text: None,
                status: Some(SessionStatus::Running),
                error: None,
                context_usage: None,
                queued_prompts: None,
                pending_interaction: None,
                live_focus: None,
                task_steps: None,
            });

            let child = codex::spawn_run(
                Some(session_id),
                &cwd,
                &effective_prompt,
                model.as_deref(),
                None,
                &image_paths,
            )?;
            let (cancel_tx, cancel_rx) = oneshot::channel();
            self.active_runs
                .lock()
                .await
                .insert((AgentKind::Codex, session_id.to_owned()), cancel_tx);

            let mgr = self.clone();
            let sid = session_id.to_owned();
            let rid = run_id.clone();
            let fallback_prompt = effective_prompt;
            tokio::spawn(async move {
                let cancelled = codex::stream_child(
                    child,
                    sid.clone(),
                    rid,
                    mgr.events_tx.clone(),
                    cancel_rx,
                    Some(fallback_prompt),
                )
                .await
                .unwrap_or(false);
                mgr.active_runs
                    .lock()
                    .await
                    .remove(&(AgentKind::Codex, sid.clone()));
                if !cancelled {
                    mgr.drain_next_after_run(AgentKind::Codex, sid).await;
                }
            });

            let qlen = self.merged_queue(AgentKind::Codex, session_id).await.len();
            Ok(SessionRunResult {
                session_id: session_id.to_owned(),
                run_id,
                queued: false,
                queue_id: None,
                queue_length: qlen,
            })
        })
    }

    fn dispatch_send_now(
        self: &Arc<Self>,
        params: SessionSendParams,
    ) -> std::pin::Pin<Box<dyn std::future::Future<Output = Result<SessionRunResult>> + Send + '_>>
    {
        Box::pin(async move {
            let run_id = uuid::Uuid::new_v4().to_string();
            let raw_prompt = params.prompt.trim();
            anyhow::ensure!(
                !raw_prompt.is_empty() || !params.attachments.is_empty(),
                "prompt and attachments cannot both be empty"
            );

            let staged = stage_attachments(&params.session_id, &params.attachments)?;
            let effective_prompt = augment_prompt_with_attachments(raw_prompt, &staged);
            let display_prompt = display_prompt_with_attachments(raw_prompt, &staged);
            let image_paths: Vec<PathBuf> = staged
                .iter()
                .filter(|a| a.is_image)
                .map(|a| a.path.clone())
                .collect();
            let upload_dirs: Vec<PathBuf> = staged
                .first()
                .and_then(|a| a.path.parent().map(PathBuf::from))
                .into_iter()
                .collect();

            let cwd = match params.cwd.clone() {
                Some(c) if !c.trim().is_empty() => c,
                _ => self
                    .get_session(params.agent, &params.session_id, 1)
                    .await
                    .map(|d| d.session.cwd)
                    .unwrap_or_default(),
            };

            // Clear any prior cancellation suppression now that a new run is starting.
            self.cancelled_runs
                .lock()
                .await
                .remove(&(params.agent, params.session_id.clone()));

            // Emit immediate user bubble so mobile UI reflects the dispatched prompt cleanly.
            let _ = self.events_tx.send(SessionStreamEvent {
                agent: params.agent,
                session_id: params.session_id.clone(),
                run_id: Some(run_id.clone()),
                event_type: "entry".into(),
                entry: Some(user_entry(&display_prompt)),
                delta_text: None,
                status: Some(SessionStatus::Running),
                error: None,
                context_usage: None,
                queued_prompts: None,
                pending_interaction: None,
                live_focus: None,
                task_steps: None,
            });

            match params.agent {
                AgentKind::Codex => {
                    // When Codex Desktop (`app-server`) or another live Codex session owns this
                    // thread's exclusive writer lock, `codex exec resume` fails with a thread-store
                    // conflict. Route directly via `codex queue` so the live Desktop session picks
                    // up and executes the prompt immediately.
                    if codex::has_active_writer_lock(&params.session_id) {
                        eprintln!(
                            "redlander-agent: codex thread {} is owned by active writer; delivering via native thread/queue/add",
                            params.session_id
                        );
                        let _ = codex::enqueue_native(
                            &params.session_id,
                            &effective_prompt,
                            &image_paths,
                        )
                        .await?;
                        let qlen = self
                            .merged_queue(AgentKind::Codex, &params.session_id)
                            .await
                            .len();
                        self.broadcast_queue(AgentKind::Codex, &params.session_id)
                            .await;
                        return Ok(SessionRunResult {
                            session_id: params.session_id,
                            run_id,
                            queued: false,
                            queue_id: None,
                            queue_length: qlen,
                        });
                    }

                    let child = codex::spawn_run(
                        Some(&params.session_id),
                        &cwd,
                        &effective_prompt,
                        params.model.as_deref(),
                        params.effort.as_deref(),
                        &image_paths,
                    )?;
                    let (cancel_tx, cancel_rx) = oneshot::channel();
                    self.active_runs
                        .lock()
                        .await
                        .insert((AgentKind::Codex, params.session_id.clone()), cancel_tx);

                    let mgr = self.clone();
                    let sid = params.session_id.clone();
                    let rid = run_id.clone();
                    let fallback_prompt = effective_prompt.clone();
                    tokio::spawn(async move {
                        let cancelled = codex::stream_child(
                            child,
                            sid.clone(),
                            rid,
                            mgr.events_tx.clone(),
                            cancel_rx,
                            Some(fallback_prompt),
                        )
                        .await
                        .unwrap_or(false);
                        mgr.active_runs
                            .lock()
                            .await
                            .remove(&(AgentKind::Codex, sid.clone()));
                        if !cancelled {
                            mgr.drain_next_after_run(AgentKind::Codex, sid).await;
                        }
                    });

                    let qlen = self
                        .prompt_queues
                        .lock()
                        .await
                        .get(&(AgentKind::Codex, params.session_id.clone()))
                        .map(|q| q.len())
                        .unwrap_or(0);
                    Ok(SessionRunResult {
                        session_id: params.session_id,
                        run_id,
                        queued: false,
                        queue_id: None,
                        queue_length: qlen,
                    })
                }

                AgentKind::Codebuddy => {
                    let spawned = codebuddy::spawn_run(
                        Some(&params.session_id),
                        &cwd,
                        params.model.as_deref(),
                        params.effort.as_deref(),
                        params.permission_mode.as_deref(),
                        &upload_dirs,
                    )?;
                    let (cancel_tx, cancel_rx) = oneshot::channel();
                    self.active_runs
                        .lock()
                        .await
                        .insert((AgentKind::Codebuddy, params.session_id.clone()), cancel_tx);
                    self.live_codebuddy_inputs
                        .lock()
                        .await
                        .insert(params.session_id.clone(), spawned.live_input.clone());

                    let mgr = self.clone();
                    let sid = params.session_id.clone();
                    let rid = run_id.clone();
                    let initial_prompt = effective_prompt.clone();
                    tokio::spawn(async move {
                        let cancelled = codebuddy::stream_child(
                            spawned,
                            initial_prompt,
                            sid.clone(),
                            rid,
                            mgr.events_tx.clone(),
                            cancel_rx,
                        )
                        .await
                        .unwrap_or(false);
                        mgr.active_runs
                            .lock()
                            .await
                            .remove(&(AgentKind::Codebuddy, sid.clone()));
                        mgr.live_codebuddy_inputs.lock().await.remove(&sid);
                        if !cancelled {
                            mgr.drain_next_after_run(AgentKind::Codebuddy, sid).await;
                        }
                    });

                    let qlen = self
                        .merged_queue(AgentKind::Codebuddy, &params.session_id)
                        .await
                        .len();
                    Ok(SessionRunResult {
                        session_id: params.session_id,
                        run_id,
                        queued: false,
                        queue_id: None,
                        queue_length: qlen,
                    })
                }

                AgentKind::Agv => {
                    agv::send_message(
                        &params.session_id,
                        &effective_prompt,
                        params.model.as_deref(),
                        self.events_tx.clone(),
                        run_id.clone(),
                    )
                    .await?;
                    let qlen = self
                        .prompt_queues
                        .lock()
                        .await
                        .get(&(AgentKind::Agv, params.session_id.clone()))
                        .map(|q| q.len())
                        .unwrap_or(0);
                    Ok(SessionRunResult {
                        session_id: params.session_id,
                        run_id,
                        queued: false,
                        queue_id: None,
                        queue_length: qlen,
                    })
                }
            }
        })
    }

    async fn rekey_active_session(&self, agent: AgentKind, old_id: &str, new_id: &str) {
        if old_id == new_id {
            return;
        }
        {
            let mut runs = self.active_runs.lock().await;
            if let Some(tx) = runs.remove(&(agent, old_id.to_owned())) {
                runs.insert((agent, new_id.to_owned()), tx);
            }
        }
        if agent == AgentKind::Codebuddy {
            let mut inputs = self.live_codebuddy_inputs.lock().await;
            if let Some(handle) = inputs.remove(old_id) {
                inputs.insert(new_id.to_owned(), handle);
            }
        }
        {
            let mut cancelled = self.cancelled_runs.lock().await;
            if let Some(ts) = cancelled.remove(&(agent, old_id.to_owned())) {
                cancelled.insert((agent, new_id.to_owned()), ts);
            }
        }
        {
            let mut qs = self.prompt_queues.lock().await;
            if let Some(old_q) = qs.remove(&(agent, old_id.to_owned())) {
                qs.entry((agent, new_id.to_owned()))
                    .or_default()
                    .extend(old_q);
                save_persisted_queues(&qs);
            }
        }
    }

    pub async fn cancel_run(&self, agent: AgentKind, session_id: &str) -> Result<bool> {
        let mut stopped = false;
        if agent == AgentKind::Agv {
            // Antigravity's ConversationService/agentapi does not expose a remote turn-cancel RPC.
            // If the desktop conversation is genuinely still running/waiting approval, report that
            // truthfully instead of emitting a fake Idle event that snaps back 500ms later.
            let agv_still_running = match agv::fetch_conversation_meta(session_id).await {
                Some(meta) => meta.running,
                None => self
                    .get_session(AgentKind::Agv, session_id, 1)
                    .await
                    .map(|d| {
                        matches!(
                            d.session.status,
                            SessionStatus::Running | SessionStatus::WaitingInput
                        )
                    })
                    .unwrap_or(false),
            };
            if agv_still_running {
                bail!(
                    "Antigravity runs cannot be stopped remotely; please Allow, Deny, or Stop in Antigravity Desktop UI."
                );
            }
        }
        self.cancelled_runs.lock().await.insert(
            (agent, session_id.to_owned()),
            chrono::Utc::now().timestamp_millis(),
        );
        if agent == AgentKind::Codebuddy {
            self.live_codebuddy_inputs.lock().await.remove(session_id);
        }
        if let Some(cancel_tx) = self
            .active_runs
            .lock()
            .await
            .remove(&(agent, session_id.to_owned()))
        {
            let _ = cancel_tx.send(());
            stopped = true;
        }

        if !stopped
            && agent == AgentKind::Codebuddy
            && let Some(bin) = crate::config::resolve_binary("codebuddy")
        {
            let ok = crate::config::tokio_command(&bin)
                .args(["stop", session_id])
                .env("PATH", crate::config::augmented_path())
                .env("CODEBUDDY_SKIP_GIT_BASH_CHECK", "1")
                .status()
                .await
                .map(|s| s.success())
                .unwrap_or(false);
            if ok {
                stopped = true;
            }
        }

        // Best-effort kill for any orphaned `codex exec resume ... <session_id>` process.
        if !stopped
            && agent == AgentKind::Codex
            && session_id.len() >= 16
            && session_id
                .chars()
                .all(|c| c.is_ascii_alphanumeric() || c == '-')
        {
            #[cfg(not(windows))]
            {
                let pattern = format!("codex.*{session_id}");
                if let Ok(st) = tokio::process::Command::new("pkill")
                    .args(["-f", &pattern])
                    .status()
                    .await
                    && st.success()
                {
                    stopped = true;
                }
            }
        }

        // Always emit Idle/completed so archived or externally-finished sessions immediately stop
        // showing Running instead of leaving the user trapped behind an error banner.
        let _ = self.events_tx.send(SessionStreamEvent {
            agent,
            session_id: session_id.to_owned(),
            run_id: None,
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
        Ok(stopped)
    }
}

fn extract_workspaces(sessions: &[AgentSession]) -> Vec<String> {
    let mut seen = HashSet::new();
    let mut out = Vec::new();
    for s in sessions {
        if !s.cwd.trim().is_empty()
            && std::path::Path::new(&s.cwd).is_dir()
            && seen.insert(s.cwd.clone())
        {
            out.push(s.cwd.clone());
        }
        if out.len() >= 20 {
            break;
        }
    }
    if let Some(home) = home_dir()
        && seen.insert(home.display().to_string())
    {
        out.push(home.display().to_string());
    }
    out
}

struct StagedAttachment {
    filename: String,
    path: PathBuf,
    mime_type: Option<String>,
    size_bytes: usize,
    is_image: bool,
}

fn sanitize_filename(raw: &str) -> String {
    let base = raw.rsplit(['/', '\\']).next().unwrap_or("attachment");
    let cleaned: String = base
        .chars()
        .map(|c| {
            if c.is_alphanumeric() || matches!(c, '.' | '-' | '_') {
                c
            } else {
                '_'
            }
        })
        .collect();
    let trimmed = cleaned.trim_matches('.');
    if trimmed.is_empty() {
        "file.bin".into()
    } else {
        trimmed.chars().take(80).collect()
    }
}

fn is_image_attachment(filename: &str, mime_type: Option<&str>) -> bool {
    if let Some(m) = mime_type
        && m.to_lowercase().starts_with("image/")
    {
        return true;
    }
    let lower = filename.to_lowercase();
    lower.ends_with(".png")
        || lower.ends_with(".jpg")
        || lower.ends_with(".jpeg")
        || lower.ends_with(".webp")
        || lower.ends_with(".gif")
        || lower.ends_with(".heic")
}

fn stage_attachments(
    session_key: &str,
    attachments: &[AttachmentPayload],
) -> Result<Vec<StagedAttachment>> {
    if attachments.is_empty() {
        return Ok(Vec::new());
    }
    anyhow::ensure!(
        attachments.len() <= 10,
        "too many attachments (max 10 per message)"
    );
    let safe_sess: String = session_key
        .chars()
        .filter(|c| c.is_ascii_alphanumeric() || *c == '-' || *c == '_')
        .take(24)
        .collect();
    let dir = config_root()?
        .join("uploads")
        .join(if safe_sess.is_empty() {
            "session"
        } else {
            &safe_sess
        });
    std::fs::create_dir_all(&dir).context("failed to create Redlander uploads directory")?;

    let ts = chrono::Utc::now().timestamp_millis();
    let mut out = Vec::with_capacity(attachments.len());
    for (idx, att) in attachments.iter().enumerate() {
        let bytes = general_purpose::STANDARD
            .decode(att.data_base64.trim())
            .with_context(|| format!("invalid base64 in attachment '{}'", att.filename))?;
        anyhow::ensure!(
            bytes.len() <= 10 * 1024 * 1024,
            "attachment '{}' exceeds 10 MiB limit",
            att.filename
        );
        let safe_name = sanitize_filename(&att.filename);
        let path = dir.join(format!("{ts}-{idx}-{safe_name}"));
        std::fs::write(&path, &bytes)
            .with_context(|| format!("failed to write staged attachment {}", path.display()))?;
        let is_image = is_image_attachment(&safe_name, att.mime_type.as_deref());
        out.push(StagedAttachment {
            filename: safe_name,
            path,
            mime_type: att.mime_type.clone(),
            size_bytes: bytes.len(),
            is_image,
        });
    }
    Ok(out)
}

fn format_bytes(size: usize) -> String {
    if size >= 1024 * 1024 {
        format!("{:.1} MB", size as f64 / (1024.0 * 1024.0))
    } else if size >= 1024 {
        format!("{:.1} KB", size as f64 / 1024.0)
    } else {
        format!("{size} B")
    }
}

fn augment_prompt_with_attachments(raw_prompt: &str, staged: &[StagedAttachment]) -> String {
    if staged.is_empty() {
        return raw_prompt.to_owned();
    }
    let mut body = if raw_prompt.is_empty() {
        "Please inspect the attached file(s).".to_owned()
    } else {
        raw_prompt.to_owned()
    };
    body.push_str("\n\n[Attached files saved on host:\n");
    for att in staged {
        let mime = att
            .mime_type
            .as_deref()
            .unwrap_or("application/octet-stream");
        body.push_str(&format!(
            "- {} ({}, {})\n",
            att.path.display(),
            mime,
            format_bytes(att.size_bytes)
        ));
    }
    body.push(']');
    body
}

fn display_prompt_with_attachments(raw_prompt: &str, staged: &[StagedAttachment]) -> String {
    if staged.is_empty() {
        return raw_prompt.to_owned();
    }
    let badges: Vec<String> = staged
        .iter()
        .map(|a| format!("📎 `{}` ({})", a.filename, format_bytes(a.size_bytes)))
        .collect();
    if raw_prompt.is_empty() {
        badges.join("  ")
    } else {
        format!("{raw_prompt}\n\n{}", badges.join("  "))
    }
}

pub(crate) fn user_entry(prompt: &str) -> TranscriptEntry {
    TranscriptEntry {
        id: uuid::Uuid::new_v4().to_string(),
        kind: EntryKind::User,
        text: prompt.to_owned(),
        tool_name: None,
        tool_args: None,
        tool_output: None,
        status: Some("sent".into()),
        timestamp_ms: Some(chrono::Utc::now().timestamp_millis()),
        model: None,
        interaction: None,
    }
}

// MARK: - Persistent Message Queue Store (`prompt_queues.json`)

fn prompt_queues_path() -> Result<PathBuf> {
    Ok(config_root()?.join("prompt_queues.json"))
}

fn parse_queue_store_key(key: &str) -> Option<(AgentKind, String)> {
    let (prefix, sid) = key.split_once(':')?;
    let agent = match prefix {
        "codex" => AgentKind::Codex,
        "agv" => AgentKind::Agv,
        "codebuddy" => AgentKind::Codebuddy,
        _ => return None,
    };
    if sid.is_empty() {
        return None;
    }
    Some((agent, sid.to_owned()))
}

fn load_persisted_queues() -> HashMap<(AgentKind, String), VecDeque<QueuedPrompt>> {
    let Ok(path) = prompt_queues_path() else {
        return HashMap::new();
    };
    let Ok(bytes) = std::fs::read(path) else {
        return HashMap::new();
    };
    let Ok(raw) = serde_json::from_slice::<HashMap<String, Vec<QueuedPrompt>>>(&bytes) else {
        return HashMap::new();
    };
    let mut out = HashMap::new();
    for (k, items) in raw {
        if !items.is_empty()
            && let Some(parsed) = parse_queue_store_key(&k)
        {
            out.insert(parsed, VecDeque::from(items));
        }
    }
    out
}

fn save_persisted_queues(queues: &HashMap<(AgentKind, String), VecDeque<QueuedPrompt>>) {
    let Ok(path) = prompt_queues_path() else {
        return;
    };
    if let Some(parent) = path.parent() {
        let _ = std::fs::create_dir_all(parent);
    }
    let serializable: HashMap<String, Vec<&QueuedPrompt>> = queues
        .iter()
        .filter(|(_, q)| !q.is_empty())
        .map(|((agent, sid), q)| (archive_store_key(*agent, sid), q.iter().collect()))
        .collect();
    if let Ok(json) = serde_json::to_vec_pretty(&serializable) {
        let tmp = path.with_extension("json.tmp");
        if std::fs::write(&tmp, &json).is_ok() && std::fs::rename(&tmp, &path).is_err() {
            let _ = std::fs::write(&path, &json);
            let _ = std::fs::remove_file(&tmp);
        }
    }
}

// MARK: - Local Archive Fallback Store

fn archive_store_key(agent: AgentKind, session_id: &str) -> String {
    format!("{}:{session_id}", agent.as_str())
}

fn local_archived_path() -> Result<PathBuf> {
    Ok(config_root()?.join("archived_sessions.json"))
}

fn load_local_archived_set() -> HashSet<String> {
    let Ok(path) = local_archived_path() else {
        return HashSet::new();
    };
    let Ok(bytes) = std::fs::read(path) else {
        return HashSet::new();
    };
    serde_json::from_slice::<HashSet<String>>(&bytes).unwrap_or_default()
}

fn update_local_archived_set(agent: AgentKind, session_id: &str, archived: bool) -> Result<()> {
    let path = local_archived_path()?;
    if let Some(parent) = path.parent() {
        std::fs::create_dir_all(parent)?;
    }
    let mut set = load_local_archived_set();
    let key = archive_store_key(agent, session_id);
    if archived {
        set.insert(key);
    } else {
        set.remove(&key);
    }
    let json = serde_json::to_vec_pretty(&set)?;
    std::fs::write(&path, json)?;
    Ok(())
}

// MARK: - Secure Remote Host File Reader (`file.read`)

fn percent_decode_utf8(input: &str) -> String {
    let bytes = input.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%'
            && i + 2 < bytes.len()
            && let (Some(h), Some(l)) = (
                (bytes[i + 1] as char).to_digit(16),
                (bytes[i + 2] as char).to_digit(16),
            )
        {
            out.push(((h << 4) | l) as u8);
            i += 3;
            continue;
        }
        out.push(bytes[i]);
        i += 1;
    }
    String::from_utf8_lossy(&out).into_owned()
}

fn normalize_host_path(raw: &str) -> PathBuf {
    let mut s = raw.trim().to_owned();
    if let Some(rest) = s.strip_prefix("file://localhost") {
        s = rest.to_owned();
    } else if let Some(rest) = s.strip_prefix("file://") {
        s = rest.to_owned();
    }
    // Strip any URL fragment (#L10-L20) or query if caller forgot to strip it.
    if let Some(hash) = s.find('#') {
        s.truncate(hash);
    }
    s = percent_decode_utf8(&s);
    // Normalize Windows file:///C:/... -> C:/...
    if s.len() >= 3
        && s.starts_with('/')
        && s.as_bytes()[1].is_ascii_alphabetic()
        && s.as_bytes()[2] == b':'
    {
        s = s[1..].to_owned();
    }
    if let Some(rest) = s.strip_prefix("~/")
        && let Some(home) = home_dir()
    {
        return home.join(rest);
    }
    PathBuf::from(s)
}

fn is_blocked_secret_path(path: &std::path::Path) -> bool {
    let lower = path.to_string_lossy().replace('\\', "/").to_lowercase();
    let name = path
        .file_name()
        .and_then(|n| n.to_str())
        .unwrap_or("")
        .to_lowercase();
    if matches!(
        name.as_str(),
        "id_rsa"
            | "id_ed25519"
            | "id_ecdsa"
            | "id_dsa"
            | "identity.key"
            | "device-key.pem"
            | "ca.key"
    ) {
        return true;
    }
    if lower.contains("/.ssh/") && (name.starts_with("id_") && !name.ends_with(".pub")) {
        return true;
    }
    if lower.contains("/.config/redlander/") && (name.ends_with(".key") || name.ends_with(".pem")) {
        return true;
    }
    false
}

fn guess_mime_type(path: &std::path::Path) -> &'static str {
    match path
        .extension()
        .and_then(|e| e.to_str())
        .map(|s| s.to_ascii_lowercase())
        .as_deref()
    {
        Some("png") => "image/png",
        Some("jpg" | "jpeg") => "image/jpeg",
        Some("gif") => "image/gif",
        Some("webp") => "image/webp",
        Some("heic" | "heif") => "image/heic",
        Some("bmp") => "image/bmp",
        Some("tif" | "tiff") => "image/tiff",
        Some("svg") => "image/svg+xml",
        Some("mp4") => "video/mp4",
        Some("mov") => "video/quicktime",
        Some("m4v") => "video/x-m4v",
        Some("webm") => "video/webm",
        Some("mkv") => "video/x-matroska",
        Some("avi") => "video/x-msvideo",
        Some("mp3") => "audio/mpeg",
        Some("m4a") => "audio/mp4",
        Some("wav") => "audio/wav",
        Some("ogg") => "audio/ogg",
        Some("md" | "markdown") => "text/markdown",
        Some("json") => "application/json",
        Some("yaml" | "yml") => "text/yaml",
        Some("toml") => "text/toml",
        Some("rs") => "text/x-rust",
        Some("swift") => "text/x-swift",
        Some("py") => "text/x-python",
        Some("ts" | "tsx") => "text/typescript",
        Some("js" | "jsx") => "text/javascript",
        Some("sh" | "bash" | "zsh") => "text/x-shellscript",
        Some("ps1") => "text/x-powershell",
        Some("html" | "htm") => "text/html",
        Some("css") => "text/css",
        Some("pdf") => "application/pdf",
        _ => "text/plain",
    }
}

pub fn read_host_file(params: FileReadParams) -> Result<FileReadResult> {
    let raw_path = normalize_host_path(&params.path);
    anyhow::ensure!(!raw_path.as_os_str().is_empty(), "empty file path");
    anyhow::ensure!(
        raw_path.exists(),
        "file not found on host: {}",
        raw_path.display()
    );
    let canonical = std::fs::canonicalize(&raw_path).unwrap_or(raw_path);
    anyhow::ensure!(
        !is_blocked_secret_path(&canonical),
        "refusing to read private key file: {}",
        canonical.display()
    );

    let filename = canonical
        .file_name()
        .and_then(|n| n.to_str())
        .map(str::to_owned)
        .unwrap_or_else(|| canonical.display().to_string());
    let display_path = canonical.display().to_string();
    let meta = std::fs::metadata(&canonical)
        .with_context(|| format!("failed to stat {}", canonical.display()))?;

    if meta.is_dir() {
        let mut entries = Vec::new();
        for entry in std::fs::read_dir(&canonical)? {
            let Ok(entry) = entry else { continue };
            let p = entry.path();
            let name = entry.file_name().to_string_lossy().into_owned();
            let emeta = entry.metadata().ok();
            let is_dir = emeta.as_ref().is_some_and(|m| m.is_dir());
            let size = emeta.as_ref().map(|m| m.len()).unwrap_or(0);
            entries.push(FileDirEntry {
                name,
                path: p.display().to_string(),
                is_directory: is_dir,
                size_bytes: size,
            });
        }
        entries.sort_by(|a, b| {
            b.is_directory
                .cmp(&a.is_directory)
                .then_with(|| a.name.to_lowercase().cmp(&b.name.to_lowercase()))
        });
        let truncated = entries.len() > 200;
        entries.truncate(200);
        return Ok(FileReadResult {
            path: display_path,
            filename,
            is_directory: true,
            is_binary: false,
            mime_type: "inode/directory".into(),
            size_bytes: meta.len(),
            truncated,
            total_lines: None,
            start_line: None,
            end_line: None,
            content: None,
            data_base64: None,
            entries,
        });
    }

    let mime = guess_mime_type(&canonical).to_owned();
    let is_image = mime.starts_with("image/") && mime != "image/svg+xml";
    let is_video_or_audio = mime.starts_with("video/") || mime.starts_with("audio/");
    if is_image {
        // Fast cached JPEG thumbnail path for inline chat previews (~25-45 KB instead of 3 MB PNGs!).
        if let Some(req_max_px) = params.thumbnail_max_px
            && req_max_px > 0
            && meta.len() <= 32 * 1024 * 1024
            && let Some(thumb_bytes) = make_cached_jpeg_thumbnail(&canonical, &meta, req_max_px)
        {
            return Ok(FileReadResult {
                path: display_path,
                filename,
                is_directory: false,
                is_binary: true,
                mime_type: "image/jpeg".into(),
                size_bytes: meta.len(),
                truncated: false,
                total_lines: None,
                start_line: None,
                end_line: None,
                content: None,
                data_base64: Some(general_purpose::STANDARD.encode(&thumb_bytes)),
                entries: Vec::new(),
            });
        }

        // Inline up to 8 MiB directly in one RPC; larger images return metadata so iOS streams via file.read_chunk.
        let inline_cap = 8 * 1024 * 1024u64;
        if meta.len() <= inline_cap {
            let bytes = std::fs::read(&canonical)?;
            return Ok(FileReadResult {
                path: display_path,
                filename,
                is_directory: false,
                is_binary: true,
                mime_type: mime,
                size_bytes: meta.len(),
                truncated: false,
                total_lines: None,
                start_line: None,
                end_line: None,
                content: None,
                data_base64: Some(general_purpose::STANDARD.encode(&bytes)),
                entries: Vec::new(),
            });
        }
        return Ok(FileReadResult {
            path: display_path,
            filename,
            is_directory: false,
            is_binary: true,
            mime_type: mime,
            size_bytes: meta.len(),
            truncated: true,
            total_lines: None,
            start_line: None,
            end_line: None,
            content: None,
            data_base64: None,
            entries: Vec::new(),
        });
    }

    if is_video_or_audio {
        // Return metadata immediately so iOS streams arbitrary-size videos via `file.read_chunk` with progress.
        return Ok(FileReadResult {
            path: display_path,
            filename,
            is_directory: false,
            is_binary: true,
            mime_type: mime,
            size_bytes: meta.len(),
            truncated: true,
            total_lines: None,
            start_line: None,
            end_line: None,
            content: None,
            data_base64: None,
            entries: Vec::new(),
        });
    }

    let max_bytes = params.max_bytes.clamp(4096, 1024 * 1024);
    let mut file = std::fs::File::open(&canonical)?;
    let mut buf = Vec::new();
    use std::io::Read as _;
    let read_cap = (max_bytes as u64).min(meta.len()) as usize;
    file.by_ref().take(read_cap as u64).read_to_end(&mut buf)?;
    let probe_len = buf.len().min(4096);
    let is_binary = buf[..probe_len].contains(&0);
    if is_binary {
        return Ok(FileReadResult {
            path: display_path,
            filename,
            is_directory: false,
            is_binary: true,
            mime_type: if mime == "text/plain" {
                "application/octet-stream".into()
            } else {
                mime
            },
            size_bytes: meta.len(),
            truncated: meta.len() > read_cap as u64,
            total_lines: None,
            start_line: None,
            end_line: None,
            content: None,
            data_base64: None,
            entries: Vec::new(),
        });
    }

    // For large text files where a line window is requested, slice around the requested line range.
    if meta.len() > max_bytes as u64
        && let Some(req_start) = params.start_line
    {
        let full = std::fs::read(&canonical).unwrap_or(buf);
        let text = String::from_utf8_lossy(&full);
        let lines: Vec<&str> = text.lines().collect();
        let total = lines.len();
        let req_end = params.end_line.unwrap_or(req_start).max(req_start);
        let win_start = req_start.saturating_sub(120).max(1);
        let win_end = (req_end + 120).min(total).max(win_start);
        let slice = if total == 0 {
            String::new()
        } else {
            lines[(win_start - 1)..win_end.min(total)].join("\n")
        };
        return Ok(FileReadResult {
            path: display_path,
            filename,
            is_directory: false,
            is_binary: false,
            mime_type: mime,
            size_bytes: meta.len(),
            truncated: win_start > 1 || win_end < total,
            total_lines: Some(total),
            start_line: Some(win_start),
            end_line: Some(win_end),
            content: Some(slice),
            data_base64: None,
            entries: Vec::new(),
        });
    }

    let text = String::from_utf8_lossy(&buf).into_owned();
    let total_lines = text.lines().count();
    Ok(FileReadResult {
        path: display_path,
        filename,
        is_directory: false,
        is_binary: false,
        mime_type: mime,
        size_bytes: meta.len(),
        truncated: meta.len() > read_cap as u64,
        total_lines: Some(total_lines),
        start_line: Some(1),
        end_line: Some(total_lines.max(1)),
        content: Some(text),
        data_base64: None,
        entries: Vec::new(),
    })
}

/// Streams arbitrary-size binary media (videos, large screenshots, recordings) in bounded E2E chunks.
pub fn read_host_file_chunk(params: FileChunkParams) -> Result<FileChunkResult> {
    let raw_path = normalize_host_path(&params.path);
    anyhow::ensure!(!raw_path.as_os_str().is_empty(), "empty file path");
    anyhow::ensure!(
        raw_path.exists(),
        "file not found on host: {}",
        raw_path.display()
    );
    let canonical = std::fs::canonicalize(&raw_path).unwrap_or(raw_path);
    anyhow::ensure!(
        !is_blocked_secret_path(&canonical),
        "refusing to read private key file: {}",
        canonical.display()
    );
    let meta = std::fs::metadata(&canonical)
        .with_context(|| format!("failed to stat {}", canonical.display()))?;
    anyhow::ensure!(
        !meta.is_dir(),
        "cannot stream directory as chunks: {}",
        canonical.display()
    );
    let total_size = meta.len();
    anyhow::ensure!(
        total_size <= 256 * 1024 * 1024,
        "file exceeds 256 MiB streaming limit ({total_size} bytes)"
    );

    let filename = canonical
        .file_name()
        .and_then(|n| n.to_str())
        .map(str::to_owned)
        .unwrap_or_else(|| canonical.display().to_string());
    let mime = guess_mime_type(&canonical).to_owned();
    let chunk_len = params.length.clamp(4096, 2 * 1024 * 1024);

    let mut buf = Vec::new();
    if params.offset < total_size {
        use std::io::{Read as _, Seek as _, SeekFrom};
        let mut f = std::fs::File::open(&canonical)?;
        f.seek(SeekFrom::Start(params.offset))?;
        f.take(chunk_len as u64).read_to_end(&mut buf)?;
    }
    let eof = params.offset.saturating_add(buf.len() as u64) >= total_size;

    Ok(FileChunkResult {
        path: canonical.display().to_string(),
        filename,
        mime_type: mime,
        offset: params.offset,
        total_size,
        eof,
        data_base64: general_purpose::STANDARD.encode(&buf),
    })
}

/// Generates & disk-caches a fast JPEG thumbnail scaled to fit within `max_px`.
fn make_cached_jpeg_thumbnail(
    path: &std::path::Path,
    meta: &std::fs::Metadata,
    max_px: u32,
) -> Option<Vec<u8>> {
    let clamped = max_px.clamp(120, 1280);
    let mtime_ms = meta
        .modified()
        .ok()
        .and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok())
        .map(|d| d.as_millis())
        .unwrap_or(0);
    let mut hasher = Sha256::new();
    hasher.update(path.to_string_lossy().as_bytes());
    hasher.update(mtime_ms.to_le_bytes());
    hasher.update(meta.len().to_le_bytes());
    hasher.update(clamped.to_le_bytes());
    let key = format!("{:x}", hasher.finalize());

    let cache_dir = config_root().ok().map(|r| r.join("thumb-cache"));
    let cache_file = cache_dir.as_ref().map(|d| d.join(format!("{key}.jpg")));
    if let Some(ref cf) = cache_file
        && let Ok(cached) = std::fs::read(cf)
        && !cached.is_empty()
    {
        return Some(cached);
    }

    let img = image::open(path).ok()?;
    let resized = if img.width() > clamped || img.height() > clamped {
        img.resize(clamped, clamped, image::imageops::FilterType::Triangle)
    } else {
        img
    };
    let rgb = resized.to_rgb8();
    let mut out = Vec::with_capacity(32 * 1024);
    let mut encoder = image::codecs::jpeg::JpegEncoder::new_with_quality(&mut out, 78);
    encoder.encode_image(&rgb).ok()?;

    if let (Some(dir), Some(cf)) = (cache_dir, cache_file)
        && std::fs::create_dir_all(&dir).is_ok()
    {
        let _ = std::fs::write(cf, &out);
    }
    Some(out)
}

// MARK: - Workspace Git Inspector (`git.status` & `git.diff`)

fn run_git_cmd(cwd: &std::path::Path, args: &[&str]) -> Result<std::process::Output> {
    std_command(std::path::Path::new("git"))
        .arg("-c")
        .arg("core.quotepath=false")
        .arg("-C")
        .arg(cwd)
        .args(args)
        .output()
        .with_context(|| format!("failed to invoke git in {}", cwd.display()))
}

pub fn run_git_status(raw_cwd: &str) -> Result<GitStatusResult> {
    let cwd = normalize_host_path(raw_cwd);
    if cwd.as_os_str().is_empty() || !cwd.exists() {
        return Ok(GitStatusResult {
            is_repo: false,
            root: raw_cwd.to_owned(),
            branch: String::new(),
            ahead: 0,
            behind: 0,
            files: Vec::new(),
            recent_commits: Vec::new(),
        });
    }

    let top = run_git_cmd(&cwd, &["rev-parse", "--show-toplevel"])?;
    if !top.status.success() {
        return Ok(GitStatusResult {
            is_repo: false,
            root: cwd.display().to_string(),
            branch: String::new(),
            ahead: 0,
            behind: 0,
            files: Vec::new(),
            recent_commits: Vec::new(),
        });
    }
    let root = String::from_utf8_lossy(&top.stdout).trim().to_owned();
    let root_path = PathBuf::from(&root);

    let branch_out = run_git_cmd(&root_path, &["branch", "--show-current"])?;
    let mut branch = String::from_utf8_lossy(&branch_out.stdout)
        .trim()
        .to_owned();
    if branch.is_empty()
        && let Ok(head_out) = run_git_cmd(&root_path, &["rev-parse", "--short", "HEAD"])
        && head_out.status.success()
    {
        branch = format!(
            "detached@{}",
            String::from_utf8_lossy(&head_out.stdout).trim()
        );
    }

    let (mut ahead, mut behind) = (0u32, 0u32);
    if let Ok(ab) = run_git_cmd(
        &root_path,
        &["rev-list", "--left-right", "--count", "HEAD...@{u}"],
    ) && ab.status.success()
    {
        let s = String::from_utf8_lossy(&ab.stdout);
        let parts: Vec<&str> = s.split_whitespace().collect();
        if parts.len() == 2 {
            ahead = parts[0].parse().unwrap_or(0);
            behind = parts[1].parse().unwrap_or(0);
        }
    }

    let status_out = run_git_cmd(
        &root_path,
        &["status", "--porcelain=v1", "-uall", "--no-renames"],
    )?;
    let mut files = Vec::new();
    for line in String::from_utf8_lossy(&status_out.stdout).lines() {
        if line.len() < 4 {
            continue;
        }
        let code = &line[0..2];
        let mut path = line[3..].trim().to_owned();
        if path.starts_with('"') && path.ends_with('"') && path.len() >= 2 {
            path = path[1..path.len() - 1].to_owned();
        }
        let bytes = code.as_bytes();
        let untracked = code == "??";
        let staged = !untracked && bytes[0] != b' ';
        let unstaged = !untracked && bytes[1] != b' ';
        files.push(GitFileChange {
            path,
            code: code.to_owned(),
            staged,
            unstaged,
            untracked,
        });
        if files.len() >= 250 {
            break;
        }
    }

    let log_out = run_git_cmd(
        &root_path,
        &[
            "log",
            "-n",
            "12",
            "--pretty=format:%H%x1f%h%x1f%s%x1f%cr%x1f%an",
        ],
    )?;
    let mut recent_commits = Vec::new();
    if log_out.status.success() {
        for line in String::from_utf8_lossy(&log_out.stdout).lines() {
            let parts: Vec<&str> = line.split('\x1f').collect();
            if parts.len() >= 5 {
                recent_commits.push(GitCommitSummary {
                    hash: parts[0].to_owned(),
                    short_hash: parts[1].to_owned(),
                    subject: parts[2].to_owned(),
                    relative_time: parts[3].to_owned(),
                    author: parts[4].to_owned(),
                });
            }
        }
    }

    Ok(GitStatusResult {
        is_repo: true,
        root,
        branch,
        ahead,
        behind,
        files,
        recent_commits,
    })
}

pub fn run_git_diff(params: GitDiffParams) -> Result<GitDiffResult> {
    let cwd = normalize_host_path(&params.cwd);
    anyhow::ensure!(cwd.exists(), "workspace does not exist: {}", cwd.display());
    let top = run_git_cmd(&cwd, &["rev-parse", "--show-toplevel"])?;
    anyhow::ensure!(
        top.status.success(),
        "not a git repository: {}",
        cwd.display()
    );
    let root = PathBuf::from(String::from_utf8_lossy(&top.stdout).trim());

    let max_diff_bytes = 512 * 1024;
    let raw_bytes: Vec<u8> = if let Some(ref commit) = params.commit
        && !commit.trim().is_empty()
    {
        let out = run_git_cmd(&root, &["show", "--stat", "--patch", commit.trim()])?;
        anyhow::ensure!(
            out.status.success(),
            "git show failed: {}",
            String::from_utf8_lossy(&out.stderr)
        );
        out.stdout
    } else if let Some(ref rel_path) = params.path
        && !rel_path.trim().is_empty()
    {
        let rel = rel_path.trim();
        let mut args = vec!["diff"];
        if params.staged {
            args.push("--cached");
        }
        args.push("--");
        args.push(rel);
        let out = run_git_cmd(&root, &args)?;
        if out.stdout.is_empty() && !params.staged {
            // Try staged diff or synthesize a diff for an untracked file.
            let staged_out = run_git_cmd(&root, &["diff", "--cached", "--", rel])?;
            if !staged_out.stdout.is_empty() {
                staged_out.stdout
            } else {
                let full_file = root.join(rel);
                if full_file.is_file() && !is_blocked_secret_path(&full_file) {
                    let bytes = std::fs::read(&full_file).unwrap_or_default();
                    let probe = bytes.len().min(4096);
                    if bytes[..probe].contains(&0) {
                        format!(
                            "diff --git a/{rel} b/{rel}\nnew binary file ({} bytes)\n",
                            bytes.len()
                        )
                        .into_bytes()
                    } else {
                        let text = String::from_utf8_lossy(&bytes);
                        let mut synth = format!(
                            "diff --git a/{rel} b/{rel}\nnew file\n--- /dev/null\n+++ b/{rel}\n"
                        );
                        let lines: Vec<&str> = text.lines().collect();
                        synth.push_str(&format!("@@ -0,0 +1,{} @@\n", lines.len()));
                        for l in lines {
                            synth.push('+');
                            synth.push_str(l);
                            synth.push('\n');
                            if synth.len() > max_diff_bytes {
                                break;
                            }
                        }
                        synth.into_bytes()
                    }
                } else {
                    Vec::new()
                }
            }
        } else {
            out.stdout
        }
    } else {
        if params.staged {
            run_git_cmd(&root, &["diff", "--cached"])?.stdout
        } else {
            let out = run_git_cmd(&root, &["diff", "HEAD"])?;
            if out.status.success() {
                out.stdout
            } else {
                run_git_cmd(&root, &["diff"])?.stdout
            }
        }
    };

    let truncated = raw_bytes.len() > max_diff_bytes;
    let slice = if truncated {
        &raw_bytes[..max_diff_bytes]
    } else {
        &raw_bytes[..]
    };
    let diff = String::from_utf8_lossy(slice).into_owned();
    Ok(GitDiffResult { diff, truncated })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn normalize_file_urls_and_windows_paths() {
        assert_eq!(
            normalize_host_path("file:///Users/marco/my%20file.md#L10-L20"),
            PathBuf::from("/Users/marco/my file.md")
        );
        assert_eq!(
            normalize_host_path("file:///C:/Users/demo/notes.txt#L5"),
            PathBuf::from("C:/Users/demo/notes.txt")
        );
        assert!(is_blocked_secret_path(std::path::Path::new(
            "/Users/marco/.ssh/id_ed25519"
        )));
        assert!(is_blocked_secret_path(std::path::Path::new(
            "/Users/marco/.config/redlander/identity.key"
        )));
        assert!(!is_blocked_secret_path(std::path::Path::new(
            "/Users/marco/lab/redlander/install.ps1"
        )));
    }

    #[test]
    fn read_host_file_reads_text_and_directory() {
        let dir = std::env::temp_dir().join(format!("redlander-fr-{}", uuid::Uuid::new_v4()));
        std::fs::create_dir_all(&dir).unwrap();
        let file = dir.join("hello.rs");
        std::fs::write(&file, "fn main() {\n    println!(\"hi\");\n}\n").unwrap();

        let res = read_host_file(FileReadParams {
            path: format!("file://{}#L1-L2", file.display()),
            start_line: Some(1),
            end_line: Some(2),
            max_bytes: 65536,
            thumbnail_max_px: None,
        })
        .unwrap();
        assert!(!res.is_directory);
        assert!(!res.is_binary);
        assert_eq!(res.filename, "hello.rs");
        assert_eq!(res.total_lines, Some(3));
        assert!(res.content.unwrap().contains("println!"));

        let dres = read_host_file(FileReadParams {
            path: dir.display().to_string(),
            start_line: None,
            end_line: None,
            max_bytes: 65536,
            thumbnail_max_px: None,
        })
        .unwrap();
        assert!(dres.is_directory);
        assert_eq!(dres.entries.len(), 1);
        assert_eq!(dres.entries[0].name, "hello.rs");

        // Verify thumbnail generation for PNG images
        let png = dir.join("sample.png");
        let img = image::RgbImage::from_fn(800, 600, |x, y| {
            image::Rgb([(x % 255) as u8, (y % 255) as u8, 128])
        });
        img.save(&png).unwrap();
        let thumb = read_host_file(FileReadParams {
            path: png.display().to_string(),
            start_line: None,
            end_line: None,
            max_bytes: 65536,
            thumbnail_max_px: Some(320),
        })
        .unwrap();
        assert_eq!(thumb.mime_type, "image/jpeg");
        let thumb_bytes = general_purpose::STANDARD
            .decode(thumb.data_base64.unwrap())
            .unwrap();
        let decoded = image::load_from_memory(&thumb_bytes).unwrap();
        assert!(decoded.width() <= 320 && decoded.height() <= 320);

        // Verify video metadata & chunked binary streaming
        let vid = dir.join("clip.mp4");
        let payload = vec![0x42u8; 10_000];
        std::fs::write(&vid, &payload).unwrap();
        let meta = read_host_file(FileReadParams {
            path: vid.display().to_string(),
            start_line: None,
            end_line: None,
            max_bytes: 65536,
            thumbnail_max_px: None,
        })
        .unwrap();
        assert_eq!(meta.mime_type, "video/mp4");
        assert!(meta.is_binary);
        assert!(meta.data_base64.is_none());
        assert_eq!(meta.size_bytes, 10_000);

        let c1 = read_host_file_chunk(FileChunkParams {
            path: vid.display().to_string(),
            offset: 0,
            length: 4096,
        })
        .unwrap();
        assert!(!c1.eof);
        assert_eq!(c1.total_size, 10_000);
        let b1 = general_purpose::STANDARD.decode(&c1.data_base64).unwrap();
        assert_eq!(b1.len(), 4096);

        let c2 = read_host_file_chunk(FileChunkParams {
            path: vid.display().to_string(),
            offset: 4096,
            length: 8192,
        })
        .unwrap();
        assert!(c2.eof);
        let b2 = general_purpose::STANDARD.decode(&c2.data_base64).unwrap();
        assert_eq!(b1.len() + b2.len(), 10_000);

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn git_status_and_diff_work_in_temp_repo() {
        let dir = std::env::temp_dir().join(format!("redlander-git-{}", uuid::Uuid::new_v4()));
        std::fs::create_dir_all(&dir).unwrap();
        let init = run_git_cmd(&dir, &["init"]);
        if init.is_err() {
            let _ = std::fs::remove_dir_all(&dir);
            return;
        }
        let _ = run_git_cmd(&dir, &["config", "user.email", "test@redlander.dev"]);
        let _ = run_git_cmd(&dir, &["config", "user.name", "Redlander Test"]);

        let f1 = dir.join("tracked.txt");
        std::fs::write(&f1, "line1\nline2\n").unwrap();
        let _ = run_git_cmd(&dir, &["add", "tracked.txt"]);
        let _ = run_git_cmd(&dir, &["commit", "-m", "initial commit"]);

        std::fs::write(&f1, "line1\nline2 modified\n").unwrap();
        let f2 = dir.join("new_note.md");
        std::fs::write(&f2, "# Hello\n").unwrap();

        let status = run_git_status(&dir.display().to_string()).unwrap();
        assert!(status.is_repo);
        assert_eq!(status.files.len(), 2);
        assert_eq!(status.recent_commits.len(), 1);
        assert_eq!(status.recent_commits[0].subject, "initial commit");

        let diff_tracked = run_git_diff(GitDiffParams {
            cwd: dir.display().to_string(),
            path: Some("tracked.txt".to_owned()),
            staged: false,
            commit: None,
        })
        .unwrap();
        assert!(diff_tracked.diff.contains("+line2 modified"));

        let diff_untracked = run_git_diff(GitDiffParams {
            cwd: dir.display().to_string(),
            path: Some("new_note.md".to_owned()),
            staged: false,
            commit: None,
        })
        .unwrap();
        assert!(diff_untracked.diff.contains("+# Hello"));

        let diff_commit = run_git_diff(GitDiffParams {
            cwd: dir.display().to_string(),
            path: None,
            staged: false,
            commit: Some(status.recent_commits[0].hash.clone()),
        })
        .unwrap();
        assert!(diff_commit.diff.contains("initial commit"));

        let _ = std::fs::remove_dir_all(&dir);
    }
}
