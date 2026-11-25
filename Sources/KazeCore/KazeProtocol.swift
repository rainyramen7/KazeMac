import Foundation

// MARK: - Handshake DTOs

public struct ClientHello: Codable, Sendable {
    public let version: Int
    public let deviceName: String
    public let clientIdPubB64: String
    public let clientEphPubB64: String
    public let clientNonceB64: String
    /// Optional HMAC-SHA256 proof bound to pairing token or 6-digit PIN (never sent in cleartext).
    public let pairingProofB64: String?

    public init(
        version: Int = 1,
        deviceName: String,
        clientIdPubB64: String,
        clientEphPubB64: String,
        clientNonceB64: String,
        pairingProofB64: String? = nil
    ) {
        self.version = version
        self.deviceName = deviceName
        self.clientIdPubB64 = clientIdPubB64
        self.clientEphPubB64 = clientEphPubB64
        self.clientNonceB64 = clientNonceB64
        self.pairingProofB64 = pairingProofB64
    }
}

public struct ServerHello: Codable, Sendable {
    public let version: Int
    public let deviceName: String
    public let serverIdPubB64: String
    public let serverEphPubB64: String
    public let serverNonceB64: String
    public let serverSigB64: String
    public let paired: Bool

    public init(
        version: Int = 1,
        deviceName: String,
        serverIdPubB64: String,
        serverEphPubB64: String,
        serverNonceB64: String,
        serverSigB64: String,
        paired: Bool
    ) {
        self.version = version
        self.deviceName = deviceName
        self.serverIdPubB64 = serverIdPubB64
        self.serverEphPubB64 = serverEphPubB64
        self.serverNonceB64 = serverNonceB64
        self.serverSigB64 = serverSigB64
        self.paired = paired
    }
}

public struct ClientAuth: Codable, Sendable {
    public let clientSigB64: String

    public init(clientSigB64: String) {
        self.clientSigB64 = clientSigB64
    }
}

public struct HandshakeReject: Codable, Sendable {
    public let error: String

    public init(error: String) {
        self.error = error
    }
}

// MARK: - Encrypted Application Frames

public enum KazeFrameType: UInt8, Sendable {
    case jsonControl = 0x01
    case fileChunk = 0x02
}

public struct KazeEnvelope: Codable, Sendable {
    public let type: String
    public let id: String
    public let text: String?
    public let fileName: String?
    public let mimeType: String?
    public let fileSize: Int64?
    public let sha256Hex: String?
    public let timestampMs: Int64?
    public let error: String?

    public init(
        type: String,
        id: String = UUID().uuidString,
        text: String? = nil,
        fileName: String? = nil,
        mimeType: String? = nil,
        fileSize: Int64? = nil,
        sha256Hex: String? = nil,
        timestampMs: Int64? = Int64(Date().timeIntervalSince1970 * 1000),
        error: String? = nil
    ) {
        self.type = type
        self.id = id
        self.text = text
        self.fileName = fileName
        self.mimeType = mimeType
        self.fileSize = fileSize
        self.sha256Hex = sha256Hex
        self.timestampMs = timestampMs
        self.error = error
    }
}

public enum KazeWireCodec {
    public static let maxFrameBytes: Int = 2 * 1024 * 1024 // 2 MB cap per frame

    public static func encodeLengthPrefixed(_ payload: Data) -> Data {
        var out = Data(capacity: 4 + payload.count)
        var len = UInt32(payload.count).bigEndian
        withUnsafeBytes(of: &len) { out.append(contentsOf: $0) }
        out.append(payload)
        return out
    }

    public static func encodeControlFrame(_ envelope: KazeEnvelope) throws -> Data {
        let json = try JSONEncoder().encode(envelope)
        var data = Data(capacity: 1 + json.count)
        data.append(KazeFrameType.jsonControl.rawValue)
        data.append(json)
        return data
    }

    public static func encodeFileChunkFrame(transferId: String, chunk: Data) -> Data {
        let idBytes = Data(transferId.utf8)
        var data = Data(capacity: 1 + 2 + idBytes.count + chunk.count)
        data.append(KazeFrameType.fileChunk.rawValue)
        var idLen = UInt16(idBytes.count).bigEndian
        withUnsafeBytes(of: &idLen) { data.append(contentsOf: $0) }
        data.append(idBytes)
        data.append(chunk)
        return data
    }

    public static func decodeFileChunkFrame(_ payload: Data) -> (transferId: String, chunk: Data)? {
        guard payload.count >= 3, payload[payload.startIndex] == KazeFrameType.fileChunk.rawValue else {
            return nil
        }
        let b0 = UInt16(payload[payload.startIndex + 1])
        let b1 = UInt16(payload[payload.startIndex + 2])
        let idLen = Int((b0 << 8) | b1)
        guard payload.count >= 3 + idLen else { return nil }
        let idStart = payload.startIndex + 3
        let idEnd = idStart + idLen
        guard let transferId = String(data: payload[idStart..<idEnd], encoding: .utf8) else {
            return nil
        }
        let chunk = Data(payload[idEnd...])
        return (transferId, chunk)
    }
}

