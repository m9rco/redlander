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
    private var currentRoute: ActiveRoute?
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
    /// 1. On Wi-Fi with cached LAN endpoints, probes direct LAN E2E first (0ms delay, 0.9s timeout).
    /// 2. Races public Center WSS (180ms stagger on Wi-Fi, 0ms off Wi-Fi, 7s timeout).
    /// 3. For HTTPS Center on port 443, automatically staggers an alternate port 8443 fallback (+1.2s)
    ///    so carrier/corporate networks that block or stall port 443 still connect seamlessly.
    func connect(to host: HostProfile, preferLAN: Bool = true) async throws -> ActiveRoute {
        disconnect(notify: false)

        let identity = try IdentityKeychain.shared.signingKey()
        guard let primaryURL = host.mode.directSocketURL else {
            throw AgentClientError.invalidURL
        }

        var candidates: [EndpointCandidate] = []

        switch host.mode {
        case let .center(centerHost, port, hostId, insecureWS):
            let lanURLs: [(String, URL)] = preferLAN
                ? host.cachedLanURLs.compactMap { base in
                    let clean = base.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                    guard let u = URL(string: "\(clean)/redlander/direct") else { return nil }
                    return (clean, u)
                }
                : []

            for (clean, lanURL) in lanURLs {
                candidates.append(
                    EndpointCandidate(
                        route: .lan(clean),
                        url: lanURL,
                        delayNs: 0,
                        timeoutSeconds: 1.2,
                        isCenter: false
                    )
                )
            }

            // Give LAN a generous 400ms head-start when Wi-Fi radio is waking up; if all LAN
            // probes fail earlier (e.g. foreign Wi-Fi), raceEndpoints wakes Center immediately.
            let centerStaggerNs: UInt64 = lanURLs.isEmpty ? 0 : 400_000_000
            candidates.append(
                EndpointCandidate(
                    route: .center(centerHost),
                    url: primaryURL,
                    delayNs: centerStaggerNs,
                    timeoutSeconds: 7.0,
                    isCenter: true
                )
            )

            // Alternate HTTPS port 8443 fallback when primary Center is 443 (avoids carrier/firewall 443 stalls).
            if !insecureWS, port == 443,
               let altURL = URL(string: "wss://\(centerHost):8443/redlander/host/\(hostId)")
            {
                candidates.append(
                    EndpointCandidate(
                        route: .center("\(centerHost):8443"),
                        url: altURL,
                        delayNs: centerStaggerNs + 1_200_000_000,
                        timeoutSeconds: 7.0,
                        isCenter: true
                    )
                )
            }

        case let .lan(wsBaseURL):
            candidates.append(
                EndpointCandidate(
                    route: .lan(wsBaseURL),
                    url: primaryURL,
                    delayNs: 0,
                    timeoutSeconds: 6.0,
                    isCenter: false
                )
            )
        }

        let winner = try await raceEndpoints(
            candidates: candidates,
            identity: identity,
            expectedPin: host.pin
        )
        winner.stream.startKeepalive()
        self.stream = winner.stream
        self.cipher = winner.cipher
        self.currentRoute = winner.route
        // Skip DEFLATE on LAN where high-speed Wi-Fi is faster than single-threaded compression.
        winner.cipher.compressionEnabled = false
        startIO(stream: winner.stream, cipher: winner.cipher)
        return winner.route
    }

    private actor LanFastFailGate {
        private var remainingLan: Int
        private var waiters: [CheckedContinuation<Void, Never>] = []

        init(lanCount: Int) {
            self.remainingLan = lanCount
        }

        func lanAttemptFailed() {
            guard remainingLan > 0 else { return }
            remainingLan -= 1
            if remainingLan == 0 {
                let pending = waiters
                waiters.removeAll()
                for cont in pending {
                    cont.resume()
                }
            }
        }

        func waitForDelayOrAllLanFailed(_ delayNs: UInt64) async {
            guard delayNs > 0, remainingLan > 0 else { return }
            let timer = Task {
                try? await Task.sleep(nanoseconds: delayNs)
                self.wakeAll()
            }
            await withTaskCancellationHandler {
                await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                    if remainingLan == 0 || Task.isCancelled {
                        cont.resume()
                    } else {
                        waiters.append(cont)
                    }
                }
            } onCancel: {
                timer.cancel()
                Task { await self.wakeAll() }
            }
            timer.cancel()
        }

        private func wakeAll() {
            let pending = waiters
            waiters.removeAll()
            for cont in pending {
                cont.resume()
            }
        }
    }

    private struct EndpointCandidate: Sendable {
        let route: ActiveRoute
        let url: URL
        let delayNs: UInt64
        let timeoutSeconds: TimeInterval
        let isCenter: Bool
    }

    private struct RaceWinner: @unchecked Sendable {
        let stream: WebSocketByteStream
        let cipher: E2ECipherState
        let route: ActiveRoute
    }

    private enum RaceAttemptOutcome: @unchecked Sendable {
        case won(RaceWinner)
        case failed(isCenter: Bool, error: Error)
    }

    private nonisolated func raceEndpoints(
        candidates: [EndpointCandidate],
        identity: Curve25519.Signing.PrivateKey,
        expectedPin: String
    ) async throws -> RaceWinner {
        let lanCount = candidates.filter { !$0.isCenter }.count
        let lanGate = LanFastFailGate(lanCount: lanCount)
        let outcome: Result<RaceWinner, Error> = await withTaskGroup(of: RaceAttemptOutcome.self) { group in
            for candidate in candidates {
                group.addTask {
                    if candidate.delayNs > 0 {
                        if candidate.isCenter && lanCount > 0 && candidate.delayNs <= 500_000_000 {
                            await lanGate.waitForDelayOrAllLanFailed(candidate.delayNs)
                            if Task.isCancelled {
                                return .failed(isCenter: candidate.isCenter, error: CancellationError())
                            }
                        } else {
                            do {
                                try await Task.sleep(nanoseconds: candidate.delayNs)
                                try Task.checkCancellation()
                            } catch {
                                return .failed(isCenter: candidate.isCenter, error: error)
                            }
                        }
                    }
                    do {
                        let (ws, state) = try await Self.performHandshakeWithTimeout(
                            url: candidate.url,
                            identity: identity,
                            expectedPin: expectedPin,
                            timeoutSeconds: candidate.timeoutSeconds
                        )
                        return .won(RaceWinner(stream: ws, cipher: state, route: candidate.route))
                    } catch {
                        if !candidate.isCenter {
                            await lanGate.lanAttemptFailed()
                        }
                        return .failed(isCenter: candidate.isCenter, error: error)
                    }
                }
            }

            var lastCenterError: Error?
            var lastOtherError: Error?
            while let result = await group.next() {
                switch result {
                case let .won(winner):
                    group.cancelAll()
                    return .success(winner)
                case let .failed(isCenter, error):
                    if isCenter {
                        if !(error is CancellationError) {
                            lastCenterError = error
                        }
                    } else if !(error is CancellationError) {
                        lastOtherError = error
                    }
                }
            }
            // Always surface the Center error instead of letting a 0.9s LAN probe timeout mask it.
            return .failure(lastCenterError ?? lastOtherError ?? AgentClientError.notConnected)
        }
        return try outcome.get()
    }

    private nonisolated static func performHandshakeWithTimeout(
        url: URL,
        identity: Curve25519.Signing.PrivateKey,
        expectedPin: String,
        timeoutSeconds: TimeInterval
    ) async throws -> (WebSocketByteStream, E2ECipherState) {
        let ephemeral = Curve25519.KeyAgreement.PrivateKey()
        let ws = WebSocketByteStream(
            url: url,
            timeoutInterval: max(2.0, timeoutSeconds),
            autoStartKeepalive: false
        )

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
                if Task.isCancelled {
                    throw CancellationError()
                }
                if timeoutTask.isCancelled {
                    throw error
                }
                if (error as NSError).domain == NSURLErrorDomain && (error as NSError).code == NSURLErrorCancelled {
                    throw TransportStreamError.timedOut
                }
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
        currentRoute = nil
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

    private struct WireEnvelopeHeader: Decodable {
        let kind: String
        let id: String?
    }

    private struct WireResponseEnvelope<T: Decodable>: Decodable {
        let ok: Bool
        let result: T?
        let error: String?
    }

    private struct WireEventEnvelope: Decodable {
        let event: String
        let payload: SessionStreamEvent?
    }

    private struct EmptyRPCResult: Decodable {}

    /// Extracts `"kind"` and `"id"` in O(1) from the leading envelope header without parsing
    /// multi-megabyte `"result"` payloads, falling back to JSONDecoder if keys are reordered.
    private nonisolated static func peekEnvelopeHeader(_ data: Data) -> (kind: String, id: String?)? {
        let prefixLen = min(data.count, 512)
        if let prefix = String(data: data.prefix(prefixLen), encoding: .utf8) {
            let headerEnd = prefix.range(of: "\"result\"")?.lowerBound
                ?? prefix.range(of: "\"payload\"")?.lowerBound
                ?? prefix.endIndex
            let headerSlice = String(prefix[..<headerEnd])
            if let kind = extractSimpleJSONStringField("kind", from: headerSlice) {
                if kind == "response" {
                    if let id = extractSimpleJSONStringField("id", from: headerSlice) {
                        return (kind, id)
                    }
                } else {
                    return (kind, nil)
                }
            }
        }
        guard let header = try? JSONDecoder().decode(WireEnvelopeHeader.self, from: data) else {
            return nil
        }
        return (header.kind, header.id)
    }

    private nonisolated static func extractSimpleJSONStringField(_ key: String, from text: String) -> String? {
        let needle = "\"\(key)\""
        guard let keyRange = text.range(of: needle) else { return nil }
        var idx = keyRange.upperBound
        while idx < text.endIndex && (text[idx] == " " || text[idx] == "\t" || text[idx] == "\n" || text[idx] == "\r") {
            idx = text.index(after: idx)
        }
        guard idx < text.endIndex, text[idx] == ":" else { return nil }
        idx = text.index(after: idx)
        while idx < text.endIndex && (text[idx] == " " || text[idx] == "\t" || text[idx] == "\n" || text[idx] == "\r") {
            idx = text.index(after: idx)
        }
        guard idx < text.endIndex, text[idx] == "\"" else { return nil }
        let start = text.index(after: idx)
        var cur = start
        while cur < text.endIndex {
            let ch = text[cur]
            if ch == "\\" {
                return nil
            }
            if ch == "\"" {
                return String(text[start..<cur])
            }
            cur = text.index(after: cur)
        }
        return nil
    }

    private func handleIncoming(_ data: Data) {
        guard let header = Self.peekEnvelopeHeader(data) else { return }

        if header.kind == "response", let id = header.id {
            pendingTimeouts.removeValue(forKey: id)?.cancel()
            guard let cont = pending.removeValue(forKey: id) else { return }
            // Pass the raw decrypted envelope directly to the awaiting caller so decoding
            // runs single-pass off the receive loop without JSONSerialization round-trips.
            cont.resume(returning: data)
            return
        }

        if header.kind == "event",
           let env = try? JSONDecoder().decode(WireEventEnvelope.self, from: data),
           env.event == "session.event",
           let streamEvent = env.payload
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
        currentRoute = nil
        for (_, t) in pendingTimeouts { t.cancel() }
        pendingTimeouts.removeAll()
        let waiters = pending
        pending.removeAll()
        for (_, cont) in waiters {
            cont.resume(throwing: error)
        }
        disconnectHandler?(error.localizedDescription)
    }

    private func sendEnvelope(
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

    /// Single-pass off-actor RPC decode: avoids locking `AgentClient` and avoids double JSON parse/serialize.
    private nonisolated func callDecoded<T: Decodable>(
        method: String,
        params: [String: Any] = [:],
        timeoutSeconds: TimeInterval = 20.0
    ) async throws -> T {
        let rawEnvelope = try await sendEnvelope(
            method: method,
            params: params,
            timeoutSeconds: timeoutSeconds
        )
        let decoded = try JSONDecoder().decode(WireResponseEnvelope<T>.self, from: rawEnvelope)
        if decoded.ok {
            if let result = decoded.result {
                return result
            }
            if T.self == EmptyRPCResult.self, let empty = EmptyRPCResult() as? T {
                return empty
            }
            throw AgentClientError.rpcError("Missing result in RPC response.")
        }
        throw AgentClientError.rpcError(decoded.error ?? "Unknown RPC error")
    }

    private nonisolated func callVoid(
        method: String,
        params: [String: Any] = [:],
        timeoutSeconds: TimeInterval = 20.0
    ) async throws {
        let rawEnvelope = try await sendEnvelope(
            method: method,
            params: params,
            timeoutSeconds: timeoutSeconds
        )
        let decoded = try JSONDecoder().decode(WireResponseEnvelope<EmptyRPCResult>.self, from: rawEnvelope)
        if !decoded.ok {
            throw AgentClientError.rpcError(decoded.error ?? "Unknown RPC error")
        }
    }

    private var negotiatedCaps: [String] {
        // High-speed LAN skips RFC 1951 DEFLATE to avoid ~70ms/chunk CPU overhead.
        (currentRoute?.isLAN == true) ? [] : ["deflate"]
    }

    private func setCompressionEnabled(_ enabled: Bool) {
        cipher?.compressionEnabled = enabled
    }

    private func isOnLANRoute() -> Bool {
        currentRoute?.isLAN == true
    }

    private func failPending(id: String, error: Error) {
        pendingTimeouts.removeValue(forKey: id)?.cancel()
        if let cont = pending.removeValue(forKey: id) {
            cont.resume(throwing: error)
        }
    }

    // MARK: - Typed RPC Helpers

    func pingLatencyMs(timeoutSeconds: TimeInterval = 4.0) async throws -> Int {
        struct PingResp: Decodable { let caps: [String]? }
        let start = Date()
        let wantsDeflate = !isOnLANRoute()
        let resp: PingResp = try await callDecoded(
            method: "ping",
            params: ["caps": negotiatedCaps],
            timeoutSeconds: timeoutSeconds
        )
        let serverSupportsDeflate = resp.caps?.contains("deflate") == true
        setCompressionEnabled(wantsDeflate && serverSupportsDeflate)
        return max(1, Int(Date().timeIntervalSince(start) * 1000))
    }

    func hostInfo(refresh: Bool = false) async throws -> HostOverview {
        var params: [String: Any] = ["caps": negotiatedCaps]
        if refresh {
            params["refresh"] = true
        }
        return try await callDecoded(method: "host.info", params: params)
    }

    func listWorkspaces() async throws -> [String] {
        struct Resp: Decodable { let workspaces: [String] }
        let resp: Resp = try await callDecoded(method: "workspaces.list")
        return resp.workspaces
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
        struct Resp: Decodable { let sessions: [AgentSession] }
        let resp: Resp = try await callDecoded(method: "sessions.list", params: params)
        return resp.sessions
    }

    func setSessionArchived(agent: AgentKind, sessionId: String, archived: Bool) async throws -> Bool {
        struct Resp: Decodable { let archived: Bool }
        let resp: Resp = try await callDecoded(
            method: "session.set_archived",
            params: [
                "agent": agent.rawValue,
                "session_id": sessionId,
                "archived": archived,
            ]
        )
        return resp.archived
    }

    nonisolated func readFile(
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
        return try await callDecoded(method: "file.read", params: params, timeoutSeconds: 30.0)
    }

    nonisolated func readFileChunk(
        path: String,
        offset: UInt64,
        length: Int = 2 * 1024 * 1024
    ) async throws -> FileChunkResult {
        try await callDecoded(
            method: "file.read_chunk",
            params: [
                "path": path,
                "offset": offset,
                "length": length,
            ],
            timeoutSeconds: 35.0
        )
    }

    func gitStatus(cwd: String) async throws -> GitStatusResult {
        try await callDecoded(
            method: "git.status",
            params: ["cwd": cwd],
            timeoutSeconds: 15.0
        )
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
        return try await callDecoded(
            method: "git.diff",
            params: params,
            timeoutSeconds: 20.0
        )
    }

    nonisolated func getSession(
        agent: AgentKind,
        sessionId: String,
        limit: Int = 150,
        subscribe: Bool = false
    ) async throws -> SessionDetail {
        var params: [String: Any] = [
            "agent": agent.rawValue,
            "session_id": sessionId,
            "limit": limit,
        ]
        if subscribe {
            params["subscribe"] = true
        }
        return try await callDecoded(method: "session.get", params: params)
    }

    func subscribe(agent: AgentKind, sessionId: String) async throws {
        try await callVoid(
            method: "session.subscribe",
            params: ["agent": agent.rawValue, "session_id": sessionId]
        )
    }

    func unsubscribe(agent: AgentKind, sessionId: String) async throws {
        try await callVoid(
            method: "session.unsubscribe",
            params: ["agent": agent.rawValue, "session_id": sessionId]
        )
    }

    func createSession(
        agent: AgentKind,
        cwd: String,
        prompt: String,
        model: String? = nil,
        effort: String? = nil,
        permissionMode: String? = nil,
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
        if let effort, !effort.isEmpty {
            params["effort"] = effort
        }
        if let permissionMode, !permissionMode.isEmpty {
            params["permission_mode"] = permissionMode
        }
        if !attachments.isEmpty {
            params["attachments"] = attachments.map(\.dictionary)
        }
        return try await callDecoded(method: "session.create", params: params)
    }

    func sendMessage(
        agent: AgentKind,
        sessionId: String,
        prompt: String,
        cwd: String? = nil,
        model: String? = nil,
        effort: String? = nil,
        permissionMode: String? = nil,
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
        if let effort, !effort.isEmpty { params["effort"] = effort }
        if let permissionMode, !permissionMode.isEmpty { params["permission_mode"] = permissionMode }
        if !attachments.isEmpty {
            params["attachments"] = attachments.map(\.dictionary)
        }
        return try await callDecoded(method: "session.send", params: params)
    }

    func removeQueuedPrompt(agent: AgentKind, sessionId: String, queueId: String) async throws -> [QueuedPrompt] {
        struct Resp: Decodable { let queued_prompts: [QueuedPrompt] }
        let resp: Resp = try await callDecoded(
            method: "session.queue.remove",
            params: [
                "agent": agent.rawValue,
                "session_id": sessionId,
                "queue_id": queueId,
            ]
        )
        return resp.queued_prompts
    }

    func clearQueue(agent: AgentKind, sessionId: String) async throws {
        try await callVoid(
            method: "session.queue.clear",
            params: ["agent": agent.rawValue, "session_id": sessionId]
        )
    }

    func sendQueuedNow(agent: AgentKind, sessionId: String, queueId: String) async throws -> SessionRunResult {
        try await callDecoded(
            method: "session.queue.send_now",
            params: [
                "agent": agent.rawValue,
                "session_id": sessionId,
                "queue_id": queueId,
            ]
        )
    }

    func cancelRun(agent: AgentKind, sessionId: String) async throws {
        try await callVoid(
            method: "session.cancel",
            params: ["agent": agent.rawValue, "session_id": sessionId]
        )
    }
}
