import CryptoKit
import Foundation
import Network
import SwiftUI
import UIKit

enum ConnectionState: Equatable {
    case disconnected
    case connecting
    case connected(latencyMs: Int, route: ActiveRoute)
    case failed(String)

    var isConnected: Bool {
        if case .connected = self { return true }
        return false
    }

    var activeRoute: ActiveRoute? {
        if case let .connected(_, route) = self { return route }
        return nil
    }
}

@MainActor
final class AppStore: ObservableObject {
    private let hostsStorageKey = "redlander.hosts.v1"

    @Published var hosts: [HostProfile] = []
    @Published var activeHost: HostProfile?
    @Published var connectionState: ConnectionState = .disconnected
    @Published var connectionStatusDetail: String?
    @Published var hostOverview: HostOverview?
    @Published var workspaces: [String] = []
    @Published var sessions: [AgentSession] = []
    @Published var archivedSessions: [AgentSession] = []
    @Published var isLoadingSessions = false
    @Published var isLoadingArchived = false
    /// By default only sessions active within the last 30 days are surfaced.
    @Published var includeOlderSessions = false
    /// Non-nil for a few seconds after archiving a session so the user can 1-tap Undo/Restore.
    @Published var recentlyArchivedSession: AgentSession?

    @Published var activeSession: AgentSession?
    @Published var entries: [TranscriptEntry] = []
    @Published var pendingInteraction: AgentInteraction?
    @Published var liveFocus: String?
    @Published var taskSteps: [TaskStep] = []
    @Published var queuedPrompts: [QueuedPrompt] = []
    @Published var selectedModelOverrides: [String: String] = [:]
    @Published var selectedEffortOverrides: [String: String] = [:]
    @Published var selectedPermissionModeOverrides: [String: String] = [:]
    @Published var isLoadingConversation = false
    @Published var loadedEntryLimit: Int = 150
    @Published var isLoadingEarlierEntries = false
    @Published var hasReachedHistoryStart = false
    @Published var streamingBuffer: String = ""
    @Published var conversationError: String?

    var canLoadEarlierEntries: Bool {
        !hasReachedHistoryStart
            && !isLoadingConversation
            && !entries.isEmpty
            && entries.count >= loadedEntryLimit
            && loadedEntryLimit < 2000
    }

    @Published var incomingInvite: PairingInvite?
    @Published var alertMessage: String?
    /// Live network interface state from NWPathMonitor for instant Wi-Fi <-> Cellular handover.
    @Published var isOnWiFi: Bool = true
    @Published var isNetworkAvailable: Bool = true

    private let client = AgentClient()
    private let pathMonitor = NWPathMonitor()
    private let pathMonitorQueue = DispatchQueue(label: "dev.redlander.network-monitor")
    private var hasReceivedInitialPath = false
    private var activeSubscribedKey: (AgentKind, String)?
    private var connectGeneration: Int = 0
    private var isConnecting = false
    private var activeConnectTask: Task<Void, Never>?
    /// Stale-while-revalidate memory caches so switching hosts or reopening chats renders at 0ms.
    private var cachedOverviewByHost: [UUID: HostOverview] = [:]
    private var cachedSessionsByHost: [UUID: [AgentSession]] = [:]
    private var cachedEntriesBySession: [String: [TranscriptEntry]] = [:]

