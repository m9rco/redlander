import CryptoKit
import Foundation

enum RedlanderCryptoError: LocalizedError {
    case invalidMagic
    case invalidLength
    case unsupportedFlags
    case fingerprintMismatch(expected: String, actual: String)
    case invalidServerSignature
    case invalidPeerKey
    case lowOrderSharedSecret
    case decryptionFailed
    case sequenceOverflow
    case frameTooLarge

    var errorDescription: String? {
        switch self {
        case .invalidMagic: return "Invalid Redlander E2E magic header."
        case .invalidLength: return "Malformed E2E handshake frame length."
        case .unsupportedFlags: return "Unsupported Redlander E2E protocol flags."
        case let .fingerprintMismatch(expected, actual):
            return "Host fingerprint mismatch! Expected \(expected), got \(actual)."
        case .invalidServerSignature: return "Host Ed25519 signature verification failed."
        case .invalidPeerKey: return "Invalid peer Curve25519 key."
        case .lowOrderSharedSecret: return "Rejected degenerate X25519 shared secret."
        case .decryptionFailed: return "Encrypted frame failed Poly1305 authentication."
        case .sequenceOverflow: return "Session sequence counter exhausted; reconnect required."
        case .frameTooLarge: return "Frame exceeds 12 MiB safety limit."
        }
    }
}

/// Byte-for-byte Swift CryptoKit implementation of `Redlander E2E v1` (matching `redlander-core/src/crypto.rs`).
enum RedlanderCrypto {
    static let magic = Data("RDL1".utf8)
    static let helloLength = 136
    static let maxPlaintextFrame = 12 * 1024 * 1024
    static let poly1305TagLength = 16
    static let maxCiphertextFrame = maxPlaintextFrame + poly1305TagLength

    static let clientHelloDomain = Data("redlander-e2e-v1-client-hello".utf8)
    static let transcriptDomain = Data("redlander-e2e-v1-transcript".utf8)
    static let sessionKeysInfo = Data("redlander-e2e-v1-session-keys".utf8)
    static let aadPrefix = Data("rdl1:".utf8)
    static let dirClientToHost: UInt8 = 0x01
    static let dirHostToClient: UInt8 = 0x02
    /// Matches `redlander_core::crypto::FRAME_DEFLATE_MARKER` (RFC 1951 raw DEFLATE).
    static let frameDeflateMarker: UInt8 = 0x01
    static let compressionMinBytes = 1024

    static func fingerprint(for ed25519PublicKey: Data) -> String {
        let digest = Data(SHA256.hash(data: ed25519PublicKey))
        let b64 = digest.base64EncodedString().replacingOccurrences(of: "=", with: "")
        return "SHA256:\(b64)"
    }

    static func formatPublicKey(_ ed25519PublicKey: Data) -> String {
        "redlander-ed25519 \(ed25519PublicKey.base64EncodedString())"
    }

    static func buildClientHello(
        clientIdentity: Curve25519.Signing.PrivateKey,
        clientEphemeral: Curve25519.KeyAgreement.PrivateKey
    ) throws -> Data {
        let ephPub = clientEphemeral.publicKey.rawRepresentation
        let idPub = clientIdentity.publicKey.rawRepresentation
        var signInput = Data(capacity: clientHelloDomain.count + 32)
        signInput.append(clientHelloDomain)
        signInput.append(ephPub)
        let sig = try clientIdentity.signature(for: signInput)

        var frame = Data(capacity: helloLength)
        frame.append(magic)
        frame.append(ephPub)
        frame.append(idPub)
        frame.append(sig)
        frame.append(contentsOf: [0, 0, 0, 0])
        return frame
    }

