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

struct AgentRuntimeInfo: Codable, Identifiable, Hashable {
    var id: String { agent.rawValue }
    let agent: AgentKind
    let displayName: String
    let installed: Bool
    let controllable: Bool
    let version: String?
    let detail: String?

    enum CodingKeys: String, CodingKey {
        case agent
        case displayName = "display_name"
        case installed
        case controllable
        case version
        case detail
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

    enum CodingKeys: String, CodingKey {
        case id, agent, title, preview, cwd, status, model
        case updatedAtMs = "updated_at_ms"
        case messageCount = "message_count"
        case controllable
        case controlHint = "control_hint"
    }

    var shortCwd: String {
        guard !cwd.isEmpty else { return "~" }
        let parts = cwd.split(separator: "/")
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

    enum CodingKeys: String, CodingKey {
        case id, kind, text
        case toolName = "tool_name"
        case toolArgs = "tool_args"
        case toolOutput = "tool_output"
        case status
        case timestampMs = "timestamp_ms"
        case model
    }
}

struct SessionDetail: Codable, Hashable {
    var session: AgentSession
    var entries: [TranscriptEntry]
}

struct SessionRunResult: Codable, Hashable {
    let sessionId: String
    let runId: String

    enum CodingKeys: String, CodingKey {
        case sessionId = "session_id"
        case runId = "run_id"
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

    enum CodingKeys: String, CodingKey {
        case agent
        case sessionId = "session_id"
        case runId = "run_id"
        case eventType = "event_type"
        case entry
        case deltaText = "delta_text"
        case status
        case error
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
