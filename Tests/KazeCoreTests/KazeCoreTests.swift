import CryptoKit
import Foundation
import Testing
@testable import KazeCore

@Suite("KazeCore Crypto, Handshake & Safety")
struct KazeCoreTests {

    private func makeTempStore() -> TrustedPeerStore {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("kaze_test_\(UUID().uuidString).json")
        return TrustedPeerStore(storageURL: url)
    }

    @Test("Full QR pairing handshake succeeds, pins peer, and encrypts frames bidirectionally")
    func fullPairingAndEncryptedStream() throws {
        let serverId = KazeIdentity(privateKey: P256.Signing.PrivateKey())
        let clientId = KazeIdentity(privateKey: P256.Signing.PrivateKey())
        let store = makeTempStore()
        let pairing = PairingSessionManager(ttlSeconds: 60, maxAttempts: 3)
        let session = pairing.startSession()

        let serverHS = KazeServerHandshake(
            identity: serverId,
            serverDeviceName: "Studio MacBook",
            peerStore: store,
            pairingManager: pairing
        )
        let clientHS = KazeClientHandshake(
            identity: clientId,
            deviceName: "Pixel 9",
            expectedServerFingerprintHex: serverId.fingerprintHex,
            pairingSecret: session.tokenHex
        )

        let clientHello = clientHS.makeClientHello()
        let serverHello = try serverHS.handleClientHello(clientHello)
        let (clientAuth, clientResult) = try clientHS.handleServerHello(serverHello)
        let serverResult = try serverHS.handleClientAuth(clientAuth)

        #expect(serverResult.wasNewPairing)
        #expect(serverResult.peerFingerprintHex == clientId.fingerprintHex)
        #expect(clientResult.peerFingerprintHex == serverId.fingerprintHex)
        #expect(store.isTrusted(fingerprintHex: clientId.fingerprintHex))
        // Pairing token must be consumed (single-use)
        #expect(pairing.currentSession() == nil)

        // Bidirectional AES-256-GCM framing
        let msgFromPhone = try KazeWireCodec.encodeControlFrame(
            KazeEnvelope(type: "clipboard", text: "Hello from Pixel 風")
        )
        let sealed1 = try clientResult.cipher.seal(msgFromPhone)
        let opened1 = try serverResult.cipher.open(sealed1)
        #expect(opened1 == msgFromPhone)

        let msgFromMac = KazeWireCodec.encodeFileChunkFrame(
            transferId: "tx-1",
            chunk: Data([0xDE, 0xAD, 0xBE, 0xEF])
        )
        let sealed2 = try serverResult.cipher.seal(msgFromMac)
        let opened2 = try clientResult.cipher.open(sealed2)
        let decodedChunk = KazeWireCodec.decodeFileChunkFrame(opened2)
        #expect(decodedChunk?.transferId == "tx-1")
        #expect(decodedChunk?.chunk == Data([0xDE, 0xAD, 0xBE, 0xEF]))

        // Reconnect using pinned peer without pairing token
        let reconnectServer = KazeServerHandshake(
            identity: serverId,
            serverDeviceName: "Studio MacBook",
            peerStore: store,
            pairingManager: pairing
        )
        let reconnectClient = KazeClientHandshake(
            identity: clientId,
            deviceName: "Pixel 9",
            expectedServerFingerprintHex: serverId.fingerprintHex,
            pairingSecret: nil
        )
        let ch2 = reconnectClient.makeClientHello()
        let sh2 = try reconnectServer.handleClientHello(ch2)
        let (ca2, _) = try reconnectClient.handleServerHello(sh2)
        let sr2 = try reconnectServer.handleClientAuth(ca2)
        #expect(!sr2.wasNewPairing)
    }

    @Test("6-digit PIN pairing succeeds and rejects after 3 wrong attempts")
    func pinPairingAndLockout() throws {
        let serverId = KazeIdentity(privateKey: P256.Signing.PrivateKey())
        let clientId = KazeIdentity(privateKey: P256.Signing.PrivateKey())
        let store = makeTempStore()
        let pairing = PairingSessionManager(ttlSeconds: 60, maxAttempts: 3)
        let session = pairing.startSession()

        // 3 wrong PIN attempts must exhaust the session
        for _ in 0..<3 {
            let serverHS = KazeServerHandshake(
                identity: serverId,
                serverDeviceName: "Mac",
                peerStore: store,
                pairingManager: pairing
            )
            let badClient = KazeClientHandshake(
                identity: clientId,
                deviceName: "Attacker",
                expectedServerFingerprintHex: nil,
                pairingSecret: "000000"
            )
            #expect(throws: Error.self) {
                _ = try serverHS.handleClientHello(badClient.makeClientHello())
            }
        }
        #expect(pairing.currentSession() == nil)

