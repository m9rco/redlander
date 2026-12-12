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
pub struct AgentModelOption {
    pub id: String,
    pub display_name: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub provider: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub context_window: Option<u64>,
    #[serde(default)]
    pub is_default: bool,
}

#[derive(Clone, Debug, Default, Serialize, Deserialize)]
pub struct AgentQuotaInfo {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub plan_label: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub credits_remaining: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub credits_used: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub credits_unit: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub primary_used_percent: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub primary_window_label: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub primary_resets_at_ms: Option<i64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub secondary_used_percent: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub secondary_window_label: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub secondary_resets_at_ms: Option<i64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub note: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub updated_at_ms: Option<i64>,
}

#[derive(Clone, Debug, Default, Serialize, Deserialize)]
pub struct ContextUsageInfo {
    pub used_tokens: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub max_tokens: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub total_tokens: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cached_tokens: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub output_tokens: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub credits_used: Option<f64>,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct AttachmentPayload {
    pub filename: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub mime_type: Option<String>,
    pub data_base64: String,
}

fn default_true() -> bool {
    true
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct QueuedPrompt {
    pub id: String,
    pub prompt: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub model: Option<String>,
    pub created_at_ms: i64,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub attachments: Vec<AttachmentPayload>,
    /// Queue backend origin: `"codex"` | `"agv"` | `"codebuddy"` | `"redlander"`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub source: Option<String>,
    /// Whether this item can be deleted via `session.queue.remove`.
    #[serde(default = "default_true")]
    pub removable: bool,
    /// Whether this item can be immediately dispatched via `session.queue.send_now`.
    #[serde(default = "default_true")]
    pub can_send_now: bool,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct AgentRuntimeInfo {
    pub agent: AgentKind,
    pub display_name: String,
    pub installed: bool,
    pub controllable: bool,
    pub version: Option<String>,
    pub detail: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub default_model: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub available_models: Vec<AgentModelOption>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub quota: Option<AgentQuotaInfo>,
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
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub context_usage: Option<ContextUsageInfo>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub source: Option<String>,
    #[serde(default)]
    pub queued_count: usize,
    #[serde(default)]
    pub archived: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub live_focus: Option<String>,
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

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct InteractionOption {
    pub label: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub value: Option<String>,
    #[serde(default, skip_serializing_if = "is_false")]
    pub recommended: bool,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct InteractionQuestion {
    pub question: String,
    #[serde(default, skip_serializing_if = "is_false")]
    pub multi_select: bool,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub options: Vec<InteractionOption>,
}

/// Interactive feedback / choice / plan-review / desktop-approval prompt from an agent.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct AgentInteraction {
    /// `"question"` | `"plan_review"` | `"desktop_approval"`
    pub kind: String,
    pub title: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub summary: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub artifact_path: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub command_detail: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub questions: Vec<InteractionQuestion>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub actions: Vec<InteractionOption>,
    #[serde(default, skip_serializing_if = "is_false")]
    pub requires_desktop: bool,
    #[serde(default, skip_serializing_if = "is_false")]
    pub pending: bool,
}

/// Live task progress step emitted by AGV (`update_steps`), Codex plans, or CodeBuddy tasks.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct TaskStep {
    pub title: String,
    /// `"done"` | `"in_progress"` | `"pending"` | `"failed"` | `"skipped"`
    pub status: String,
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
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub interaction: Option<AgentInteraction>,
}

fn is_false(v: &bool) -> bool {
    !*v
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct SessionDetail {
    pub session: AgentSession,
    pub entries: Vec<TranscriptEntry>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub queued_prompts: Vec<QueuedPrompt>,
    #[serde(default, skip_serializing_if = "is_false")]
    pub subscribed: bool,
    #[serde(default, skip_serializing_if = "is_false")]
    pub has_more: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub pending_interaction: Option<AgentInteraction>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub live_focus: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub task_steps: Vec<TaskStep>,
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
    #[serde(default)]
    pub subscribe: bool,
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
    #[serde(default)]
    pub effort: Option<String>,
    #[serde(default)]
    pub permission_mode: Option<String>,
    #[serde(default)]
    pub attachments: Vec<AttachmentPayload>,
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
    #[serde(default)]
    pub effort: Option<String>,
    #[serde(default)]
    pub permission_mode: Option<String>,
    #[serde(default)]
    pub queue_if_busy: bool,
    #[serde(default)]
    pub attachments: Vec<AttachmentPayload>,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct SessionQueueRemoveParams {
    pub agent: AgentKind,
    pub session_id: String,
    pub queue_id: String,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct SessionArchiveParams {
    pub agent: AgentKind,
    pub session_id: String,
    pub archived: bool,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct FileReadParams {
    pub path: String,
    #[serde(default)]
    pub start_line: Option<usize>,
    #[serde(default)]
    pub end_line: Option<usize>,
    #[serde(default = "default_file_max_bytes")]
    pub max_bytes: usize,
    /// When set on image files, returns a cached JPEG thumbnail scaled to fit within `max_px`.
    #[serde(default)]
    pub thumbnail_max_px: Option<u32>,
}

fn default_file_max_bytes() -> usize {
    512 * 1024
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct FileDirEntry {
    pub name: String,
    pub path: String,
    pub is_directory: bool,
    pub size_bytes: u64,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct FileReadResult {
    pub path: String,
    pub filename: String,
    pub is_directory: bool,
    pub is_binary: bool,
    pub mime_type: String,
    pub size_bytes: u64,
    #[serde(default)]
    pub truncated: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub total_lines: Option<usize>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub start_line: Option<usize>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub end_line: Option<usize>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub content: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub data_base64: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub entries: Vec<FileDirEntry>,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct FileChunkParams {
    pub path: String,
    #[serde(default)]
    pub offset: u64,
    #[serde(default = "default_file_chunk_len")]
    pub length: usize,
}

fn default_file_chunk_len() -> usize {
    2 * 1024 * 1024
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct FileChunkResult {
    pub path: String,
    pub filename: String,
    pub mime_type: String,
    pub offset: u64,
    pub total_size: u64,
    pub eof: bool,
    pub data_base64: String,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct GitStatusParams {
    pub cwd: String,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct GitFileChange {
    pub path: String,
    /// Two-letter porcelain code (e.g. " M", "M ", "??", "A ", " D").
    pub code: String,
    pub staged: bool,
    pub unstaged: bool,
    pub untracked: bool,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct GitCommitSummary {
    pub hash: String,
    pub short_hash: String,
    pub subject: String,
    pub relative_time: String,
    pub author: String,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct GitStatusResult {
    pub is_repo: bool,
    pub root: String,
    pub branch: String,
    pub ahead: u32,
    pub behind: u32,
    #[serde(default)]
    pub files: Vec<GitFileChange>,
    #[serde(default)]
    pub recent_commits: Vec<GitCommitSummary>,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct GitDiffParams {
    pub cwd: String,
    #[serde(default)]
    pub path: Option<String>,
    #[serde(default)]
    pub staged: bool,
    #[serde(default)]
    pub commit: Option<String>,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct GitDiffResult {
    pub diff: String,
    #[serde(default)]
    pub truncated: bool,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct SessionRunResult {
    pub session_id: String,
    pub run_id: String,
    #[serde(default)]
    pub queued: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub queue_id: Option<String>,
    #[serde(default)]
    pub queue_length: usize,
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
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub context_usage: Option<ContextUsageInfo>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub queued_prompts: Option<Vec<QueuedPrompt>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub pending_interaction: Option<AgentInteraction>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub live_focus: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub task_steps: Option<Vec<TaskStep>>,
}

impl SessionStreamEvent {
    pub fn simple(
        agent: AgentKind,
        session_id: impl Into<String>,
        event_type: impl Into<String>,
    ) -> Self {
        Self {
            agent,
            session_id: session_id.into(),
            run_id: None,
            event_type: event_type.into(),
            entry: None,
            delta_text: None,
            status: None,
            error: None,
            context_usage: None,
            queued_prompts: None,
            pending_interaction: None,
            live_focus: None,
            task_steps: None,
        }
    }
}
