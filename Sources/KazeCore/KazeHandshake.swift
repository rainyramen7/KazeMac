import CryptoKit
import Foundation

public struct HandshakeResult: Sendable {
    public let peerName: String
    public let peerFingerprintHex: String
    public let cipher: KazeSessionCipher
    public let wasNewPairing: Bool

    public init(peerName: String, peerFingerprintHex: String, cipher: KazeSessionCipher, wasNewPairing: Bool) {
        self.peerName = peerName
        self.peerFingerprintHex = peerFingerprintHex
        self.cipher = cipher
        self.wasNewPairing = wasNewPairing
    }
}

/// Server-side (macOS) state machine for the 3-step mutual-auth ephemeral P-256 handshake.
public final class KazeServerHandshake {
    private let identity: KazeIdentity
    private let serverDeviceName: String
    private let peerStore: TrustedPeerStore
    private let pairingManager: PairingSessionManager

    private var serverEphPriv: P256.KeyAgreement.PrivateKey?
    private var clientIdPub: Data?
    private var clientEphPub: Data?
    private var clientDeviceName: String = "Android"
    private var transcriptHash: Data?
    private var isNewPairing: Bool = false

    public init(
        identity: KazeIdentity,
        serverDeviceName: String,
        peerStore: TrustedPeerStore,
        pairingManager: PairingSessionManager
    ) {
        self.identity = identity
        self.serverDeviceName = serverDeviceName
        self.peerStore = peerStore
        self.pairingManager = pairingManager
    }

    /// Step 1 -> Step 2: Validates ClientHello (pinned peer OR active pairing proof) and builds ServerHello.
    public func handleClientHello(_ hello: ClientHello, now: Date = Date()) throws -> ServerHello {
        guard hello.version == 1 else {
            throw KazeCryptoError.handshakeFailed("Unsupported protocol version \(hello.version)")
        }
        guard let cIdPub = Data(base64Encoded: hello.clientIdPubB64), cIdPub.count == 65,
              let cEphPub = Data(base64Encoded: hello.clientEphPubB64), cEphPub.count == 65,
              let cNonce = Data(base64Encoded: hello.clientNonceB64), cNonce.count == 32 else {
            throw KazeCryptoError.handshakeFailed("Malformed ClientHello keys or nonce")
        }

        let clientFp = KazeCrypto.sha256Hex(cIdPub)
        let alreadyTrusted = peerStore.isTrusted(fingerprintHex: clientFp)

        if !alreadyTrusted {
            guard let proofB64 = hello.pairingProofB64,
                  let proof = Data(base64Encoded: proofB64),
                  pairingManager.verifyAndConsume(
                    proof: proof,
                    clientIdPub: cIdPub,
                    clientEphPub: cEphPub,
                    clientNonce: cNonce,
                    now: now
                  ) else {
                throw KazeCryptoError.handshakeFailed("Untrusted peer and invalid/expired pairing proof")
            }
            self.isNewPairing = true
        } else {
            self.isNewPairing = false
        }

        let sEphPriv = P256.KeyAgreement.PrivateKey()
        let sEphPub = sEphPriv.publicKey.x963Representation
        let sNonce = KazeCrypto.randomBytes(32)

        let tHash = KazeCrypto.transcriptHash(
            clientIdPub: cIdPub,
            clientEphPub: cEphPub,
            clientNonce: cNonce,
            serverIdPub: identity.publicKeyRaw,
            serverEphPub: sEphPub,
            serverNonce: sNonce
        )
        let sigInput = KazeCrypto.serverSignatureInput(transcriptHash: tHash)
        let serverSig = try identity.sign(data: sigInput)

        self.serverEphPriv = sEphPriv
        self.clientIdPub = cIdPub
        self.clientEphPub = cEphPub
        self.clientDeviceName = hello.deviceName.isEmpty ? "Android" : hello.deviceName
        self.transcriptHash = tHash

        return ServerHello(
            version: 1,
            deviceName: serverDeviceName,
            serverIdPubB64: identity.publicKeyRaw.base64EncodedString(),
            serverEphPubB64: sEphPub.base64EncodedString(),
            serverNonceB64: sNonce.base64EncodedString(),
            serverSigB64: serverSig.base64EncodedString(),
            paired: true
        )
    }

