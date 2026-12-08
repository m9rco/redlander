import CryptoKit
import XCTest
@testable import Redlander

final class RedlanderCryptoTests: XCTestCase {
    /// Verifies byte-for-byte parity with `redlander-core/src/crypto.rs::deterministic_vector`.
    func testCrossLanguageRustParityVector() throws {
        let clientId = try Curve25519.Signing.PrivateKey(rawRepresentation: Data(repeating: 1, count: 32))
        let hostId = try Curve25519.Signing.PrivateKey(rawRepresentation: Data(repeating: 2, count: 32))
        let clientEph = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: Data(repeating: 3, count: 32))
        let hostEph = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: Data(repeating: 4, count: 32))

        let pin = RedlanderCrypto.fingerprint(for: hostId.publicKey.rawRepresentation)
        XCTAssertEqual(pin, "SHA256:ajgD1fBZkCocba+8m6RykhL3yqwIY0zDrnaydSnwOCc")

        let transcript = RedlanderCrypto.buildTranscript(
            clientEphPub: clientEph.publicKey.rawRepresentation,
            clientIdPub: clientId.publicKey.rawRepresentation,
            hostEphPub: hostEph.publicKey.rawRepresentation,
            hostIdPub: hostId.publicKey.rawRepresentation
        )
        let shared = try clientEph.sharedSecretFromKeyAgreement(with: hostEph.publicKey)
        let (c2h, h2c) = try RedlanderCrypto.deriveSessionKeys(sharedSecret: shared, transcript: transcript)

        let c2hB64 = c2h.withUnsafeBytes { Data($0).base64EncodedString() }
        let h2cB64 = h2c.withUnsafeBytes { Data($0).base64EncodedString() }
        XCTAssertEqual(c2hB64, "0wGg0WFQZbbHRuqYlj2lrvMiWsuIV8fLG0oiVnh1CRM=")
        XCTAssertEqual(h2cB64, "IGLS+uZPFqzVg7cBgkNyUcbeDnKquN4kqPR+6Pm5M3A=")

        let cipher = E2ECipherState(sendKey: c2h, recvKey: h2c)
        let ct = try cipher.seal(Data("redlander-vector-v1".utf8))
        XCTAssertEqual(ct.base64EncodedString(), "Lb3sziSkP8+7q+BCy1olykesLibv5+E9Wpw/SMkKUSGs/co=")
    }

    func testHandshakeRejectsWrongHostPin() throws {
        let clientId = Curve25519.Signing.PrivateKey()
        let hostId = Curve25519.Signing.PrivateKey()
        let wrongHostId = Curve25519.Signing.PrivateKey()
        let clientEph = Curve25519.KeyAgreement.PrivateKey()
        let hostEph = Curve25519.KeyAgreement.PrivateKey()

        let transcript = RedlanderCrypto.buildTranscript(
            clientEphPub: clientEph.publicKey.rawRepresentation,
            clientIdPub: clientId.publicKey.rawRepresentation,
            hostEphPub: hostEph.publicKey.rawRepresentation,
            hostIdPub: hostId.publicKey.rawRepresentation
        )
        let sig = try hostId.signature(for: transcript)

        var serverHello = Data(capacity: RedlanderCrypto.helloLength)
        serverHello.append(RedlanderCrypto.magic)
        serverHello.append(hostEph.publicKey.rawRepresentation)
        serverHello.append(hostId.publicKey.rawRepresentation)
        serverHello.append(sig)
        serverHello.append(contentsOf: [0, 0, 0, 0])

        let wrongPin = RedlanderCrypto.fingerprint(for: wrongHostId.publicKey.rawRepresentation)
        XCTAssertThrowsError(
            try RedlanderCrypto.completeClientHandshake(
                serverHello: serverHello,
                clientIdentity: clientId,
                clientEphemeral: clientEph,
                expectedHostPin: wrongPin
            )
        )
    }

    func testPairingLinkParsing() {
        let centerURL = "redlander://pair?host=center.example.com&port=443&code=abcd&name=Mac%20Studio&user=marco&pin=SHA256:ajgD1fBZkCocba%2B8m6RykhL3yqwIY0zDrnaydSnwOCc"
        let invite = PairingInvite.parse(centerURL)
        XCTAssertNotNil(invite)
        XCTAssertEqual(invite?.name, "Mac Studio")
        XCTAssertEqual(invite?.user, "marco")
        XCTAssertEqual(invite?.pin, "SHA256:ajgD1fBZkCocba+8m6RykhL3yqwIY0zDrnaydSnwOCc")

        let lanURL = "redlander://lan?url=ws%3A%2F%2F192.168.1.20%3A7890&code=ef01&name=MBP&user=marco&pin=SHA256:ajgD1fBZkCocba%2B8m6RykhL3yqwIY0zDrnaydSnwOCc"
        let lanInvite = PairingInvite.parse(lanURL)
        XCTAssertNotNil(lanInvite)
        XCTAssertEqual(lanInvite?.endpointSummary, "ws://192.168.1.20:7890")
    }
}
