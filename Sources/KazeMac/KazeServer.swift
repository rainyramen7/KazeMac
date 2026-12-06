import AppKit
import CryptoKit
import Darwin
import Foundation
import KazeCore
import Network
import Observation
import ServiceManagement
import SwiftUI
import SystemConfiguration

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
    public let peerName: String

    public init(
        id: String,
        direction: Direction,
        kind: Kind,
        timestamp: Date,
        badge: String,
        peerName: String = "Phone"
    ) {
        self.id = id
        self.direction = direction
        self.kind = kind
        self.timestamp = timestamp
        self.badge = badge
        self.peerName = peerName
    }
}

public struct QueuedOutboundItem: Identifiable, Sendable {
    public enum Payload: Sendable {
        case clipboard(text: String)
        case file(url: URL, fileName: String, sizeBytes: Int64)
    }

    public let id: String
    public let targetFingerprintHex: String
    public let targetDeviceName: String
    public let payload: Payload
    public let badge: String
    public let queuedAt: Date

    public init(
        id: String = UUID().uuidString,
        targetFingerprintHex: String,
        targetDeviceName: String,
        payload: Payload,
        badge: String,
        queuedAt: Date = Date()
    ) {
        self.id = id
        self.targetFingerprintHex = targetFingerprintHex.lowercased()
        self.targetDeviceName = targetDeviceName
        self.payload = payload
        self.badge = badge
        self.queuedAt = queuedAt
    }
}

private final class IncomingFileTransfer: @unchecked Sendable {
    let id: String
    let originalName: String
    let sanitizedName: String
    let expectedSize: Int64
    let tempURL: URL
    let handle: FileHandle
    private var hasher = SHA256()
    private(set) var bytesReceived: Int64 = 0
    private var lastReportedProgress: Double = 0
    private var lastReportedAt: CFAbsoluteTime = 0
    private var isClosed: Bool = false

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

    /// Appends a raw slice without extra copies and returns a throttled progress value (every >=2% or >=80ms).
    func append(_ chunk: Data) throws -> Double? {
        hasher.update(data: chunk)
        try handle.write(contentsOf: chunk)
        bytesReceived += Int64(chunk.count)
        guard expectedSize > 0 else { return nil }
        let progress = min(0.99, Double(bytesReceived) / Double(expectedSize))
        let now = CFAbsoluteTimeGetCurrent()
        if progress - lastReportedProgress >= 0.02 || now - lastReportedAt >= 0.08 {
            lastReportedProgress = progress
            lastReportedAt = now
            return progress
        }
        return nil
    }

    func finish() -> String {
        if !isClosed {
            try? handle.close()
            isClosed = true
        }
        let digest = hasher.finalize()
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    func abort() {
        if !isClosed {
            try? handle.close()
            isClosed = true
        }
        try? FileManager.default.removeItem(at: tempURL)
    }
}

/// Active authenticated session for a single connected Android phone.
/// File chunk writes and AES-GCM decryption happen on KazeServer's background netQueue to keep MainActor free.
private final class PeerSession: @unchecked Sendable {
    let fingerprintHex: String
    let deviceName: String
    let connection: NWConnection
    let cipher: KazeSessionCipher
    var lastPingSentAt: Date?
    var isDrainingQueue: Bool = false

    private let filesLock = NSLock()
    private var incomingFiles: [String: IncomingFileTransfer] = [:]
    private var isTornDown: Bool = false

    init(fingerprintHex: String, deviceName: String, connection: NWConnection, cipher: KazeSessionCipher) {
        self.fingerprintHex = fingerprintHex.lowercased()
        self.deviceName = deviceName
        self.connection = connection
        self.cipher = cipher
    }

    func startIncomingFile(_ transfer: IncomingFileTransfer) -> Bool {
        filesLock.lock()
        defer { filesLock.unlock() }
        if let existing = incomingFiles.removeValue(forKey: transfer.id) {
            existing.abort()
        }
        guard incomingFiles.count < 4 else {
            transfer.abort()
            return false
        }
        incomingFiles[transfer.id] = transfer
        return true
    }

    func appendIncomingChunk(transferId: String, chunk: Data) -> Result<Double?, Error>? {
        filesLock.lock()
        guard let transfer = incomingFiles[transferId] else {
            filesLock.unlock()
            return nil
        }
        filesLock.unlock()
        do {
            let throttledProgress = try transfer.append(chunk)
            return .success(throttledProgress)
        } catch {
            removeIncomingFile(id: transferId)?.abort()
            return .failure(error)
        }
    }

    func removeIncomingFile(id: String) -> IncomingFileTransfer? {
        filesLock.lock()
        defer { filesLock.unlock() }
        return incomingFiles.removeValue(forKey: id)
    }

    func teardown() {
        filesLock.lock()
        if isTornDown {
            filesLock.unlock()
            return
        }
        isTornDown = true
        let activeTransfers = Array(incomingFiles.values)
        incomingFiles.removeAll()
        filesLock.unlock()
        for transfer in activeTransfers {
            transfer.abort()
        }
        connection.stateUpdateHandler = nil
        connection.cancel()
    }
}

@MainActor
@Observable
public final class KazeServer {
    public static let maxClipboardBytes = 512 * 1024 // 512 KB cap

