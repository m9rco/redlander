import Foundation
import SwiftUI

// MARK: - Host & Pairing Models

enum HostConnectionMode: Codable, Hashable {
    case center(host: String, port: Int, hostId: String, insecureWS: Bool)
    case lan(wsBaseURL: String)

    var subtitle: String {
        switch self {
        case let .center(host, port, _, insecureWS):
            let scheme = insecureWS ? "ws" : "wss"
            return port == 443 && !insecureWS ? host : "\(scheme)://\(host):\(port)"
        case let .lan(wsBaseURL):
            return wsBaseURL
        }
    }

    var badgeText: String {
        switch self {
        case .center: return "Center"
        case .lan: return "LAN"
        }
    }

    var directSocketURL: URL? {
        switch self {
        case let .center(host, port, hostId, insecureWS):
            let scheme = insecureWS ? "ws" : "wss"
            return URL(string: "\(scheme)://\(host):\(port)/redlander/host/\(hostId)")
        case let .lan(wsBaseURL):
            let clean = wsBaseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            return URL(string: "\(clean)/redlander/direct")
        }
    }
}

struct HostProfile: Identifiable, Codable, Hashable {
    let id: UUID
    var name: String
    var user: String
    var pin: String
    var mode: HostConnectionMode
    var lastConnectedAt: Date?
    var cachedLanURLs: [String]

    enum CodingKeys: String, CodingKey {
        case id, name, user, pin, mode, lastConnectedAt, cachedLanURLs
    }

    init(
        id: UUID = UUID(),
        name: String,
        user: String,
        pin: String,
        mode: HostConnectionMode,
        lastConnectedAt: Date? = nil,
        cachedLanURLs: [String] = []
    ) {
        self.id = id
        self.name = name
        self.user = user
        self.pin = pin
        self.mode = mode
        self.lastConnectedAt = lastConnectedAt
        self.cachedLanURLs = cachedLanURLs
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        user = try c.decode(String.self, forKey: .user)
        pin = try c.decode(String.self, forKey: .pin)
        mode = try c.decode(HostConnectionMode.self, forKey: .mode)
        lastConnectedAt = try c.decodeIfPresent(Date.self, forKey: .lastConnectedAt)
        cachedLanURLs = try c.decodeIfPresent([String].self, forKey: .cachedLanURLs) ?? []
    }

    var shortFingerprint: String {
        let stripped = pin.replacingOccurrences(of: "SHA256:", with: "")
        return String(stripped.prefix(14)) + "…"
    }
}

struct PairingInvite: Identifiable, Equatable {
    enum Kind: Equatable {
        case center(host: String, port: Int, insecureWS: Bool)
        case lan(wsBaseURL: String)
    }

    let id = UUID()
    let kind: Kind
    let code: String
    let name: String
    let user: String
    let pin: String

    var approveURL: URL? {
        switch kind {
        case let .center(host, port, insecureWS):
            let scheme = insecureWS ? "ws" : "wss"
            return URL(string: "\(scheme)://\(host):\(port)/redlander/pair")
        case let .lan(wsBaseURL):
            let clean = wsBaseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            return URL(string: "\(clean)/redlander/lan-pair")
        }
    }

    var endpointSummary: String {
        switch kind {
        case let .center(host, port, _):
            return "\(host):\(port)"
        case let .lan(wsBaseURL):
            return wsBaseURL
        }
    }

    static func parse(_ raw: String) -> PairingInvite? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              url.scheme?.lowercased() == "redlander",
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let items = components.queryItems
        else {
            return nil
        }

        func param(_ key: String) -> String? {
            items.first(where: { $0.name == key })?.value
        }

        guard let code = param("code"), !code.isEmpty,
              let name = param("name"), !name.isEmpty,
              let pin = param("pin"), pin.hasPrefix("SHA256:")
        else {
            return nil
        }
        let user = param("user") ?? "user"

        switch url.host?.lowercased() {
        case "pair":
            guard let host = param("host"), !host.isEmpty else { return nil }
            let port = Int(param("port") ?? "443") ?? 443
            let insecure = (param("insecure") == "1" || param("insecure") == "true")
            return PairingInvite(
                kind: .center(host: host, port: port, insecureWS: insecure),
                code: code,
                name: name,
                user: user,
                pin: pin
            )
        case "lan":
            guard let wsURL = param("url"), !wsURL.isEmpty else { return nil }
            return PairingInvite(
                kind: .lan(wsBaseURL: wsURL),
                code: code,
                name: name,
                user: user,
                pin: pin
            )
        default:
            return nil
        }
    }
}

// MARK: - Agent Domain Models (1:1 with redlander-core/src/protocol.rs)