    static func completeClientHandshake(
        serverHello: Data,
        clientIdentity: Curve25519.Signing.PrivateKey,
        clientEphemeral: Curve25519.KeyAgreement.PrivateKey,
        expectedHostPin: String
    ) throws -> E2ECipherState {
        guard serverHello.count == helloLength else {
            throw RedlanderCryptoError.invalidLength
        }
        guard serverHello[0..<4] == magic else {
            throw RedlanderCryptoError.invalidMagic
        }
        guard serverHello[132..<136] == Data([0, 0, 0, 0]) else {
            throw RedlanderCryptoError.unsupportedFlags
        }

        let hostEphBytes = Data(serverHello[4..<36])
        let hostIdBytes = Data(serverHello[36..<68])
        let hostSigBytes = Data(serverHello[68..<132])

        let actualPin = fingerprint(for: hostIdBytes)
        guard constantTimeEqual(Data(actualPin.utf8), Data(expectedHostPin.utf8)) else {
            throw RedlanderCryptoError.fingerprintMismatch(expected: expectedHostPin, actual: actualPin)
        }

        let hostVerifyKey: Curve25519.Signing.PublicKey
        do {
            hostVerifyKey = try Curve25519.Signing.PublicKey(rawRepresentation: hostIdBytes)
        } catch {
            throw RedlanderCryptoError.invalidPeerKey
        }

        let transcript = buildTranscript(
            clientEphPub: clientEphemeral.publicKey.rawRepresentation,
            clientIdPub: clientIdentity.publicKey.rawRepresentation,
            hostEphPub: hostEphBytes,
            hostIdPub: hostIdBytes
        )
        guard hostVerifyKey.isValidSignature(hostSigBytes, for: transcript) else {
            throw RedlanderCryptoError.invalidServerSignature
        }

        let hostEphPub: Curve25519.KeyAgreement.PublicKey
        do {
            hostEphPub = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: hostEphBytes)
        } catch {
            throw RedlanderCryptoError.invalidPeerKey
        }

        let sharedSecret = try clientEphemeral.sharedSecretFromKeyAgreement(with: hostEphPub)
        let (c2h, h2c) = try deriveSessionKeys(sharedSecret: sharedSecret, transcript: transcript)
        return E2ECipherState(sendKey: c2h, recvKey: h2c)
    }

    static func buildTranscript(
        clientEphPub: Data,
        clientIdPub: Data,
        hostEphPub: Data,
        hostIdPub: Data
    ) -> Data {
        var out = Data(capacity: transcriptDomain.count + 128)
        out.append(transcriptDomain)
        out.append(clientEphPub)
        out.append(clientIdPub)
        out.append(hostEphPub)
        out.append(hostIdPub)
        return out
    }

    static func deriveSessionKeys(
        sharedSecret: SharedSecret,
        transcript: Data
    ) throws -> (SymmetricKey, SymmetricKey) {
        let sharedBytes = sharedSecret.withUnsafeBytes { Data($0) }
        if sharedBytes.allSatisfy({ $0 == 0 }) {
            throw RedlanderCryptoError.lowOrderSharedSecret
        }
        let salt = Data(SHA256.hash(data: transcript))
        let derived = sharedSecret.hkdfDerivedSymmetricKey(
            using: SHA256.self,
            salt: salt,
            sharedInfo: sessionKeysInfo,
            outputByteCount: 64
        )
        let okm = derived.withUnsafeBytes { Data($0) }
        let c2h = SymmetricKey(data: okm[0..<32])
        let h2c = SymmetricKey(data: okm[32..<64])
        return (c2h, h2c)
    }

    static func makeNonce(seq: UInt64) throws -> ChaChaPoly.Nonce {
        var bytes = Data(count: 12)
        var be = seq.bigEndian
        withUnsafeBytes(of: &be) { raw in
            bytes.replaceSubrange(4..<12, with: raw)
        }
        return try ChaChaPoly.Nonce(data: bytes)
    }

    static func makeAAD(direction: UInt8, seq: UInt64) -> Data {
        var aad = Data(capacity: 14)
        aad.append(aadPrefix)
        aad.append(direction)
        var be = seq.bigEndian
        withUnsafeBytes(of: &be) { aad.append(contentsOf: $0) }
        return aad
    }

    static func constantTimeEqual(_ a: Data, _ b: Data) -> Bool {
        guard a.count == b.count else { return false }
        var diff: UInt8 = 0
        for (x, y) in zip(a, b) {
            diff |= x ^ y
        }
        return diff == 0
    }
}

