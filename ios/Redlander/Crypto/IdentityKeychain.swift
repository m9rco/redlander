import CryptoKit
import Foundation
import Security

/// Persists this iPhone's Ed25519 identity keypair in Keychain and manages optional mTLS relay certs.
final class IdentityKeychain {
    static let shared = IdentityKeychain()

    private let service = "dev.redlander.mobile.identity"
    private let account = "ed25519-seed-v1"

    private let lock = NSLock()
    private var cachedKey: Curve25519.Signing.PrivateKey?

    private init() {}

    func signingKey() throws -> Curve25519.Signing.PrivateKey {
        lock.lock()
        defer { lock.unlock() }

        if let cachedKey {
            return cachedKey
        }
        if let existing = try loadSeed() {
            let key = try Curve25519.Signing.PrivateKey(rawRepresentation: existing)
            cachedKey = key
            return key
        }
        let fresh = Curve25519.Signing.PrivateKey()
        try saveSeed(fresh.rawRepresentation)
        cachedKey = fresh
        return fresh
    }

    var publicKeyLine: String {
        guard let key = try? signingKey() else { return "" }
        return RedlanderCrypto.formatPublicKey(key.publicKey.rawRepresentation)
    }

    var fingerprint: String {
        guard let key = try? signingKey() else { return "" }
        return RedlanderCrypto.fingerprint(for: key.publicKey.rawRepresentation)
    }

    private func loadSeed() throws -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess, let data = result as? Data else {
            throw NSError(
                domain: NSOSStatusErrorDomain,
                code: Int(status),
                userInfo: [NSLocalizedDescriptionKey: "Keychain read failed (\(status))"]
            )
        }
        return data
    }

    private func saveSeed(_ seed: Data) throws {
        let addQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecValueData as String: seed,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        let status = SecItemAdd(addQuery as CFDictionary, nil)
        if status == errSecDuplicateItem {
            let filter: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: account,
            ]
            let update: [String: Any] = [kSecValueData as String: seed]
            let upStatus = SecItemUpdate(filter as CFDictionary, update as CFDictionary)
            guard upStatus == errSecSuccess else {
                throw NSError(domain: NSOSStatusErrorDomain, code: Int(upStatus))
            }
            return
        }
        guard status == errSecSuccess else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
    }

    /// Exports only the public key line to Documents in DEBUG builds for convenience pairing.
    func exportPublicKeyForDevelopment() {
        #if DEBUG
        guard let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else {
            return
        }
        let target = docs.appendingPathComponent("redlander-phone-public-key.pub")
        try? (publicKeyLine + "\n").write(to: target, atomically: true, encoding: .utf8)
        #endif
    }
}

/// Optional P-256 client-certificate enrollment for mTLS-protected public centers (matching tmux-link).
final class RelayClientCertificateStore {
    static let shared = RelayClientCertificateStore()

    private let tag = "dev.redlander.mobile.mtls.p256".data(using: .utf8)!
    private let certDefaultsKey = "redlander.mtls.enrolledCertDER"
    private let hostDefaultsKey = "redlander.mtls.enrolledHost"

    private init() {}

    var enrolledHost: String? {
        UserDefaults.standard.string(forKey: hostDefaultsKey)
    }

    var hasEnrolledCertificate: Bool {
        UserDefaults.standard.data(forKey: certDefaultsKey) != nil
    }

    /// Reads optional `Documents/redlander-enrollment.json` pushed via `devicectl` and stores the issued cert.
    func processEnrollmentIfPresent() {
        guard let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else {
            return
        }
        let file = docs.appendingPathComponent("redlander-enrollment.json")
        guard let data = try? Data(contentsOf: file),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: String],
              let host = json["host"],
              let b64 = json["certificate"],
              let der = Data(base64Encoded: b64)
        else {
            return
        }
        UserDefaults.standard.set(der, forKey: certDefaultsKey)
        UserDefaults.standard.set(host, forKey: hostDefaultsKey)
        try? FileManager.default.removeItem(at: file)
    }

    /// Attempts to build a URLCredential if a matching SecIdentity exists in Keychain.
    func urlCredential(for host: String) -> URLCredential? {
        guard let expectedHost = enrolledHost,
              expectedHost.lowercased() == host.lowercased(),
              let certData = UserDefaults.standard.data(forKey: certDefaultsKey),
              let cert = SecCertificateCreateWithData(nil, certData as CFData)
        else {
            return nil
        }
        let query: [String: Any] = [
            kSecClass as String: kSecClassIdentity,
            kSecReturnRef as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll,
        ]
        var items: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &items) == errSecSuccess,
              let identities = items as? [SecIdentity]
        else {
            return nil
        }
        for identity in identities {
            var secCert: SecCertificate?
            if SecIdentityCopyCertificate(identity, &secCert) == errSecSuccess,
               let secCert,
               SecCertificateCopyData(secCert) as Data == certData
            {
                return URLCredential(identity: identity, certificates: [cert], persistence: .forSession)
            }
        }
        return nil
    }
}