enum AgentKind: String, Codable, CaseIterable, Identifiable, Hashable {
    case codex
    case agv
    case codebuddy

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .codex: return "Codex"
        case .agv: return "Antigravity"
        case .codebuddy: return "CodeBuddy"
        }
    }

    var shortBadge: String {
        switch self {
        case .codex: return "Codex"
        case .agv: return "AGV"
        case .codebuddy: return "CodeBuddy"
        }
    }

    var iconName: String {
        switch self {
        case .codex: return "terminal.fill"
        case .agv: return "sparkles"
        case .codebuddy: return "cpu.fill"
        }
    }

    var tint: Color {
        switch self {
        case .codex: return Color(red: 0.14, green: 0.62, blue: 0.45)
        case .agv: return Color(red: 0.25, green: 0.48, blue: 0.95)
        case .codebuddy: return Color(red: 0.88, green: 0.43, blue: 0.18)
        }
    }
}

enum SessionStatus: String, Codable, Hashable {
    case running
    case idle
    case waitingInput = "waiting_input"
    case error

    var label: String {
        switch self {
        case .running: return "Running"
        case .idle: return "Idle"
        case .waitingInput: return "Waiting"
        case .error: return "Error"
        }
    }
}

enum TokenFormatter {
    static func compact(_ count: UInt64) -> String {
        if count >= 1_000_000 {
            let val = Double(count) / 1_000_000.0
            return val >= 10 ? String(format: "%.0fM", val) : String(format: "%.1fM", val)
        }
        if count >= 1_000 {
            let val = Double(count) / 1_000.0
            return val >= 100 ? String(format: "%.0fk", val) : String(format: "%.1fk", val)
        }
        return "\(count)"
    }

    static func credits(_ value: Double) -> String {
        if value >= 10_000 {
            return String(format: "%.1fk", value / 1_000.0)
        }
        if value >= 100 {
            return String(format: "%.0f", value)
        }
        if value == floor(value) {
            return String(format: "%.0f", value)
        }
        return String(format: "%.2f", value)
    }
}

struct AgentModelOption: Codable, Identifiable, Hashable {
    let id: String
    let displayName: String
    let provider: String?
    let contextWindow: UInt64?
    let isDefault: Bool

    enum CodingKeys: String, CodingKey {
        case id
        case displayName = "display_name"
        case provider
        case contextWindow = "context_window"
        case isDefault = "is_default"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        displayName = try c.decode(String.self, forKey: .displayName)
        provider = try c.decodeIfPresent(String.self, forKey: .provider)
        contextWindow = try c.decodeIfPresent(UInt64.self, forKey: .contextWindow)
        isDefault = try c.decodeIfPresent(Bool.self, forKey: .isDefault) ?? false
    }

    var shortContextBadge: String? {
        guard let ctx = contextWindow, ctx > 0 else { return nil }
        return TokenFormatter.compact(ctx)
    }
}

struct AgentQuotaInfo: Codable, Hashable {
    let planLabel: String?
    let creditsRemaining: Double?
    let creditsUsed: Double?
    let creditsUnit: String?
    let primaryUsedPercent: Double?
    let primaryWindowLabel: String?
    let primaryResetsAtMs: Int64?
    let secondaryUsedPercent: Double?
    let secondaryWindowLabel: String?
    let secondaryResetsAtMs: Int64?
    let note: String?
    let updatedAtMs: Int64?

    enum CodingKeys: String, CodingKey {
        case planLabel = "plan_label"
        case creditsRemaining = "credits_remaining"
        case creditsUsed = "credits_used"
        case creditsUnit = "credits_unit"
        case primaryUsedPercent = "primary_used_percent"
        case primaryWindowLabel = "primary_window_label"
        case primaryResetsAtMs = "primary_resets_at_ms"
        case secondaryUsedPercent = "secondary_used_percent"
        case secondaryWindowLabel = "secondary_window_label"
        case secondaryResetsAtMs = "secondary_resets_at_ms"
        case note
        case updatedAtMs = "updated_at_ms"
    }

    var primaryRemainingPercent: Double? {
        guard let used = primaryUsedPercent else { return nil }
        return max(0, min(100, 100.0 - used))
    }

    var compactBadgeText: String? {
        if let rem = creditsRemaining {
            let cr = TokenFormatter.credits(rem)
            if let usedPct = primaryUsedPercent, let win = primaryWindowLabel {
                let left = Int(max(0, min(100, 100.0 - usedPct)).rounded())
                return "\(cr) cr · \(left)% \(win)"
            }
            return "\(cr) cr left"
        }
        if let usedPct = primaryUsedPercent, let win = primaryWindowLabel {
            let left = Int(max(0, min(100, 100.0 - usedPct)).rounded())
            return "\(left)% left (\(win))"
        }
        if let used = creditsUsed, used > 0 {
            return "\(TokenFormatter.credits(used)) cr used"
        }
        if let note, !note.isEmpty {
            return note
        }
        return nil
    }