/// Stateful AEAD framer for a live client <-> host E2E connection.
/// Uses Apple CryptoKit ARM64 hardware-accelerated ChaCha20-Poly1305 plus transparent
/// Foundation raw-DEFLATE decompression (`0x01` prefix) for large JSON transcripts.
final class E2ECipherState {
    private let sendKey: SymmetricKey
    private let recvKey: SymmetricKey
    private var sendSeq: UInt64 = 0
    private var recvSeq: UInt64 = 0
    var compressionEnabled: Bool = false

    init(sendKey: SymmetricKey, recvKey: SymmetricKey) {
        self.sendKey = sendKey
        self.recvKey = recvKey
    }

    func seal(_ plaintext: Data) throws -> Data {
        guard plaintext.count <= RedlanderCrypto.maxPlaintextFrame else {
            throw RedlanderCryptoError.frameTooLarge
        }
        let seq = sendSeq
        guard seq < UInt64.max else { throw RedlanderCryptoError.sequenceOverflow }
        sendSeq = seq + 1

        var wirePlaintext = plaintext
        if compressionEnabled, plaintext.count >= RedlanderCrypto.compressionMinBytes,
           let compressed = try? (plaintext as NSData).compressed(using: .zlib) as Data,
           (compressed.count + 1) * 100 < plaintext.count * 85
        {
            var marked = Data(capacity: 1 + compressed.count)
            marked.append(RedlanderCrypto.frameDeflateMarker)
            marked.append(compressed)
            wirePlaintext = marked
        }

        let nonce = try RedlanderCrypto.makeNonce(seq: seq)
        let aad = RedlanderCrypto.makeAAD(direction: RedlanderCrypto.dirClientToHost, seq: seq)
        let sealed = try ChaChaPoly.seal(wirePlaintext, using: sendKey, nonce: nonce, authenticating: aad)

        var out = Data(capacity: sealed.ciphertext.count + sealed.tag.count)
        out.append(sealed.ciphertext)
        out.append(sealed.tag)
        return out
    }

    func open(_ ciphertextWithTag: Data) throws -> Data {
        guard ciphertextWithTag.count >= RedlanderCrypto.poly1305TagLength,
              ciphertextWithTag.count <= RedlanderCrypto.maxCiphertextFrame
        else {
            throw RedlanderCryptoError.decryptionFailed
        }
        let seq = recvSeq
        guard seq < UInt64.max else { throw RedlanderCryptoError.sequenceOverflow }
        recvSeq = seq + 1

        let splitIndex = ciphertextWithTag.endIndex - RedlanderCrypto.poly1305TagLength
        let ct = ciphertextWithTag[ciphertextWithTag.startIndex..<splitIndex]
        let tag = ciphertextWithTag[splitIndex..<ciphertextWithTag.endIndex]

        let nonce = try RedlanderCrypto.makeNonce(seq: seq)
        let aad = RedlanderCrypto.makeAAD(direction: RedlanderCrypto.dirHostToClient, seq: seq)
        let box = try ChaChaPoly.SealedBox(nonce: nonce, ciphertext: ct, tag: tag)
        let plaintext: Data
        do {
            plaintext = try ChaChaPoly.open(box, using: recvKey, authenticating: aad)
        } catch {
            throw RedlanderCryptoError.decryptionFailed
        }

        // Transparently inflate RFC 1951 raw-DEFLATE payloads prefixed with 0x01.
        if plaintext.first == RedlanderCrypto.frameDeflateMarker {
            let compressedSlice = Data(plaintext.dropFirst())
            guard let inflated = try? (compressedSlice as NSData).decompressed(using: .zlib) as Data,
                  inflated.count <= RedlanderCrypto.maxPlaintextFrame
            else {
                throw RedlanderCryptoError.decryptionFailed
            }
            return inflated
        }
        return plaintext
    }
}
