import AppKit
import CryptoKit
import Darwin
import Foundation
import KazeCore
import Network
import SwiftUI

public struct SessionBreezeItem: Identifiable, Sendable {
    public enum Direction: Sendable {
        case fromAndroid
        case toAndroid
    }

    public enum Kind: Sendable {
        case clipboard(text: String)
        case file(fileName: String, savedURL: URL?, sizeBytes: Int64, quarantinedTempURL: URL?)
    }

    public let id: String
    public let direction: Direction
    public let kind: Kind
    public let timestamp: Date
    public let badge: String
}

public struct QueuedOutboundItem: Identifiable, Sendable {
    public enum Payload: Sendable {
        case clipboard(text: String)
        case file(url: URL, fileName: String, sizeBytes: Int64)
    }

    public let id: String
    public let payload: Payload
    public let badge: String
    public let queuedAt: Date

    public init(id: String = UUID().uuidString, payload: Payload, badge: String, queuedAt: Date = Date()) {
        self.id = id
        self.payload = payload
        self.badge = badge
        self.queuedAt = queuedAt
    }
}

private final class IncomingFileTransfer {
    let id: String
    let originalName: String
    let sanitizedName: String
    let expectedSize: Int64
    let tempURL: URL
    let handle: FileHandle
    var hasher = SHA256()
    var bytesReceived: Int64 = 0

