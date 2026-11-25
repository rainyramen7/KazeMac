import CryptoKit
import Foundation
import Security

public enum KazeCryptoError: Error, LocalizedError, Sendable {
    case invalidPublicKey
    case invalidSignature
    case handshakeFailed(String)
    case decryptionFailed
    case keyStorageError(String)
    case counterExhausted

    public var errorDescription: String? {
        switch self {
        case .invalidPublicKey: return "Invalid P-256 public key representation"
        case .invalidSignature: return "Peer ECDSA signature verification failed"
        case .handshakeFailed(let msg): return "Handshake failed: \(msg)"
        case .decryptionFailed: return "AEAD frame authentication/decryption failed"
        case .keyStorageError(let msg): return "Key storage error: \(msg)"
        case .counterExhausted: return "Session frame counter exhausted; reconnect required"
        }
    }
}

public enum KazeDirection: UInt8, Sendable {
    case clientToServer = 0x01
    case serverToClient = 0x02
}

/// Manages a P-256 signing identity key and provides fingerprint helpers.
public final class KazeIdentity: Sendable {
    public let privateKey: P256.Signing.PrivateKey
    /// 65-byte uncompressed X9.63 public key (0x04 || X || Y)
    public let publicKeyRaw: Data
    /// Lowercase hex SHA-256 digest of `publicKeyRaw`
    public let fingerprintHex: String

    public init(privateKey: P256.Signing.PrivateKey) {
        self.privateKey = privateKey
        self.publicKeyRaw = privateKey.publicKey.x963Representation
        self.fingerprintHex = KazeCrypto.sha256Hex(self.publicKeyRaw)
    }

    /// Formatted colon-separated short fingerprint for visual verification (first 8 bytes).
    public var shortFingerprint: String {
        KazeCrypto.formatShortFingerprint(fingerprintHex)
    }

    public func sign(data: Data) throws -> Data {
        let sig = try privateKey.signature(for: data)
        return sig.derRepresentation
    }

    /// Loads or creates a persistent identity key stored in macOS Keychain (with app-support fallback if Keychain is restricted).
    public static func loadOrCreate(service: String = "com.kaze.mac.identity", account: String = "device-p256") -> KazeIdentity {
        if let raw = readFromKeychain(service: service, account: account),
           let key = try? P256.Signing.PrivateKey(rawRepresentation: raw) {
            return KazeIdentity(privateKey: key)
        }
        let fresh = P256.Signing.PrivateKey()
        let saved = saveToKeychain(data: fresh.rawRepresentation, service: service, account: account)
        if !saved {
            // Fallback for ad-hoc CLI/sandbox environments: restricted 0600 file in Application Support
            if let fallbackKey = loadOrSaveFallbackFile(defaultKey: fresh) {
                return KazeIdentity(privateKey: fallbackKey)
            }
        }
        return KazeIdentity(privateKey: fresh)
    }

    private static func readFromKeychain(service: String, account: String) -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data else { return nil }
        return data
    }

    @discardableResult
    private static func saveToKeychain(data: Data, service: String, account: String) -> Bool {
        let deleteQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(deleteQuery as CFDictionary)

        let addQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            kSecValueData as String: data
        ]
        return SecItemAdd(addQuery as CFDictionary, nil) == errSecSuccess
    }

    private static func loadOrSaveFallbackFile(defaultKey: P256.Signing.PrivateKey) -> P256.Signing.PrivateKey? {
        guard let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        let dir = appSupport.appendingPathComponent("KazeMac", isDirectory: true)
        let file = dir.appendingPathComponent("identity.key")
        if let data = try? Data(contentsOf: file),
           let key = try? P256.Signing.PrivateKey(rawRepresentation: data) {
            return key
        }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? defaultKey.rawRepresentation.write(to: file, options: [.atomic])
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        return defaultKey
    }
}