    init() {
        loadHosts()
        refreshDeviceIdentityAndBootstrap()
        startNetworkMonitor()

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
                        guard let self else { return }
                        let wasConnected = self.connectionState.isConnected
                        if let reason {
                            self.connectionState = .failed(reason)
                            // Automatically recover when an active connection drops (Wi-Fi -> 5G or Wi-Fi -> Wi-Fi),
                            // without spinning in a loop if a fresh connect() already failed.
                            if wasConnected, let host = self.activeHost, self.isNetworkAvailable, !self.isConnecting {
                                Task { @MainActor [weak self] in
                                    await self?.connect(
                                        to: host,
                                        preferLAN: self?.isOnWiFi ?? false,
                                        preserveSessionState: true,
                                        force: true
                                    )
                                }
                            }
                        } else {
                            self.connectionState = .disconnected
                        }
                    }
                }
            )
        }
    }

    private func startNetworkMonitor() {
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let available = (path.status == .satisfied)
            let onWiFi = path.usesInterfaceType(.wifi) || path.usesInterfaceType(.wiredEthernet)
            Task { @MainActor [weak self] in
                self?.handleNetworkPathChange(available: available, onWiFi: onWiFi)
            }
        }
        pathMonitor.start(queue: pathMonitorQueue)
    }

    private func handleNetworkPathChange(available: Bool, onWiFi: Bool) {
        let wasAvailable = isNetworkAvailable
        let wasWiFi = isOnWiFi
        isNetworkAvailable = available
        isOnWiFi = onWiFi

        let isInitial = !hasReceivedInitialPath
        hasReceivedInitialPath = true
        guard let host = activeHost else { return }

        // Left Wi-Fi (or cold-launched off Wi-Fi) while connected over LAN -> immediately switch to Center!
        if (!onWiFi && (wasWiFi || isInitial)), available {
            if case let .connected(_, route) = connectionState, route.isLAN {
                Task { @MainActor [weak self] in
                    await self?.connect(to: host, preferLAN: false, preserveSessionState: true, force: true)
                }
                return
            }
        }

        // Network recovered (e.g. cellular came up or switched Wi-Fi) while disconnected/failed -> auto-reconnect!
        if !isInitial, available && (!wasAvailable || wasWiFi != onWiFi) {
            if case .failed = connectionState {
                Task { @MainActor [weak self] in
                    await self?.connect(to: host, preferLAN: onWiFi, preserveSessionState: true, force: true)
                }
            }
        }
    }

    func refreshDeviceIdentityAndBootstrap() {
        IdentityKeychain.shared.exportPublicKey()
        RelayClientCertificateStore.shared.prepareAndProcessEnrollment()
        importBootstrapHostIfPresent()
    }

    /// Imports optional public host profile(s) pushed via `devicectl` (`Documents/redlander-bootstrap-host.json`).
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
            let lan_urls: [String]?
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
                ),
                cachedLanURLs: item.lan_urls ?? []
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
            var merged = host
            if merged.cachedLanURLs.isEmpty {
                merged.cachedLanURLs = hosts[idx].cachedLanURLs
            }
            hosts[idx] = merged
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

    // MARK: - Connection Lifecycle (LAN-first with automatic Center fallback)

    private var effectiveMaxAgeDays: Int {
        includeOlderSessions ? 0 : 30
    }

    func connect(
        to host: HostProfile,
        preferLAN: Bool? = nil,
        preserveSessionState: Bool = false,
        force: Bool = false
    ) async {
        if isConnecting && activeHost?.id == host.id && !force {
            return
        }
        // Cancel any superseded in-flight handshake immediately so its sockets close right away.
        activeConnectTask?.cancel()
        activeConnectTask = nil

        connectGeneration += 1
        let myGen = connectGeneration
        isConnecting = true

        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.connectGeneration == myGen {
                    self.isConnecting = false
                    self.activeConnectTask = nil
                }
            }

            // Always read the latest saved version (so newly cached LAN URLs are picked up).
            let latestHost = self.hosts.first(where: { $0.id == host.id }) ?? host
            let switchingHost = self.activeHost?.id != latestHost.id
            self.activeHost = latestHost
            self.connectionState = .connecting
            if switchingHost || !preserveSessionState {
                self.hostOverview = self.cachedOverviewByHost[latestHost.id]
                self.sessions = self.cachedSessionsByHost[latestHost.id] ?? []
                self.archivedSessions = []
                self.recentlyArchivedSession = nil
                self.workspaces = []
                self.activeSession = nil
                self.entries = []
                self.pendingInteraction = nil
                self.liveFocus = nil
                self.taskSteps = []
                self.queuedPrompts = []
                self.streamingBuffer = ""
                self.activeSubscribedKey = nil
            }
            self.isLoadingSessions = self.sessions.isEmpty

            let useLAN = preferLAN ?? self.isOnWiFi
            let retryDelaysNs: [UInt64] = [0, 450_000_000]
            var lastError: Error?

            for (attempt, delayNs) in retryDelaysNs.enumerated() {
                guard self.connectGeneration == myGen, !Task.isCancelled else { return }
                if delayNs > 0 {
                    self.connectionStatusDetail = "Retrying via \(latestHost.mode.subtitle) (\(attempt + 1)/\(retryDelaysNs.count))…"
                    try? await Task.sleep(nanoseconds: delayNs)
                    guard self.connectGeneration == myGen, !Task.isCancelled else { return }
                } else {
                    self.connectionStatusDetail = useLAN && !latestHost.cachedLanURLs.isEmpty
                        ? "Probing LAN & \(latestHost.mode.subtitle)…"
                        : "Dialing \(latestHost.mode.subtitle)…"
                }
                do {
                    let route = try await self.client.connect(to: latestHost, preferLAN: useLAN && attempt == 0)
                    guard self.connectGeneration == myGen, !Task.isCancelled else { return }

                    self.connectionStatusDetail = "Syncing \(route.label) session…"
                    // Pipeline ping + info + sessions + workspaces concurrently (FIFO AEAD write queue guarantees nonce order).
                    async let pingTask = self.client.pingLatencyMs(timeoutSeconds: 6.0)
                    async let infoTask = self.client.hostInfo()
                    async let sessionsTask = self.client.listSessions(limit: 80, maxAgeDays: self.effectiveMaxAgeDays)
                    async let workspacesTask = self.client.listWorkspaces()

                    let latency = try await pingTask
                    guard self.connectGeneration == myGen, !Task.isCancelled else { return }
                    self.connectionState = .connected(latencyMs: latency, route: route)
                    self.connectionStatusDetail = nil

                    let overview = try? await infoTask
                    if let overview {
                        self.hostOverview = overview
                        self.cachedOverviewByHost[latestHost.id] = overview
                    }

                    var updatedHost = latestHost
                    updatedHost.lastConnectedAt = Date()
                    if let discoveredLan = overview?.lanEndpoints, !discoveredLan.isEmpty {
                        updatedHost.cachedLanURLs = discoveredLan
                    }
                    self.addOrUpdateHost(updatedHost)
                    self.activeHost = updatedHost

                    let loadedSessions = try await sessionsTask
                    guard self.connectGeneration == myGen, !Task.isCancelled else { return }
                    self.sessions = loadedSessions
                    self.cachedSessionsByHost[latestHost.id] = loadedSessions
                    self.workspaces = (try? await workspacesTask) ?? []
                    self.isLoadingSessions = false

                    // If we reconnected while viewing a conversation, seamlessly refresh & resubscribe in 1 RPC.
                    if let current = self.activeSession {
                        if let detail = try? await self.client.getSession(
                            agent: current.agent,
                            sessionId: current.id,
                            limit: self.loadedEntryLimit,
                            subscribe: true
                        ) {
                            self.activeSession = detail.session
                            self.entries = detail.entries
                            let more = detail.hasMore ?? (detail.entries.count >= self.loadedEntryLimit)
                            self.hasReachedHistoryStart = !more || self.loadedEntryLimit >= 2000
                            self.cachedEntriesBySession[self.modelKey(for: current)] = detail.entries
                            self.applyQueuedPrompts(detail.queuedPrompts)
                            self.pendingInteraction = detail.pendingInteraction
                            self.liveFocus = detail.liveFocus
                            self.taskSteps = detail.taskSteps
                            self.conversationError = nil
                            if !detail.subscribed {
                                try? await self.client.subscribe(agent: current.agent, sessionId: current.id)
                            }
                        } else {
                            try? await self.client.subscribe(agent: current.agent, sessionId: current.id)
                        }
                        self.activeSubscribedKey = (current.agent, current.id)
                    }
                    return
                } catch {
                    if Task.isCancelled { return }
                    lastError = error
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

            guard self.connectGeneration == myGen, !Task.isCancelled else { return }
            self.isLoadingSessions = false
            self.connectionStatusDetail = nil
            self.connectionState = .failed(self.friendlyConnectionError(lastError, host: latestHost))
        }
        activeConnectTask = task
        await task.value
    }

    private func friendlyConnectionError(_ error: Error?, host: HostProfile) -> String {
        guard let error else { return "Connection failed." }
        let nsErr = error as NSError
        if nsErr.domain == NSURLErrorDomain && nsErr.code == NSURLErrorNotConnectedToInternet && !isOnWiFi {
            return "Network unavailable on Cellular. Check iOS Settings → Redlander → Wireless Data → WLAN & Cellular."
        }
        if case .center = host.mode, !RelayClientCertificateStore.shared.hasActiveIdentity {
            return "\(error.localizedDescription) (mTLS client cert missing — re-enroll device)"
        }
        return error.localizedDescription
    }

    /// Probes an active socket after foregrounding or automatically reconnects if dropped.
    func reconnectIfNeeded() async {
        guard let host = activeHost, !isConnecting else { return }
        if case let .connected(_, route) = connectionState {
            // If we were on LAN but are no longer on Wi-Fi, skip probing the dead LAN socket!
            if route.isLAN && !isOnWiFi {
                await connect(to: host, preferLAN: false, preserveSessionState: true, force: true)
                return
            }
            do {
                let latency = try await client.pingLatencyMs(timeoutSeconds: 3.0)
                connectionState = .connected(latencyMs: latency, route: route)
                // Always silently catch up sessions and the open conversation on foreground return!
                await refreshSessionsSilently()
                if let current = activeSession {
                    if let detail = try? await client.getSession(
                        agent: current.agent,
                        sessionId: current.id,
                        limit: loadedEntryLimit,
                        subscribe: true
                    ), activeSession?.id == current.id, activeSession?.agent == current.agent {
                        activeSession = detail.session
                        entries = detail.entries
                        cachedEntriesBySession[modelKey(for: current)] = detail.entries
                        applyQueuedPrompts(detail.queuedPrompts)
                        pendingInteraction = detail.pendingInteraction
                        liveFocus = detail.liveFocus
                        taskSteps = detail.taskSteps
                        updateSessionInList(activeSession ?? detail.session)
                    }
                }
                return
            } catch {
                // Socket went stale while backgrounded or after network switch; fall through to reconnect cleanly.
            }
        }
        await connect(to: host, preferLAN: isOnWiFi, preserveSessionState: true, force: true)
    }

    func disconnect() {
        activeConnectTask?.cancel()
        activeConnectTask = nil
        connectGeneration += 1
        isConnecting = false
        connectionStatusDetail = nil
        activeSubscribedKey = nil
        activeSession = nil
        entries = []
        pendingInteraction = nil
        liveFocus = nil
        taskSteps = []
        queuedPrompts = []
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
                await connect(to: host, preferLAN: isOnWiFi, preserveSessionState: true, force: true)
            }
            return
        }
        if case let .connected(_, route) = connectionState, route.isLAN && !isOnWiFi, let host = activeHost {
            await connect(to: host, preferLAN: false, preserveSessionState: true, force: true)
            return
        }
        let currentRoute = connectionState.activeRoute ?? .center(activeHost?.mode.subtitle ?? "")
        isLoadingSessions = true
        defer { isLoadingSessions = false }
        do {
            async let pingTask = client.pingLatencyMs(timeoutSeconds: 3.5)
            async let infoTask = client.hostInfo(refresh: false)
            async let listTask = client.listSessions(
                agent: agent,
                limit: 80,
                includeArchived: false,
                maxAgeDays: effectiveMaxAgeDays
            )
            let (latency, info, list) = try await (pingTask, infoTask, listTask)
            connectionState = .connected(latencyMs: latency, route: currentRoute)
            hostOverview = info
            sessions = list
            if let hid = activeHost?.id {
                cachedOverviewByHost[hid] = info
                cachedSessionsByHost[hid] = list
            }
        } catch {
            if let host = activeHost {
                await connect(to: host, preferLAN: isOnWiFi, preserveSessionState: true, force: true)
            } else {
                alertMessage = "Failed to refresh sessions: \(error.localizedDescription)"
            }
        }
    }

    /// Lightweight background poll for SessionListView while any session is `.running`,
    /// so completed sessions immediately clear their Running badge and stop ticking.
    func refreshSessionsSilently() async {
        guard connectionState.isConnected, !isLoadingSessions else { return }
        if let list = try? await client.listSessions(
            limit: 80,
            includeArchived: false,
            maxAgeDays: effectiveMaxAgeDays
        ) {
            sessions = list
            if let hid = activeHost?.id {
                cachedSessionsByHost[hid] = list
            }
        }
    }

    func loadArchivedSessions() async {
        guard connectionState.isConnected else { return }
        isLoadingArchived = true
        defer { isLoadingArchived = false }
        do {
            let list = try await client.listSessions(
                limit: 160,
                includeArchived: true,
                maxAgeDays: 0
            )
            archivedSessions = list.filter(\.archived)
        } catch {
            alertMessage = "Failed to load archived sessions: \(error.localizedDescription)"
        }
    }

    @discardableResult
    func setSessionArchived(_ session: AgentSession, archived: Bool) async -> Bool {
        var updated = session
        updated.archived = archived

        // Optimistic UI update so archive / restore feels instantaneous.
        if archived {
            updated.status = .idle
            updated.queuedCount = 0
            sessions.removeAll { $0.id == session.id && $0.agent == session.agent }
            archivedSessions.removeAll { $0.id == session.id && $0.agent == session.agent }
            archivedSessions.insert(updated, at: 0)
            recentlyArchivedSession = updated
            if activeSession?.id == session.id && activeSession?.agent == session.agent {
                queuedPrompts = []
                streamingBuffer = ""
            }
        } else {
            archivedSessions.removeAll { $0.id == session.id && $0.agent == session.agent }
            if !sessions.contains(where: { $0.id == session.id && $0.agent == session.agent }) {
                sessions.append(updated)
                sessions.sort { $0.updatedAtMs > $1.updatedAtMs }
            } else {
                updateSessionInList(updated)
            }
            if recentlyArchivedSession?.id == session.id && recentlyArchivedSession?.agent == session.agent {
                recentlyArchivedSession = nil
            }
        }
        if activeSession?.id == session.id && activeSession?.agent == session.agent {
            activeSession = updated
        }

        do {
            _ = try await client.setSessionArchived(
                agent: session.agent,
                sessionId: session.id,
                archived: archived
            )
            if let hid = activeHost?.id {
                cachedSessionsByHost[hid] = sessions
            }
            Haptics.notify(.success)
            if archived {
                let capturedId = session.id
                Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 6_500_000_000)
                    if self?.recentlyArchivedSession?.id == capturedId {
                        self?.recentlyArchivedSession = nil
                    }
                }
            }
            return true
        } catch {
            // Revert optimistic state on failure.
            if archived {
                archivedSessions.removeAll { $0.id == session.id && $0.agent == session.agent }
                sessions.append(session)
                sessions.sort { $0.updatedAtMs > $1.updatedAtMs }
                if recentlyArchivedSession?.id == session.id {
                    recentlyArchivedSession = nil
                }
            } else {
                sessions.removeAll { $0.id == session.id && $0.agent == session.agent }
                archivedSessions.insert(session, at: 0)
            }
            if activeSession?.id == session.id && activeSession?.agent == session.agent {
                activeSession = session
            }
            alertMessage = "Failed to \(archived ? "archive" : "restore") session: \(error.localizedDescription)"
            Haptics.notify(.error)
            return false
        }
    }

    func readRemoteFile(
        path: String,
        startLine: Int? = nil,
        endLine: Int? = nil,
        maxBytes: Int = 512 * 1024,
        thumbnailMaxPx: Int? = nil
    ) async throws -> FileReadResult {
        try await client.readFile(
            path: path,
            startLine: startLine,
            endLine: endLine,
            maxBytes: maxBytes,
            thumbnailMaxPx: thumbnailMaxPx
        )
    }

    func readRemoteFileChunk(
        path: String,
        offset: UInt64,
        length: Int = 512 * 1024
    ) async throws -> FileChunkResult {
        try await client.readFileChunk(path: path, offset: offset, length: length)
    }

    func fetchGitStatus(cwd: String) async throws -> GitStatusResult {
        try await client.gitStatus(cwd: cwd)
    }

    func fetchGitDiff(
        cwd: String,
        path: String? = nil,
        staged: Bool = false,
        commit: String? = nil
    ) async throws -> GitDiffResult {
        try await client.gitDiff(cwd: cwd, path: path, staged: staged, commit: commit)
    }

    /// Loads & caches a remote host image. When `thumbnailMaxPx` is set, asks the host for a fast
    /// server-cached JPEG thumbnail (~30 KB instead of 3 MB PNGs) while keeping full-res cached separately.
    func fetchRemoteImage(path: String, thumbnailMaxPx: Int? = nil) async throws -> UIImage {
        let hostScope = activeHost?.id.uuidString ?? "host"
        // If full-resolution is already cached in memory, return it immediately even for thumbnails.
        if let fullCached = RemoteMediaCache.shared.image(hostScope: hostScope, path: path, variant: "full") {
            return fullCached
        }
        let variant = thumbnailMaxPx.map { "thumb-\($0)" } ?? "full"
        if let cached = RemoteMediaCache.shared.image(hostScope: hostScope, path: path, variant: variant) {
            return cached
        }
        let res = try await client.readFile(path: path, thumbnailMaxPx: thumbnailMaxPx)
        if let b64 = res.dataBase64,
           let data = Data(base64Encoded: b64),
           let img = UIImage(data: data)
        {
            RemoteMediaCache.shared.store(image: img, hostScope: hostScope, path: path, variant: variant)
            return img
        }
        let localURL = try await downloadRemoteBinaryFile(
            path: path,
            preferredFilename: res.filename,
            onProgress: { _, _ in }
        )
        let data = try Data(contentsOf: localURL)
        guard let img = UIImage(data: data) else {
            throw AgentClientError.rpcError("Unable to decode image (\(res.filename)).")
        }
        RemoteMediaCache.shared.store(image: img, hostScope: hostScope, path: path, variant: "full")
        return img
    }

    /// Streams arbitrary-size binary media (videos, recordings, large images) over E2E chunks into
    /// a cached local temp file preserving its extension (required by AVPlayer).
    func downloadRemoteBinaryFile(
        path: String,
        preferredFilename: String? = nil,
        onProgress: @escaping @MainActor (Int64, Int64) -> Void
    ) async throws -> URL {
        let hostScope = activeHost?.id.uuidString ?? "host"
        let ext = ((preferredFilename ?? path) as NSString).pathExtension.lowercased()
        let safeExt = ext.isEmpty ? "bin" : ext
        let cachedURL = RemoteMediaCache.shared.diskURL(hostScope: hostScope, path: path, ext: safeExt)
        if FileManager.default.fileExists(atPath: cachedURL.path),
           let attrs = try? FileManager.default.attributesOfItem(atPath: cachedURL.path),
           let sz = attrs[.size] as? NSNumber,
           sz.int64Value > 0
        {
            onProgress(sz.int64Value, sz.int64Value)
            return cachedURL
        }

        let partURL = cachedURL.appendingPathExtension("part-\(UUID().uuidString)")
        FileManager.default.createFile(atPath: partURL.path, contents: nil)
        let handle = try FileHandle(forWritingTo: partURL)
        var succeeded = false
        defer {
            try? handle.close()
            if !succeeded {
                try? FileManager.default.removeItem(at: partURL)
            }
        }

        let chunkSize = 2 * 1024 * 1024
        var writtenBytes: UInt64 = 0

        // First chunk establishes `totalSize` and handles small files in a single RTT.
        try Task.checkCancellation()
        let firstChunk = try await client.readFileChunk(path: path, offset: 0, length: chunkSize)
        if !firstChunk.dataBase64.isEmpty {
            guard let decoded = Data(base64Encoded: firstChunk.dataBase64) else {
                throw AgentClientError.rpcError("Corrupt base64 chunk while downloading \(firstChunk.filename)")
            }
            if !decoded.isEmpty {
                try handle.write(contentsOf: decoded)
                writtenBytes += UInt64(decoded.count)
            }
        }
        onProgress(Int64(writtenBytes), Int64(firstChunk.totalSize))

        // Pipeline up to 3 concurrent chunk fetches in strict offset order to saturate LAN/5G throughput.
        if !firstChunk.eof && writtenBytes < firstChunk.totalSize {
            let totalSize = firstChunk.totalSize
            let maxInFlight = 3
            var nextRequestOffset = writtenBytes
            var inFlight: [Task<FileChunkResult, Error>] = []
            defer {
                for task in inFlight {
                    task.cancel()
                }
            }

            let rpcClient = self.client
            func enqueueMore() {
                while inFlight.count < maxInFlight && nextRequestOffset < totalSize {
                    let reqOffset = nextRequestOffset
                    let reqLen = Int(min(UInt64(chunkSize), totalSize - reqOffset))
                    nextRequestOffset += UInt64(reqLen)
                    inFlight.append(Task {
                        try await rpcClient.readFileChunk(path: path, offset: reqOffset, length: reqLen)
                    })
                }
            }

            enqueueMore()
            while !inFlight.isEmpty {
                try Task.checkCancellation()
                let headTask = inFlight.removeFirst()
                let chunk = try await headTask.value
                if !chunk.dataBase64.isEmpty {
                    guard let decoded = Data(base64Encoded: chunk.dataBase64) else {
                        throw AgentClientError.rpcError("Corrupt base64 chunk while downloading \(chunk.filename)")
                    }
                    if !decoded.isEmpty {
                        try handle.write(contentsOf: decoded)
                        writtenBytes += UInt64(decoded.count)
                    }
                }
                onProgress(Int64(writtenBytes), Int64(totalSize))
                if chunk.eof || writtenBytes >= totalSize {
                    break
                }
                enqueueMore()
            }
        }
        try handle.close()
        try? FileManager.default.removeItem(at: cachedURL)
        try FileManager.default.moveItem(at: partURL, to: cachedURL)
        succeeded = true
        return cachedURL
    }

    func resolveSession(conversationId: String) -> AgentSession {
        if let existing = sessions.first(where: { $0.id == conversationId })
            ?? archivedSessions.first(where: { $0.id == conversationId })
        {
            return existing
        }
        return AgentSession(
            id: conversationId,
            agent: .agv,
            title: conversationId,
            preview: "",
            cwd: "",
            status: .idle,
            model: nil,
            updatedAtMs: Int64(Date().timeIntervalSince1970 * 1000),
            messageCount: 0,
            controllable: runtimeInfo(for: .agv)?.controllable ?? false,
            controlHint: nil
        )
    }

    func resolveSubagentSession(agent: AgentKind, threadId: String, title: String, cwd: String) -> AgentSession {
        if let existing = sessions.first(where: { $0.id == threadId && $0.agent == agent })
            ?? archivedSessions.first(where: { $0.id == threadId && $0.agent == agent })
        {
            return existing
        }
        return AgentSession(
            id: threadId,
            agent: agent,
            title: title.isEmpty ? "Subagent \(String(threadId.prefix(8)))" : title,
            preview: "",
            cwd: cwd,
            status: .idle,
            model: nil,
            updatedAtMs: Int64(Date().timeIntervalSince1970 * 1000),
            messageCount: 0,
            controllable: false,
            controlHint: "Subagent thread (read-only view)"
        )
    }

    func effectiveEffort(for session: AgentSession) -> String? {
        selectedEffortOverrides[modelKey(for: session)]
    }

    func setEffortOverride(_ effort: String?, for session: AgentSession) {
        let key = modelKey(for: session)
        if let effort, !effort.isEmpty {
            selectedEffortOverrides[key] = effort
        } else {
            selectedEffortOverrides.removeValue(forKey: key)
        }
    }

    func effectivePermissionMode(for session: AgentSession) -> String? {
        selectedPermissionModeOverrides[modelKey(for: session)]
    }

    func setPermissionModeOverride(_ mode: String?, for session: AgentSession) {
        let key = modelKey(for: session)
        if let mode, !mode.isEmpty {
            selectedPermissionModeOverrides[key] = mode
        } else {
            selectedPermissionModeOverrides.removeValue(forKey: key)
        }
    }

    // MARK: - Runtime Models & Quota Helpers

    func runtimeInfo(for agent: AgentKind) -> AgentRuntimeInfo? {
        hostOverview?.agents.first(where: { $0.agent == agent })
    }

    func availableModels(for agent: AgentKind) -> [AgentModelOption] {
        runtimeInfo(for: agent)?.availableModels ?? []
    }

    func modelKey(for session: AgentSession) -> String {
        "\(session.agent.rawValue):\(session.id)"
    }

    func effectiveModel(for session: AgentSession) -> String? {
        if let override = selectedModelOverrides[modelKey(for: session)], !override.isEmpty {
            return override
        }
        if let sessModel = session.model, !sessModel.isEmpty {
            return sessModel
        }
        return runtimeInfo(for: session.agent)?.defaultModel
    }

    func setModelOverride(_ model: String?, for session: AgentSession) {
        let key = modelKey(for: session)
        if let model, !model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            selectedModelOverrides[key] = model
            if var active = activeSession, active.id == session.id, active.agent == session.agent {
                active.model = model
                activeSession = active
                updateSessionInList(active)
            }
        } else {
            selectedModelOverrides.removeValue(forKey: key)
        }
    }

    // MARK: - Conversation Control

    func openSession(_ session: AgentSession) async {
        await unsubscribeActive()

        let cacheKey = modelKey(for: session)
        activeSession = session
        entries = cachedEntriesBySession[cacheKey] ?? []
        pendingInteraction = nil
        liveFocus = session.liveFocus
        taskSteps = []
        queuedPrompts = []
        loadedEntryLimit = 150
        isLoadingEarlierEntries = false
        hasReachedHistoryStart = false
        streamingBuffer = ""
        conversationError = nil
        isLoadingConversation = entries.isEmpty

        do {
            let detail = try await client.getSession(
                agent: session.agent,
                sessionId: session.id,
                limit: loadedEntryLimit,
                subscribe: true
            )
            activeSession = detail.session
            entries = detail.entries
            let more = detail.hasMore ?? (detail.entries.count >= loadedEntryLimit)
            hasReachedHistoryStart = !more
            cachedEntriesBySession[cacheKey] = detail.entries
            applyQueuedPrompts(detail.queuedPrompts)
            pendingInteraction = detail.pendingInteraction
            liveFocus = detail.liveFocus
            taskSteps = detail.taskSteps
            if !detail.subscribed {
                try? await client.subscribe(agent: session.agent, sessionId: session.id)
            }
            activeSubscribedKey = (session.agent, session.id)
            isLoadingConversation = false
        } catch {
            isLoadingConversation = false
            conversationError = error.localizedDescription
        }
    }

    /// Expands the loaded transcript window backwards (150 -> 400 -> 1000 -> 2000) without losing scroll position.
    func loadEarlierEntries() async {
        guard let session = activeSession, !isLoadingEarlierEntries, !hasReachedHistoryStart else { return }
        let nextLimit: Int = {
            if loadedEntryLimit < 400 { return 400 }
            if loadedEntryLimit < 1000 { return 1000 }
            return 2000
        }()
        isLoadingEarlierEntries = true
        defer { isLoadingEarlierEntries = false }

        let oldCount = entries.count
        do {
            let detail = try await client.getSession(
                agent: session.agent,
                sessionId: session.id,
                limit: nextLimit
            )
            // Guard against switching sessions while the request was in flight.
            guard activeSession?.id == session.id, activeSession?.agent == session.agent else { return }
            loadedEntryLimit = nextLimit
            activeSession = detail.session
            entries = detail.entries
            cachedEntriesBySession[modelKey(for: session)] = detail.entries
            applyQueuedPrompts(detail.queuedPrompts)
            pendingInteraction = detail.pendingInteraction
            liveFocus = detail.liveFocus
            taskSteps = detail.taskSteps
            let more = detail.hasMore ?? (detail.entries.count >= nextLimit)
            if !more || detail.entries.count <= oldCount || nextLimit >= 2000 {
                hasReachedHistoryStart = true
            }
            Haptics.selection()
        } catch {
            conversationError = error.localizedDescription
        }
    }

    func closeActiveSession() async {
        await unsubscribeActive()
        activeSession = nil
        entries = []
        pendingInteraction = nil
        liveFocus = nil
        taskSteps = []
        queuedPrompts = []
        loadedEntryLimit = 150
        isLoadingEarlierEntries = false
        hasReachedHistoryStart = false
        streamingBuffer = ""
        conversationError = nil
    }

    private func unsubscribeActive() async {
        guard let (agent, sid) = activeSubscribedKey else { return }
        activeSubscribedKey = nil
        try? await client.unsubscribe(agent: agent, sessionId: sid)
    }

    /// Lightweight in-place refresh of the active conversation without tearing down subscription or flashing loaders.
    func refreshActiveSession() async {
        guard let session = activeSession else { return }
        do {
            let detail = try await client.getSession(
                agent: session.agent,
                sessionId: session.id,
                limit: loadedEntryLimit,
                subscribe: false
            )
            guard activeSession?.id == session.id, activeSession?.agent == session.agent else { return }
            activeSession = detail.session
            entries = detail.entries
            cachedEntriesBySession[modelKey(for: session)] = detail.entries
            applyQueuedPrompts(detail.queuedPrompts)
            pendingInteraction = detail.pendingInteraction
            liveFocus = detail.liveFocus
            taskSteps = detail.taskSteps
            conversationError = nil
            updateSessionInList(detail.session)
            Haptics.selection()
        } catch {
            conversationError = error.localizedDescription
        }
    }

    func sendPrompt(
        _ prompt: String,
        model: String? = nil,
        queueIfBusy: Bool = true,
        attachments: [PendingAttachment] = []
    ) async {
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (!trimmed.isEmpty || !attachments.isEmpty), var session = activeSession else { return }
        conversationError = nil
        let isWaitingDesktop = session.status == .waitingInput && pendingInteraction?.requiresDesktop == true
        let originalStatus = session.status
        if !isWaitingDesktop {
            pendingInteraction = nil
        }

        let payloads = attachments.map { $0.toPayload() }
        let displayText: String = {
            guard !attachments.isEmpty else { return trimmed }
            let badges = attachments.map { "📎 `\($0.filename)` (\($0.sizeLabel))" }.joined(separator: "  ")
            return trimmed.isEmpty ? badges : "\(trimmed)\n\n\(badges)"
        }()

        let chosenModel = model ?? selectedModelOverrides[modelKey(for: session)]
        let chosenEffort = selectedEffortOverrides[modelKey(for: session)]
        let chosenMode = selectedPermissionModeOverrides[modelKey(for: session)]
        let willLikelyQueue = (queueIfBusy && session.status == .running)
            || (session.agent == .agv && isWaitingDesktop)
        let optimisticId = "local-optimistic-\(UUID().uuidString)"
        let optimisticQueueId = "local-queued-\(UUID().uuidString)"
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)

        if !willLikelyQueue {
            entries.append(
                TranscriptEntry(
                    id: optimisticId,
                    kind: .user,
                    text: displayText,
                    toolName: nil,
                    toolArgs: nil,
                    toolOutput: nil,
                    status: "sending",
                    timestampMs: nowMs,
                    model: chosenModel
                )
            )
            session.status = .running
            activeSession = session
            updateSessionInList(session)
        } else {
            // Immediately render an inline queued chat bubble so follow-up messages
            // feel instantaneous in the conversation timeline with zero send lag.
            queuedPrompts.append(
                QueuedPrompt(
                    id: optimisticQueueId,
                    prompt: displayText,
                    model: chosenModel,
                    createdAtMs: nowMs,
                    attachments: payloads,
                    source: session.agent.rawValue,
                    removable: false,
                    canSendNow: false
                )
            )
            session.queuedCount = queuedPrompts.count
            activeSession = session
            updateSessionInList(session)
        }

        do {
            let res = try await client.sendMessage(
                agent: session.agent,
                sessionId: session.id,
                prompt: trimmed,
                cwd: session.cwd,
                model: chosenModel,
                effort: chosenEffort,
                permissionMode: chosenMode,
                queueIfBusy: queueIfBusy,
                attachments: payloads
            )
            if res.queued {
                entries.removeAll { $0.id == optimisticId }
                queuedPrompts.removeAll { $0.id == optimisticQueueId }
                if let qid = res.queueId, !queuedPrompts.contains(where: { $0.id == qid }) {
                    queuedPrompts.append(
                        QueuedPrompt(
                            id: qid,
                            prompt: displayText,
                            model: chosenModel,
                            createdAtMs: nowMs,
                            attachments: payloads,
                            source: session.agent.rawValue,
                            removable: session.agent == .codex,
                            canSendNow: false
                        )
                    )
                }
                if var latest = activeSession, latest.id == session.id, latest.agent == session.agent {
                    if originalStatus == .waitingInput {
                        latest.status = .waitingInput
                    }
                    activeSession = latest
                    updateSessionInList(latest)
                }
                applyQueuedPrompts(queuedPrompts)
                Haptics.impact(.light)
            } else {
                queuedPrompts.removeAll { $0.id == optimisticQueueId }
                if let idx = entries.firstIndex(where: { $0.id == optimisticId }) {
                    let old = entries[idx]
                    entries[idx] = TranscriptEntry(
                        id: old.id,
                        kind: old.kind,
                        text: old.text,
                        toolName: old.toolName,
                        toolArgs: old.toolArgs,
                        toolOutput: old.toolOutput,
                        status: "sent",
                        timestampMs: old.timestampMs,
                        model: old.model
                    )
                } else if willLikelyQueue {
                    let normDisplay = Self.normalizePromptForMatch(displayText)
                    let alreadyLanded = entries.suffix(4).contains { e in
                        e.kind == .user && Self.normalizePromptForMatch(e.text) == normDisplay
                    }
                    if !alreadyLanded {
                        entries.append(
                            TranscriptEntry(
                                id: optimisticId,
                                kind: .user,
                                text: displayText,
                                toolName: nil,
                                toolArgs: nil,
                                toolOutput: nil,
                                status: "sent",
                                timestampMs: nowMs,
                                model: chosenModel
                            )
                        )
                    }
                }
                if var latest = activeSession, latest.id == session.id, latest.agent == session.agent {
                    latest.status = .running
                    activeSession = latest
                    updateSessionInList(latest)
                }
                applyQueuedPrompts(queuedPrompts)
            }
        } catch {
            entries.removeAll { $0.id == optimisticId }
            queuedPrompts.removeAll { $0.id == optimisticQueueId }
            if var latest = activeSession, latest.id == session.id, latest.agent == session.agent {
                latest.queuedCount = queuedPrompts.count
                if !willLikelyQueue {
                    latest.status = .error
                }
                activeSession = latest
                updateSessionInList(latest)
            }
            conversationError = error.localizedDescription
        }
    }

    func removeQueuedPrompt(_ item: QueuedPrompt) async {
        guard var session = activeSession else { return }
        queuedPrompts.removeAll { $0.id == item.id }
        session.queuedCount = queuedPrompts.count
        activeSession = session
        updateSessionInList(session)
        do {
            let updated = try await client.removeQueuedPrompt(
                agent: session.agent,
                sessionId: session.id,
                queueId: item.id
            )
            queuedPrompts = updated
            session.queuedCount = updated.count
            activeSession = session
            updateSessionInList(session)
        } catch {
            conversationError = error.localizedDescription
        }
    }

    func clearQueuedPrompts() async {
        guard var session = activeSession else { return }
        queuedPrompts = []
        session.queuedCount = 0
        activeSession = session
        updateSessionInList(session)
        do {
            try await client.clearQueue(agent: session.agent, sessionId: session.id)
        } catch {
            conversationError = error.localizedDescription
        }
    }

    func sendQueuedPromptNow(_ item: QueuedPrompt) async {
        guard var session = activeSession else { return }
        queuedPrompts.removeAll { $0.id == item.id }
        session.queuedCount = queuedPrompts.count
        activeSession = session
        updateSessionInList(session)
        do {
            _ = try await client.sendQueuedNow(
                agent: session.agent,
                sessionId: session.id,
                queueId: item.id
            )
            Haptics.impact(.medium)
        } catch {
            conversationError = error.localizedDescription
        }
    }

    func createNewSession(
        agent: AgentKind,
        cwd: String,
        prompt: String,
        model: String? = nil,
        attachments: [PendingAttachment] = []
    ) async throws -> AgentSession {
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let payloads = attachments.map { $0.toPayload() }
        let displayText: String = {
            guard !attachments.isEmpty else { return trimmed }
            let badges = attachments.map { "📎 `\($0.filename)` (\($0.sizeLabel))" }.joined(separator: "  ")
            return trimmed.isEmpty ? badges : "\(trimmed)\n\n\(badges)"
        }()
        let res = try await client.createSession(
            agent: agent,
            cwd: cwd,
            prompt: trimmed,
            model: model,
            attachments: payloads
        )
        let titleBase = trimmed.isEmpty ? (attachments.first?.filename ?? "File Task") : trimmed
        let placeholder = AgentSession(
            id: res.sessionId,
            agent: agent,
            title: String(titleBase.prefix(64)),
            preview: displayText,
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
        queuedPrompts = []
        if let model, !model.isEmpty {
            selectedModelOverrides[modelKey(for: placeholder)] = model
        }
        entries = [
            TranscriptEntry(
                id: "local-optimistic-\(res.runId)",
                kind: .user,
                text: displayText,
                toolName: nil,
                toolArgs: nil,
                toolOutput: nil,
                status: "sent",
                timestampMs: placeholder.updatedAtMs,
                model: model
            )
        ]
        streamingBuffer = ""
        conversationError = nil
        activeSubscribedKey = (agent, res.sessionId)
        return placeholder
    }

    func cancelActiveRun() async {
        guard let session = activeSession else { return }
        await cancelRun(for: session)
    }

    func cancelRun(for target: AgentSession) async {
        var session = target
        do {
            try await client.cancelRun(agent: session.agent, sessionId: session.id)
            session.status = .idle
            if activeSession?.id == session.id && activeSession?.agent == session.agent {
                activeSession = session
                pendingInteraction = nil
                streamingBuffer = ""
                conversationError = nil
            }
            updateSessionInList(session)
            Haptics.notify(.success)
        } catch {
            Haptics.notify(.error)
            if activeSession?.id == session.id && activeSession?.agent == session.agent {
                conversationError = error.localizedDescription
            }
        }
    }

    // MARK: - Live Streaming Events

    private func handleStreamEvent(_ event: SessionStreamEvent) {
        if event.eventType == "session.bound" {
            let pendingId = event.runId.map { "pending-\($0)" }
            if let current = activeSession,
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
            if let pendingId,
               let idx = sessions.firstIndex(where: { $0.id == pendingId && $0.agent == event.agent })
            {
                let existing = sessions[idx]
                sessions[idx] = AgentSession(
                    id: event.sessionId,
                    agent: existing.agent,
                    title: existing.title,
                    preview: existing.preview,
                    cwd: existing.cwd,
                    status: event.status ?? existing.status,
                    model: existing.model,
                    updatedAtMs: Int64(Date().timeIntervalSince1970 * 1000),
                    messageCount: existing.messageCount,
                    controllable: existing.controllable,
                    controlHint: existing.controlHint
                )
                return
            }
        }

        if let status = event.status {
            if var sess = sessions.first(where: { $0.id == event.sessionId && $0.agent == event.agent }) {
                sess.status = status
                if let ctx = event.contextUsage {
                    sess.contextUsage = ctx
                }
                if let qp = event.queuedPrompts {
                    sess.queuedCount = qp.count
                }
                sess.updatedAtMs = Int64(Date().timeIntervalSince1970 * 1000)
                updateSessionInList(sess)
            } else if var archived = archivedSessions.first(where: { $0.id == event.sessionId && $0.agent == event.agent }) {
                archived.status = status
                if let qp = event.queuedPrompts {
                    archived.queuedCount = qp.count
                }
                updateSessionInList(archived)
            }
        }

        guard var current = activeSession,
              current.agent == event.agent,
              current.id == event.sessionId
        else {
            return
        }

        if let ctx = event.contextUsage {
            current.contextUsage = ctx
            activeSession = current
            updateSessionInList(current)
        }

        if event.eventType == "interaction.updated" {
            pendingInteraction = event.pendingInteraction
            if let st = event.status {
                current.status = st
                activeSession = current
                updateSessionInList(current)
            }
            return
        }

        if event.eventType == "progress.updated" {
            liveFocus = event.liveFocus
            if let steps = event.taskSteps {
                taskSteps = steps
            }
            current.liveFocus = event.liveFocus
            if let st = event.status {
                current.status = st
            }
            activeSession = current
            updateSessionInList(current)
            return
        }

        if event.eventType == "queue.updated", let qp = event.queuedPrompts {
            let incomingNorms = Set(qp.map { Self.normalizePromptForMatch($0.prompt) })
            let inFlightLocal = queuedPrompts.filter {
                $0.id.hasPrefix("local-queued-") && !incomingNorms.contains(Self.normalizePromptForMatch($0.prompt))
            }
            if let st = event.status {
                current.status = st
                activeSession = current
            }
            applyQueuedPrompts(qp + inFlightLocal)
            return
        }

        if let status = event.status {
            let prevStatus = current.status
            current.status = status
            activeSession = current
            if status == .waitingInput && pendingInteraction == nil && prevStatus != .waitingInput {
                let targetAgent = current.agent
                let targetId = current.id
                let limit = loadedEntryLimit
                Task { @MainActor [weak self] in
                    guard let self,
                          let detail = try? await self.client.getSession(agent: targetAgent, sessionId: targetId, limit: limit),
                          self.activeSession?.id == targetId,
                          self.activeSession?.agent == targetAgent
                    else { return }
                    self.activeSession = detail.session
                    self.pendingInteraction = detail.pendingInteraction
                    self.updateSessionInList(detail.session)
                }
            } else if status != .waitingInput && pendingInteraction?.requiresDesktop == true {
                pendingInteraction = nil
            }
        }

        if let delta = event.deltaText, !delta.isEmpty {
            streamingBuffer += delta
        }

        if let entry = event.entry {
            if let inter = entry.interaction {
                pendingInteraction = inter
            } else if entry.kind == .user {
                pendingInteraction = nil
            }
            if entry.kind == .assistant {
                if !streamingBuffer.isEmpty {
                    streamingBuffer = ""
                }
                conversationError = nil
            }
            let incomingTrim = entry.text.trimmingCharacters(in: .whitespacesAndNewlines)
            // Replace matching optimistic or just-echoed user bubble instead of duplicating it.
            if entry.kind == .user,
               let dupIdx = entries.lastIndex(where: { existing in
                   guard existing.kind == .user else { return false }
                   let sameText = existing.text.trimmingCharacters(in: .whitespacesAndNewlines) == incomingTrim
                   guard sameText else { return false }
                   if existing.id.hasPrefix("local-optimistic-") {
                       return true
                   }
                   // Deduplicate `dispatch_send_now` synthetic UUID user bubble vs adapter transcript step.
                   if let t1 = existing.timestampMs, let t2 = entry.timestampMs {
                       return abs(t2 - t1) < 45_000
                   }
                   return false
               })
            {
                entries[dupIdx] = entry
            } else if let existingIdx = entries.firstIndex(where: { $0.id == entry.id }) {
                entries[existingIdx] = entry
            } else {
                entries.append(entry)
            }
            cachedEntriesBySession[modelKey(for: current)] = entries
            current.preview = String(entry.text.prefix(120))
            current.updatedAtMs = Int64(Date().timeIntervalSince1970 * 1000)
            activeSession = current
            updateSessionInList(current)
            if entry.kind == .user {
                applyQueuedPrompts(queuedPrompts)
            }
        }

        if event.eventType == "completed" {
            Haptics.notify(.success)
            conversationError = nil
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
            if pendingInteraction?.requiresDesktop == true {
                pendingInteraction = nil
            }
            activeSession = current
            updateSessionInList(current)
            applyQueuedPrompts(queuedPrompts)
        }

        if event.eventType == "error", let err = event.error {
            Haptics.notify(.error)
            conversationError = err
            current.status = .error
            activeSession = current
            updateSessionInList(current)
        }
    }

    private static func normalizePromptForMatch(_ text: String) -> String {
        var s = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let range = s.range(of: "\n\n[Attached files saved on host:") {
            s = String(s[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let range = s.range(of: "\n\n📎 ") {
            s = String(s[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return s.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// Reconciles server/local queue items against already-delivered user turns in `entries`
    /// so an already-sent message never lingers as a ghost queued bubble (even against older host agents).
    private static func reconcileQueuedPrompts(
        _ candidates: [QueuedPrompt],
        against entries: [TranscriptEntry]
    ) -> [QueuedPrompt] {
        guard !candidates.isEmpty else { return [] }
        let deliveredUsers: [(norm: String, ts: Int64?)] = entries
            .reversed()
            .filter { $0.kind == .user }
            .prefix(8)
            .compactMap { entry in
                let norm = normalizePromptForMatch(entry.text)
                return norm.isEmpty ? nil : (norm, entry.timestampMs)
            }

        var seenIds = Set<String>()
        var out: [QueuedPrompt] = []
        for item in candidates {
            guard seenIds.insert(item.id).inserted else { continue }
            let norm = normalizePromptForMatch(item.prompt)
            if !norm.isEmpty {
                let toleranceMs: Int64 = item.id.hasPrefix("local-queued-") ? 2_000 : 5_000
                let alreadyDelivered = deliveredUsers.contains { user in
                    guard user.norm == norm else { return false }
                    if let uts = user.ts {
                        return uts >= item.createdAtMs - toleranceMs
                    }
                    return !item.id.hasPrefix("local-queued-")
                }
                if alreadyDelivered { continue }
            }
            out.append(item)
        }
        return out
    }

    private func applyQueuedPrompts(_ candidates: [QueuedPrompt]) {
        let reconciled = Self.reconcileQueuedPrompts(candidates, against: entries)
        if queuedPrompts != reconciled {
            queuedPrompts = reconciled
        }
        if var current = activeSession, current.queuedCount != reconciled.count {
            current.queuedCount = reconciled.count
            activeSession = current
            updateSessionInList(current)
        }
    }

    private func updateSessionInList(_ updated: AgentSession) {
        if let idx = sessions.firstIndex(where: { $0.id == updated.id && $0.agent == updated.agent }) {
            sessions[idx] = updated
        }
        if let idx = archivedSessions.firstIndex(where: { $0.id == updated.id && $0.agent == updated.agent }) {
            archivedSessions[idx] = updated
        }
    }
}
