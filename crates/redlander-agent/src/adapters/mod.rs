//! Unified multi-agent manager coordinating Codex, Antigravity (AGV), and CodeBuddy.

pub mod agv;
pub mod codebuddy;
pub mod codex;

use crate::config::{config_root, current_user, default_host_name, home_dir};
use anyhow::{Context, Result, bail};
use base64::{Engine, engine::general_purpose};
use redlander_core::protocol::{
    AgentKind, AgentSession, AttachmentPayload, EntryKind, HostOverview, QueuedPrompt,
    SessionCreateParams, SessionDetail, SessionRunResult, SessionSendParams, SessionStatus,
    SessionStreamEvent, TranscriptEntry,
};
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
    prompt_queues: Mutex<HashMap<(AgentKind, String), VecDeque<QueuedPrompt>>>,
    agv_drainers: Mutex<HashSet<String>>,
    overview_cache: Mutex<Option<(Instant, HostOverview)>>,
    workspaces_cache: Mutex<Option<(Instant, Vec<String>)>>,
}

impl AgentManager {
    pub fn new(fingerprint: String) -> Arc<Self> {
        Self::with_lan_endpoints(fingerprint, Vec::new())
    }

    pub fn with_lan_endpoints(fingerprint: String, lan_endpoints: Vec<String>) -> Arc<Self> {
        let (events_tx, _) = broadcast::channel(512);
        Arc::new(Self {
            started_at: Instant::now(),
            fingerprint,
            lan_endpoints,
            events_tx,
            active_runs: Mutex::new(HashMap::new()),
            prompt_queues: Mutex::new(HashMap::new()),
            agv_drainers: Mutex::new(HashSet::new()),
            overview_cache: Mutex::new(None),
            workspaces_cache: Mutex::new(None),
        })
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

    /// Returns a cached HostOverview (15s TTL) without blocking the Tokio runtime.
    pub async fn host_overview_cached(&self, force_refresh: bool) -> HostOverview {
        if !force_refresh
            && let Some((ts, mut cached)) = self.overview_cache.lock().await.clone()
            && ts.elapsed() < Duration::from_secs(15)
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
        let queue_counts: HashMap<(AgentKind, String), usize> = {
            let qs = self.prompt_queues.lock().await;
            qs.iter()
                .filter(|(_, q)| !q.is_empty())
                .map(|(k, q)| (k.clone(), q.len()))
                .collect()
        };

        let mut all = tokio::task::spawn_blocking(move || {
            std::thread::scope(|s| {
                let h_codex = if filter_agent.is_none() || filter_agent == Some(AgentKind::Codex) {
                    Some(s.spawn(move || codex::list_sessions(limit, include_archived).ok()))
                } else {
                    None
                };
                let h_agv = if filter_agent.is_none() || filter_agent == Some(AgentKind::Agv) {
                    Some(s.spawn(move || agv::list_sessions(limit).ok()))
                } else {
                    None
                };
                let h_cb = if filter_agent.is_none() || filter_agent == Some(AgentKind::Codebuddy) {
                    Some(s.spawn(move || codebuddy::list_sessions(limit).ok()))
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
            if running_keys.contains(&key) {
                sess.status = SessionStatus::Running;
            }
            sess.queued_count = queue_counts.get(&key).copied().unwrap_or(0);
        }
        if let Some(days) = max_age_days
            && days > 0
        {
            let cutoff_ms = chrono::Utc::now().timestamp_millis() - (days as i64) * 86_400_000;
            all.retain(|s| {
                s.status == SessionStatus::Running
                    || s.queued_count > 0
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

    pub async fn get_session(
        &self,
        agent: AgentKind,
        session_id: &str,
        limit: usize,
    ) -> Result<SessionDetail> {
        let sid = session_id.to_owned();
        let limit = limit.clamp(1, 500);
        let is_running = self
            .active_runs
            .lock()
            .await
            .contains_key(&(agent, sid.clone()));
        let queued: Vec<QueuedPrompt> = self
            .prompt_queues
            .lock()
            .await
            .get(&(agent, sid.clone()))
            .map(|q| q.iter().cloned().collect())
            .unwrap_or_default();

        let mut detail = tokio::task::spawn_blocking(move || match agent {
            AgentKind::Codex => codex::get_session(&sid, limit),
            AgentKind::Agv => agv::get_session(&sid, limit),
            AgentKind::Codebuddy => codebuddy::get_session(&sid, limit),
        })
        .await??;

        if is_running {
            detail.session.status = SessionStatus::Running;
        }
        detail.session.queued_count = queued.len();
        detail.queued_prompts = queued;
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

    async fn broadcast_queue(&self, agent: AgentKind, session_id: &str) {
        let items: Vec<QueuedPrompt> = self
            .prompt_queues
            .lock()
            .await
            .get(&(agent, session_id.to_owned()))
            .map(|q| q.iter().cloned().collect())
            .unwrap_or_default();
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
        if agent == AgentKind::Agv
            && let Ok(detail) = self.get_session(agent, session_id, 1).await
        {
            return detail.session.status == SessionStatus::Running;
        }
        false
    }

    pub async fn remove_queued_prompt(
        &self,
        agent: AgentKind,
        session_id: &str,
        queue_id: &str,
    ) -> Vec<QueuedPrompt> {
        let items = {
            let mut qs = self.prompt_queues.lock().await;
            if let Some(q) = qs.get_mut(&(agent, session_id.to_owned())) {
                q.retain(|p| p.id != queue_id);
                let vec: Vec<QueuedPrompt> = q.iter().cloned().collect();
                if q.is_empty() {
                    qs.remove(&(agent, session_id.to_owned()));
                }
                vec
            } else {
                Vec::new()
            }
        };
        self.broadcast_queue(agent, session_id).await;
        items
    }

    pub async fn clear_queue(&self, agent: AgentKind, session_id: &str) {
        self.prompt_queues
            .lock()
            .await
            .remove(&(agent, session_id.to_owned()));
        self.broadcast_queue(agent, session_id).await;
    }

    pub async fn send_queued_now(
        self: &Arc<Self>,
        agent: AgentKind,
        session_id: &str,
        queue_id: &str,
    ) -> Result<SessionRunResult> {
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
            queue_if_busy: false,
            attachments: item.attachments,
        })
        .await
    }

    fn spawn_agv_queue_drainer(self: &Arc<Self>, session_id: String) {
        let mgr = self.clone();
        tokio::spawn(async move {
            {
                let mut drainers = mgr.agv_drainers.lock().await;
                if !drainers.insert(session_id.clone()) {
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
                    .get(&(AgentKind::Agv, session_id.clone()))
                    .is_some_and(|q| !q.is_empty());
                if !has_items {
                    break;
                }
                let is_running = mgr
                    .get_session(AgentKind::Agv, &session_id, 1)
                    .await
                    .map(|d| d.session.status == SessionStatus::Running)
                    .unwrap_or(false);
                if !is_running {
                    let next = {
                        let mut qs = mgr.prompt_queues.lock().await;
                        let item = qs
                            .get_mut(&(AgentKind::Agv, session_id.clone()))
                            .and_then(|q| q.pop_front());
                        if qs
                            .get(&(AgentKind::Agv, session_id.clone()))
                            .is_some_and(|q| q.is_empty())
                        {
                            qs.remove(&(AgentKind::Agv, session_id.clone()));
                        }
                        item
                    };
                    mgr.broadcast_queue(AgentKind::Agv, &session_id).await;
                    if let Some(item) = next {
                        let _ = mgr
                            .dispatch_send_now(SessionSendParams {
                                agent: AgentKind::Agv,
                                session_id: session_id.clone(),
                                prompt: item.prompt,
                                cwd: None,
                                model: item.model,
                                queue_if_busy: false,
                                attachments: item.attachments,
                            })
                            .await;
                        // Give AGV a moment to flip status to RUNNING before checking again.
                        tokio::time::sleep(Duration::from_secs(3)).await;
                    }
                }
            }
            mgr.agv_drainers.lock().await.remove(&session_id);
        });
    }

    async fn drain_next_after_run(self: &Arc<Self>, agent: AgentKind, session_id: String) {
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
                });

                let mgr = self.clone();
                let pid = pending_id.clone();
                let rid = run_id.clone();
                tokio::spawn(async move {
                    let _ = codex::stream_child(
                        child,
                        pid.clone(),
                        rid,
                        mgr.events_tx.clone(),
                        cancel_rx,
                    )
                    .await;
                    mgr.active_runs
                        .lock()
                        .await
                        .remove(&(AgentKind::Codex, pid));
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
                let child = codebuddy::spawn_run(
                    None,
                    &params.cwd,
                    &effective_prompt,
                    params.model.as_deref(),
                    &upload_dirs,
                )?;
                let (cancel_tx, cancel_rx) = oneshot::channel();
                self.active_runs
                    .lock()
                    .await
                    .insert((AgentKind::Codebuddy, pending_id.clone()), cancel_tx);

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
                });

                let mgr = self.clone();
                let pid = pending_id.clone();
                let rid = run_id.clone();
                tokio::spawn(async move {
                    let _ = codebuddy::stream_child(
                        child,
                        pid.clone(),
                        rid,
                        mgr.events_tx.clone(),
                        cancel_rx,
                    )
                    .await;
                    mgr.active_runs
                        .lock()
                        .await
                        .remove(&(AgentKind::Codebuddy, pid));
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

        if params.queue_if_busy && self.is_session_busy(params.agent, &params.session_id).await {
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
            };
            let qlen = {
                let mut qs = self.prompt_queues.lock().await;
                let q = qs
                    .entry((params.agent, params.session_id.clone()))
                    .or_default();
                q.push_back(item);
                q.len()
            };
            self.broadcast_queue(params.agent, &params.session_id).await;
            if params.agent == AgentKind::Agv {
                self.spawn_agv_queue_drainer(params.session_id.clone());
            }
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
            });

            match params.agent {
                AgentKind::Codex => {
                    let child = codex::spawn_run(
                        Some(&params.session_id),
                        &cwd,
                        &effective_prompt,
                        params.model.as_deref(),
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
                    tokio::spawn(async move {
                        let _ = codex::stream_child(
                            child,
                            sid.clone(),
                            rid,
                            mgr.events_tx.clone(),
                            cancel_rx,
                        )
                        .await;
                        mgr.active_runs
                            .lock()
                            .await
                            .remove(&(AgentKind::Codex, sid.clone()));
                        mgr.drain_next_after_run(AgentKind::Codex, sid).await;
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
                    let child = codebuddy::spawn_run(
                        Some(&params.session_id),
                        &cwd,
                        &effective_prompt,
                        params.model.as_deref(),
                        &upload_dirs,
                    )?;
                    let (cancel_tx, cancel_rx) = oneshot::channel();
                    self.active_runs
                        .lock()
                        .await
                        .insert((AgentKind::Codebuddy, params.session_id.clone()), cancel_tx);

                    let mgr = self.clone();
                    let sid = params.session_id.clone();
                    let rid = run_id.clone();
                    tokio::spawn(async move {
                        let _ = codebuddy::stream_child(
                            child,
                            sid.clone(),
                            rid,
                            mgr.events_tx.clone(),
                            cancel_rx,
                        )
                        .await;
                        mgr.active_runs
                            .lock()
                            .await
                            .remove(&(AgentKind::Codebuddy, sid.clone()));
                        mgr.drain_next_after_run(AgentKind::Codebuddy, sid).await;
                    });

                    let qlen = self
                        .prompt_queues
                        .lock()
                        .await
                        .get(&(AgentKind::Codebuddy, params.session_id.clone()))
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

    pub async fn cancel_run(&self, agent: AgentKind, session_id: &str) -> Result<bool> {
        if let Some(cancel_tx) = self
            .active_runs
            .lock()
            .await
            .remove(&(agent, session_id.to_owned()))
        {
            let _ = cancel_tx.send(());
            return Ok(true);
        }
        if agent == AgentKind::Codebuddy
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
            return Ok(ok);
        }
        bail!("no active Redlander-managed run for {session_id}")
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

fn user_entry(prompt: &str) -> TranscriptEntry {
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
    }
}