public enum KazeCrypto {
    public static func randomBytes(_ count: Int) -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        let status = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        if status != errSecSuccess {
            for i in 0..<count {
                bytes[i] = UInt8.random(in: 0...255)
            }
        }
        return Data(bytes)
    }

    public static func sha256(_ data: Data) -> Data {
        Data(SHA256.hash(data: data))
    }

    public static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    public static func formatShortFingerprint(_ hex: String) -> String {
        let prefix = String(hex.uppercased().prefix(16))
        var pairs: [String] = []
        var idx = prefix.startIndex
        while idx < prefix.endIndex {
            let next = prefix.index(idx, offsetBy: 2, limitedBy: prefix.endIndex) ?? prefix.endIndex
            pairs.append(String(prefix[idx..<next]))
            idx = next
        }
        return pairs.joined(separator: ":")
    }

    public static func constantTimeEqual(_ a: Data, _ b: Data) -> Bool {
        guard a.count == b.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<a.count {
            diff |= a[a.index(a.startIndex, offsetBy: i)] ^ b[b.index(b.startIndex, offsetBy: i)]
        }
        return diff == 0
    }

    /// Computes HMAC-SHA256 pairing proof so neither QR token nor 6-digit PIN is sent in cleartext.
    public static func pairingProof(secret: String, clientIdPub: Data, clientEphPub: Data, clientNonce: Data) -> Data {
        let key = SymmetricKey(data: Data(secret.utf8))
        var payload = Data("KAZE-PAIR-V1".utf8)
        payload.append(clientIdPub)
        payload.append(clientEphPub)
        payload.append(clientNonce)
        return Data(HMAC<SHA256>.authenticationCode(for: payload, using: key))
    }

    /// Deterministic 342-byte handshake transcript hash shared byte-for-byte with Android.
    public static func transcriptHash(
        clientIdPub: Data,
        clientEphPub: Data,
        clientNonce: Data,
        serverIdPub: Data,
        serverEphPub: Data,
        serverNonce: Data
    ) -> Data {
        var transcript = Data("KAZE-V1-TRANSCRIPT".utf8)
        transcript.append(clientIdPub)
        transcript.append(clientEphPub)
        transcript.append(clientNonce)
        transcript.append(serverIdPub)
        transcript.append(serverEphPub)
        transcript.append(serverNonce)
        return sha256(transcript)
    }

    public static func serverSignatureInput(transcriptHash: Data) -> Data {
        var data = Data("KAZE-V1-SERVER".utf8)
        data.append(transcriptHash)
        return data
    }

    public static func clientSignatureInput(transcriptHash: Data) -> Data {
        var data = Data("KAZE-V1-CLIENT".utf8)
        data.append(transcriptHash)
        return data
    }

    public static func verifyECDSA(publicKeyRaw: Data, signatureDER: Data, message: Data) throws -> Bool {
        guard let pubKey = try? P256.Signing.PublicKey(x963Representation: publicKeyRaw) else {
            throw KazeCryptoError.invalidPublicKey
        }
        guard let sig = try? P256.Signing.ECDSASignature(derRepresentation: signatureDER) else {
            return false
        }
        return pubKey.isValidSignature(sig, for: message)
    }

    public static func deriveSessionKeys(
        myEphPrivate: P256.KeyAgreement.PrivateKey,
        peerEphPublicRaw: Data,
        transcriptHash: Data
    ) throws -> (c2sKey: SymmetricKey, s2cKey: SymmetricKey) {
        guard let peerPub = try? P256.KeyAgreement.PublicKey(x963Representation: peerEphPublicRaw) else {
            throw KazeCryptoError.invalidPublicKey
        }
        let shared = try myEphPrivate.sharedSecretFromKeyAgreement(with: peerPub)
        let c2s = shared.hkdfDerivedSymmetricKey(
            using: SHA256.self,
            salt: transcriptHash,
            sharedInfo: Data("kaze-v1-c2s".utf8),
            outputByteCount: 32
        )
        let s2c = shared.hkdfDerivedSymmetricKey(
            using: SHA256.self,
            salt: transcriptHash,
            sharedInfo: Data("kaze-v1-s2c".utf8),
            outputByteCount: 32
        )
        return (c2s, s2c)
    }
}

/// Stateful directional AES-256-GCM cipher with strictly monotonic 64-bit counters and AAD.
public final class KazeSessionCipher: @unchecked Sendable {
    private let sendKey: SymmetricKey
    private let recvKey: SymmetricKey
    private let sendDir: KazeDirection
    private let recvDir: KazeDirection
    private var sendCounter: UInt64 = 0
    private var recvCounter: UInt64 = 0
    private let sendLock = NSLock()
    private let recvLock = NSLock()

    public init(c2sKey: SymmetricKey, s2cKey: SymmetricKey, isServer: Bool) {
        if isServer {
            self.sendKey = s2cKey
            self.recvKey = c2sKey
            self.sendDir = .serverToClient
            self.recvDir = .clientToServer
        } else {
            self.sendKey = c2sKey
            self.recvKey = s2cKey
            self.sendDir = .clientToServer
            self.recvDir = .serverToClient
        }
    }

    public func seal(_ plaintext: Data) throws -> Data {
        sendLock.lock()
        defer { sendLock.unlock() }
        guard sendCounter < UInt64.max else { throw KazeCryptoError.counterExhausted }
        let counter = sendCounter
        sendCounter += 1

        let nonceData = makeNonce(direction: sendDir, counter: counter)
        let aad = makeAAD(direction: sendDir, counter: counter)
        let nonce = try AES.GCM.Nonce(data: nonceData)
        let sealed = try AES.GCM.seal(plaintext, using: sendKey, nonce: nonce, authenticating: aad)
        var out = Data(capacity: sealed.ciphertext.count + sealed.tag.count)
        out.append(sealed.ciphertext)
        out.append(sealed.tag)
        return out
    }

    public func open(_ ciphertextAndTag: Data) throws -> Data {
        recvLock.lock()
        defer { recvLock.unlock() }
        guard ciphertextAndTag.count >= 16 else { throw KazeCryptoError.decryptionFailed }
        guard recvCounter < UInt64.max else { throw KazeCryptoError.counterExhausted }
        let counter = recvCounter
        recvCounter += 1

        let nonceData = makeNonce(direction: recvDir, counter: counter)
        let aad = makeAAD(direction: recvDir, counter: counter)
        let nonce = try AES.GCM.Nonce(data: nonceData)
        let ctLen = ciphertextAndTag.count - 16
        let ciphertext = ciphertextAndTag.prefix(ctLen)
        let tag = ciphertextAndTag.suffix(16)
        let box = try AES.GCM.SealedBox(nonce: nonce, ciphertext: ciphertext, tag: tag)
        do {
            return try AES.GCM.open(box, using: recvKey, authenticating: aad)
        } catch {
            throw KazeCryptoError.decryptionFailed
        }
    }

    private func makeNonce(direction: KazeDirection, counter: UInt64) -> Data {
        var data = Data(capacity: 12)
        data.append(contentsOf: [0x00, 0x00, 0x00, direction.rawValue])
        var be = counter.bigEndian
        withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
        return data
    }

    private func makeAAD(direction: KazeDirection, counter: UInt64) -> Data {
        var data = Data(capacity: 9)
        data.append(direction.rawValue)
        var be = counter.bigEndian
        withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
        return data
    }
}