    /// Step 3: Verifies ClientAuth ECDSA signature, pins peer if newly paired, and derives AES-256-GCM cipher.
    public func handleClientAuth(_ auth: ClientAuth) throws -> HandshakeResult {
        guard let cIdPub = clientIdPub,
              let cEphPub = clientEphPub,
              let sEphPriv = serverEphPriv,
              let tHash = transcriptHash else {
            throw KazeCryptoError.handshakeFailed("Handshake state not initialized")
        }
        guard let sig = Data(base64Encoded: auth.clientSigB64) else {
            throw KazeCryptoError.invalidSignature
        }
        let expectedMsg = KazeCrypto.clientSignatureInput(transcriptHash: tHash)
        let valid = try KazeCrypto.verifyECDSA(publicKeyRaw: cIdPub, signatureDER: sig, message: expectedMsg)
        guard valid else {
            throw KazeCryptoError.invalidSignature
        }

        let keys = try KazeCrypto.deriveSessionKeys(
            myEphPrivate: sEphPriv,
            peerEphPublicRaw: cEphPub,
            transcriptHash: tHash
        )
        let peerFp = KazeCrypto.sha256Hex(cIdPub)
        if isNewPairing {
            peerStore.save(peer: TrustedPeer(deviceName: clientDeviceName, fingerprintHex: peerFp))
        }

        let cipher = KazeSessionCipher(c2sKey: keys.c2sKey, s2cKey: keys.s2cKey, isServer: true)
        return HandshakeResult(
            peerName: clientDeviceName,
            peerFingerprintHex: peerFp,
            cipher: cipher,
            wasNewPairing: isNewPairing
        )
    }
}

/// Client-side handshake helper (used in cross-verification tests and mirrors Android's Kotlin client byte-for-byte).
public final class KazeClientHandshake {
    private let identity: KazeIdentity
    private let deviceName: String
    private let expectedServerFingerprintHex: String?
    private let pairingSecret: String?

    private var clientEphPriv: P256.KeyAgreement.PrivateKey?
    private var clientNonce: Data?

    public init(
        identity: KazeIdentity,
        deviceName: String,
        expectedServerFingerprintHex: String?,
        pairingSecret: String? = nil
    ) {
        self.identity = identity
        self.deviceName = deviceName
        self.expectedServerFingerprintHex = expectedServerFingerprintHex?.lowercased()
        self.pairingSecret = pairingSecret
    }

    public func makeClientHello() -> ClientHello {
        let eph = P256.KeyAgreement.PrivateKey()
        let nonce = KazeCrypto.randomBytes(32)
        self.clientEphPriv = eph
        self.clientNonce = nonce

        let ephPub = eph.publicKey.x963Representation
        var proofB64: String? = nil
        if let secret = pairingSecret {
            let proof = KazeCrypto.pairingProof(
                secret: secret,
                clientIdPub: identity.publicKeyRaw,
                clientEphPub: ephPub,
                clientNonce: nonce
            )
            proofB64 = proof.base64EncodedString()
        }

        return ClientHello(
            version: 1,
            deviceName: deviceName,
            clientIdPubB64: identity.publicKeyRaw.base64EncodedString(),
            clientEphPubB64: ephPub.base64EncodedString(),
            clientNonceB64: nonce.base64EncodedString(),
            pairingProofB64: proofB64
        )
    }

    public func handleServerHello(_ hello: ServerHello) throws -> (ClientAuth, HandshakeResult) {
        guard let cEphPriv = clientEphPriv, let cNonce = clientNonce else {
            throw KazeCryptoError.handshakeFailed("ClientHello not created")
        }
        guard hello.version == 1 else {
            throw KazeCryptoError.handshakeFailed("Unsupported server version \(hello.version)")
        }
        guard let sIdPub = Data(base64Encoded: hello.serverIdPubB64), sIdPub.count == 65,
              let sEphPub = Data(base64Encoded: hello.serverEphPubB64), sEphPub.count == 65,
              let sNonce = Data(base64Encoded: hello.serverNonceB64), sNonce.count == 32,
              let sSig = Data(base64Encoded: hello.serverSigB64) else {
            throw KazeCryptoError.handshakeFailed("Malformed ServerHello")
        }

        let serverFp = KazeCrypto.sha256Hex(sIdPub)
        if let expected = expectedServerFingerprintHex, expected != serverFp {
            throw KazeCryptoError.handshakeFailed("Server fingerprint mismatch! Possible MITM.")
        }

        let tHash = KazeCrypto.transcriptHash(
            clientIdPub: identity.publicKeyRaw,
            clientEphPub: cEphPriv.publicKey.x963Representation,
            clientNonce: cNonce,
            serverIdPub: sIdPub,
            serverEphPub: sEphPub,
            serverNonce: sNonce
        )
        let serverMsg = KazeCrypto.serverSignatureInput(transcriptHash: tHash)
        let valid = try KazeCrypto.verifyECDSA(publicKeyRaw: sIdPub, signatureDER: sSig, message: serverMsg)
        guard valid else {
            throw KazeCryptoError.invalidSignature
        }

        let clientMsg = KazeCrypto.clientSignatureInput(transcriptHash: tHash)
        let clientSig = try identity.sign(data: clientMsg)
        let keys = try KazeCrypto.deriveSessionKeys(
            myEphPrivate: cEphPriv,
            peerEphPublicRaw: sEphPub,
            transcriptHash: tHash
        )
        let cipher = KazeSessionCipher(c2sKey: keys.c2sKey, s2cKey: keys.s2cKey, isServer: false)
        let result = HandshakeResult(
            peerName: hello.deviceName,
            peerFingerprintHex: serverFp,
            cipher: cipher,
            wasNewPairing: pairingSecret != nil
        )
        return (ClientAuth(clientSigB64: clientSig.base64EncodedString()), result)
    }
}