    public var isListening: Bool = false
    public var listenPort: Int = 51820
    public var localIPAddress: String = "127.0.0.1"
    public var connectedFingerprints: Set<String> = []
    public var peerLatencies: [String: Int] = [:]
    public var selectedTargetFingerprint: String? = nil
    public var statusBanner: String? = nil
    public var statusIsError: Bool = false
    public var transferProgress: Double? = nil
    public var sessionHistory: [SessionBreezeItem] = []
    public var outboundQueue: [QueuedOutboundItem] = []
    public var trustedPeers: [TrustedPeer] = []
    public var showJapaneseLabels: Bool = true
    public var launchAtLogin: Bool = false
    public var pulsePersimmon: Bool = false
    public var clipboardDraft: String = ""
    public var clipboardIsConcealed: Bool = false
    public var clipboardOversizedBytes: Int? = nil

    // Pairing UI State
    public var activePairingURI: String? = nil
    public var activePairingPin: String? = nil
    public var pairingSecondsRemaining: Int = 0

    @ObservationIgnored private var lastPasteboardChangeCount: Int = -1
    @ObservationIgnored private var pulseResetTask: Task<Void, Never>?
    @ObservationIgnored private var statusResetTask: Task<Void, Never>?

    @ObservationIgnored public private(set) var identity: KazeIdentity?
    @ObservationIgnored public let deviceName: String
    @ObservationIgnored private let peerStore: TrustedPeerStore
    @ObservationIgnored private let pairingManager = PairingSessionManager(ttlSeconds: 60, maxAttempts: 3)

    @ObservationIgnored private var listener: NWListener?
    @ObservationIgnored private var pathMonitor: NWPathMonitor?
    @ObservationIgnored private var wakeObserver: NSObjectProtocol?
    @ObservationIgnored private var listenerRestartTask: Task<Void, Never>?
    @ObservationIgnored private let netQueue = DispatchQueue(label: "com.kaze.mac.network", qos: .userInitiated)
    @ObservationIgnored private let netQueueEncoder = JSONEncoder()
    @ObservationIgnored private let netQueueDecoder = JSONDecoder()
    @ObservationIgnored private var sessions: [String: PeerSession] = [:]
    @ObservationIgnored private var pairingTimer: Timer?
    @ObservationIgnored private var sharedKeepaliveTimer: Timer?
    @ObservationIgnored private var hotkeyManager: GlobalHotkeyManager?

    public init() {
        // Never allow macOS Automatic/Sudden Termination to silently kill the menu-bar listener
        ProcessInfo.processInfo.disableAutomaticTermination("KazeMac menu-bar listener")
        ProcessInfo.processInfo.disableSuddenTermination()

        self.deviceName = Self.fastComputerName()
        self.peerStore = TrustedPeerStore()
        self.trustedPeers = peerStore.allPeers()
        self.selectedTargetFingerprint = self.trustedPeers.first?.fingerprintHex
        self.localIPAddress = Self.detectLANIPv4() ?? "127.0.0.1"
        self.launchAtLogin = (SMAppService.mainApp.status == .enabled)

        self.hotkeyManager = GlobalHotkeyManager { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                ClipboardPreviewHUDController.shared.show(server: self)
            }
        }

        installWakeAndNetworkObservers()

        // Load Keychain identity & sweep stale temp files off the main thread so launch never stalls
        Task { @MainActor [weak self] in
            let loadedIdentity = await Task.detached(priority: .userInitiated) {
                Self.sweepStaleIncomingTempDir()
                return KazeIdentity.loadOrCreate()
            }.value
            guard let self else { return }
            self.identity = loadedIdentity
            self.startServer()
        }
    }

    public func toggleLaunchAtLogin() {
        do {
            if launchAtLogin {
                try SMAppService.mainApp.unregister()
                launchAtLogin = false
                showStatus("Launch at Login disabled", isError: false)
            } else {
                try SMAppService.mainApp.register()
                launchAtLogin = (SMAppService.mainApp.status == .enabled)
                if launchAtLogin {
                    showStatus("Launch at Login enabled", isError: false)
                } else {
                    showStatus("Approve Kaze in System Settings → Login Items", isError: false)
                }
            }
        } catch {
            launchAtLogin = (SMAppService.mainApp.status == .enabled)
            showStatus("Login item error: \(error.localizedDescription)", isError: true)
        }
    }

