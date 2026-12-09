import Foundation
import SwiftUI

enum ConnectionState: Equatable {
    case disconnected
    case connecting
    case connected(latencyMs: Int)
    case failed(String)

    var isConnected: Bool {
        if case .connected = self { return true }
        return false
    }
}

@MainActor
final class AppStore: ObservableObject {
    private let hostsStorageKey = "redlander.hosts.v1"

    @Published var hosts: [HostProfile] = []
    @Published var activeHost: HostProfile?
    @Published var connectionState: ConnectionState = .disconnected
    @Published var hostOverview: HostOverview?
    @Published var workspaces: [String] = []
    @Published var sessions: [AgentSession] = []
    @Published var isLoadingSessions = false

    @Published var activeSession: AgentSession?
    @Published var entries: [TranscriptEntry] = []
    @Published var isLoadingConversation = false
    @Published var streamingBuffer: String = ""
    @Published var conversationError: String?

    @Published var incomingInvite: PairingInvite?
    @Published var alertMessage: String?

    private let client = AgentClient()
    private var activeSubscribedKey: (AgentKind, String)?
    private var isConnecting = false

    init() {
        loadHosts()
        refreshDeviceIdentityAndBootstrap()

        Task { [weak self] in
            guard let self else { return }
            await self.client.setHandlers(
                onEvent: { [weak self] event in
                    Task { @MainActor in
                        self?.handleStreamEvent(event)
                    }
                },
                onDisconnect: { [weak self] reason in
                    Task { @MainActor in
                        if let reason {
                            self?.connectionState = .failed(reason)
                        } else {
                            self?.connectionState = .disconnected
                        }
                    }
                }
            )
        }
    }

    func refreshDeviceIdentityAndBootstrap() {
        IdentityKeychain.shared.exportPublicKey()
        RelayClientCertificateStore.shared.prepareAndProcessEnrollment()
        importBootstrapHostIfPresent()
    }

    /// Imports optional public host profile pushed via `devicectl` (`Documents/redlander-bootstrap-host.json`).
    private func importBootstrapHostIfPresent() {
        guard let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else {
            return
        }
        let file = docs.appendingPathComponent("redlander-bootstrap-host.json")
        guard FileManager.default.fileExists(atPath: file.path),
              let data = try? Data(contentsOf: file)
        else {
            return
        }
        struct BootstrapHost: Decodable {
            let name: String
            let user: String
            let pin: String
            let center: String
            let port: Int
            let host_id: String
            let insecure_ws: Bool?
        }
        let items: [BootstrapHost]
        if let list = try? JSONDecoder().decode([BootstrapHost].self, from: data) {
            items = list
        } else if let single = try? JSONDecoder().decode(BootstrapHost.self, from: data) {
            items = [single]
        } else {
            return
        }
        for item in items {
            let profile = HostProfile(
                name: item.name,
                user: item.user,
                pin: item.pin,
                mode: .center(
                    host: item.center,
                    port: item.port,
                    hostId: item.host_id,
                    insecureWS: item.insecure_ws ?? false
                )
            )
            addOrUpdateHost(profile)
        }
        try? FileManager.default.removeItem(at: file)
    }

    // MARK: - Persistence

    private func loadHosts() {
        guard let data = UserDefaults.standard.data(forKey: hostsStorageKey),
              let decoded = try? JSONDecoder().decode([HostProfile].self, from: data)
        else {
            return
        }
        hosts = decoded
    }

    private func saveHosts() {
        if let data = try? JSONEncoder().encode(hosts) {
            UserDefaults.standard.set(data, forKey: hostsStorageKey)
        }
    }

    func addOrUpdateHost(_ host: HostProfile) {
        if let idx = hosts.firstIndex(where: { $0.pin == host.pin && $0.mode == host.mode }) {
            hosts[idx] = host
        } else {
            hosts.insert(host, at: 0)
        }
        saveHosts()
    }

    func deleteHosts(at offsets: IndexSet) {
        for idx in offsets {
            if hosts[idx].id == activeHost?.id {
                disconnect()
            }
        }
        hosts.remove(atOffsets: offsets)
        saveHosts()
    }

    func deleteHost(_ host: HostProfile) {
        if host.id == activeHost?.id {
            disconnect()
        }
        hosts.removeAll { $0.id == host.id }
        saveHosts()
    }

    // MARK: - Deep Link & Pairing

    func handleIncomingURL(_ url: URL) {
        if let invite = PairingInvite.parse(url.absoluteString) {
            incomingInvite = invite
        }
    }

    func approveAndSave(invite: PairingInvite) async throws -> HostProfile {
        let profile = try await AgentClient.approvePairing(invite: invite)
        addOrUpdateHost(profile)
        return profile
    }

    // MARK: - Connection Lifecycle