    var primaryResetDate: Date? {
        guard let ms = primaryResetsAtMs, ms > 0 else { return nil }
        return Date(timeIntervalSince1970: Double(ms) / 1000.0)
    }
}

struct ContextUsageInfo: Codable, Hashable {
    let usedTokens: UInt64
    let maxTokens: UInt64?
    let totalTokens: UInt64?
    let cachedTokens: UInt64?
    let outputTokens: UInt64?
    let creditsUsed: Double?

    enum CodingKeys: String, CodingKey {
        case usedTokens = "used_tokens"
        case maxTokens = "max_tokens"
        case totalTokens = "total_tokens"
        case cachedTokens = "cached_tokens"
        case outputTokens = "output_tokens"
        case creditsUsed = "credits_used"
    }

    var usageFraction: Double? {
        guard let maxTokens, maxTokens > 0, usedTokens > 0 else { return nil }
        return min(1.0, max(0.0, Double(usedTokens) / Double(maxTokens)))
    }

    var percentInt: Int? {
        guard let frac = usageFraction else { return nil }
        return Int((frac * 100.0).rounded())
    }

    var compactSummary: String {
        if let maxTokens, maxTokens > 0, usedTokens > 0 {
            return "\(TokenFormatter.compact(usedTokens)) / \(TokenFormatter.compact(maxTokens))"
        }
        if usedTokens > 0 {
            return "\(TokenFormatter.compact(usedTokens)) ctx"
        }
        if let totalTokens, totalTokens > 0 {
            return "\(TokenFormatter.compact(totalTokens)) tot"
        }
        return "0 ctx"
    }

    var meterColor: Color {
        guard let frac = usageFraction else { return .secondary }
        if frac >= 0.85 { return .red }
        if frac >= 0.65 { return .orange }
        return .green
    }
}

struct AttachmentPayload: Codable, Hashable {
    let filename: String
    let mimeType: String?
    let dataBase64: String

    enum CodingKeys: String, CodingKey {
        case filename
        case mimeType = "mime_type"
        case dataBase64 = "data_base64"
    }

    var dictionary: [String: Any] {
        var dict: [String: Any] = [
            "filename": filename,
            "data_base64": dataBase64,
        ]
        if let mimeType { dict["mime_type"] = mimeType }
        return dict
    }
}

struct PendingAttachment: Identifiable {
    let id = UUID()
    let filename: String
    let mimeType: String
    let data: Data
    let thumbnail: UIImage?

    var isImage: Bool {
        mimeType.lowercased().hasPrefix("image/")
    }

    var sizeLabel: String {
        ByteCountFormatter.string(fromByteCount: Int64(data.count), countStyle: .file)
    }

    func toPayload() -> AttachmentPayload {
        AttachmentPayload(
            filename: filename,
            mimeType: mimeType,
            dataBase64: data.base64EncodedString()
        )
    }
}

struct QueuedPrompt: Codable, Identifiable, Hashable {
    let id: String
    let prompt: String
    let model: String?
    let createdAtMs: Int64
    let attachments: [AttachmentPayload]?
    /// Queue backend origin: `"codex"` | `"agv"` | `"codebuddy"` | `"redlander"`.
    let source: String?
    let removable: Bool
    let canSendNow: Bool

    var isNative: Bool {
        guard let src = source?.lowercased() else { return false }
        return src == "codex" || src == "agv" || src == "codebuddy"
    }

    var sourceBadgeLabel: String? {
        switch source?.lowercased() {
        case "codex": return "Codex Native"
        case "agv": return "AGV Native"
        case "codebuddy": return "CodeBuddy Live"
        case "redlander": return "Fallback"
        default: return nil
        }
    }

    enum CodingKeys: String, CodingKey {
        case id, prompt, model, attachments, source, removable
        case createdAtMs = "created_at_ms"
        case canSendNow = "can_send_now"
    }

    init(
        id: String,
        prompt: String,
        model: String?,
        createdAtMs: Int64,
        attachments: [AttachmentPayload]? = nil,
        source: String? = nil,
        removable: Bool = true,
        canSendNow: Bool = true
    ) {
        self.id = id
        self.prompt = prompt
        self.model = model
        self.createdAtMs = createdAtMs
        self.attachments = attachments
        self.source = source
        self.removable = removable
        self.canSendNow = canSendNow
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        prompt = try c.decode(String.self, forKey: .prompt)
        model = try c.decodeIfPresent(String.self, forKey: .model)
        createdAtMs = try c.decode(Int64.self, forKey: .createdAtMs)
        attachments = try c.decodeIfPresent([AttachmentPayload].self, forKey: .attachments)
        source = try c.decodeIfPresent(String.self, forKey: .source)
        removable = try c.decodeIfPresent(Bool.self, forKey: .removable) ?? true
        canSendNow = try c.decodeIfPresent(Bool.self, forKey: .canSendNow) ?? true
    }
}

