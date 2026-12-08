import CryptoKit
import Foundation
import Security

/// Persists this iPhone's Ed25519 identity keypair in Keychain.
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

    /// Exports ONLY the Ed25519 public key to Documents so a paired Mac can inspect it via devicectl.
    func exportPublicKey() {
        guard let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else {
            return
        }
        let target = docs.appendingPathComponent("redlander-phone-public-key.pub")
        let content = Data((publicKeyLine + "\n").utf8)
        if (try? Data(contentsOf: target)) != content {
            try? content.write(to: target, options: .atomic)
        }
    }
}

/// Manages a Keychain-resident P-256 private key and enrolled X.509 client certificate (SecIdentity)
/// for mTLS connections to a public `redlander-center` behind nginx.
///
/// The private key is generated in Keychain and never leaves the device; only the SPKI public key
/// (`Documents/redlander-device-public.pem`) is exported for signing.
final class RelayClientCertificateStore {
    static let shared = RelayClientCertificateStore()

    private let keyTag = Data("dev.redlander.mobile.mtls.p256.v1".utf8)
    private let certDefaultsKey = "redlander.mtls.enrolledCertDER"
    private let hostDefaultsKey = "redlander.mtls.enrolledHost"
    private let certLabelPrefix = "dev.redlander.mobile.mtls.cert."

    private init() {}

    var enrolledHost: String? {
        UserDefaults.standard.string(forKey: hostDefaultsKey)
    }

    var hasActiveIdentity: Bool {
        guard let host = enrolledHost else { return false }
        return urlCredential(for: host) != nil
    }

    var lastEnrollmentError: String?

    /// Ensures the Keychain P-256 private key exists, exports its public PEM, and imports
    /// `Documents/redlander-enrollment.json` if present.
    func prepareAndProcessEnrollment() {
        lastEnrollmentError = nil
        do {
            let privateKey = try loadOrCreateP256PrivateKey()
            let publicX963 = try exportPublicKeyPEM(from: privateKey)
            try importEnrollmentIfPresent(expectedPublicX963: publicX963)
        } catch {
            lastEnrollmentError = error.localizedDescription
            NSLog("Redlander mTLS enrollment error: %@", error.localizedDescription)
        }
    }

    private func loadOrCreateP256PrivateKey() throws -> SecKey {
        let query: [String: Any] = [
            kSecClass as String: kSecClassKey,
            kSecAttrApplicationTag as String: keyTag,
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
            kSecReturnRef as String: true,
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecSuccess, let key = item {
            return (key as! SecKey)
        }

        let attrs: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeySizeInBits as String: 256,
            kSecPrivateKeyAttrs as String: [
                kSecAttrIsPermanent as String: true,
                kSecAttrApplicationTag as String: keyTag,
                kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            ],
        ]
        var error: Unmanaged<CFError>?
        guard let created = SecKeyCreateRandomKey(attrs as CFDictionary, &error) else {
            throw error?.takeRetainedValue() ?? NSError(domain: NSOSStatusErrorDomain, code: -1)
        }
        return created
    }

    @discardableResult
    private func exportPublicKeyPEM(from privateKey: SecKey) throws -> Data {
        guard let publicKey = SecKeyCopyPublicKey(privateKey) else {
            throw NSError(domain: "RedlanderMTLS", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed to derive P-256 public key"])
        }
        var err: Unmanaged<CFError>?
        guard let x963 = SecKeyCopyExternalRepresentation(publicKey, &err) as Data? else {
            throw err?.takeRetainedValue() ?? NSError(domain: "RedlanderMTLS", code: 2)
        }
        let ckPub = try P256.Signing.PublicKey(x963Representation: x963)
        let pemData = Data((ckPub.pemRepresentation + "\n").utf8)

        if let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first {
            let target = docs.appendingPathComponent("redlander-device-public.pem")
            if (try? Data(contentsOf: target)) != pemData {
                try pemData.write(to: target, options: .atomic)
            }
        }
        return x963
    }

    private func importEnrollmentIfPresent(expectedPublicX963: Data) throws {
        guard let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else {
            return
        }
        let manifest = docs.appendingPathComponent("redlander-enrollment.json")
        guard FileManager.default.fileExists(atPath: manifest.path) else {
            return
        }

        struct EnrollmentManifest: Decodable {
            let host: String
            let certificate: Data
        }

        let raw = try Data(contentsOf: manifest)
        let item = try JSONDecoder().decode(EnrollmentManifest.self, from: raw)
        let host = item.host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !host.isEmpty else {
            throw NSError(domain: "RedlanderMTLS", code: 3, userInfo: [NSLocalizedDescriptionKey: "Enrollment host is empty"])
        }
        guard let cert = SecCertificateCreateWithData(nil, item.certificate as CFData),
              let certPubKey = SecCertificateCopyKey(cert),
              let certX963 = SecKeyCopyExternalRepresentation(certPubKey, nil) as Data?,
              certX963 == expectedPublicX963
        else {
            throw NSError(domain: "RedlanderMTLS", code: 4, userInfo: [NSLocalizedDescriptionKey: "Enrolled certificate does not match device P-256 key"])
        }

        // Remove any prior certificate stored for this host, then add the newly issued cert.
        let label = certLabelPrefix + host
        let deleteQuery: [String: Any] = [
            kSecClass as String: kSecClassCertificate,
            kSecAttrLabel as String: label,
        ]
        SecItemDelete(deleteQuery as CFDictionary)

        let addQuery: [String: Any] = [
            kSecClass as String: kSecClassCertificate,
            kSecValueRef as String: cert,
            kSecAttrLabel as String: label,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
        guard addStatus == errSecSuccess || addStatus == errSecDuplicateItem else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(addStatus), userInfo: [NSLocalizedDescriptionKey: "Failed to store client certificate in Keychain (\(addStatus))"])
        }

        UserDefaults.standard.set(item.certificate, forKey: certDefaultsKey)
        UserDefaults.standard.set(host, forKey: hostDefaultsKey)
        try? FileManager.default.removeItem(at: manifest)
    }

    /// Returns a Keychain-backed URLCredential matching the enrolled host for URLSession mTLS challenges.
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
               (SecCertificateCopyData(secCert) as Data) == certData
            {
                return URLCredential(identity: identity, certificates: [cert], persistence: .forSession)
            }
        }
        return nil
    }
}