    private func installWakeAndNetworkObservers() {
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                // Refresh LAN IP after sleep/wake and re-bind listener + Bonjour if needed
                let freshIP = Self.detectLANIPv4() ?? "127.0.0.1"
                let ipChanged = (freshIP != self.localIPAddress)
                self.localIPAddress = freshIP
                if self.identity != nil && (!self.isListening || ipChanged) {
                    self.startServer()
                }
            }
        }

        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            guard path.status == .satisfied else { return }
            Task { @MainActor in
                guard let self else { return }
                let freshIP = Self.detectLANIPv4() ?? "127.0.0.1"
                if freshIP != self.localIPAddress {
                    self.localIPAddress = freshIP
                    if self.identity != nil && !self.isListening {
                        self.startServer()
                    }
                } else if self.identity != nil && !self.isListening {
                    self.startServer()
                }
            }
        }
        monitor.start(queue: netQueue)
        self.pathMonitor = monitor
    }

    // MARK: - Multi-Phone Target Selection Helpers

    public var connectedCount: Int {
        connectedFingerprints.count
    }

    public var selectedTargetPeer: TrustedPeer? {
        if let fp = selectedTargetFingerprint,
           let peer = trustedPeers.first(where: { $0.fingerprintHex == fp }) {
            return peer
        }
        if let liveFp = connectedFingerprints.first,
           let peer = trustedPeers.first(where: { $0.fingerprintHex == liveFp }) {
            return peer
        }
        return trustedPeers.first
    }

    public var isSelectedTargetConnected: Bool {
        guard let fp = selectedTargetPeer?.fingerprintHex else { return false }
        return sessions[fp] != nil
    }

    public var selectedTargetName: String {
        guard let peer = selectedTargetPeer else { return "Phone" }
        return displayName(for: peer)
    }

    public var selectedTargetLatencyMs: Int? {
        guard let fp = selectedTargetPeer?.fingerprintHex else { return nil }
        return peerLatencies[fp]
    }

    public func isPeerConnected(_ fingerprintHex: String) -> Bool {
        connectedFingerprints.contains(fingerprintHex.lowercased())
    }

    public func queuedCount(for fingerprintHex: String) -> Int {
        let lower = fingerprintHex.lowercased()
        return outboundQueue.filter { $0.targetFingerprintHex == lower }.count
    }

    /// Disambiguates two paired phones with identical model names using the first 4 hex chars of their P-256 fingerprint.
    public func displayName(for peer: TrustedPeer) -> String {
        let sameNameCount = trustedPeers.filter { $0.deviceName == peer.deviceName }.count
        if sameNameCount > 1 {
            let suffix = String(peer.fingerprintHex.prefix(4)).uppercased()
            return "\(peer.deviceName) · \(suffix)"
        }
        return peer.deviceName
    }

    public func selectTargetPeer(_ fingerprintHex: String) {
        let lower = fingerprintHex.lowercased()
        guard trustedPeers.contains(where: { $0.fingerprintHex == lower }) else { return }
        selectedTargetFingerprint = lower
    }

    private func syncSelectedTarget() {
        if let fp = selectedTargetFingerprint,
           trustedPeers.contains(where: { $0.fingerprintHex == fp }) {
            return
        }
        if let liveFp = connectedFingerprints.first {
            selectedTargetFingerprint = liveFp
        } else {
            selectedTargetFingerprint = trustedPeers.first?.fingerprintHex
        }
    }

    // MARK: - Server Lifecycle

    public func startServer() {
        guard let identity else { return }
        stopServer()
        localIPAddress = Self.detectLANIPv4() ?? "127.0.0.1"

        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        // Android uses standard LAN Wi-Fi/Ethernet; keep Apple AWDL peer-to-peer and cellular off for battery life.
        params.includePeerToPeer = false
        params.prohibitedInterfaceTypes = [.cellular]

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

            nwListener.stateUpdateHandler = { [weak self, weak nwListener] state in
                Task { @MainActor in
                    guard let self else { return }
                    switch state {
                    case .ready:
                        self.isListening = true
                        if let port = nwListener?.port {
                            self.listenPort = Int(port.rawValue)
                        }
                    case .failed(let error):
                        self.isListening = false
                        nwListener?.stateUpdateHandler = nil
                        nwListener?.newConnectionHandler = nil
                        self.showStatus("Listener failed: \(error.localizedDescription)", isError: true)
                        // Automatically recover listener after transient network/sleep failure
                        self.listenerRestartTask?.cancel()
                        self.listenerRestartTask = Task { [weak self] in
                            try? await Task.sleep(for: .seconds(2))
                            guard !Task.isCancelled, let self, !self.isListening else { return }
                            self.startServer()
                        }
                    case .cancelled:
                        self.isListening = false
                        nwListener?.stateUpdateHandler = nil
                        nwListener?.newConnectionHandler = nil
                    default:
                        break
                    }
                }
            }

            nwListener.newConnectionHandler = { [weak self] conn in
                self?.handleNewConnection(conn, identity: identity)
            }

            nwListener.start(queue: netQueue)
            self.listener = nwListener
        } catch {
            showStatus("Unable to start Kaze server: \(error.localizedDescription)", isError: true)
        }
    }

    public func stopServer() {
        cancelPairingSession()
        sharedKeepaliveTimer?.invalidate()
        sharedKeepaliveTimer = nil
        for (_, session) in sessions {
            session.teardown()
        }
        sessions.removeAll()
        connectedFingerprints.removeAll()
        peerLatencies.removeAll()
        listener?.stateUpdateHandler = nil
        listener?.newConnectionHandler = nil
        listener?.cancel()
        listener = nil
        isListening = false
    }

    // MARK: - Pairing Window

    public func startPairingSession() {
        guard let identity else {
            showStatus("Waiting for Mac Keychain identity...", isError: true)
            return
        }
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
        let timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                if let active = self.pairingManager.currentSession() {
                    let rem = max(0, Int(ceil(active.expiresAt.timeIntervalSinceNow)))
                    if self.pairingSecondsRemaining != rem {
                        self.pairingSecondsRemaining = rem
                    }
                } else {
                    self.cancelPairingSession()
                }
            }
        }
        timer.tolerance = 0.2
        pairingTimer = timer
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
        let fp = peer.fingerprintHex.lowercased()
        if let session = sessions.removeValue(forKey: fp) {
            connectedFingerprints.remove(fp)
            peerLatencies.removeValue(forKey: fp)
            if sessions.isEmpty {
                sharedKeepaliveTimer?.invalidate()
                sharedKeepaliveTimer = nil
                transferProgress = nil
            }
            // Flush the unpair control frame on netQueue before tearing down the socket
            sendEnvelope(KazeEnvelope(type: "unpair"), on: session) {
                session.teardown()
            }
        }
        outboundQueue.removeAll { $0.targetFingerprintHex == fp }
        peerStore.remove(fingerprintHex: fp)
        trustedPeers = peerStore.allPeers()
        syncSelectedTarget()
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

    // MARK: - Outbound Manual Push & Per-Phone Queue

    public func refreshClipboardPreview(force: Bool = false) {
        let changeCount = NSPasteboard.general.changeCount
        if !force && changeCount == lastPasteboardChangeCount {
            return
        }
        lastPasteboardChangeCount = changeCount
        switch ClipboardGuard.readSafeString(maxBytes: Self.maxClipboardBytes) {
        case .concealedBlocked:
            clipboardIsConcealed = true
            clipboardOversizedBytes = nil
            clipboardDraft = ""
        case .oversized(let bytes):
            clipboardIsConcealed = false
            clipboardOversizedBytes = bytes
            clipboardDraft = ""
        case .empty:
            clipboardIsConcealed = false
            clipboardOversizedBytes = nil
            clipboardDraft = ""
        case .text(let s):
            clipboardIsConcealed = false
            clipboardOversizedBytes = nil
            clipboardDraft = s
        }
    }

    public func pushTextToAndroid(_ rawText: String) {
        let text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            showStatus("Mac clipboard has no text to push", isError: true)
            return
        }
        guard text.utf8.count <= Self.maxClipboardBytes else {
            showStatus("Clipboard text exceeds 512 KB limit — drop as file instead", isError: true)
            return
        }
        guard let target = selectedTargetPeer else {
            showStatus("Pair an Android phone first (QR)", isError: true)
            return
        }

        let badge = text.hasPrefix("http://") || text.hasPrefix("https://") ? "URL" : "CLIP"
        let targetName = displayName(for: target)

        guard let session = sessions[target.fingerprintHex] else {
            enqueueOutbound(QueuedOutboundItem(
                targetFingerprintHex: target.fingerprintHex,
                targetDeviceName: targetName,
                payload: .clipboard(text: text),
                badge: badge
            ))
            triggerPersimmonPulse()
            let pending = queuedCount(for: target.fingerprintHex)
            showStatus("Queued for \(targetName) (\(pending) pending)", isError: false)
            return
        }

        sendClipboardNow(text: text, badge: badge, to: session, displayTarget: targetName)
    }

    public func sendFileToAndroid(url: URL) {
        guard let target = selectedTargetPeer else {
            showStatus("Pair an Android phone first (QR)", isError: true)
            return
        }

        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        let fileSize = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        let safeName = FileSafety.sanitizeFileName(url.lastPathComponent)
        let ext = url.pathExtension.uppercased()
        let badge = ext.isEmpty ? "FILE" : String(ext.prefix(4))
        let targetName = displayName(for: target)

        guard let session = sessions[target.fingerprintHex] else {
            enqueueOutbound(QueuedOutboundItem(
                targetFingerprintHex: target.fingerprintHex,
                targetDeviceName: targetName,
                payload: .file(url: url, fileName: safeName, sizeBytes: fileSize),
                badge: badge
            ))
            triggerPersimmonPulse()
            let pending = queuedCount(for: target.fingerprintHex)
            showStatus("Queued \(safeName) for \(targetName) (\(pending) pending)", isError: false)
            return
        }

        Task {
            _ = await sendFileNow(url: url, to: session, displayTarget: targetName)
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

    private func sendClipboardNow(text: String, badge: String, to session: PeerSession, displayTarget: String) {
        let env = KazeEnvelope(type: "clipboard", text: text)
        sendEnvelope(env, on: session)
        prependHistory(SessionBreezeItem(
            id: env.id,
            direction: .toAndroid,
            kind: .clipboard(text: text),
            timestamp: Date(),
            badge: badge,
            peerName: displayTarget
        ))
        triggerPersimmonPulse()
        showStatus("Pushed clipboard to \(displayTarget)", isError: false)
    }

    private func sendFileNow(url: URL, to session: PeerSession, displayTarget: String) async -> Bool {
        let targetFp = session.fingerprintHex
        guard sessions[targetFp] === session else { return false }
        let connection = session.connection
        let cipher = session.cipher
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
                let startRaw = try KazeWireCodec.encodeControlFrame(startEnv)
                try await self.sendEncryptedFrameDirect(startRaw, on: connection, cipher: cipher)
                await MainActor.run {
                    self.transferProgress = 0.02
                }

                let handle = try FileHandle(forReadingFrom: url)
                defer { try? handle.close() }
                var hasher = SHA256()
                var sent: Int64 = 0
                var lastProgressReported: Double = 0.02
                var lastProgressAt = CFAbsoluteTimeGetCurrent()
                let chunkSize = 64 * 1024

                while true {
                    let prepared: (frame: Data, count: Int)? = try autoreleasepool {
                        let chunk = try handle.read(upToCount: chunkSize) ?? Data()
                        if chunk.isEmpty { return nil }
                        hasher.update(data: chunk)
                        let rawFrame = KazeWireCodec.encodeFileChunkFrame(transferId: transferId, chunk: chunk)
                        return (rawFrame, chunk.count)
                    }
                    guard let prepared else { break }
                    try await self.sendEncryptedFrameDirect(prepared.frame, on: connection, cipher: cipher)
                    sent += Int64(prepared.count)
                    if fileSize > 0 {
                        let progress = min(0.99, Double(sent) / Double(fileSize))
                        let now = CFAbsoluteTimeGetCurrent()
                        if progress - lastProgressReported >= 0.02 || now - lastProgressAt >= 0.08 {
                            lastProgressReported = progress
                            lastProgressAt = now
                            await MainActor.run {
                                self.transferProgress = progress
                            }
                        }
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
                let endRaw = try KazeWireCodec.encodeControlFrame(endEnv)
                try await self.sendEncryptedFrameDirect(endRaw, on: connection, cipher: cipher)

                await MainActor.run {
                    self.transferProgress = nil
                    let ext = url.pathExtension.uppercased()
                    self.prependHistory(SessionBreezeItem(
                        id: transferId,
                        direction: .toAndroid,
                        kind: .file(fileName: safeName, savedURL: url, sizeBytes: totalSent, quarantinedTempURL: nil),
                        timestamp: Date(),
                        badge: ext.isEmpty ? "FILE" : String(ext.prefix(4)),
                        peerName: displayTarget
                    ))
                    self.triggerPersimmonPulse()
                    self.showStatus("Sent \(safeName) to \(displayTarget)", isError: false)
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

    private func drainOutboundQueue(for session: PeerSession) {
        let fp = session.fingerprintHex
        guard !session.isDrainingQueue else { return }
        let pendingForPeer = outboundQueue.filter { $0.targetFingerprintHex == fp }
        guard !pendingForPeer.isEmpty else { return }

        session.isDrainingQueue = true
        let initialCount = pendingForPeer.count
        let displayTarget = trustedPeers.first(where: { $0.fingerprintHex == fp }).map { displayName(for: $0) } ?? session.deviceName

        Task { @MainActor [weak self] in
            defer { session.isDrainingQueue = false }
            try? await Task.sleep(for: .milliseconds(160))

            var sentCount = 0
            while let self, self.sessions[fp] === session,
                  let nextIdx = self.outboundQueue.firstIndex(where: { $0.targetFingerprintHex == fp }) {
                let next = self.outboundQueue.remove(at: nextIdx)
                switch next.payload {
                case .clipboard(let text):
                    self.sendClipboardNow(text: text, badge: next.badge, to: session, displayTarget: displayTarget)
                    sentCount += 1
                    try? await Task.sleep(for: .milliseconds(100))

                case .file(let url, _, _):
                    let ok = await self.sendFileNow(url: url, to: session, displayTarget: displayTarget)
                    if ok {
                        sentCount += 1
                    } else if self.sessions[fp] !== session {
                        self.outboundQueue.insert(next, at: 0)
                        break
                    }
                }
            }

            if let self, sentCount > 0 {
                let label = sentCount == 1 ? "1 queued breeze" : "\(sentCount)/\(initialCount) queued breezes"
                self.showStatus("Delivered \(label) to \(displayTarget)", isError: false)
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
                badge: sessionHistory[idx].badge,
                peerName: sessionHistory[idx].peerName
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

    // MARK: - Connection & Handshake (Runs off MainActor on netQueue)

    private nonisolated func handleNewConnection(_ connection: NWConnection, identity: KazeIdentity) {
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            guard let self, let connection else { return }
            switch state {
            case .ready:
                self.performServerHandshake(on: connection, identity: identity)
            case .failed:
                connection.stateUpdateHandler = nil
                Task { @MainActor in
                    if let fp = self.sessions.first(where: { $0.value.connection === connection })?.key {
                        self.disconnectPeer(fingerprintHex: fp)
                    }
                }
            case .cancelled:
                Task { @MainActor in
                    if let fp = self.sessions.first(where: { $0.value.connection === connection })?.key {
                        self.disconnectPeer(fingerprintHex: fp)
                    }
                }
            default:
                break
            }
        }
        connection.start(queue: netQueue)
    }

    private nonisolated func performServerHandshake(on connection: NWConnection, identity: KazeIdentity) {
        let handshake = KazeServerHandshake(
            identity: identity,
            serverDeviceName: deviceName,
            peerStore: peerStore,
            pairingManager: pairingManager
        )

        // Guard against stalled / half-open unauthenticated LAN connections leaking FDs
        let timeoutTask = Task { [weak self, weak connection] in
            try? await Task.sleep(for: .seconds(12))
            guard !Task.isCancelled, let self, let connection else { return }
            let isAuthenticated = await MainActor.run {
                self.sessions.values.contains { $0.connection === connection }
            }
            if !isAuthenticated {
                self.netQueue.async {
                    connection.stateUpdateHandler = nil
                    connection.cancel()
                }
            }
        }

        readLengthPrefixedFrame(from: connection) { [weak self] result in
            guard let self else {
                timeoutTask.cancel()
                return
            }
            switch result {
            case .failure:
                timeoutTask.cancel()
                connection.stateUpdateHandler = nil
                connection.cancel()
            case .success(let helloData):
                do {
                    let clientHello = try self.netQueueDecoder.decode(ClientHello.self, from: helloData)
                    let serverHello = try handshake.handleClientHello(clientHello)
                    let serverHelloBytes = try self.netQueueEncoder.encode(serverHello)
                    self.writeLengthPrefixedFrame(serverHelloBytes, to: connection) { err in
                        if err != nil {
                            timeoutTask.cancel()
                            connection.stateUpdateHandler = nil
                            connection.cancel()
                            return
                        }
                        self.readLengthPrefixedFrame(from: connection) { authRes in
                            timeoutTask.cancel()
                            switch authRes {
                            case .failure:
                                connection.stateUpdateHandler = nil
                                connection.cancel()
                            case .success(let authData):
                                do {
                                    let clientAuth = try self.netQueueDecoder.decode(ClientAuth.self, from: authData)
                                    let hsResult = try handshake.handleClientAuth(clientAuth)
                                    Task { @MainActor in
                                        self.promoteAuthenticatedConnection(connection, result: hsResult)
                                    }
                                } catch {
                                    connection.stateUpdateHandler = nil
                                    connection.cancel()
                                    Task { @MainActor in
                                        self.showStatus("Peer auth rejected", isError: true)
                                    }
                                }
                            }
                        }
                    }
                } catch {
                    timeoutTask.cancel()
                    if let rejectBytes = try? self.netQueueEncoder.encode(HandshakeReject(error: error.localizedDescription)) {
                        self.writeLengthPrefixedFrame(rejectBytes, to: connection) { _ in
                            connection.stateUpdateHandler = nil
                            connection.cancel()
                        }
                    } else {
                        connection.stateUpdateHandler = nil
                        connection.cancel()
                    }
                    Task { @MainActor in
                        self.showStatus("Rejected untrusted peer", isError: true)
                    }
                }
            }
        }
    }

    private func promoteAuthenticatedConnection(_ connection: NWConnection, result: HandshakeResult) {
        let fp = result.peerFingerprintHex.lowercased()
        if let existing = sessions[fp], existing.connection !== connection {
            existing.teardown()
        }

        let session = PeerSession(
            fingerprintHex: fp,
            deviceName: result.peerName,
            connection: connection,
            cipher: result.cipher
        )
        sessions[fp] = session
        connectedFingerprints.insert(fp)
        trustedPeers = peerStore.allPeers()

        if result.wasNewPairing || selectedTargetFingerprint == nil || !isSelectedTargetConnected {
            selectedTargetFingerprint = fp
        }

        if result.wasNewPairing {
            cancelPairingSession()
            showStatus("Paired & pinned \(result.peerName)", isError: false)
        } else {
            showStatus("Connected to \(result.peerName)", isError: false)
        }

        triggerPersimmonPulse()
        sendPing(to: session)
        ensureSharedKeepaliveTimer()
        receiveNextEncryptedFrame(on: session)
        drainOutboundQueue(for: session)
    }

    private func disconnectPeer(fingerprintHex: String) {
        let fp = fingerprintHex.lowercased()
        if let session = sessions.removeValue(forKey: fp) {
            session.teardown()
        }
        connectedFingerprints.remove(fp)
        peerLatencies.removeValue(forKey: fp)
        if sessions.isEmpty {
            sharedKeepaliveTimer?.invalidate()
            sharedKeepaliveTimer = nil
            transferProgress = nil
        }
        syncSelectedTarget()
    }

    /// Single coalesced 30s keepalive timer across all connected phones (stops completely when idle).
    private func ensureSharedKeepaliveTimer() {
        guard sharedKeepaliveTimer == nil, !sessions.isEmpty else { return }
        let timer = Timer.scheduledTimer(withTimeInterval: 30.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                if self.sessions.isEmpty {
                    self.sharedKeepaliveTimer?.invalidate()
                    self.sharedKeepaliveTimer = nil
                    return
                }
                for (_, session) in self.sessions {
                    self.sendPing(to: session)
                }
            }
        }
        timer.tolerance = 5.0
        sharedKeepaliveTimer = timer
    }

    private func sendPing(to session: PeerSession) {
        guard sessions[session.fingerprintHex] === session else { return }
        session.lastPingSentAt = Date()
        sendEnvelope(KazeEnvelope(type: "ping"), on: session)
    }

    // MARK: - Encrypted Framing Loop (Decrypt & File Chunk I/O off MainActor)

    private nonisolated func receiveNextEncryptedFrame(on session: PeerSession) {
        let fp = session.fingerprintHex
        readLengthPrefixedFrame(from: session.connection) { [weak self] result in
            guard let self else { return }
            switch result {
            case .failure:
                Task { @MainActor in
                    if self.sessions[fp] === session {
                        self.disconnectPeer(fingerprintHex: fp)
                    }
                }
            case .success(let encrypted):
                // Decrypt & process high-frequency file chunks right here on netQueue (off MainActor)
                do {
                    let plaintext = try session.cipher.open(encrypted)
                    guard let firstByte = plaintext.first,
                          let frameType = KazeFrameType(rawValue: firstByte) else {
                        self.receiveNextEncryptedFrame(on: session)
                        return
                    }

                    switch frameType {
                    case .fileChunk:
                        if let decoded = KazeWireCodec.decodeFileChunkFrame(plaintext),
                           let chunkResult = session.appendIncomingChunk(transferId: decoded.transferId, chunk: decoded.chunk) {
                            switch chunkResult {
                            case .success(let throttledProgress):
                                if let progress = throttledProgress {
                                    Task { @MainActor in
                                        self.transferProgress = progress
                                    }
                                }
                            case .failure:
                                Task { @MainActor in
                                    self.transferProgress = nil
                                }
                            }
                        }
                        self.receiveNextEncryptedFrame(on: session)

                    case .jsonControl:
                        let jsonBytes = plaintext.dropFirst()
                        if let env = try? self.netQueueDecoder.decode(KazeEnvelope.self, from: jsonBytes) {
                            self.handleControlFrameOnNetQueue(env, from: session)
                        }
                        self.receiveNextEncryptedFrame(on: session)
                    }
                } catch {
                    Task { @MainActor in
                        guard self.sessions[fp] === session else { return }
                        self.showStatus("Integrity error — dropped \(session.deviceName)", isError: true)
                        self.disconnectPeer(fingerprintHex: fp)
                    }
                }
            }
        }
    }

    /// Processes latency-sensitive or I/O-heavy control frames directly on serial netQueue
    /// (zero MainActor wakeups for keepalive pings, strict ordering for file_start/chunk/file_end,
    /// and zero MainActor disk I/O).
    private nonisolated func handleControlFrameOnNetQueue(_ env: KazeEnvelope, from session: PeerSession) {
        let fp = session.fingerprintHex
        switch env.type {
        case "ping":
            sendEnvelopeOnNetQueue(KazeEnvelope(type: "pong", id: env.id), on: session)

        case "file_start":
            guard let name = env.fileName else { return }
            let size = env.fileSize ?? 0
            do {
                let transfer = try IncomingFileTransfer(id: env.id, originalName: name, expectedSize: size)
                if session.startIncomingFile(transfer) {
                    Task { @MainActor in
                        guard self.sessions[fp] === session else { return }
                        self.transferProgress = 0.02
                    }
                } else {
                    Task { @MainActor in
                        guard self.sessions[fp] === session else { return }
                        self.showStatus("Too many concurrent incoming files", isError: true)
                    }
                }
            } catch {
                Task { @MainActor in
                    guard self.sessions[fp] === session else { return }
                    self.showStatus("Failed to stage incoming file", isError: true)
                }
            }

        case "file_end":
            guard let transfer = session.removeIncomingFile(id: env.id) else { return }
            let computedHash = transfer.finish()
            if let expected = env.sha256Hex?.lowercased(), expected != computedHash {
                transfer.abort()
                Task { @MainActor in
                    self.transferProgress = nil
                    self.showStatus("Rejected file: SHA-256 mismatch", isError: true)
                }
                return
            }

            let needsConfirm = FileSafety.requiresConfirmation(
                fileName: transfer.sanitizedName,
                sizeBytes: transfer.bytesReceived
            )
            let ext = (transfer.sanitizedName as NSString).pathExtension.uppercased()
            let badge = ext.isEmpty ? "FILE" : String(ext.prefix(4))

            if needsConfirm {
                let sanitizedName = transfer.sanitizedName
                let bytesReceived = transfer.bytesReceived
                let tempURL = transfer.tempURL
                Task { @MainActor in
                    self.transferProgress = nil
                    guard self.sessions[fp] === session else {
                        try? FileManager.default.removeItem(at: tempURL)
                        return
                    }
                    let peerLabel = self.trustedPeers.first(where: { $0.fingerprintHex == fp }).map { self.displayName(for: $0) } ?? session.deviceName
                    self.prependHistory(SessionBreezeItem(
                        id: env.id,
                        direction: .fromAndroid,
                        kind: .file(
                            fileName: sanitizedName,
                            savedURL: nil,
                            sizeBytes: bytesReceived,
                            quarantinedTempURL: tempURL
                        ),
                        timestamp: Date(),
                        badge: "HOLD",
                        peerName: peerLabel
                    ))
                    self.showStatus("Review \(sanitizedName) before saving", isError: true)
                }
            } else {
                do {
                    let destDir = FileSafety.downloadsKazeDirectory()
                    try FileManager.default.createDirectory(at: destDir, withIntermediateDirectories: true)
                    let finalURL = FileSafety.uniqueDestinationURL(in: destDir, sanitizedName: transfer.sanitizedName)
                    try FileManager.default.moveItem(at: transfer.tempURL, to: finalURL)
                    let bytesReceived = transfer.bytesReceived
                    sendEnvelopeOnNetQueue(KazeEnvelope(type: "ack", id: env.id), on: session)
                    Task { @MainActor in
                        self.transferProgress = nil
                        let peerLabel = self.trustedPeers.first(where: { $0.fingerprintHex == fp }).map { self.displayName(for: $0) } ?? session.deviceName
                        self.prependHistory(SessionBreezeItem(
                            id: env.id,
                            direction: .fromAndroid,
                            kind: .file(
                                fileName: finalURL.lastPathComponent,
                                savedURL: finalURL,
                                sizeBytes: bytesReceived,
                                quarantinedTempURL: nil
                            ),
                            timestamp: Date(),
                            badge: badge,
                            peerName: peerLabel
                        ))
                        self.triggerPersimmonPulse()
                        self.showStatus("Saved \(finalURL.lastPathComponent) from \(peerLabel)", isError: false)
                    }
                } catch {
                    transfer.abort()
                    Task { @MainActor in
                        self.transferProgress = nil
                        self.showStatus("Could not write ~/Downloads/Kaze", isError: true)
                    }
                }
            }

        default:
            Task { @MainActor in
                guard self.sessions[fp] === session else { return }
                self.handleEnvelope(env, from: session)
            }
        }
    }

    private func handleEnvelope(_ env: KazeEnvelope, from session: PeerSession) {
        let fp = session.fingerprintHex
        let peerLabel = trustedPeers.first(where: { $0.fingerprintHex == fp }).map { displayName(for: $0) } ?? session.deviceName

        switch env.type {
        case "pong":
            if let sentAt = session.lastPingSentAt {
                let ms = max(1, Int(Date().timeIntervalSince(sentAt) * 1000))
                if peerLatencies[fp] != ms {
                    peerLatencies[fp] = ms
                }
            }

        case "clipboard":
            guard let text = env.text, !text.isEmpty else { return }
            ClipboardGuard.writeString(text)
            refreshClipboardPreview(force: true)
            let badge = text.hasPrefix("http://") || text.hasPrefix("https://") ? "URL" : "CLIP"
            prependHistory(SessionBreezeItem(
                id: env.id,
                direction: .fromAndroid,
                kind: .clipboard(text: text),
                timestamp: Date(),
                badge: badge,
                peerName: peerLabel
            ))
            sendEnvelope(KazeEnvelope(type: "ack", id: env.id), on: session)
            triggerPersimmonPulse()
            showStatus("Copied breeze from \(peerLabel)", isError: false)

        case "unpair":
            outboundQueue.removeAll { $0.targetFingerprintHex == fp }
            peerStore.remove(fingerprintHex: fp)
            trustedPeers = peerStore.allPeers()
            disconnectPeer(fingerprintHex: fp)
            showStatus("\(peerLabel) unpaired", isError: false)

        default:
            break
        }
    }

    private func sendEnvelope(
        _ envelope: KazeEnvelope,
        on session: PeerSession,
        completion: (@Sendable () -> Void)? = nil
    ) {
        netQueue.async { [weak self] in
            guard let self else {
                completion?()
                return
            }
            self.sendEnvelopeOnNetQueue(envelope, on: session, completion: completion)
        }
    }

    private nonisolated func sendEnvelopeOnNetQueue(
        _ envelope: KazeEnvelope,
        on session: PeerSession,
        completion: (@Sendable () -> Void)? = nil
    ) {
        guard let json = try? netQueueEncoder.encode(envelope) else {
            completion?()
            return
        }
        var raw = Data(capacity: 1 + json.count)
        raw.append(KazeFrameType.jsonControl.rawValue)
        raw.append(json)
        guard let sealed = try? session.cipher.seal(raw) else {
            completion?()
            return
        }
        writeLengthPrefixedFrame(sealed, to: session.connection) { _ in
            completion?()
        }
    }

    private nonisolated func sendEncryptedFrameDirect(
        _ raw: Data,
        on connection: NWConnection,
        cipher: KazeSessionCipher
    ) async throws {
        let sealed = try cipher.seal(raw)
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            writeLengthPrefixedFrame(sealed, to: connection) { err in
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

    // MARK: - UI & Cleanup Helpers

    private func prependHistory(_ item: SessionBreezeItem) {
        sessionHistory.insert(item, at: 0)
        if sessionHistory.count > 12 {
            let evicted = sessionHistory.suffix(from: 12)
            for old in evicted {
                if case .file(_, _, _, let tempURL?) = old.kind {
                    try? FileManager.default.removeItem(at: tempURL)
                }
            }
            sessionHistory = Array(sessionHistory.prefix(12))
        }
    }

    private func triggerPersimmonPulse() {
        pulsePersimmon = true
        pulseResetTask?.cancel()
        pulseResetTask = Task {
            try? await Task.sleep(for: .seconds(1.8))
            guard !Task.isCancelled else { return }
            pulsePersimmon = false
        }
    }

    private func showStatus(_ msg: String, isError: Bool) {
        statusBanner = msg
        statusIsError = isError
        statusResetTask?.cancel()
        statusResetTask = Task {
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled else { return }
            if statusBanner == msg {
                statusBanner = nil
            }
        }
    }

    private nonisolated static func sweepStaleIncomingTempDir() {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("KazeIncoming", isDirectory: true)
        try? FileManager.default.removeItem(at: tempDir)
    }

    /// Reads the Mac's friendly computer name via SystemConfiguration (<0.2ms, zero DNS/mDNS lookup),
    /// avoiding `Host.current().localizedName` which blocks the main thread for 2-5 seconds on launch.
    private static func fastComputerName() -> String {
        if let name = SCDynamicStoreCopyComputerName(nil, nil) as String?, !name.isEmpty {
            return name
        }
        let host = ProcessInfo.processInfo.hostName
        if !host.isEmpty {
            return host.replacingOccurrences(of: ".local", with: "")
        }
        return "Mac"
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