struct AgentRuntimeInfo: Codable, Identifiable, Hashable {
    var id: String { agent.rawValue }
    let agent: AgentKind
    let displayName: String
    let installed: Bool
    let controllable: Bool
    let version: String?
    let detail: String?
    let defaultModel: String?
    let availableModels: [AgentModelOption]
    let quota: AgentQuotaInfo?

    enum CodingKeys: String, CodingKey {
        case agent
        case displayName = "display_name"
        case installed
        case controllable
        case version
        case detail
        case defaultModel = "default_model"
        case availableModels = "available_models"
        case quota
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        agent = try c.decode(AgentKind.self, forKey: .agent)
        displayName = try c.decode(String.self, forKey: .displayName)
        installed = try c.decode(Bool.self, forKey: .installed)
        controllable = try c.decode(Bool.self, forKey: .controllable)
        version = try c.decodeIfPresent(String.self, forKey: .version)
        detail = try c.decodeIfPresent(String.self, forKey: .detail)
        defaultModel = try c.decodeIfPresent(String.self, forKey: .defaultModel)
        availableModels = try c.decodeIfPresent([AgentModelOption].self, forKey: .availableModels) ?? []
        quota = try c.decodeIfPresent(AgentQuotaInfo.self, forKey: .quota)
    }
}

struct HostOverview: Codable, Hashable {
    let hostName: String
    let user: String
    let os: String
    let arch: String
    let agentVersion: String
    let fingerprint: String
    let uptimeSecs: UInt64
    let agents: [AgentRuntimeInfo]
    let lanEndpoints: [String]?

    enum CodingKeys: String, CodingKey {
        case hostName = "host_name"
        case user, os, arch
        case agentVersion = "agent_version"
        case fingerprint
        case uptimeSecs = "uptime_secs"
        case agents
        case lanEndpoints = "lan_endpoints"
    }
}

struct AgentSession: Codable, Identifiable, Hashable {
    let id: String
    let agent: AgentKind
    var title: String
    var preview: String
    var cwd: String
    var status: SessionStatus
    var model: String?
    var updatedAtMs: Int64
    var messageCount: Int
    var controllable: Bool
    var controlHint: String?
    var contextUsage: ContextUsageInfo?
    var source: String?
    var queuedCount: Int
    var archived: Bool
    var liveFocus: String?

    enum CodingKeys: String, CodingKey {
        case id, agent, title, preview, cwd, status, model
        case updatedAtMs = "updated_at_ms"
        case messageCount = "message_count"
        case controllable
        case controlHint = "control_hint"
        case contextUsage = "context_usage"
        case source
        case queuedCount = "queued_count"
        case archived
        case liveFocus = "live_focus"
    }

    init(
        id: String,
        agent: AgentKind,
        title: String,
        preview: String,
        cwd: String,
        status: SessionStatus,
        model: String?,
        updatedAtMs: Int64,
        messageCount: Int,
        controllable: Bool,
        controlHint: String?,
        contextUsage: ContextUsageInfo? = nil,
        source: String? = nil,
        queuedCount: Int = 0,
        archived: Bool = false,
        liveFocus: String? = nil
    ) {
        self.id = id
        self.agent = agent
        self.title = title
        self.preview = preview
        self.cwd = cwd
        self.status = status
        self.model = model
        self.updatedAtMs = updatedAtMs
        self.messageCount = messageCount
        self.controllable = controllable
        self.controlHint = controlHint
        self.contextUsage = contextUsage
        self.source = source
        self.queuedCount = queuedCount
        self.archived = archived
        self.liveFocus = liveFocus
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        agent = try c.decode(AgentKind.self, forKey: .agent)
        title = try c.decode(String.self, forKey: .title)
        preview = try c.decode(String.self, forKey: .preview)
        cwd = try c.decode(String.self, forKey: .cwd)
        status = try c.decode(SessionStatus.self, forKey: .status)
        model = try c.decodeIfPresent(String.self, forKey: .model)
        updatedAtMs = try c.decode(Int64.self, forKey: .updatedAtMs)
        messageCount = try c.decode(Int.self, forKey: .messageCount)
        controllable = try c.decode(Bool.self, forKey: .controllable)
        controlHint = try c.decodeIfPresent(String.self, forKey: .controlHint)
        contextUsage = try c.decodeIfPresent(ContextUsageInfo.self, forKey: .contextUsage)
        source = try c.decodeIfPresent(String.self, forKey: .source)
        queuedCount = try c.decodeIfPresent(Int.self, forKey: .queuedCount) ?? 0
        archived = try c.decodeIfPresent(Bool.self, forKey: .archived) ?? false
        liveFocus = try c.decodeIfPresent(String.self, forKey: .liveFocus)
    }