    func connect(to host: HostProfile, preserveSessionState: Bool = false) async {
        if isConnecting && activeHost?.id == host.id {
            return
        }
        isConnecting = true
        defer { isConnecting = false }

        let switchingHost = activeHost?.id != host.id
        activeHost = host
        connectionState = .connecting
        if switchingHost || !preserveSessionState {
            hostOverview = nil
            sessions = []
            workspaces = []
            activeSession = nil
            entries = []
            streamingBuffer = ""
            activeSubscribedKey = nil
        }
        isLoadingSessions = true

        let retryDelaysNs: [UInt64] = [0, 350_000_000, 800_000_000]
        var lastError: Error?

        for (attempt, delayNs) in retryDelaysNs.enumerated() {
            if delayNs > 0 {
                try? await Task.sleep(nanoseconds: delayNs)
            }
            do {
                try await client.connect(to: host)
                let latency = try await client.pingLatencyMs()
                connectionState = .connected(latencyMs: latency)

                var updatedHost = host
                updatedHost.lastConnectedAt = Date()
                addOrUpdateHost(updatedHost)
                activeHost = updatedHost

                async let infoTask = client.hostInfo()
                async let sessionsTask = client.listSessions(limit: 80)
                async let workspacesTask = client.listWorkspaces()

                hostOverview = try? await infoTask
                sessions = try await sessionsTask
                workspaces = (try? await workspacesTask) ?? []
                isLoadingSessions = false

                // If we reconnected while viewing a conversation, seamlessly refresh & resubscribe.
                if let current = activeSession {
                    if let detail = try? await client.getSession(agent: current.agent, sessionId: current.id) {
                        activeSession = detail.session
                        entries = detail.entries
                        conversationError = nil
                    }
                    try? await client.subscribe(agent: current.agent, sessionId: current.id)
                    activeSubscribedKey = (current.agent, current.id)
                }
                return
            } catch {
                lastError = error
                // Never retry cryptographic identity / pinning failures.
                if let cryptoErr = error as? RedlanderCryptoError {
                    switch cryptoErr {
                    case .fingerprintMismatch, .invalidServerSignature:
                        break
                    default:
                        if attempt < retryDelaysNs.count - 1 { continue }
                    }
                    break
                }
            }
        }

        isLoadingSessions = false
        connectionState = .failed(lastError?.localizedDescription ?? "Connection failed.")
    }

    /// Probes an active socket after foregrounding or automatically reconnects if dropped.
    func reconnectIfNeeded() async {
        guard let host = activeHost, !isConnecting else { return }
        if connectionState.isConnected {
            do {
                let latency = try await client.pingLatencyMs()
                connectionState = .connected(latencyMs: latency)
                return
            } catch {
                // Socket went stale while backgrounded; fall through to reconnect cleanly.
            }
        }
        await connect(to: host, preserveSessionState: true)
    }

    func disconnect() {
        isConnecting = false
        activeSubscribedKey = nil
        activeSession = nil
        entries = []
        streamingBuffer = ""
        connectionState = .disconnected
        hostOverview = nil
        Task {
            await client.disconnect(notify: false)
        }
    }

    func refreshSessions(agent: AgentKind? = nil) async {
        if !connectionState.isConnected {
            if let host = activeHost {
                await connect(to: host, preserveSessionState: true)
            }
            return
        }
        isLoadingSessions = true
        defer { isLoadingSessions = false }
        do {
            async let pingTask = client.pingLatencyMs()
            async let listTask = client.listSessions(agent: agent, limit: 80)
            let (latency, list) = try await (pingTask, listTask)
            connectionState = .connected(latencyMs: latency)
            sessions = list
        } catch {
            if let host = activeHost {
                await connect(to: host, preserveSessionState: true)
            } else {
                alertMessage = "Failed to refresh sessions: \(error.localizedDescription)"
            }
        }
    }

    // MARK: - Conversation Control

    func openSession(_ session: AgentSession) async {
        await unsubscribeActive()

        activeSession = session
        entries = []
        streamingBuffer = ""
        conversationError = nil
        isLoadingConversation = true

        do {
            let detail = try await client.getSession(agent: session.agent, sessionId: session.id)
            activeSession = detail.session
            entries = detail.entries
            try? await client.subscribe(agent: session.agent, sessionId: session.id)
            activeSubscribedKey = (session.agent, session.id)
            isLoadingConversation = false
        } catch {
            isLoadingConversation = false
            conversationError = error.localizedDescription
        }
    }

    func closeActiveSession() async {
        await unsubscribeActive()
        activeSession = nil
        entries = []
        streamingBuffer = ""
        conversationError = nil
    }

    private func unsubscribeActive() async {
        guard let (agent, sid) = activeSubscribedKey else { return }
        activeSubscribedKey = nil
        try? await client.unsubscribe(agent: agent, sessionId: sid)
    }

