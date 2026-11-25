import Foundation

public struct TrustedPeer: Codable, Equatable, Sendable, Identifiable {
    public var id: String { fingerprintHex }
    public let deviceName: String
    public let fingerprintHex: String
    public let pairedAt: Date

    public init(deviceName: String, fingerprintHex: String, pairedAt: Date = Date()) {
        self.deviceName = deviceName
        self.fingerprintHex = fingerprintHex.lowercased()
        self.pairedAt = pairedAt
    }

    public var shortFingerprint: String {
        KazeCrypto.formatShortFingerprint(fingerprintHex)
    }
}

public final class TrustedPeerStore: @unchecked Sendable {
    private let lock = NSLock()
    private let storageURL: URL
    private var peers: [String: TrustedPeer] = [:]

    public init(storageURL: URL? = nil) {
        if let storageURL {
            self.storageURL = storageURL
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.homeDirectoryForCurrentUser
            let dir = appSupport.appendingPathComponent("KazeMac", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            self.storageURL = dir.appendingPathComponent("trusted_peers.json")
        }
        load()
    }

    public func allPeers() -> [TrustedPeer] {
        lock.lock()
        defer { lock.unlock() }
        return Array(peers.values).sorted { $0.pairedAt > $1.pairedAt }
    }

    public func peer(forFingerprint fp: String) -> TrustedPeer? {
        lock.lock()
        defer { lock.unlock() }
        return peers[fp.lowercased()]
    }

    public func isTrusted(fingerprintHex: String) -> Bool {
        peer(forFingerprint: fingerprintHex) != nil
    }

    public func save(peer: TrustedPeer) {
        lock.lock()
        defer { lock.unlock() }
        peers[peer.fingerprintHex.lowercased()] = peer
        persistLocked()
    }

    public func remove(fingerprintHex: String) {
        lock.lock()
        defer { lock.unlock() }
        peers.removeValue(forKey: fingerprintHex.lowercased())
        persistLocked()
    }

    public func removeAll() {
        lock.lock()
        defer { lock.unlock() }
        peers.removeAll()
        persistLocked()
    }

    private func load() {
        guard let data = try? Data(contentsOf: storageURL),
              let decoded = try? JSONDecoder().decode([TrustedPeer].self, from: data) else {
            return
        }
        peers = Dictionary(uniqueKeysWithValues: decoded.map { ($0.fingerprintHex.lowercased(), $0) })
    }

    private func persistLocked() {
        let dir = storageURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(Array(peers.values)) {
            try? data.write(to: storageURL, options: [.atomic])
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: storageURL.path)
        }
    }
}
