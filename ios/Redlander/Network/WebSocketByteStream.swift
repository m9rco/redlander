import Foundation

enum TransportStreamError: LocalizedError {
    case closed
    case timedOut
    case invalidFrameSize(Int)
    case nonBinaryMessage

    var errorDescription: String? {
        switch self {
        case .closed: return "WebSocket connection closed."
        case .timedOut: return "Connection timed out."
        case let .invalidFrameSize(size): return "Invalid wire frame size (\(size))."
        case .nonBinaryMessage: return "Expected binary WebSocket frame."
        }
    }
}

/// High-throughput adapter over URLSessionWebSocketTask compatible with redlander-core.
/// Uses an O(1) read cursor (avoiding O(N^2) Data.removeFirst shifts), single-message binary
/// writes up to 512 KiB, thread-safe close(), active keepalive dead-socket detection, and
/// session + task-level mTLS client certificate presentation.
final class WebSocketByteStream: NSObject, URLSessionDelegate, URLSessionTaskDelegate, URLSessionWebSocketDelegate {
    private var session: URLSession!
    private var task: URLSessionWebSocketTask!
    private var buffer = Data()
    private var readOffset: Int = 0
    private var pingTask: Task<Void, Never>?
    private let targetHost: String
    private let closeLock = NSLock()
    private var isClosed = false

    init(url: URL, timeoutInterval: TimeInterval = 20, autoStartKeepalive: Bool = true) {
        self.targetHost = url.host ?? ""
        super.init()
        let config = URLSessionConfiguration.ephemeral
        config.waitsForConnectivity = false
        config.timeoutIntervalForRequest = timeoutInterval
        // Never cap timeoutIntervalForResource to 60s on a long-lived WebSocket:
        // URLSession treats timeoutIntervalForResource as the total lifetime of the task!
        config.timeoutIntervalForResource = 60 * 60 * 24 * 7
        config.allowsCellularAccess = true
        config.allowsExpensiveNetworkAccess = true
        config.allowsConstrainedNetworkAccess = true
        self.session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        self.task = session.webSocketTask(with: url)
        self.task.maximumMessageSize = 16 * 1024 * 1024
        self.task.resume()
        if autoStartKeepalive {
            startKeepalive()
        }
    }

    func startKeepalive() {
        closeLock.lock()
        let closed = isClosed
        closeLock.unlock()
        guard !closed, pingTask == nil else { return }
        pingTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 20_000_000_000)
                guard let self, !Task.isCancelled else { break }
                let alive = await self.sendPingWithTimeout(seconds: 10.0)
                if !alive {
                    self.close()
                    break
                }
            }
        }
    }

    private func sendPingWithTimeout(seconds: TimeInterval) async -> Bool {
        await withCheckedContinuation { continuation in
            let lock = NSLock()
            var finished = false
            func finish(_ ok: Bool) {
                lock.lock()
                defer { lock.unlock() }
                guard !finished else { return }
                finished = true
                continuation.resume(returning: ok)
            }

            let timer = DispatchWorkItem { finish(false) }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + seconds, execute: timer)

            self.task.sendPing { error in
                timer.cancel()
                finish(error == nil)
            }
        }
    }

    func close() {
        closeLock.lock()
        if isClosed {
            closeLock.unlock()
            return
        }
        isClosed = true
        closeLock.unlock()

        pingTask?.cancel()
        pingTask = nil
        task.cancel(with: .normalClosure, reason: nil)
        session.invalidateAndCancel()
    }

    func writeLengthPrefixed(_ payload: Data) async throws {
        var packet = Data(capacity: 4 + payload.count)
        var beLen = UInt32(payload.count).bigEndian
        withUnsafeBytes(of: &beLen) { packet.append(contentsOf: $0) }
        packet.append(payload)

        // Send coalesced packet in a single WebSocket binary message up to 512 KiB.
        let chunkSize = 524_288
        if packet.count <= chunkSize {
            try await task.send(.data(packet))
            return
        }
        var offset = 0
        while offset < packet.count {
            let end = min(offset + chunkSize, packet.count)
            try await task.send(.data(Data(packet[offset..<end])))
            offset = end
        }
    }

    func readLengthPrefixed(maxLength: Int) async throws -> Data {
        try await ensureAvailable(4)
        let base = buffer.startIndex + readOffset
        let length = Int(
            (UInt32(buffer[base]) << 24)
                | (UInt32(buffer[base + 1]) << 16)
                | (UInt32(buffer[base + 2]) << 8)
                | UInt32(buffer[base + 3])
        )
        readOffset += 4
        guard length >= 1 && length <= maxLength else {
            throw TransportStreamError.invalidFrameSize(length)
        }
        return try await readExact(length)
    }

    private func ensureAvailable(_ count: Int) async throws {
        while (buffer.count - readOffset) < count {
            if readOffset > 0 && readOffset == buffer.count {
                buffer.removeAll(keepingCapacity: buffer.count <= 262_144)
                readOffset = 0
            }
            let msg = try await task.receive()
            switch msg {
            case let .data(data):
                if buffer.isEmpty && readOffset == 0 {
                    buffer = data
                } else {
                    buffer.append(data)
                }
            case .string:
                throw TransportStreamError.nonBinaryMessage
            @unknown default:
                throw TransportStreamError.closed
            }
        }
    }

    private func readExact(_ count: Int) async throws -> Data {
        try await ensureAvailable(count)
        let start = buffer.startIndex + readOffset
        let end = start + count
        let out = Data(buffer[start..<end])
        readOffset += count

        // O(1) reset when fully consumed; compact only when dead prefix grows large.
        if readOffset == buffer.count {
            buffer.removeAll(keepingCapacity: buffer.count <= 262_144)
            readOffset = 0
        } else if readOffset >= 65_536 && readOffset * 2 >= buffer.count {
            buffer = Data(buffer[(buffer.startIndex + readOffset)...])
            readOffset = 0
        }
        return out
    }

    // MARK: - mTLS Client Certificate Challenge (session-level & task-level for public center behind nginx)

    private func handleChallenge(
        _ challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodClientCertificate {
            if let cred = RelayClientCertificateStore.shared.urlCredential(for: targetHost) {
                completionHandler(.useCredential, cred)
                return
            }
        }
        completionHandler(.performDefaultHandling, nil)
    }

    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        handleChallenge(challenge, completionHandler: completionHandler)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        handleChallenge(challenge, completionHandler: completionHandler)
    }
}