    var shortCwd: String {
        guard !cwd.isEmpty else { return "~" }
        let normalized = cwd.replacingOccurrences(of: "\\", with: "/")
        let parts = normalized.split(separator: "/")
        if parts.count >= 2 {
            return parts.suffix(2).joined(separator: "/")
        }
        return cwd
    }

    var updatedDate: Date {
        Date(timeIntervalSince1970: Double(updatedAtMs) / 1000.0)
    }
}

enum EntryKind: String, Codable, Hashable {
    case user
    case assistant
    case thinking
    case toolCall = "tool_call"
    case toolResult = "tool_result"
    case fileChange = "file_change"
    case system
    case error
}

struct InteractionOption: Codable, Identifiable, Hashable {
    var id: String { "\(label)::\(value ?? "")" }
    let label: String
    let value: String?
    let recommended: Bool

    var submitValue: String {
        value ?? label
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        label = try c.decode(String.self, forKey: .label)
        value = try c.decodeIfPresent(String.self, forKey: .value)
        recommended = try c.decodeIfPresent(Bool.self, forKey: .recommended) ?? false
    }
}

struct InteractionQuestion: Codable, Identifiable, Hashable {
    var id: String { question }
    let question: String
    let multiSelect: Bool
    let options: [InteractionOption]

    enum CodingKeys: String, CodingKey {
        case question, options
        case multiSelect = "multi_select"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        question = try c.decode(String.self, forKey: .question)
        multiSelect = try c.decodeIfPresent(Bool.self, forKey: .multiSelect) ?? false
        options = try c.decodeIfPresent([InteractionOption].self, forKey: .options) ?? []
    }
}

struct AgentInteraction: Codable, Hashable {
    let kind: String
    let title: String
    let summary: String?
    let artifactPath: String?
    let commandDetail: String?
    let questions: [InteractionQuestion]
    let actions: [InteractionOption]
    let requiresDesktop: Bool
    let pending: Bool

    enum CodingKeys: String, CodingKey {
        case kind, title, summary, questions, actions, pending
        case artifactPath = "artifact_path"
        case commandDetail = "command_detail"
        case requiresDesktop = "requires_desktop"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        kind = try c.decode(String.self, forKey: .kind)
        title = try c.decode(String.self, forKey: .title)
        summary = try c.decodeIfPresent(String.self, forKey: .summary)
        artifactPath = try c.decodeIfPresent(String.self, forKey: .artifactPath)
        commandDetail = try c.decodeIfPresent(String.self, forKey: .commandDetail)
        questions = try c.decodeIfPresent([InteractionQuestion].self, forKey: .questions) ?? []
        actions = try c.decodeIfPresent([InteractionOption].self, forKey: .actions) ?? []
        requiresDesktop = try c.decodeIfPresent(Bool.self, forKey: .requiresDesktop) ?? false
        pending = try c.decodeIfPresent(Bool.self, forKey: .pending) ?? false
    }
}

struct TranscriptEntry: Codable, Identifiable, Hashable {
    let id: String
    let kind: EntryKind
    var text: String
    var toolName: String?
    var toolArgs: String?
    var toolOutput: String?
    var status: String?
    var timestampMs: Int64?
    var model: String?
    var interaction: AgentInteraction?

    enum CodingKeys: String, CodingKey {
        case id, kind, text
        case toolName = "tool_name"
        case toolArgs = "tool_args"
        case toolOutput = "tool_output"
        case status
        case timestampMs = "timestamp_ms"
        case model
        case interaction
    }

    init(
        id: String,
        kind: EntryKind,
        text: String,
        toolName: String?,
        toolArgs: String?,
        toolOutput: String?,
        status: String?,
        timestampMs: Int64?,
        model: String?,
        interaction: AgentInteraction? = nil
    ) {
        self.id = id
        self.kind = kind
        self.text = text
        self.toolName = toolName
        self.toolArgs = toolArgs
        self.toolOutput = toolOutput
        self.status = status
        self.timestampMs = timestampMs
        self.model = model
        self.interaction = interaction
    }
}

struct TaskStep: Codable, Identifiable, Hashable {
    var id: String { "\(title)::\(status)" }
    let title: String
    let status: String

    var isDone: Bool { status == "done" }
    var isInProgress: Bool { status == "in_progress" }
    var isFailed: Bool { status == "failed" }
    var isSkipped: Bool { status == "skipped" }
}