    func sendPrompt(_ prompt: String, model: String? = nil) async {
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, var session = activeSession else { return }
        conversationError = nil

        session.status = .running
        activeSession = session
        updateSessionInList(session)

        do {
            _ = try await client.sendMessage(
                agent: session.agent,
                sessionId: session.id,
                prompt: trimmed,
                cwd: session.cwd,
                model: model
            )
        } catch {
            session.status = .error
            activeSession = session
            updateSessionInList(session)
            conversationError = error.localizedDescription
        }
    }

    func createNewSession(
        agent: AgentKind,
        cwd: String,
        prompt: String,
        model: String? = nil
    ) async throws -> AgentSession {
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let res = try await client.createSession(agent: agent, cwd: cwd, prompt: trimmed, model: model)
        let placeholder = AgentSession(
            id: res.sessionId,
            agent: agent,
            title: String(trimmed.prefix(64)),
            preview: trimmed,
            cwd: cwd,
            status: .running,
            model: model,
            updatedAtMs: Int64(Date().timeIntervalSince1970 * 1000),
            messageCount: 1,
            controllable: true,
            controlHint: nil
        )
        sessions.insert(placeholder, at: 0)
        activeSession = placeholder
        entries = [
            TranscriptEntry(
                id: "local-init-\(res.runId)",
                kind: .user,
                text: trimmed,
                toolName: nil,
                toolArgs: nil,
                toolOutput: nil,
                status: "sent",
                timestampMs: placeholder.updatedAtMs,
                model: nil
            )
        ]
        streamingBuffer = ""
        conversationError = nil
        activeSubscribedKey = (agent, res.sessionId)
        return placeholder
    }

    func cancelActiveRun() async {
        guard let session = activeSession else { return }
        do {
            try await client.cancelRun(agent: session.agent, sessionId: session.id)
        } catch {
            conversationError = error.localizedDescription
        }
    }

    // MARK: - Live Streaming Events

    private func handleStreamEvent(_ event: SessionStreamEvent) {
        // Rebind temporary pending-<runId> ID to the real backend session/thread ID.
        if event.eventType == "session.bound",
           let current = activeSession,
           current.agent == event.agent,
           current.id.hasPrefix("pending-")
        {
            let rebound = AgentSession(
                id: event.sessionId,
                agent: current.agent,
                title: current.title,
                preview: current.preview,
                cwd: current.cwd,
                status: event.status ?? .running,
                model: current.model,
                updatedAtMs: Int64(Date().timeIntervalSince1970 * 1000),
                messageCount: entries.count,
                controllable: current.controllable,
                controlHint: current.controlHint
            )
            sessions.removeAll { $0.id == current.id }
            sessions.insert(rebound, at: 0)
            activeSession = rebound
            activeSubscribedKey = (event.agent, event.sessionId)
            return
        }

        if let status = event.status {
            if var sess = sessions.first(where: { $0.id == event.sessionId && $0.agent == event.agent }) {
                sess.status = status
                sess.updatedAtMs = Int64(Date().timeIntervalSince1970 * 1000)
                updateSessionInList(sess)
            }
        }

        guard var current = activeSession,
              current.agent == event.agent,
              current.id == event.sessionId
        else {
            return
        }

        if let status = event.status {
            current.status = status
            activeSession = current
        }

        if let delta = event.deltaText, !delta.isEmpty {
            streamingBuffer += delta
        }

        if let entry = event.entry {
            if !streamingBuffer.isEmpty && entry.kind == .assistant {
                streamingBuffer = ""
            }
            if let existingIdx = entries.firstIndex(where: { $0.id == entry.id }) {
                entries[existingIdx] = entry
            } else {
                entries.append(entry)
            }
            current.preview = String(entry.text.prefix(120))
            current.updatedAtMs = Int64(Date().timeIntervalSince1970 * 1000)
            activeSession = current
            updateSessionInList(current)
        }

        if event.eventType == "completed" {
            Haptics.notify(.success)
            if !streamingBuffer.isEmpty {
                entries.append(
                    TranscriptEntry(
                        id: UUID().uuidString,
                        kind: .assistant,
                        text: streamingBuffer.trimmingCharacters(in: .whitespacesAndNewlines),
                        toolName: nil,
                        toolArgs: nil,
                        toolOutput: nil,
                        status: "completed",
                        timestampMs: Int64(Date().timeIntervalSince1970 * 1000),
                        model: nil
                    )
                )
                streamingBuffer = ""
            }
            current.status = .idle
            activeSession = current
            updateSessionInList(current)
        }

        if event.eventType == "error", let err = event.error {
            Haptics.notify(.error)
            conversationError = err
            current.status = .error
            activeSession = current
            updateSessionInList(current)
        }
    }

    private func updateSessionInList(_ updated: AgentSession) {
        if let idx = sessions.firstIndex(where: { $0.id == updated.id && $0.agent == updated.agent }) {
            sessions[idx] = updated
        }
    }
}