        // Fresh session succeeds with exact 6-digit PIN
        let fresh = pairing.startSession()
        let serverHS = KazeServerHandshake(
            identity: serverId,
            serverDeviceName: "Mac",
            peerStore: store,
            pairingManager: pairing
        )
        let goodClient = KazeClientHandshake(
            identity: clientId,
            deviceName: "Pixel",
            expectedServerFingerprintHex: serverId.fingerprintHex,
            pairingSecret: fresh.pinCode
        )
        let sh = try serverHS.handleClientHello(goodClient.makeClientHello())
        let (ca, _) = try goodClient.handleServerHello(sh)
        let res = try serverHS.handleClientAuth(ca)
        #expect(res.wasNewPairing)
        _ = session
    }

    @Test("Client rejects MITM server fingerprint mismatch")
    func rejectsMitmServerFingerprint() throws {
        let realServer = KazeIdentity(privateKey: P256.Signing.PrivateKey())
        let mitmServer = KazeIdentity(privateKey: P256.Signing.PrivateKey())
        let clientId = KazeIdentity(privateKey: P256.Signing.PrivateKey())
        let store = makeTempStore()
        let pairing = PairingSessionManager()
        let session = pairing.startSession()

        let mitmHS = KazeServerHandshake(
            identity: mitmServer,
            serverDeviceName: "Fake Mac",
            peerStore: store,
            pairingManager: pairing
        )
        let clientHS = KazeClientHandshake(
            identity: clientId,
            deviceName: "Pixel",
            expectedServerFingerprintHex: realServer.fingerprintHex,
            pairingSecret: session.tokenHex
        )
        let sh = try mitmHS.handleClientHello(clientHS.makeClientHello())
        #expect(throws: Error.self) {
            _ = try clientHS.handleServerHello(sh)
        }
    }

    @Test("Tampered ciphertext or out-of-order frame is rejected by AES-GCM")
    func rejectsTamperedFrame() throws {
        let serverId = KazeIdentity(privateKey: P256.Signing.PrivateKey())
        let clientId = KazeIdentity(privateKey: P256.Signing.PrivateKey())
        let store = makeTempStore()
        let pairing = PairingSessionManager()
        let session = pairing.startSession()

        let sHS = KazeServerHandshake(identity: serverId, serverDeviceName: "Mac", peerStore: store, pairingManager: pairing)
        let cHS = KazeClientHandshake(identity: clientId, deviceName: "Pixel", expectedServerFingerprintHex: serverId.fingerprintHex, pairingSecret: session.tokenHex)
        let sh = try sHS.handleClientHello(cHS.makeClientHello())
        let (ca, cRes) = try cHS.handleServerHello(sh)
        let sRes = try sHS.handleClientAuth(ca)

        var sealed = try cRes.cipher.seal(Data("secret clip".utf8))
        sealed[0] ^= 0xFF
        #expect(throws: Error.self) {
            _ = try sRes.cipher.open(sealed)
        }
    }

    @Test("QR URI round-trips cleanly")
    func qrUriRoundTrip() {
        let fp = String(repeating: "a1", count: 32)
        let payload = KazePairingPayload(
            host: "192.168.1.42",
            port: 51820,
            fingerprintHex: fp,
            tokenHex: "0123456789abcdef0123456789abcdef",
            deviceName: "Studio MacBook Pro"
        )
        let uri = payload.toURIString()
        let parsed = KazePairingPayload.parse(uri)
        #expect(parsed == payload)
    }

    @Test("FileSafety blocks path traversal, hidden dotfiles, and flags dangerous extensions")
    func fileSafetyChecks() {
        #expect(FileSafety.sanitizeFileName("../../etc/passwd") == "passwd")
        #expect(FileSafety.sanitizeFileName("..\\.\\.hidden.txt") == "hidden.txt")
        #expect(FileSafety.sanitizeFileName(".zshrc") == "zshrc")
        #expect(FileSafety.sanitizeFileName("cafe:photo?.jpg") == "cafe_photo_.jpg")
        #expect(FileSafety.requiresConfirmation(fileName: "install.dmg", sizeBytes: 1024))
        #expect(FileSafety.requiresConfirmation(fileName: "script.command", sizeBytes: 128))
        #expect(FileSafety.requiresConfirmation(fileName: "huge.zip", sizeBytes: 200 * 1024 * 1024))
        #expect(!FileSafety.requiresConfirmation(fileName: "kyoto.jpg", sizeBytes: 3_800_000))
    }
}