struct SessionDetail: Codable, Hashable {
    var session: AgentSession
    var entries: [TranscriptEntry]
    var queuedPrompts: [QueuedPrompt]
    var subscribed: Bool
    var hasMore: Bool?
    var pendingInteraction: AgentInteraction?
    var liveFocus: String?
    var taskSteps: [TaskStep]

    enum CodingKeys: String, CodingKey {
        case session, entries
        case queuedPrompts = "queued_prompts"
        case subscribed
        case hasMore = "has_more"
        case pendingInteraction = "pending_interaction"
        case liveFocus = "live_focus"
        case taskSteps = "task_steps"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        session = try c.decode(AgentSession.self, forKey: .session)
        entries = try c.decode([TranscriptEntry].self, forKey: .entries)
        queuedPrompts = try c.decodeIfPresent([QueuedPrompt].self, forKey: .queuedPrompts) ?? []
        subscribed = try c.decodeIfPresent(Bool.self, forKey: .subscribed) ?? false
        hasMore = try c.decodeIfPresent(Bool.self, forKey: .hasMore)
        pendingInteraction = try c.decodeIfPresent(AgentInteraction.self, forKey: .pendingInteraction)
        liveFocus = try c.decodeIfPresent(String.self, forKey: .liveFocus)
        taskSteps = try c.decodeIfPresent([TaskStep].self, forKey: .taskSteps) ?? []
    }
}

struct SessionRunResult: Codable, Hashable {
    let sessionId: String
    let runId: String
    let queued: Bool
    let queueId: String?
    let queueLength: Int

    enum CodingKeys: String, CodingKey {
        case sessionId = "session_id"
        case runId = "run_id"
        case queued
        case queueId = "queue_id"
        case queueLength = "queue_length"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        sessionId = try c.decode(String.self, forKey: .sessionId)
        runId = try c.decode(String.self, forKey: .runId)
        queued = try c.decodeIfPresent(Bool.self, forKey: .queued) ?? false
        queueId = try c.decodeIfPresent(String.self, forKey: .queueId)
        queueLength = try c.decodeIfPresent(Int.self, forKey: .queueLength) ?? 0
    }
}

struct SessionStreamEvent: Codable, Hashable {
    let agent: AgentKind
    let sessionId: String
    let runId: String?
    let eventType: String
    let entry: TranscriptEntry?
    let deltaText: String?
    let status: SessionStatus?
    let error: String?
    let contextUsage: ContextUsageInfo?
    let queuedPrompts: [QueuedPrompt]?
    let pendingInteraction: AgentInteraction?
    let liveFocus: String?
    let taskSteps: [TaskStep]?

    enum CodingKeys: String, CodingKey {
        case agent
        case sessionId = "session_id"
        case runId = "run_id"
        case eventType = "event_type"
        case entry
        case deltaText = "delta_text"
        case status
        case error
        case contextUsage = "context_usage"
        case queuedPrompts = "queued_prompts"
        case pendingInteraction = "pending_interaction"
        case liveFocus = "live_focus"
        case taskSteps = "task_steps"
    }
}

// MARK: - Pairing Control Wire Messages

struct PairingApproveRequest: Encodable {
    let action = "approve"
    let code: String
    let pin: String
    let phone_key: String
}

struct PairingReply: Decodable {
    let id: String?
    let approved: Bool?
    let ready: Bool?
    let phone_key: String?
    let error: String?
}

// MARK: - Remote File Preview & Link Models

struct FileDirEntry: Codable, Identifiable, Hashable {
    var id: String { path }
    let name: String
    let path: String
    let isDirectory: Bool
    let sizeBytes: UInt64

    enum CodingKeys: String, CodingKey {
        case name, path
        case isDirectory = "is_directory"
        case sizeBytes = "size_bytes"
    }
}

struct FileReadResult: Codable, Hashable {
    let path: String
    let filename: String
    let isDirectory: Bool
    let isBinary: Bool
    let mimeType: String
    let sizeBytes: UInt64
    let truncated: Bool
    let totalLines: Int?
    let startLine: Int?
    let endLine: Int?
    let content: String?
    let dataBase64: String?
    let entries: [FileDirEntry]

