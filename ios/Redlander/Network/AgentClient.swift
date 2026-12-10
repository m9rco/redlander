import CryptoKit
import Foundation

enum ActiveRoute: Equatable, Sendable {
    case lan(String)
    case center(String)

    var label: String {
        switch self {
        case .lan: return "LAN"
        case .center: return "Center"
        }
    }

    var isLAN: Bool {
        if case .lan = self { return true }
        return false
    }

    var detail: String {
        switch self {
        case let .lan(url): return url
        case let .center(host): return host
        }
    }
}

enum AgentClientError: LocalizedError {
    case notConnected
    case invalidURL
    case rpcError(String)
    case pairingFailed(String)

    var errorDescription: String? {
        switch self {
        case .notConnected: return "Not connected to host."
        case .invalidURL: return "Invalid host connection URL."
        case let .rpcError(msg): return msg
        case let .pairingFailed(msg): return msg
        }
    }
}

/// Manages pairing approval and live E2E encrypted JSON-RPC communication with a Redlander host.
actor AgentClient {
    private var stream: WebSocketByteStream?
    private var cipher: E2ECipherState?
    private var receiveTask: Task<Void, Never>?
    private var writeTask: Task<Void, Never>?
    private var writeContinuation: AsyncStream<(String, Data)>.Continuation?
    private var pending: [String: CheckedContinuation<Data, Error>] = [:]
    private var pendingTimeouts: [String: Task<Void, Never>] = [:]
    private var nextId: Int = 1

    private var eventHandler: (@Sendable (SessionStreamEvent) -> Void)?
    private var disconnectHandler: (@Sendable (String?) -> Void)?

    func setHandlers(
        onEvent: @escaping @Sendable (SessionStreamEvent) -> Void,
        onDisconnect: @escaping @Sendable (String?) -> Void
    ) {
        self.eventHandler = onEvent
        self.disconnectHandler = onDisconnect
    }

    /// Approves a pairing invite on either a public redlander-center (`/redlander/pair`) or LAN host (`/redlander/lan-pair`).
    static func approvePairing(invite: PairingInvite) async throws -> HostProfile {
        guard let url = invite.approveURL else {
            throw AgentClientError.invalidURL
        }
        let phoneKey = IdentityKeychain.shared.publicKeyLine
        guard !phoneKey.isEmpty else {
            throw AgentClientError.pairingFailed("Unable to load device Ed25519 identity key.")
        }

        let ws = WebSocketByteStream(url: url)
        defer { ws.close() }

        let req = PairingApproveRequest(code: invite.code, pin: invite.pin, phone_key: phoneKey)
        let reqData = try JSONEncoder().encode(req)
        try await ws.writeLengthPrefixed(reqData)

        let replyData = try await ws.readLengthPrefixed(maxLength: 8192)
        let reply = try JSONDecoder().decode(PairingReply.self, from: replyData)
        if let err = reply.error, !err.isEmpty {
            throw AgentClientError.pairingFailed(err)
        }
        guard reply.approved == true else {
            throw AgentClientError.pairingFailed("Center did not approve pairing.")
        }

        let mode: HostConnectionMode
        switch invite.kind {
        case let .center(host, port, insecureWS):
            guard let hostId = reply.id, !hostId.isEmpty else {
                throw AgentClientError.pairingFailed("Center returned empty host id.")
            }
            mode = .center(host: host, port: port, hostId: hostId, insecureWS: insecureWS)
        case let .lan(wsBaseURL):
            mode = .lan(wsBaseURL: wsBaseURL)
        }

        return HostProfile(
            name: invite.name,
            user: invite.user,
            pin: invite.pin,
            mode: mode,
            lastConnectedAt: Date()
        )
    }

    /// Connects using Happy Eyeballs (RFC 8305):
    /// 1. Starts direct LAN E2E immediately (wins in ~3-15ms on same Wi-Fi with zero relay traffic).
    /// 2. If LAN hasn't won within 180ms (e.g., on 5G/outside), starts the public center WSS handshake
    ///    in parallel and uses whichever completes first, cutting off-LAN reconnect wait by ~600ms!
    func connect(to host: HostProfile, preferLAN: Bool = true) async throws -> ActiveRoute {
        disconnect(notify: false)

        let identity = try IdentityKeychain.shared.signingKey()
        guard let primaryURL = host.mode.directSocketURL else {
            throw AgentClientError.invalidURL
        }

        if preferLAN, case let .center(centerHost, _, _, _) = host.mode, !host.cachedLanURLs.isEmpty {
            let lanCandidates: [(String, URL)] = host.cachedLanURLs.compactMap { base in
                let clean = base.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                guard let u = URL(string: "\(clean)/redlander/direct") else { return nil }
                return (clean, u)
            }

            if !lanCandidates.isEmpty {
                let winner = try await raceLANAndCenter(
                    lanCandidates: lanCandidates,
                    centerHost: centerHost,
                    centerURL: primaryURL,
                    identity: identity,
                    expectedPin: host.pin
                )
                self.stream = winner.stream
                self.cipher = winner.cipher
                startIO(stream: winner.stream, cipher: winner.cipher)
                return winner.route
            }
        }

        // Direct single-endpoint connect (explicit LAN host or center host off-Wi-Fi / without cached LAN endpoints).
        let (ws, state) = try await performHandshakeWithTimeout(
            url: primaryURL,
            identity: identity,
            expectedPin: host.pin,
            timeoutSeconds: 12.0
        )
        self.stream = ws
        self.cipher = state
        startIO(stream: ws, cipher: state)

        switch host.mode {
        case let .center(centerHost, _, _, _):
            return .center(centerHost)
        case let .lan(wsBaseURL):
            return .lan(wsBaseURL)
        }
    }

    private struct RaceWinner {
        let stream: WebSocketByteStream
        let cipher: E2ECipherState
        let route: ActiveRoute
    }

    private func raceLANAndCenter(
        lanCandidates: [(String, URL)],
        centerHost: String,
        centerURL: URL,
        identity: Curve25519.Signing.PrivateKey,
        expectedPin: String
    ) async throws -> RaceWinner {
        try await withThrowingTaskGroup(of: RaceWinner.self) { group in
            // Task A: Immediate LAN E2E probe(s)
            for (clean, lanURL) in lanCandidates {
                group.addTask {
                    let (ws, state) = try await self.performHandshakeWithTimeout(
                        url: lanURL,
                        identity: identity,
                        expectedPin: expectedPin,
                        timeoutSeconds: 0.9
                    )
                    return RaceWinner(stream: ws, cipher: state, route: .lan(clean))
                }
            }

            // Task B: Staggered 180ms Center WSS fallback (only opens socket if LAN hasn't already won!)
            group.addTask {
                try await Task.sleep(nanoseconds: 180_000_000)
                try Task.checkCancellation()
                let (ws, state) = try await self.performHandshakeWithTimeout(
                    url: centerURL,
                    identity: identity,
                    expectedPin: expectedPin,
                    timeoutSeconds: 12.0
                )
                return RaceWinner(stream: ws, cipher: state, route: .center(centerHost))
            }

            var lastError: Error?
            while true {
                do {
                    guard let winner = try await group.next() else {
                        throw lastError ?? AgentClientError.notConnected
                    }
                    group.cancelAll()
                    return winner
                } catch {
                    lastError = error
                }
            }
        }
    }

    private func performHandshakeWithTimeout(
        url: URL,
        identity: Curve25519.Signing.PrivateKey,
        expectedPin: String,
        timeoutSeconds: TimeInterval
    ) async throws -> (WebSocketByteStream, E2ECipherState) {
        let ephemeral = Curve25519.KeyAgreement.PrivateKey()
        let ws = WebSocketByteStream(url: url, timeoutInterval: max(2.0, timeoutSeconds))

        let timeoutTask = Task {
            try await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
            ws.close()
        }
        defer { timeoutTask.cancel() }

        return try await withTaskCancellationHandler {
            do {
                let clientHello = try RedlanderCrypto.buildClientHello(
                    clientIdentity: identity,
                    clientEphemeral: ephemeral
                )
                try await ws.writeLengthPrefixed(clientHello)

                let serverHello = try await ws.readLengthPrefixed(maxLength: RedlanderCrypto.helloLength)
                let state = try RedlanderCrypto.completeClientHandshake(
                    serverHello: serverHello,
                    clientIdentity: identity,
                    clientEphemeral: ephemeral,
                    expectedHostPin: expectedPin
                )
                return (ws, state)
            } catch {
                ws.close()
                throw error
            }
        } onCancel: {
            ws.close()
        }
    }

    func disconnect(notify: Bool = false) {
        receiveTask?.cancel()
        receiveTask = nil
        writeContinuation?.finish()
        writeContinuation = nil
        writeTask?.cancel()
        writeTask = nil
        stream?.close()
        stream = nil
        cipher = nil
        for (_, t) in pendingTimeouts { t.cancel() }
        pendingTimeouts.removeAll()
        let waiters = pending
        pending.removeAll()
        for (_, cont) in waiters {
            cont.resume(throwing: AgentClientError.notConnected)
        }
        if notify {
            disconnectHandler?(nil)
        }
    }

    private func startIO(stream: WebSocketByteStream, cipher: E2ECipherState) {
        let (outStream, outCont) = AsyncStream<(String, Data)>.makeStream()
        writeContinuation = outCont

        // Strictly serialize WebSocket writes in FIFO sendSeq order so concurrent pipelined RPCs
        // can never reorder ChaCha20-Poly1305 nonces over high-latency cellular/WAN links!
        writeTask = Task { [weak self] in
            for await (id, ciphertext) in outStream {
                if Task.isCancelled { break }
                do {
                    try await stream.writeLengthPrefixed(ciphertext)
                } catch {
                    await self?.failPending(id: id, error: error)
                    await self?.handleStreamFailure(error)
                    break
                }
            }
        }

        receiveTask = Task { [weak self] in
            do {
                while !Task.isCancelled {
                    let ciphertext = try await stream.readLengthPrefixed(
                        maxLength: RedlanderCrypto.maxCiphertextFrame
                    )
                    let plaintext = try cipher.open(ciphertext)
                    await self?.handleIncoming(plaintext)
                }
            } catch {
                if !Task.isCancelled {
                    await self?.handleStreamFailure(error)
                }
            }
        }
    }

    private func handleIncoming(_ data: Data) {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let kind = obj["kind"] as? String
        else {
            return
        }

        if kind == "response", let id = obj["id"] as? String {
            pendingTimeouts.removeValue(forKey: id)?.cancel()
            guard let cont = pending.removeValue(forKey: id) else { return }
            let ok = obj["ok"] as? Bool ?? false
            if ok {
                if let resultObj = obj["result"],
                   let resultData = try? JSONSerialization.data(withJSONObject: resultObj)
                {
                    cont.resume(returning: resultData)
                } else {
                    cont.resume(returning: Data("{}".utf8))
                }
            } else {
                let msg = obj["error"] as? String ?? "Unknown RPC error"
                cont.resume(throwing: AgentClientError.rpcError(msg))
            }
            return
        }

        if kind == "event",
           let eventName = obj["event"] as? String,
           eventName == "session.event",
           let payloadObj = obj["payload"],
           let payloadData = try? JSONSerialization.data(withJSONObject: payloadObj),
           let streamEvent = try? JSONDecoder().decode(SessionStreamEvent.self, from: payloadData)
        {
            eventHandler?(streamEvent)
        }
    }

    private func handleStreamFailure(_ error: Error) {
        receiveTask?.cancel()
        receiveTask = nil
        writeContinuation?.finish()
        writeContinuation = nil
        writeTask?.cancel()
        writeTask = nil
        stream?.close()
        stream = nil
        cipher = nil
        for (_, t) in pendingTimeouts { t.cancel() }
        pendingTimeouts.removeAll()
        let waiters = pending
        pending.removeAll()
        for (_, cont) in waiters {
            cont.resume(throwing: error)
        }
        disconnectHandler?(error.localizedDescription)
    }

    func callRaw(
        method: String,
        params: [String: Any] = [:],
        timeoutSeconds: TimeInterval = 20.0
    ) async throws -> Data {
        guard stream != nil, let cipher, let writeCont = writeContinuation else {
            throw AgentClientError.notConnected
        }
        let id = "ios-\(nextId)"
        nextId += 1

        let envelope: [String: Any] = [
            "kind": "request",
            "id": id,
            "method": method,
            "params": params,
        ]
        let plaintext = try JSONSerialization.data(withJSONObject: envelope)
        let ciphertext = try cipher.seal(plaintext)

        return try await withCheckedThrowingContinuation { continuation in
            pending[id] = continuation
            pendingTimeouts[id] = Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(max(1.0, timeoutSeconds) * 1_000_000_000))
                guard !Task.isCancelled else { return }
                await self?.failPending(id: id, error: TransportStreamError.timedOut)
            }
            writeCont.yield((id, ciphertext))
        }
    }

    private func failPending(id: String, error: Error) {
        pendingTimeouts.removeValue(forKey: id)?.cancel()
        if let cont = pending.removeValue(forKey: id) {
            cont.resume(throwing: error)
        }
    }

    // MARK: - Typed RPC Helpers

    func pingLatencyMs(timeoutSeconds: TimeInterval = 4.0) async throws -> Int {
        let start = Date()
        let data = try await callRaw(
            method: "ping",
            params: ["caps": ["deflate"]],
            timeoutSeconds: timeoutSeconds
        )
        if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let caps = obj["caps"] as? [String],
           caps.contains("deflate")
        {
            cipher?.compressionEnabled = true
        }
        return max(1, Int(Date().timeIntervalSince(start) * 1000))
    }

    func hostInfo(refresh: Bool = false) async throws -> HostOverview {
        var params: [String: Any] = ["caps": ["deflate"]]
        if refresh {
            params["refresh"] = true
        }
        let data = try await callRaw(method: "host.info", params: params)
        return try JSONDecoder().decode(HostOverview.self, from: data)
    }

    func listWorkspaces() async throws -> [String] {
        let data = try await callRaw(method: "workspaces.list")
        struct Resp: Decodable { let workspaces: [String] }
        return try JSONDecoder().decode(Resp.self, from: data).workspaces
    }

    func listSessions(
        agent: AgentKind? = nil,
        limit: Int = 80,
        includeArchived: Bool = false,
        maxAgeDays: Int = 30
    ) async throws -> [AgentSession] {
        var params: [String: Any] = [
            "limit": limit,
            "include_archived": includeArchived,
            "max_age_days": maxAgeDays,
        ]
        if let agent {
            params["agent"] = agent.rawValue
        }
        let data = try await callRaw(method: "sessions.list", params: params)
        struct Resp: Decodable { let sessions: [AgentSession] }
        return try JSONDecoder().decode(Resp.self, from: data).sessions
    }

    func setSessionArchived(agent: AgentKind, sessionId: String, archived: Bool) async throws -> Bool {
        let data = try await callRaw(
            method: "session.set_archived",
            params: [
                "agent": agent.rawValue,
                "session_id": sessionId,
                "archived": archived,
            ]
        )
        struct Resp: Decodable { let archived: Bool }
        return try JSONDecoder().decode(Resp.self, from: data).archived
    }

    func readFile(
        path: String,
        startLine: Int? = nil,
        endLine: Int? = nil,
        maxBytes: Int = 512 * 1024,
        thumbnailMaxPx: Int? = nil
    ) async throws -> FileReadResult {
        var params: [String: Any] = [
            "path": path,
            "max_bytes": maxBytes,
        ]
        if let startLine { params["start_line"] = startLine }
        if let endLine { params["end_line"] = endLine }
        if let thumbnailMaxPx { params["thumbnail_max_px"] = thumbnailMaxPx }
        let data = try await callRaw(method: "file.read", params: params, timeoutSeconds: 30.0)
        return try JSONDecoder().decode(FileReadResult.self, from: data)
    }

    func readFileChunk(
        path: String,
        offset: UInt64,
        length: Int = 2 * 1024 * 1024
    ) async throws -> FileChunkResult {
        let data = try await callRaw(
            method: "file.read_chunk",
            params: [
                "path": path,
                "offset": offset,
                "length": length,
            ],
            timeoutSeconds: 35.0
        )
        return try JSONDecoder().decode(FileChunkResult.self, from: data)
    }

    func gitStatus(cwd: String) async throws -> GitStatusResult {
        let data = try await callRaw(
            method: "git.status",
            params: ["cwd": cwd],
            timeoutSeconds: 15.0
        )
        return try JSONDecoder().decode(GitStatusResult.self, from: data)
    }

    func gitDiff(
        cwd: String,
        path: String? = nil,
        staged: Bool = false,
        commit: String? = nil
    ) async throws -> GitDiffResult {
        var params: [String: Any] = [
            "cwd": cwd,
            "staged": staged,
        ]
        if let path, !path.isEmpty { params["path"] = path }
        if let commit, !commit.isEmpty { params["commit"] = commit }
        let data = try await callRaw(
            method: "git.diff",
            params: params,
            timeoutSeconds: 20.0
        )
        return try JSONDecoder().decode(GitDiffResult.self, from: data)
    }

    func getSession(agent: AgentKind, sessionId: String, limit: Int = 150) async throws -> SessionDetail {
        let data = try await callRaw(
            method: "session.get",
            params: [
                "agent": agent.rawValue,
                "session_id": sessionId,
                "limit": limit,
            ]
        )
        return try JSONDecoder().decode(SessionDetail.self, from: data)
    }

    func subscribe(agent: AgentKind, sessionId: String) async throws {
        _ = try await callRaw(
            method: "session.subscribe",
            params: ["agent": agent.rawValue, "session_id": sessionId]
        )
    }

    func unsubscribe(agent: AgentKind, sessionId: String) async throws {
        _ = try await callRaw(
            method: "session.unsubscribe",
            params: ["agent": agent.rawValue, "session_id": sessionId]
        )
    }

    func createSession(
        agent: AgentKind,
        cwd: String,
        prompt: String,
        model: String? = nil,
        attachments: [AttachmentPayload] = []
    ) async throws -> SessionRunResult {
        var params: [String: Any] = [
            "agent": agent.rawValue,
            "cwd": cwd,
            "prompt": prompt,
        ]
        if let model, !model.isEmpty {
            params["model"] = model
        }
        if !attachments.isEmpty {
            params["attachments"] = attachments.map(\.dictionary)
        }
        let data = try await callRaw(method: "session.create", params: params)
        return try JSONDecoder().decode(SessionRunResult.self, from: data)
    }

    func sendMessage(
        agent: AgentKind,
        sessionId: String,
        prompt: String,
        cwd: String? = nil,
        model: String? = nil,
        queueIfBusy: Bool = false,
        attachments: [AttachmentPayload] = []
    ) async throws -> SessionRunResult {
        var params: [String: Any] = [
            "agent": agent.rawValue,
            "session_id": sessionId,
            "prompt": prompt,
            "queue_if_busy": queueIfBusy,
        ]
        if let cwd, !cwd.isEmpty { params["cwd"] = cwd }
        if let model, !model.isEmpty { params["model"] = model }
        if !attachments.isEmpty {
            params["attachments"] = attachments.map(\.dictionary)
        }
        let data = try await callRaw(method: "session.send", params: params)
        return try JSONDecoder().decode(SessionRunResult.self, from: data)
    }

    func removeQueuedPrompt(agent: AgentKind, sessionId: String, queueId: String) async throws -> [QueuedPrompt] {
        let data = try await callRaw(
            method: "session.queue.remove",
            params: [
                "agent": agent.rawValue,
                "session_id": sessionId,
                "queue_id": queueId,
            ]
        )
        struct Resp: Decodable { let queued_prompts: [QueuedPrompt] }
        return try JSONDecoder().decode(Resp.self, from: data).queued_prompts
    }

    func clearQueue(agent: AgentKind, sessionId: String) async throws {
        _ = try await callRaw(
            method: "session.queue.clear",
            params: ["agent": agent.rawValue, "session_id": sessionId]
        )
    }

    func sendQueuedNow(agent: AgentKind, sessionId: String, queueId: String) async throws -> SessionRunResult {
        let data = try await callRaw(
            method: "session.queue.send_now",
            params: [
                "agent": agent.rawValue,
                "session_id": sessionId,
                "queue_id": queueId,
            ]
        )
        return try JSONDecoder().decode(SessionRunResult.self, from: data)
    }

    func cancelRun(agent: AgentKind, sessionId: String) async throws {
        _ = try await callRaw(
            method: "session.cancel",
            params: ["agent": agent.rawValue, "session_id": sessionId]
        )
    }
}
