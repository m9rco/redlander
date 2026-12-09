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

/// Adapts URLSessionWebSocketTask into a length-prefixed binary byte stream compatible with redlander-core.
final class WebSocketByteStream: NSObject, URLSessionDelegate, URLSessionWebSocketDelegate {
    private var session: URLSession!
    private var task: URLSessionWebSocketTask!
    private var buffer = Data()
    private var pingTask: Task<Void, Never>?
    private let targetHost: String

    init(url: URL, timeoutInterval: TimeInterval = 20) {
        self.targetHost = url.host ?? ""
        super.init()
        let config = URLSessionConfiguration.ephemeral
        config.waitsForConnectivity = false
        config.timeoutIntervalForRequest = timeoutInterval
        self.session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        self.task = session.webSocketTask(with: url)
        self.task.maximumMessageSize = 5 * 1024 * 1024
        self.task.resume()
        startKeepalive()
    }

    private func startKeepalive() {
        pingTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 20_000_000_000)
                guard let self, !Task.isCancelled else { break }
                self.task.sendPing { _ in }
            }
        }
    }

    func close() {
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

        // Chunk large frames to 32 KiB binary messages matching redlander-core's byte_stream.
        let chunkSize = 32_768
        var offset = 0
        while offset < packet.count {
            let end = min(offset + chunkSize, packet.count)
            let slice = Data(packet[offset..<end])
            try await task.send(.data(slice))
            offset = end
        }
    }

    func readLengthPrefixed(maxLength: Int) async throws -> Data {
        let header = try await readExact(4)
        let length = Int(
            (UInt32(header[0]) << 24)
                | (UInt32(header[1]) << 16)
                | (UInt32(header[2]) << 8)
                | UInt32(header[3])
        )
        guard length >= 1 && length <= maxLength else {
            throw TransportStreamError.invalidFrameSize(length)
        }
        return try await readExact(length)
    }

    private func readExact(_ count: Int) async throws -> Data {
        while buffer.count < count {
            let msg = try await task.receive()
            switch msg {
            case let .data(data):
                buffer.append(data)
            case .string:
                throw TransportStreamError.nonBinaryMessage
            @unknown default:
                throw TransportStreamError.closed
            }
        }
        let out = Data(buffer.prefix(count))
        buffer.removeFirst(count)
        return out
    }

    // MARK: - mTLS Client Certificate Challenge (for public redlander-center behind nginx)

    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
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
}