    enum CodingKeys: String, CodingKey {
        case path, filename, truncated, content, entries
        case isDirectory = "is_directory"
        case isBinary = "is_binary"
        case mimeType = "mime_type"
        case sizeBytes = "size_bytes"
        case totalLines = "total_lines"
        case startLine = "start_line"
        case endLine = "end_line"
        case dataBase64 = "data_base64"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        path = try c.decode(String.self, forKey: .path)
        filename = try c.decode(String.self, forKey: .filename)
        isDirectory = try c.decodeIfPresent(Bool.self, forKey: .isDirectory) ?? false
        isBinary = try c.decodeIfPresent(Bool.self, forKey: .isBinary) ?? false
        mimeType = try c.decodeIfPresent(String.self, forKey: .mimeType) ?? "text/plain"
        sizeBytes = try c.decodeIfPresent(UInt64.self, forKey: .sizeBytes) ?? 0
        truncated = try c.decodeIfPresent(Bool.self, forKey: .truncated) ?? false
        totalLines = try c.decodeIfPresent(Int.self, forKey: .totalLines)
        startLine = try c.decodeIfPresent(Int.self, forKey: .startLine)
        endLine = try c.decodeIfPresent(Int.self, forKey: .endLine)
        content = try c.decodeIfPresent(String.self, forKey: .content)
        dataBase64 = try c.decodeIfPresent(String.self, forKey: .dataBase64)
        entries = try c.decodeIfPresent([FileDirEntry].self, forKey: .entries) ?? []
    }
}

struct FileChunkResult: Codable, Hashable {
    let path: String
    let filename: String
    let mimeType: String
    let offset: UInt64
    let totalSize: UInt64
    let eof: Bool
    let dataBase64: String

    enum CodingKeys: String, CodingKey {
        case path, filename, offset, eof
        case mimeType = "mime_type"
        case totalSize = "total_size"
        case dataBase64 = "data_base64"
    }
}

// MARK: - Workspace Git Inspector Models (1:1 with redlander-core/src/protocol.rs)

struct GitFileChange: Codable, Identifiable, Hashable {
    var id: String { "\(code)::\(path)" }
    let path: String
    let code: String
    let staged: Bool
    let unstaged: Bool
    let untracked: Bool

    var shortBadge: String {
        if untracked { return "??" }
        let trimmed = code.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty ? "M" : trimmed
    }

    var badgeColor: Color {
        if untracked { return .green }
        if code.contains("D") { return .red }
        if code.contains("A") { return .green }
        if code.contains("U") { return .purple }
        return .orange
    }

    var filename: String {
        let norm = path.replacingOccurrences(of: "\\", with: "/")
        return norm.split(separator: "/").last.map(String.init) ?? path
    }

    var directoryPath: String? {
        let norm = path.replacingOccurrences(of: "\\", with: "/")
        guard let slash = norm.lastIndex(of: "/") else { return nil }
        return String(norm[..<slash])
    }
}

struct GitCommitSummary: Codable, Identifiable, Hashable {
    var id: String { hash }
    let hash: String
    let shortHash: String
    let subject: String
    let relativeTime: String
    let author: String

    enum CodingKeys: String, CodingKey {
        case hash, subject, author
        case shortHash = "short_hash"
        case relativeTime = "relative_time"
    }
}

struct GitStatusResult: Codable, Hashable {
    let isRepo: Bool
    let root: String
    let branch: String
    let ahead: Int
    let behind: Int
    let files: [GitFileChange]
    let recentCommits: [GitCommitSummary]

    enum CodingKeys: String, CodingKey {
        case root, branch, ahead, behind, files
        case isRepo = "is_repo"
        case recentCommits = "recent_commits"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        isRepo = try c.decodeIfPresent(Bool.self, forKey: .isRepo) ?? false
        root = try c.decodeIfPresent(String.self, forKey: .root) ?? ""
        branch = try c.decodeIfPresent(String.self, forKey: .branch) ?? ""
        ahead = try c.decodeIfPresent(Int.self, forKey: .ahead) ?? 0
        behind = try c.decodeIfPresent(Int.self, forKey: .behind) ?? 0
        files = try c.decodeIfPresent([GitFileChange].self, forKey: .files) ?? []
        recentCommits = try c.decodeIfPresent([GitCommitSummary].self, forKey: .recentCommits) ?? []
    }
}

struct GitDiffResult: Codable, Hashable {
    let diff: String
    let truncated: Bool

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        diff = try c.decodeIfPresent(String.self, forKey: .diff) ?? ""
        truncated = try c.decodeIfPresent(Bool.self, forKey: .truncated) ?? false
    }

    enum CodingKeys: String, CodingKey {
        case diff, truncated
    }
}

enum InlineMediaKind: Hashable {
    case image
    case video

    static func detect(from pathOrURL: String) -> InlineMediaKind? {
        let cleaned = pathOrURL
            .components(separatedBy: "#").first?
            .components(separatedBy: "?").first?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() ?? ""
        let ext = (cleaned as NSString).pathExtension
        switch ext {
        case "png", "jpg", "jpeg", "gif", "webp", "heic", "heif", "bmp", "tif", "tiff":
            return .image
        case "mp4", "mov", "m4v", "webm", "mkv", "avi":
            return .video
        default:
            return nil
        }
    }
}