    init(id: String, originalName: String, expectedSize: Int64) throws {
        self.id = id
        self.originalName = originalName
        self.sanitizedName = FileSafety.sanitizeFileName(originalName)
        self.expectedSize = expectedSize
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("KazeIncoming", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        self.tempURL = tempDir.appendingPathComponent("\(UUID().uuidString)_\(sanitizedName)")
        FileManager.default.createFile(atPath: tempURL.path, contents: nil)
        self.handle = try FileHandle(forWritingTo: tempURL)
    }

    func append(_ chunk: Data) throws {
        hasher.update(data: chunk)
        try handle.write(contentsOf: chunk)
        bytesReceived += Int64(chunk.count)
    }

    func finish() -> String {
        try? handle.close()
        let digest = hasher.finalize()
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    func abort() {
        try? handle.close()
        try? FileManager.default.removeItem(at: tempURL)
    }
}

@MainActor
public final class KazeServer: ObservableObject {
    @Published public var isListening: Bool = false
    @Published public var listenPort: Int = 51820
    @Published public var localIPAddress: String = "127.0.0.1"
    @Published public var connectedPeerName: String? = nil
    @Published public var connectedPeerFingerprint: String? = nil
    @Published public var latencyMs: Int? = nil
    @Published public var statusBanner: String? = nil
    @Published public var statusIsError: Bool = false
    @Published public var transferProgress: Double? = nil
    @Published public var sessionHistory: [SessionBreezeItem] = []
    @Published public var outboundQueue: [QueuedOutboundItem] = []
    @Published public var trustedPeers: [TrustedPeer] = []
    @Published public var showJapaneseLabels: Bool = true
    @Published public var pulsePersimmon: Bool = false
    @Published public var clipboardDraft: String = ""
    @Published public var clipboardIsConcealed: Bool = false

    // Pairing UI State
    @Published public var activePairingURI: String? = nil
    @Published public var activePairingPin: String? = nil
    @Published public var pairingSecondsRemaining: Int = 0

    private var lastPasteboardChangeCount: Int = -1
    private var isDrainingQueue: Bool = false

    public let identity: KazeIdentity
    public let deviceName: String
    private let peerStore: TrustedPeerStore
    private let pairingManager = PairingSessionManager(ttlSeconds: 60, maxAttempts: 3)

    private var listener: NWListener?
    private let netQueue = DispatchQueue(label: "com.kaze.mac.network")
    private var activeConnection: NWConnection?
    private var activeCipher: KazeSessionCipher?
    private var incomingFiles: [String: IncomingFileTransfer] = [:]
    private var pairingTimer: Timer?
    private var pingTimer: Timer?
    private var lastPingSentAt: Date?
    private var hotkeyManager: GlobalHotkeyManager?

    public init() {
        self.identity = KazeIdentity.loadOrCreate()
        self.deviceName = Host.current().localizedName ?? "Mac"
        self.peerStore = TrustedPeerStore()
        self.trustedPeers = peerStore.allPeers()
        self.localIPAddress = Self.detectLANIPv4() ?? "127.0.0.1"

        self.hotkeyManager = GlobalHotkeyManager { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                ClipboardPreviewHUDController.shared.show(server: self)
            }
        }
        startServer()
    }

    public var isConnected: Bool {
        connectedPeerName != nil && activeCipher != nil
    }

    public func startServer() {
        stopServer()
        localIPAddress = Self.detectLANIPv4() ?? "127.0.0.1"

        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        params.includePeerToPeer = true

        do {
            let preferredPort = NWEndpoint.Port(rawValue: 51820)
            let nwListener: NWListener
            if let preferredPort, let bound = try? NWListener(using: params, on: preferredPort) {
                nwListener = bound
            } else {
                nwListener = try NWListener(using: params)
            }

            var txt = NWTXTRecord()
            txt["v"] = "1"
            txt["fp"] = String(identity.fingerprintHex.prefix(16))
            nwListener.service = NWListener.Service(name: deviceName, type: "_kaze._tcp", txtRecord: txt)

            nwListener.stateUpdateHandler = { [weak self] state in
                Task { @MainActor in
                    guard let self else { return }
                    switch state {
                    case .ready:
                        self.isListening = true
                        if let port = nwListener.port {
                            self.listenPort = Int(port.rawValue)
                        }
                    case .failed(let error):
                        self.isListening = false
                        self.showStatus("Listener failed: \(error.localizedDescription)", isError: true)
                    case .cancelled:
                        self.isListening = false
                    default:
                        break
                    }
                }
            }

            nwListener.newConnectionHandler = { [weak self] conn in
                Task { @MainActor in
                    self?.handleNewConnection(conn)
                }
            }

            nwListener.start(queue: netQueue)
            self.listener = nwListener
        } catch {
            showStatus("Unable to start Kaze server: \(error.localizedDescription)", isError: true)
        }
    }

    public func stopServer() {
        pingTimer?.invalidate()
        pingTimer = nil
        activeConnection?.cancel()
        activeConnection = nil
        activeCipher = nil
        listener?.cancel()
        listener = nil
        isListening = false
    }

    // MARK: - Pairing Window

    public func startPairingSession() {
        localIPAddress = Self.detectLANIPv4() ?? "127.0.0.1"
        let session = pairingManager.startSession()
        let payload = KazePairingPayload(
            host: localIPAddress,
            port: listenPort,
            fingerprintHex: identity.fingerprintHex,
            tokenHex: session.tokenHex,
            deviceName: deviceName
        )
        activePairingURI = payload.toURIString()
        activePairingPin = session.pinCode
        pairingSecondsRemaining = 60

        pairingTimer?.invalidate()
        pairingTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                if let active = self.pairingManager.currentSession() {
                    let rem = max(0, Int(ceil(active.expiresAt.timeIntervalSinceNow)))
                    self.pairingSecondsRemaining = rem
                } else {
                    self.cancelPairingSession()
                }
            }
        }
    }

    public func cancelPairingSession() {
        pairingManager.cancelSession()
        pairingTimer?.invalidate()
        pairingTimer = nil
        activePairingURI = nil
        activePairingPin = nil
        pairingSecondsRemaining = 0
    }

    public func forgetPeer(_ peer: TrustedPeer) {
        if connectedPeerFingerprint == peer.fingerprintHex {
            let env = KazeEnvelope(type: "unpair")
            sendEnvelope(env)
            disconnectActivePeer()
        }
        peerStore.remove(fingerprintHex: peer.fingerprintHex)
        trustedPeers = peerStore.allPeers()
        showStatus("Forgot \(peer.deviceName)", isError: false)
    }

    public func clearSessionHistory() {
        for item in sessionHistory {
            if case .file(_, _, _, let tempURL?) = item.kind {
                try? FileManager.default.removeItem(at: tempURL)
            }
        }
        sessionHistory.removeAll()
    }

    // MARK: - Outbound Manual Push

    public func refreshClipboardPreview(force: Bool = false) {
        let changeCount = NSPasteboard.general.changeCount
        if !force && changeCount == lastPasteboardChangeCount {
            return
        }
        lastPasteboardChangeCount = changeCount
        switch ClipboardGuard.readSafeString() {
        case .concealedBlocked:
            clipboardIsConcealed = true
            clipboardDraft = ""
        case .empty:
            clipboardIsConcealed = false
            clipboardDraft = ""
        case .text(let s):
            clipboardIsConcealed = false
            clipboardDraft = s
        }
    }

    public func pushTextToAndroid(_ rawText: String) {
        let text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            showStatus("Mac clipboard has no text to push", isError: true)
            return
        }
        let badge = text.hasPrefix("http://") || text.hasPrefix("https://") ? "URL" : "CLIP"
        if !isConnected {
            enqueueOutbound(QueuedOutboundItem(payload: .clipboard(text: text), badge: badge))
            triggerPersimmonPulse()
            showStatus("Queued for Phone (\(outboundQueue.count) pending)", isError: false)
            return
        }
        sendClipboardNow(text: text, badge: badge)
    }

    public func sendFileToAndroid(url: URL) {
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        let fileSize = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        let safeName = FileSafety.sanitizeFileName(url.lastPathComponent)
        let ext = url.pathExtension.uppercased()
        let badge = ext.isEmpty ? "FILE" : String(ext.prefix(4))

        if !isConnected {
            enqueueOutbound(QueuedOutboundItem(
                payload: .file(url: url, fileName: safeName, sizeBytes: fileSize),
                badge: badge
            ))
            triggerPersimmonPulse()
            showStatus("Queued \(safeName) (\(outboundQueue.count) pending)", isError: false)
            return
        }

        Task {
            _ = await sendFileNow(url: url)
        }
    }

    public func removeQueuedItem(id: String) {
        outboundQueue.removeAll { $0.id == id }
    }

    public func clearOutboundQueue() {
        outboundQueue.removeAll()
    }

    private func enqueueOutbound(_ item: QueuedOutboundItem) {
        outboundQueue.append(item)
        if outboundQueue.count > 25 {
            outboundQueue.removeFirst(outboundQueue.count - 25)
        }
    }

    private func sendClipboardNow(text: String, badge: String) {
        let env = KazeEnvelope(type: "clipboard", text: text)
        sendEnvelope(env)
        prependHistory(SessionBreezeItem(
            id: env.id,
            direction: .toAndroid,
            kind: .clipboard(text: text),
            timestamp: Date(),
            badge: badge
        ))
        triggerPersimmonPulse()
        showStatus("Pushed clipboard to \(connectedPeerName ?? "Android")", isError: false)
    }

    private func sendFileNow(url: URL) async -> Bool {
        guard isConnected else { return false }
        let scoped = url.startAccessingSecurityScopedResource()
        return await Task.detached(priority: .userInitiated) { [weak self] () -> Bool in
            defer {
                if scoped { url.stopAccessingSecurityScopedResource() }
            }
            guard let self else { return false }
            do {
                let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
                let fileSize = (attrs[.size] as? NSNumber)?.int64Value ?? 0
                let safeName = FileSafety.sanitizeFileName(url.lastPathComponent)
                let transferId = UUID().uuidString

                let startEnv = KazeEnvelope(
                    type: "file_start",
                    id: transferId,
                    fileName: safeName,
                    mimeType: Self.guessMimeType(for: url),
                    fileSize: fileSize
                )
                await MainActor.run {
                    self.transferProgress = 0.02
                    self.sendEnvelope(startEnv)
                }

                let handle = try FileHandle(forReadingFrom: url)
                defer { try? handle.close() }
                var hasher = SHA256()
                var sent: Int64 = 0
                let chunkSize = 64 * 1024

                while true {
                    let chunk = try handle.read(upToCount: chunkSize) ?? Data()
                    if chunk.isEmpty { break }
                    hasher.update(data: chunk)
                    let rawFrame = KazeWireCodec.encodeFileChunkFrame(transferId: transferId, chunk: chunk)
                    try await self.sendEncryptedRawFrame(rawFrame)
                    sent += Int64(chunk.count)
                    let progress = fileSize > 0 ? Double(sent) / Double(fileSize) : 1.0
                    await MainActor.run {
                        self.transferProgress = min(0.99, progress)
                    }
                }

                let totalSent = sent
                let shaHex = hasher.finalize().map { String(format: "%02x", $0) }.joined()
                let endEnv = KazeEnvelope(
                    type: "file_end",
                    id: transferId,
                    fileName: safeName,
                    fileSize: totalSent,
                    sha256Hex: shaHex
                )
                await MainActor.run {
                    self.sendEnvelope(endEnv)
                    self.transferProgress = nil
                    let ext = url.pathExtension.uppercased()
                    self.prependHistory(SessionBreezeItem(
                        id: transferId,
                        direction: .toAndroid,
                        kind: .file(fileName: safeName, savedURL: url, sizeBytes: totalSent, quarantinedTempURL: nil),
                        timestamp: Date(),
                        badge: ext.isEmpty ? "FILE" : String(ext.prefix(4))
                    ))
                    self.triggerPersimmonPulse()
                    self.showStatus("Sent \(safeName)", isError: false)
                }
                return true
            } catch {
                await MainActor.run {
                    self.transferProgress = nil
                    self.showStatus("File send failed: \(error.localizedDescription)", isError: true)
                }
                return false
            }
        }.value
    }

    private func drainOutboundQueueIfNeeded() {
        guard !isDrainingQueue, isConnected, !outboundQueue.isEmpty else { return }
        isDrainingQueue = true
        let initialCount = outboundQueue.count

        Task { @MainActor [weak self] in
            defer { self?.isDrainingQueue = false }
            // Brief settle pause after handshake so Android's receive loop is ready
            try? await Task.sleep(for: .milliseconds(160))

            var sentCount = 0
            while let self, self.isConnected, !self.outboundQueue.isEmpty {
                let next = self.outboundQueue.removeFirst()
                switch next.payload {
                case .clipboard(let text):
                    self.sendClipboardNow(text: text, badge: next.badge)
                    sentCount += 1
                    try? await Task.sleep(for: .milliseconds(100))

                case .file(let url, _, _):
                    let ok = await self.sendFileNow(url: url)
                    if ok {
                        sentCount += 1
                    } else if !self.isConnected {
                        // Connection dropped mid-transfer: keep item at front of queue for next reconnect
                        self.outboundQueue.insert(next, at: 0)
                        break
                    }
                }
            }

            if let self, sentCount > 0 {
                let label = sentCount == 1 ? "1 queued breeze" : "\(sentCount)/\(initialCount) queued breezes"
                self.showStatus("Delivered \(label) to \(self.connectedPeerName ?? "Phone")", isError: false)
            }
        }
    }

    public func approveQuarantinedFile(itemId: String) {
        guard let idx = sessionHistory.firstIndex(where: { $0.id == itemId }),
              case .file(let name, _, let size, let tempURL?) = sessionHistory[idx].kind else {
            return
        }
        do {
            let destDir = FileSafety.downloadsKazeDirectory()
            try FileManager.default.createDirectory(at: destDir, withIntermediateDirectories: true)
            let finalURL = FileSafety.uniqueDestinationURL(in: destDir, sanitizedName: name)
            try FileManager.default.moveItem(at: tempURL, to: finalURL)
            let updated = SessionBreezeItem(
                id: sessionHistory[idx].id,
                direction: .fromAndroid,
                kind: .file(fileName: finalURL.lastPathComponent, savedURL: finalURL, sizeBytes: size, quarantinedTempURL: nil),
                timestamp: sessionHistory[idx].timestamp,
                badge: sessionHistory[idx].badge
            )
            sessionHistory[idx] = updated
            showStatus("Saved to ~/Downloads/Kaze/\(finalURL.lastPathComponent)", isError: false)
        } catch {
            showStatus("Could not save file: \(error.localizedDescription)", isError: true)
        }
    }

    public func discardQuarantinedFile(itemId: String) {
        guard let idx = sessionHistory.firstIndex(where: { $0.id == itemId }),
              case .file(_, _, _, let tempURL?) = sessionHistory[idx].kind else {
            return
        }
        try? FileManager.default.removeItem(at: tempURL)
        sessionHistory.remove(at: idx)
        showStatus("Discarded quarantined file", isError: false)
    }

    // MARK: - Connection & Handshake

    private func handleNewConnection(_ connection: NWConnection) {
        connection.stateUpdateHandler = { [weak self] state in
            Task { @MainActor in
                guard let self else { return }
                switch state {
                case .ready:
                    self.performServerHandshake(on: connection)
                case .failed, .cancelled:
                    if self.activeConnection === connection {
                        self.disconnectActivePeer()
                    }
                default:
                    break
                }
            }
        }
        connection.start(queue: netQueue)
    }

    private func performServerHandshake(on connection: NWConnection) {
        let handshake = KazeServerHandshake(
            identity: identity,
            serverDeviceName: deviceName,
            peerStore: peerStore,
            pairingManager: pairingManager
        )

        readLengthPrefixedFrame(from: connection) { [weak self] result in
            Task { @MainActor in
                guard let self else { return }
                switch result {
                case .failure:
                    connection.cancel()
                case .success(let helloData):
                    do {
                        let clientHello = try JSONDecoder().decode(ClientHello.self, from: helloData)
                        let serverHello = try handshake.handleClientHello(clientHello)
                        let serverHelloBytes = try JSONEncoder().encode(serverHello)
                        self.writeLengthPrefixedFrame(serverHelloBytes, to: connection) { err in
                            if err != nil {
                                connection.cancel()
                                return
                            }
                            self.readLengthPrefixedFrame(from: connection) { authRes in
                                Task { @MainActor in
                                    switch authRes {
                                    case .failure:
                                        connection.cancel()
                                    case .success(let authData):
                                        do {
                                            let clientAuth = try JSONDecoder().decode(ClientAuth.self, from: authData)
                                            let hsResult = try handshake.handleClientAuth(clientAuth)
                                            self.promoteAuthenticatedConnection(connection, result: hsResult)
                                        } catch {
                                            connection.cancel()
                                            self.showStatus("Peer auth rejected", isError: true)
                                        }
                                    }
                                }
                            }
                        }
                    } catch {
                        if let rejectBytes = try? JSONEncoder().encode(HandshakeReject(error: error.localizedDescription)) {
                            self.writeLengthPrefixedFrame(rejectBytes, to: connection) { _ in
                                connection.cancel()
                            }
                        } else {
                            connection.cancel()
                        }
                        self.showStatus("Rejected untrusted peer", isError: true)
                    }
                }
            }
        }
    }

    private func promoteAuthenticatedConnection(_ connection: NWConnection, result: HandshakeResult) {
        if let existing = activeConnection, existing !== connection {
            existing.cancel()
        }
        activeConnection = connection
        activeCipher = result.cipher
        connectedPeerName = result.peerName
        connectedPeerFingerprint = result.peerFingerprintHex
        trustedPeers = peerStore.allPeers()

        if result.wasNewPairing {
            cancelPairingSession()
            showStatus("Paired & pinned \(result.peerName)", isError: false)
        } else {
            showStatus("Connected to \(result.peerName)", isError: false)
        }
        triggerPersimmonPulse()
        startKeepalivePing()
        receiveNextEncryptedFrame(on: connection, cipher: result.cipher)
        drainOutboundQueueIfNeeded()
    }

    private func disconnectActivePeer() {
        pingTimer?.invalidate()
        pingTimer = nil
        for (_, transfer) in incomingFiles {
            transfer.abort()
        }
        incomingFiles.removeAll()
        activeConnection?.cancel()
        activeConnection = nil
        activeCipher = nil
        connectedPeerName = nil
        connectedPeerFingerprint = nil
        latencyMs = nil
        transferProgress = nil
    }

    private func startKeepalivePing() {
        pingTimer?.invalidate()
        sendPing()
        pingTimer = Timer.scheduledTimer(withTimeInterval: 20.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.sendPing()
            }
        }
    }

    private func sendPing() {
        guard isConnected else { return }
        lastPingSentAt = Date()
        sendEnvelope(KazeEnvelope(type: "ping"))
    }

    // MARK: - Encrypted Framing Loop

    private func receiveNextEncryptedFrame(on connection: NWConnection, cipher: KazeSessionCipher) {
        readLengthPrefixedFrame(from: connection) { [weak self] result in
            Task { @MainActor in
                guard let self, self.activeConnection === connection else { return }
                switch result {
                case .failure:
                    self.disconnectActivePeer()
                case .success(let encrypted):
                    do {
                        let plaintext = try cipher.open(encrypted)
                        self.handleDecryptedFrame(plaintext)
                        self.receiveNextEncryptedFrame(on: connection, cipher: cipher)
                    } catch {
                        self.showStatus("Integrity error — dropped connection", isError: true)
                        self.disconnectActivePeer()
                    }
                }
            }
        }
    }

    private func handleDecryptedFrame(_ payload: Data) {
        guard let firstByte = payload.first,
              let frameType = KazeFrameType(rawValue: firstByte) else { return }

        switch frameType {
        case .jsonControl:
            let jsonBytes = payload.dropFirst()
            guard let env = try? JSONDecoder().decode(KazeEnvelope.self, from: jsonBytes) else { return }
            handleEnvelope(env)

        case .fileChunk:
            guard let decoded = KazeWireCodec.decodeFileChunkFrame(payload),
                  let transfer = incomingFiles[decoded.transferId] else { return }
            do {
                try transfer.append(decoded.chunk)
                if transfer.expectedSize > 0 {
                    transferProgress = min(0.99, Double(transfer.bytesReceived) / Double(transfer.expectedSize))
                }
            } catch {
                transfer.abort()
                incomingFiles.removeValue(forKey: decoded.transferId)
                transferProgress = nil
            }
        }
    }

    private func handleEnvelope(_ env: KazeEnvelope) {
        switch env.type {
        case "ping":
            sendEnvelope(KazeEnvelope(type: "pong", id: env.id))

        case "pong":
            if let sentAt = lastPingSentAt {
                latencyMs = max(1, Int(Date().timeIntervalSince(sentAt) * 1000))
            }

        case "clipboard":
            guard let text = env.text, !text.isEmpty else { return }
            ClipboardGuard.writeString(text)
            let badge = text.hasPrefix("http://") || text.hasPrefix("https://") ? "URL" : "CLIP"
            prependHistory(SessionBreezeItem(
                id: env.id,
                direction: .fromAndroid,
                kind: .clipboard(text: text),
                timestamp: Date(),
                badge: badge
            ))
            sendEnvelope(KazeEnvelope(type: "ack", id: env.id))
            triggerPersimmonPulse()
            showStatus("Copied breeze from \(connectedPeerName ?? "Android")", isError: false)

        case "file_start":
            guard let name = env.fileName else { return }
            let size = env.fileSize ?? 0
            do {
                let transfer = try IncomingFileTransfer(id: env.id, originalName: name, expectedSize: size)
                incomingFiles[env.id] = transfer
                transferProgress = 0.02
            } catch {
                showStatus("Failed to stage incoming file", isError: true)
            }

        case "file_end":
            guard let transfer = incomingFiles.removeValue(forKey: env.id) else { return }
            transferProgress = nil
            let computedHash = transfer.finish()
            if let expected = env.sha256Hex?.lowercased(), expected != computedHash {
                transfer.abort()
                showStatus("Rejected file: SHA-256 mismatch", isError: true)
                return
            }

            let needsConfirm = FileSafety.requiresConfirmation(
                fileName: transfer.sanitizedName,
                sizeBytes: transfer.bytesReceived
            )
            let ext = (transfer.sanitizedName as NSString).pathExtension.uppercased()
            let badge = ext.isEmpty ? "FILE" : String(ext.prefix(4))

            if needsConfirm {
                prependHistory(SessionBreezeItem(
                    id: env.id,
                    direction: .fromAndroid,
                    kind: .file(
                        fileName: transfer.sanitizedName,
                        savedURL: nil,
                        sizeBytes: transfer.bytesReceived,
                        quarantinedTempURL: transfer.tempURL
                    ),
                    timestamp: Date(),
                    badge: "HOLD"
                ))
                showStatus("Review \(transfer.sanitizedName) before saving", isError: true)
            } else {
                do {
                    let destDir = FileSafety.downloadsKazeDirectory()
                    try FileManager.default.createDirectory(at: destDir, withIntermediateDirectories: true)
                    let finalURL = FileSafety.uniqueDestinationURL(in: destDir, sanitizedName: transfer.sanitizedName)
                    try FileManager.default.moveItem(at: transfer.tempURL, to: finalURL)
                    prependHistory(SessionBreezeItem(
                        id: env.id,
                        direction: .fromAndroid,
                        kind: .file(
                            fileName: finalURL.lastPathComponent,
                            savedURL: finalURL,
                            sizeBytes: transfer.bytesReceived,
                            quarantinedTempURL: nil
                        ),
                        timestamp: Date(),
                        badge: badge
                    ))
                    sendEnvelope(KazeEnvelope(type: "ack", id: env.id))
                    triggerPersimmonPulse()
                    showStatus("Saved \(finalURL.lastPathComponent)", isError: false)
                } catch {
                    transfer.abort()
                    showStatus("Could not write ~/Downloads/Kaze", isError: true)
                }
            }

        case "unpair":
            if let fp = connectedPeerFingerprint {
                peerStore.remove(fingerprintHex: fp)
                trustedPeers = peerStore.allPeers()
            }
            disconnectActivePeer()
            showStatus("Phone unpaired", isError: false)

        default:
            break
        }
    }

    private func sendEnvelope(_ envelope: KazeEnvelope) {
        guard let conn = activeConnection, let cipher = activeCipher else { return }
        guard let raw = try? KazeWireCodec.encodeControlFrame(envelope),
              let sealed = try? cipher.seal(raw) else { return }
        writeLengthPrefixedFrame(sealed, to: conn) { _ in }
    }

    private func sendEncryptedRawFrame(_ raw: Data) async throws {
        let pair: (NWConnection, KazeSessionCipher)? = await MainActor.run {
            guard let c = self.activeConnection, let k = self.activeCipher else { return nil }
            return (c, k)
        }
        guard let (conn, cipher) = pair else {
            throw KazeCryptoError.handshakeFailed("Disconnected")
        }
        let sealed = try cipher.seal(raw)
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            writeLengthPrefixedFrame(sealed, to: conn) { err in
                if let err { cont.resume(throwing: err) }
                else { cont.resume() }
            }
        }
    }

    // MARK: - Low-level Length-Prefixed NWConnection I/O

    private nonisolated func readLengthPrefixedFrame(
        from connection: NWConnection,
        completion: @escaping @Sendable (Result<Data, Error>) -> Void
    ) {
        connection.receive(minimumIncompleteLength: 4, maximumLength: 4) { header, _, isComplete, error in
            if let error {
                completion(.failure(error))
                return
            }
            guard let header, header.count == 4 else {
                completion(.failure(KazeCryptoError.handshakeFailed(isComplete ? "EOF" : "Short header")))
                return
            }
            let len = header.withUnsafeBytes { ptr -> UInt32 in
                ptr.loadUnaligned(as: UInt32.self).bigEndian
            }
            let bodyLen = Int(len)
            guard bodyLen > 0, bodyLen <= KazeWireCodec.maxFrameBytes else {
                completion(.failure(KazeCryptoError.handshakeFailed("Invalid frame length \(bodyLen)")))
                return
            }
            connection.receive(minimumIncompleteLength: bodyLen, maximumLength: bodyLen) { body, _, _, err in
                if let err {
                    completion(.failure(err))
                    return
                }
                guard let body, body.count == bodyLen else {
                    completion(.failure(KazeCryptoError.handshakeFailed("Truncated frame")))
                    return
                }
                completion(.success(body))
            }
        }
    }

    private nonisolated func writeLengthPrefixedFrame(
        _ payload: Data,
        to connection: NWConnection,
        completion: @escaping @Sendable (Error?) -> Void
    ) {
        let framed = KazeWireCodec.encodeLengthPrefixed(payload)
        connection.send(content: framed, completion: .contentProcessed { err in
            completion(err)
        })
    }

    // MARK: - UI Helpers

    private func prependHistory(_ item: SessionBreezeItem) {
        sessionHistory.insert(item, at: 0)
        if sessionHistory.count > 12 {
            sessionHistory = Array(sessionHistory.prefix(12))
        }
    }

    private func triggerPersimmonPulse() {
        pulsePersimmon = true
        Task {
            try? await Task.sleep(for: .seconds(1.8))
            pulsePersimmon = false
        }
    }

    private func showStatus(_ msg: String, isError: Bool) {
        statusBanner = msg
        statusIsError = isError
        Task {
            try? await Task.sleep(for: .seconds(4))
            if statusBanner == msg {
                statusBanner = nil
            }
        }
    }

    public static func detectLANIPv4() -> String? {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let firstAddr = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }

        var fallback: String?
        var ptr: UnsafeMutablePointer<ifaddrs>? = firstAddr
        while let current = ptr {
            let flags = Int32(current.pointee.ifa_flags)
            let isUp = (flags & IFF_UP) != 0
            let isLoopback = (flags & IFF_LOOPBACK) != 0
            if isUp && !isLoopback, let addr = current.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) {
                var hostBuffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(
                    addr,
                    socklen_t(addr.pointee.sa_len),
                    &hostBuffer,
                    socklen_t(hostBuffer.count),
                    nil,
                    0,
                    NI_NUMERICHOST
                ) == 0 {
                    let ip = String(cString: hostBuffer)
                    let iface = String(cString: current.pointee.ifa_name)
                    if iface == "en0" {
                        return ip
                    }
                    if fallback == nil && iface.hasPrefix("en") {
                        fallback = ip
                    }
                }
            }
            ptr = current.pointee.ifa_next
        }
        return fallback
    }

    private nonisolated static func guessMimeType(for url: URL) -> String {
        switch url.pathExtension.lowercased() {
        case "jpg", "jpeg": return "image/jpeg"
        case "png": return "image/png"
        case "webp": return "image/webp"
        case "pdf": return "application/pdf"
        case "txt", "md": return "text/plain"
        case "mp4": return "video/mp4"
        default: return "application/octet-stream"
        }
    }
}
