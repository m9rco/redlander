//! Unified multi-agent manager coordinating Codex, Antigravity (AGV), and CodeBuddy.

pub mod agv;
pub mod codebuddy;
pub mod codex;

use crate::config::{current_user, default_host_name, home_dir};
use anyhow::{Result, bail};
use redlander_core::protocol::{
    AgentKind, AgentRuntimeInfo, AgentSession, EntryKind, HostOverview, SessionCreateParams,
    SessionDetail, SessionRunResult, SessionSendParams, SessionStatus, SessionStreamEvent,
    TranscriptEntry,
};
use std::{
    collections::{HashMap, HashSet},
    sync::Arc,
    time::Instant,
};
use tokio::sync::{Mutex, broadcast, oneshot};

pub struct AgentManager {
    started_at: Instant,
    fingerprint: String,
    lan_endpoints: Vec<String>,
    events_tx: broadcast::Sender<SessionStreamEvent>,
    active_runs: Mutex<HashMap<(AgentKind, String), oneshot::Sender<()>>>,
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
        })
    }

    pub fn subscribe_events(&self) -> broadcast::Receiver<SessionStreamEvent> {
        self.events_tx.subscribe()
    }

    pub fn host_overview(&self) -> HostOverview {
        let agents: Vec<AgentRuntimeInfo> =
            vec![codex::detect(), agv::detect(), codebuddy::detect()];
        HostOverview {
            host_name: default_host_name(),
            user: current_user(),
            os: std::env::consts::OS.to_owned(),
            arch: std::env::consts::ARCH.to_owned(),
            agent_version: env!("CARGO_PKG_VERSION").to_owned(),
            fingerprint: self.fingerprint.clone(),
            uptime_secs: self.started_at.elapsed().as_secs(),
            agents,
            lan_endpoints: self.lan_endpoints.clone(),
        }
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

        let mut all = tokio::task::spawn_blocking(move || {
            let mut out = Vec::new();
            if (filter_agent.is_none() || filter_agent == Some(AgentKind::Codex))
                && let Ok(list) = codex::list_sessions(limit, include_archived)
            {
                out.extend(list);
            }
            if (filter_agent.is_none() || filter_agent == Some(AgentKind::Agv))
                && let Ok(list) = agv::list_sessions(limit)
            {
                out.extend(list);
            }
            if (filter_agent.is_none() || filter_agent == Some(AgentKind::Codebuddy))
                && let Ok(list) = codebuddy::list_sessions(limit)
            {
                out.extend(list);
            }
            out
        })
        .await?;

        for sess in &mut all {
            if running_keys.contains(&(sess.agent, sess.id.clone())) {
                sess.status = SessionStatus::Running;
            }
        }
        if let Some(days) = max_age_days
            && days > 0
        {
            let cutoff_ms = chrono::Utc::now().timestamp_millis() - (days as i64) * 86_400_000;
            all.retain(|s| s.status == SessionStatus::Running || s.updated_at_ms >= cutoff_ms);
        }
        all.sort_by_key(|a| std::cmp::Reverse(a.updated_at_ms));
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

        let mut detail = tokio::task::spawn_blocking(move || match agent {
            AgentKind::Codex => codex::get_session(&sid, limit),
            AgentKind::Agv => agv::get_session(&sid, limit),
            AgentKind::Codebuddy => codebuddy::get_session(&sid, limit),
        })
        .await??;

        if is_running {
            detail.session.status = SessionStatus::Running;
        }
        Ok(detail)
    }

    pub async fn list_workspaces(&self) -> Result<Vec<String>> {
        let sessions = self.list_sessions(None, 80, false, Some(30)).await?;
        let mut seen = HashSet::new();
        let mut out = Vec::new();
        for s in sessions {
            if !s.cwd.trim().is_empty()
                && std::path::Path::new(&s.cwd).is_dir()
                && seen.insert(s.cwd.clone())
            {
                out.push(s.cwd);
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
        Ok(out)
    }

    pub async fn create_session(
        self: &Arc<Self>,
        params: SessionCreateParams,
    ) -> Result<SessionRunResult> {
        let run_id = uuid::Uuid::new_v4().to_string();
        let prompt = params.prompt.trim();
        anyhow::ensure!(!prompt.is_empty(), "prompt cannot be empty");

        match params.agent {
            AgentKind::Codex => {
                let pending_id = format!("pending-{run_id}");
                let child = codex::spawn_run(None, &params.cwd, prompt, params.model.as_deref())?;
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
                    entry: Some(user_entry(prompt)),
                    delta_text: None,
                    status: Some(SessionStatus::Running),
                    error: None,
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
                })
            }

            AgentKind::Codebuddy => {
                let pending_id = format!("pending-{run_id}");
                let child =
                    codebuddy::spawn_run(None, &params.cwd, prompt, params.model.as_deref())?;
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
                    entry: Some(user_entry(prompt)),
                    delta_text: None,
                    status: Some(SessionStatus::Running),
                    error: None,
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
                })
            }

            AgentKind::Agv => {
                let sid = agv::create_conversation(
                    prompt,
                    params.model.as_deref(),
                    None,
                    self.events_tx.clone(),
                    run_id.clone(),
                )
                .await?;
                Ok(SessionRunResult {
                    session_id: sid,
                    run_id,
                })
            }
        }
    }

    pub async fn send_message(
        self: &Arc<Self>,
        params: SessionSendParams,
    ) -> Result<SessionRunResult> {
        let run_id = uuid::Uuid::new_v4().to_string();
        let prompt = params.prompt.trim();
        anyhow::ensure!(!prompt.is_empty(), "prompt cannot be empty");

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
            entry: Some(user_entry(prompt)),
            delta_text: None,
            status: Some(SessionStatus::Running),
            error: None,
        });

        match params.agent {
            AgentKind::Codex => {
                let child = codex::spawn_run(
                    Some(&params.session_id),
                    &cwd,
                    prompt,
                    params.model.as_deref(),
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
                        .remove(&(AgentKind::Codex, sid));
                });

                Ok(SessionRunResult {
                    session_id: params.session_id,
                    run_id,
                })
            }

            AgentKind::Codebuddy => {
                let child = codebuddy::spawn_run(
                    Some(&params.session_id),
                    &cwd,
                    prompt,
                    params.model.as_deref(),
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
                        .remove(&(AgentKind::Codebuddy, sid));
                });

                Ok(SessionRunResult {
                    session_id: params.session_id,
                    run_id,
                })
            }

            AgentKind::Agv => {
                agv::send_message(
                    &params.session_id,
                    prompt,
                    params.model.as_deref(),
                    self.events_tx.clone(),
                    run_id.clone(),
                )
                .await?;
                Ok(SessionRunResult {
                    session_id: params.session_id,
                    run_id,
                })
            }
        }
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
            let ok = tokio::process::Command::new(bin)
                .args(["stop", session_id])
                .env("PATH", crate::config::augmented_path())
                .status()
                .await
                .map(|s| s.success())
                .unwrap_or(false);
            return Ok(ok);
        }
        bail!("no active Redlander-managed run for {session_id}")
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