// MARK: - QR Pairing URI & Ephemeral Pairing Session

public struct KazePairingPayload: Equatable, Sendable {
    public let host: String
    public let port: Int
    public let fingerprintHex: String
    public let tokenHex: String
    public let deviceName: String

    public init(host: String, port: Int, fingerprintHex: String, tokenHex: String, deviceName: String) {
        self.host = host
        self.port = port
        self.fingerprintHex = fingerprintHex.lowercased()
        self.tokenHex = tokenHex.lowercased()
        self.deviceName = deviceName
    }

    public func toURIString() -> String {
        var components = URLComponents()
        components.scheme = "kaze"
        components.host = "pair"
        components.queryItems = [
            URLQueryItem(name: "v", value: "1"),
            URLQueryItem(name: "h", value: host),
            URLQueryItem(name: "p", value: String(port)),
            URLQueryItem(name: "fp", value: fingerprintHex),
            URLQueryItem(name: "t", value: tokenHex),
            URLQueryItem(name: "n", value: deviceName)
        ]
        return components.string ?? ""
    }

    public static func parse(_ uri: String) -> KazePairingPayload? {
        guard let components = URLComponents(string: uri),
              components.scheme == "kaze",
              components.host == "pair",
              let items = components.queryItems else {
            return nil
        }
        let map = Dictionary(uniqueKeysWithValues: items.compactMap { item -> (String, String)? in
            guard let v = item.value else { return nil }
            return (item.name, v)
        })
        guard map["v"] == "1",
              let host = map["h"], !host.isEmpty,
              let portStr = map["p"], let port = Int(portStr), port > 0, port <= 65535,
              let fp = map["fp"], fp.count == 64,
              let token = map["t"], token.count >= 16,
              let name = map["n"], !name.isEmpty else {
            return nil
        }
        return KazePairingPayload(host: host, port: port, fingerprintHex: fp, tokenHex: token, deviceName: name)
    }
}

/// Manages a single-use 60-second pairing window with QR token + 6-digit PIN fallback (max 3 attempts).
public final class PairingSessionManager: @unchecked Sendable {
    public struct ActiveSession: Sendable {
        public let tokenHex: String
        public let pinCode: String
        public let expiresAt: Date
        public var failedAttempts: Int = 0
    }

    private let lock = NSLock()
    private var session: ActiveSession?
    public let ttlSeconds: TimeInterval
    public let maxAttempts: Int

    public init(ttlSeconds: TimeInterval = 60, maxAttempts: Int = 3) {
        self.ttlSeconds = ttlSeconds
        self.maxAttempts = maxAttempts
    }

    public func startSession(now: Date = Date()) -> ActiveSession {
        lock.lock()
        defer { lock.unlock() }
        let tokenBytes = KazeCrypto.randomBytes(16)
        let tokenHex = tokenBytes.map { String(format: "%02x", $0) }.joined()
        let pinInt = Int.random(in: 0..<1_000_000)
        let pinCode = String(format: "%06d", pinInt)
        let active = ActiveSession(tokenHex: tokenHex, pinCode: pinCode, expiresAt: now.addingTimeInterval(ttlSeconds))
        self.session = active
        return active
    }

    public func currentSession(now: Date = Date()) -> ActiveSession? {
        lock.lock()
        defer { lock.unlock() }
        guard let s = session, now < s.expiresAt, s.failedAttempts < maxAttempts else {
            session = nil
            return nil
        }
        return s
    }

    public func cancelSession() {
        lock.lock()
        defer { lock.unlock() }
        session = nil
    }

    /// Validates a client's HMAC pairing proof against either the active QR token or 6-digit PIN.
    /// Consumes the session immediately on success, or increments failure count (auto-expiring after maxAttempts).
    public func verifyAndConsume(
        proof: Data,
        clientIdPub: Data,
        clientEphPub: Data,
        clientNonce: Data,
        now: Date = Date()
    ) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard var s = session, now < s.expiresAt, s.failedAttempts < maxAttempts else {
            session = nil
            return false
        }
        let tokenExpected = KazeCrypto.pairingProof(
            secret: s.tokenHex,
            clientIdPub: clientIdPub,
            clientEphPub: clientEphPub,
            clientNonce: clientNonce
        )
        let pinExpected = KazeCrypto.pairingProof(
            secret: s.pinCode,
            clientIdPub: clientIdPub,
            clientEphPub: clientEphPub,
            clientNonce: clientNonce
        )
        if KazeCrypto.constantTimeEqual(proof, tokenExpected) || KazeCrypto.constantTimeEqual(proof, pinExpected) {
            session = nil
            return true
        }
        s.failedAttempts += 1
        if s.failedAttempts >= maxAttempts {
            session = nil
        } else {
            session = s
        }
        return false
    }
}