struct InlineMediaRef: Identifiable, Hashable {
    enum Source: Hashable {
        case hostPath(String)
        case webURL(URL)
    }

    var id: String { rawTarget }
    let rawTarget: String
    let caption: String
    let kind: InlineMediaKind
    let source: Source

    var filename: String {
        switch source {
        case let .hostPath(p):
            let norm = p.replacingOccurrences(of: "\\", with: "/")
            return norm.split(separator: "/").last.map(String.init) ?? p
        case let .webURL(u):
            return u.lastPathComponent.isEmpty ? u.absoluteString : u.lastPathComponent
        }
    }

    static func from(rawTarget: String, caption: String = "", forceImage: Bool = false) -> InlineMediaRef? {
        let trimmed = rawTarget.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        // Skip badge SVGs (e.g., shields.io or GitHub Actions badges)
        if trimmed.lowercased().contains(".svg") || trimmed.lowercased().contains("img.shields.io") {
            return nil
        }

        if trimmed.lowercased().hasPrefix("http://") || trimmed.lowercased().hasPrefix("https://") {
            guard let url = URL(string: trimmed) else { return nil }
            let kind: InlineMediaKind
            if let detected = InlineMediaKind.detect(from: trimmed) {
                kind = detected
            } else if forceImage {
                kind = .image
            } else {
                return nil
            }
            return InlineMediaRef(rawTarget: trimmed, caption: caption, kind: kind, source: .webURL(url))
        }

        var path = trimmed
        if path.lowercased().hasPrefix("file://") {
            if let u = URL(string: path.replacingOccurrences(of: "\\", with: "/")) {
                path = RemoteFileTarget.parse(fileURL: u).path
            } else {
                path = path
                    .replacingOccurrences(of: "file://localhost", with: "")
                    .replacingOccurrences(of: "file://", with: "")
                    .removingPercentEncoding ?? path
            }
        }
        if let hash = path.firstIndex(of: "#") {
            path = String(path[..<hash])
        }
        // Normalize Windows /c:/... -> c:/...
        let chars = Array(path)
        if chars.count >= 3, chars[0] == "/", chars[1].isLetter, chars[2] == ":" {
            path = String(path.dropFirst())
        }
        // Require either absolute Unix/Windows path or explicit forceImage
        let isAbsolute = path.hasPrefix("/")
            || path.hasPrefix("~/")
            || (chars.count >= 3 && chars[0].isLetter && chars[1] == ":" && (chars[2] == "/" || chars[2] == "\\"))
        guard isAbsolute else { return nil }

        let kind: InlineMediaKind
        if let detected = InlineMediaKind.detect(from: path) {
            kind = detected
        } else if forceImage {
            kind = .image
        } else {
            return nil
        }
        return InlineMediaRef(rawTarget: trimmed, caption: caption, kind: kind, source: .hostPath(path))
    }
}

struct WebLinkTarget: Identifiable, Hashable {
    let id = UUID()
    let url: URL
}

struct RemoteFileTarget: Identifiable, Hashable {
    let id = UUID()
    let path: String
    let startLine: Int?
    let endLine: Int?

    var displayName: String {
        let norm = path.replacingOccurrences(of: "\\", with: "/")
        return norm.split(separator: "/").last.map(String.init) ?? path
    }

    static func parse(fileURL: URL) -> RemoteFileTarget {
        var rawPath = fileURL.path
        if rawPath.isEmpty {
            let abs = fileURL.absoluteString
            if let stripped = abs.components(separatedBy: "#").first {
                rawPath = stripped
                    .replacingOccurrences(of: "file://localhost", with: "")
                    .replacingOccurrences(of: "file://", with: "")
                    .removingPercentEncoding ?? stripped
            }
        }
        // Normalize Windows /C:/Users/... -> C:/Users/...
        let chars = Array(rawPath)
        if chars.count >= 3, chars[0] == "/", chars[1].isLetter, chars[2] == ":" {
            rawPath = String(rawPath.dropFirst())
        }

        var startLine: Int? = nil
        var endLine: Int? = nil
        if let frag = fileURL.fragment?.trimmingCharacters(in: .whitespacesAndNewlines), !frag.isEmpty {
            // Supports #L10, #L10-L25, #L10-25, #10-25
            let clean = frag.replacingOccurrences(of: "L", with: "", options: .caseInsensitive)
            let parts = clean.split(separator: "-")
            if let s = parts.first.flatMap({ Int($0) }), s > 0 {
                startLine = s
                if parts.count >= 2, let e = Int(parts[1]), e >= s {
                    endLine = e
                } else {
                    endLine = s
                }
            }
        }
        return RemoteFileTarget(path: rawPath, startLine: startLine, endLine: endLine)
    }
}
