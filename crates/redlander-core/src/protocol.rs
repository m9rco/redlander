//! Structured JSON-RPC protocol & domain models shared by host agent and iOS client.

use serde::{Deserialize, Serialize};
use serde_json::Value;

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum AgentKind {
    Codex,
    Agv,
    Codebuddy,
}

impl AgentKind {
    pub fn as_str(&self) -> &'static str {
        match self {
            AgentKind::Codex => "codex",
            AgentKind::Agv => "agv",
            AgentKind::Codebuddy => "codebuddy",
        }
    }

    pub fn display_name(&self) -> &'static str {
        match self {
            AgentKind::Codex => "Codex",
            AgentKind::Agv => "Antigravity",
            AgentKind::Codebuddy => "CodeBuddy",
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum SessionStatus {
    Running,
    Idle,
    WaitingInput,
    Error,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct AgentRuntimeInfo {
    pub agent: AgentKind,
    pub display_name: String,
    pub installed: bool,
    pub controllable: bool,
    pub version: Option<String>,
    pub detail: Option<String>,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct HostOverview {
    pub host_name: String,
    pub user: String,
    pub os: String,
    pub arch: String,
    pub agent_version: String,
    pub fingerprint: String,
    pub uptime_secs: u64,
    pub agents: Vec<AgentRuntimeInfo>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub lan_endpoints: Vec<String>,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct AgentSession {
    pub id: String,
    pub agent: AgentKind,
    pub title: String,
    pub preview: String,
    pub cwd: String,
    pub status: SessionStatus,
    pub model: Option<String>,
    pub updated_at_ms: i64,
    pub message_count: usize,
    pub controllable: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub control_hint: Option<String>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum EntryKind {
    User,
    Assistant,
    Thinking,
    ToolCall,
    ToolResult,
    FileChange,
    System,
    Error,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct TranscriptEntry {
    pub id: String,
    pub kind: EntryKind,
    pub text: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub tool_name: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub tool_args: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub tool_output: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub status: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub timestamp_ms: Option<i64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub model: Option<String>,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct SessionDetail {
    pub session: AgentSession,
    pub entries: Vec<TranscriptEntry>,
}

/// Top-level message transmitted inside an E2E encrypted frame.
#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum WireEnvelope {
    Request {
        id: String,
        method: String,
        #[serde(default)]
        params: Value,
    },
    Response {
        id: String,
        ok: bool,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        result: Option<Value>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        error: Option<String>,
    },
    Event {
        event: String,
        payload: Value,
    },
}

impl WireEnvelope {
    pub fn ok_response(id: String, result: impl Serialize) -> anyhow::Result<Self> {
        Ok(Self::Response {
            id,
            ok: true,
            result: Some(serde_json::to_value(result)?),
            error: None,
        })
    }

    pub fn err_response(id: String, error: impl Into<String>) -> Self {
        Self::Response {
            id,
            ok: false,
            result: None,
            error: Some(error.into()),
        }
    }

    pub fn event(event: impl Into<String>, payload: impl Serialize) -> anyhow::Result<Self> {
        Ok(Self::Event {
            event: event.into(),
            payload: serde_json::to_value(payload)?,
        })
    }
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct SessionListParams {
    #[serde(default)]
    pub agent: Option<AgentKind>,
    #[serde(default = "default_list_limit")]
    pub limit: usize,
    #[serde(default)]
    pub include_archived: bool,
    /// Exclude inactive sessions older than this many days (default: 30; set 0 to disable).
    #[serde(default = "default_max_age_days")]
    pub max_age_days: Option<u32>,
}

fn default_list_limit() -> usize {
    60
}

fn default_max_age_days() -> Option<u32> {
    Some(30)
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct SessionGetParams {
    pub agent: AgentKind,
    pub session_id: String,
    #[serde(default = "default_entry_limit")]
    pub limit: usize,
}

fn default_entry_limit() -> usize {
    120
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct SessionTargetParams {
    pub agent: AgentKind,
    pub session_id: String,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct SessionCreateParams {
    pub agent: AgentKind,
    pub cwd: String,
    pub prompt: String,
    #[serde(default)]
    pub model: Option<String>,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct SessionSendParams {
    pub agent: AgentKind,
    pub session_id: String,
    pub prompt: String,
    #[serde(default)]
    pub cwd: Option<String>,
    #[serde(default)]
    pub model: Option<String>,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct SessionRunResult {
    pub session_id: String,
    pub run_id: String,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct SessionStreamEvent {
    pub agent: AgentKind,
    pub session_id: String,
    pub run_id: Option<String>,
    pub event_type: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub entry: Option<TranscriptEntry>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub delta_text: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub status: Option<SessionStatus>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
}
