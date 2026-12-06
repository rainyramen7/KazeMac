import AppKit
import KazeCore
import SwiftUI
import UniformTypeIdentifiers

public struct MenuBarPopoverView: View {
    var server: KazeServer
    @State private var showingPairing = false
    @State private var isDropTargeted = false

    public init(server: KazeServer) {
        self.server = server
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            headerRow

            if let banner = server.statusBanner {
                HStack(spacing: 6) {
                    Circle()
                        .fill(server.statusIsError ? SuzuriColors.persimmon : SuzuriColors.celadon)
                        .frame(width: 6, height: 6)
                    Text(banner)
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .foregroundStyle(SuzuriColors.ivory)
                        .lineLimit(1)
                    Spacer()
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(SuzuriColors.surface)
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(server.statusIsError ? SuzuriColors.persimmon.opacity(0.6) : SuzuriColors.hairline, lineWidth: 1)
                )
                .clipShape(RoundedRectangle(cornerRadius: 8))
            }

            if showingPairing {
                pairingView
            } else {
                mainControlView
            }

            footerRow
        }
        .padding(14)
        .frame(width: 344)
        .fixedSize(horizontal: false, vertical: true)
        .background {
            SuzuriGridBackground()
        }
        .preferredColorScheme(.dark)
        .onAppear {
            server.refreshClipboardPreview(force: false)
        }
    }

    // MARK: - Header

    private var headerRow: some View {
        HStack(alignment: .center) {
            HStack(spacing: 9) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8)
                        .fill(SuzuriColors.surface)
                        .overlay(
                            RoundedRectangle(cornerRadius: 8)
                                .stroke(server.pulsePersimmon ? SuzuriColors.persimmon : SuzuriColors.hairline, lineWidth: 1)
                        )
                    KakiMotif(size: 17)
                }
                .frame(width: 30, height: 30)

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text("KAZE")
                            .font(.system(size: 13.5, weight: .bold))
                            .tracking(2.2)
                            .foregroundStyle(SuzuriColors.ivory)
                        if server.showJapaneseLabels {
                            Text("風")
                                .font(.system(size: 11.5))
                                .foregroundStyle(SuzuriColors.faint)
                        }
                    }

                    HStack(spacing: 5) {
                        Circle()
                            .fill(server.connectedCount > 0 ? SuzuriColors.celadon : SuzuriColors.faint)
                            .frame(width: 6, height: 6)
                        if server.connectedCount > 1 {
                            Text("\(server.connectedCount) phones live · P-256")
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(SuzuriColors.celadon)
                        } else if server.isSelectedTargetConnected {
                            let msText = server.selectedTargetLatencyMs.map { " · \($0)ms" } ?? ""
                            Text("\(server.selectedTargetName) · P-256\(msText)")
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(SuzuriColors.celadon)
                        } else {
                            Text("Waiting on \(server.localIPAddress):\(server.listenPort)")
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(SuzuriColors.mist)
                        }
                    }
                }
            }

            Spacer()

            Text("⌘⇧K")
                .font(.system(size: 10, weight: .medium, design: .monospaced))
                .foregroundStyle(SuzuriColors.mist)
                .padding(.horizontal, 7)
                .padding(.vertical, 4)
                .background(SuzuriColors.surface)
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(SuzuriColors.hairline, lineWidth: 1))
                .clipShape(RoundedRectangle(cornerRadius: 6))
        }
        .padding(.bottom, 8)
        .overlay(alignment: .bottom) {
            Rectangle().fill(SuzuriColors.hairline).frame(height: 1)
        }
    }

    // MARK: - Main Controls

    private var mainControlView: some View {
        VStack(alignment: .leading, spacing: 11) {
            // Target Phone Switcher (shown whenever 2+ phones are paired)
            if server.trustedPeers.count > 1 {
                targetPhoneSwitcher
            }

            // Live Clipboard Preview Card (isolated subview so typing only updates this card)
            PopoverClipboardPreviewCard(server: server, formatBytes: formatBytes)

            // Drag & Drop File Zone
            Button(action: pickAndSendFile) {
                VStack(spacing: 4) {
                    Text(server.showJapaneseLabels ? "ファイルをドロップ · Drop or Pick File" : "Drop or Pick File to Send")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(SuzuriColors.ivory)
                    Text(server.isSelectedTargetConnected
                         ? "Target: \(server.selectedTargetName) · LAN only"
                         : "\(server.selectedTargetName) offline · files queue automatically")
                        .font(.system(size: 9.5, design: .monospaced))
                        .foregroundStyle(SuzuriColors.faint)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
                .background(isDropTargeted ? SuzuriColors.persimmonSoft : SuzuriColors.surface)
                .overlay(
                    RoundedRectangle(cornerRadius: 11)
                        .strokeBorder(
                            isDropTargeted ? SuzuriColors.persimmon : SuzuriColors.hairline,
                            style: StrokeStyle(lineWidth: 1.2, dash: [4, 4])
                        )
                )
                .clipShape(RoundedRectangle(cornerRadius: 11))
            }
            .buttonStyle(.plain)
            .onDrop(of: [UTType.fileURL], isTargeted: $isDropTargeted) { providers in
                handleFileDrop(providers: providers)
            }

            if !server.outboundQueue.isEmpty {
                queuedItemsSection
            }

            if let progress = server.transferProgress {
                VStack(alignment: .leading, spacing: 4) {
                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Capsule().fill(SuzuriColors.surfaceAlt)
                            Capsule()
                                .fill(SuzuriColors.persimmon)
                                .frame(width: max(8, geo.size.width * progress))
                        }
                    }
                    .frame(height: 5)
                    HStack {
                        Text("Streaming encrypted breeze...")
                        Spacer()
                        Text("\(Int(progress * 100))%")
                    }
                    .font(.system(size: 9.5, design: .monospaced))
                    .foregroundStyle(SuzuriColors.mist)
                }
            }

            // Session Breezes
            VStack(alignment: .leading, spacing: 7) {
                HStack {
                    Text(server.showJapaneseLabels ? "履歴 · SESSION BREEZES" : "SESSION BREEZES")
                        .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                        .tracking(1.0)
                        .foregroundStyle(SuzuriColors.faint)
                    Spacer()
                    if !server.sessionHistory.isEmpty {
                        Button("CLEAR") {
                            server.clearSessionHistory()
                        }
                        .buttonStyle(.plain)
                        .font(.system(size: 9.5, design: .monospaced))
                        .foregroundStyle(SuzuriColors.mist)
                    }
                }

                if server.sessionHistory.isEmpty {
                    Text("No breezes yet this session. Ephemeral RAM only.")
                        .font(.system(size: 11))
                        .foregroundStyle(SuzuriColors.faint)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(11)
                        .background(SuzuriColors.surface)
                        .overlay(RoundedRectangle(cornerRadius: 10).stroke(SuzuriColors.hairline, lineWidth: 1))
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                } else {
                    VStack(spacing: 6) {
                        ForEach(server.sessionHistory.prefix(4)) { item in
                            breezeRow(item)
                        }
                    }
                }
            }
        }
    }

    private func breezeRow(_ item: SessionBreezeItem) -> some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 5) {
                    let prefix = item.direction == .fromAndroid ? "↓ \(item.peerName)" : "↑ \(item.peerName)"
                    Text("\(prefix) · \(item.badge)")
                        .font(.system(size: 9, weight: .medium, design: .monospaced))
                        .foregroundStyle(item.direction == .fromAndroid ? SuzuriColors.persimmon : SuzuriColors.mist)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(item.direction == .fromAndroid ? SuzuriColors.persimmonSoft : SuzuriColors.surfaceAlt)
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                }

                switch item.kind {
                case .clipboard(let text):
                    Text(text)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(SuzuriColors.ivory)
                        .lineLimit(1)
                case .file(let name, _, let bytes, let quarantined):
                    Text(name)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(SuzuriColors.ivory)
                        .lineLimit(1)
                    Text(quarantined != nil ? "Quarantined · Confirm to save" : "\(formatBytes(bytes)) · ~/Downloads/Kaze")
                        .font(.system(size: 9.5))
                        .foregroundStyle(quarantined != nil ? SuzuriColors.persimmon : SuzuriColors.mist)
                }
            }

            Spacer(minLength: 4)

            switch item.kind {
            case .clipboard(let text):
                Button("Copy") {
                    ClipboardGuard.writeString(text)
                    server.refreshClipboardPreview(force: true)
                }
                .buttonStyle(.plain)
                .font(.system(size: 10, weight: .medium, design: .monospaced))
                .foregroundStyle(SuzuriColors.persimmon)
                .padding(.horizontal, 7)
                .padding(.vertical, 4)
                .background(SuzuriColors.persimmonSoft)
                .clipShape(RoundedRectangle(cornerRadius: 6))

            case .file(_, let savedURL, _, let quarantined):
                if quarantined != nil {
                    HStack(spacing: 4) {
                        Button("Save") { server.approveQuarantinedFile(itemId: item.id) }
                            .buttonStyle(.plain)
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                            .foregroundStyle(SuzuriColors.base)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 4)
                            .background(SuzuriColors.celadon)
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                        Button("✕") { server.discardQuarantinedFile(itemId: item.id) }
                            .buttonStyle(.plain)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(SuzuriColors.mist)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 4)
                            .background(SuzuriColors.surfaceAlt)
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                    }
                } else if let savedURL {
                    Button("Reveal") {
                        NSWorkspace.shared.activateFileViewerSelecting([savedURL])
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundStyle(SuzuriColors.persimmon)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 4)
                    .background(SuzuriColors.persimmonSoft)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                }
            }
        }
        .padding(9)
        .background(SuzuriColors.surface)
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(SuzuriColors.hairline, lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    // MARK: - Pairing View

    private var pairingView: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(server.showJapaneseLabels ? "ペアリング · Pair Android Phone" : "Pair Android Phone")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(SuzuriColors.ivory)
                Spacer()
                Button("Back") {
                    server.cancelPairingSession()
                    showingPairing = false
                }
                .buttonStyle(.plain)
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(SuzuriColors.mist)
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .contentShape(Rectangle())
            }

            if let uri = server.activePairingURI, let pin = server.activePairingPin {
                VStack(spacing: 10) {
                    QRCodeView(content: uri)
                        .frame(width: 170, height: 170)
                        .padding(10)
                        .background(SuzuriColors.ivory)
                        .clipShape(RoundedRectangle(cornerRadius: 12))

                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("6-DIGIT FALLBACK")
                                .font(.system(size: 9, design: .monospaced))
                                .foregroundStyle(SuzuriColors.faint)
                            Text(formatPin(pin))
                                .font(.system(size: 18, weight: .bold, design: .monospaced))
                                .foregroundStyle(SuzuriColors.persimmon)
                        }
                        Spacer()
                        VStack(alignment: .trailing, spacing: 2) {
                            Text("EXPIRES IN")
                                .font(.system(size: 9, design: .monospaced))
                                .foregroundStyle(SuzuriColors.faint)
                            Text("\(server.pairingSecondsRemaining)s")
                                .font(.system(size: 15, weight: .semibold, design: .monospaced))
                                .foregroundStyle(SuzuriColors.ivory)
                        }
                    }

                    VStack(alignment: .leading, spacing: 2) {
                        Text("MAC P-256 FINGERPRINT · \(server.localIPAddress):\(server.listenPort)")
                            .font(.system(size: 9, design: .monospaced))
                            .foregroundStyle(SuzuriColors.faint)
                        Text(server.identity?.shortFingerprint ?? "Loading...")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(SuzuriColors.celadon)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(12)
                .background(SuzuriColors.surface)
                .overlay(RoundedRectangle(cornerRadius: 12).stroke(SuzuriColors.hairline, lineWidth: 1))
                .clipShape(RoundedRectangle(cornerRadius: 12))
            } else {
                Button("Generate 60s Pairing QR & PIN") {
                    server.startPairingSession()
                }
                .buttonStyle(.plain)
                .font(.system(size: 12, weight: .bold))
                .foregroundStyle(SuzuriColors.base)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 10)
                .background(SuzuriColors.persimmon)
                .clipShape(RoundedRectangle(cornerRadius: 10))
            }

            if !server.trustedPeers.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("PAIRED DEVICES")
                        .font(.system(size: 9.5, design: .monospaced))
                        .foregroundStyle(SuzuriColors.faint)
                    ForEach(server.trustedPeers) { peer in
                        HStack {
                            VStack(alignment: .leading, spacing: 1) {
                                Text(peer.deviceName)
                                    .font(.system(size: 11.5, weight: .medium))
                                    .foregroundStyle(SuzuriColors.ivory)
                                Text(peer.shortFingerprint)
                                    .font(.system(size: 9.5, design: .monospaced))
                                    .foregroundStyle(SuzuriColors.mist)
                            }
                            Spacer()
                            Button("Forget") {
                                server.forgetPeer(peer)
                            }
                            .buttonStyle(.plain)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(SuzuriColors.persimmon)
                        }
                        .padding(8)
                        .background(SuzuriColors.surface)
                        .overlay(RoundedRectangle(cornerRadius: 8).stroke(SuzuriColors.hairline, lineWidth: 1))
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                    }
                }
            }
        }
    }

    // MARK: - Footer

    private var footerRow: some View {
        HStack {
            Button(showingPairing ? "Close Pairing" : "Pair Phone (QR)") {
                if showingPairing {
                    server.cancelPairingSession()
                    showingPairing = false
                } else {
                    server.startPairingSession()
                    showingPairing = true
                }
            }
            .buttonStyle(.plain)
            .font(.system(size: 10.5, design: .monospaced))
            .foregroundStyle(SuzuriColors.mist)
            .padding(.vertical, 2)
            .contentShape(Rectangle())

            Spacer()

            Button(server.launchAtLogin ? "Login: ON" : "Login: OFF") {
                server.toggleLaunchAtLogin()
            }
            .buttonStyle(.plain)
            .font(.system(size: 10, design: .monospaced))
            .foregroundStyle(server.launchAtLogin ? SuzuriColors.celadon : SuzuriColors.faint)
            .help("Start Kaze automatically when you log in")

            Text("·").foregroundStyle(SuzuriColors.hairline)

            Button(server.showJapaneseLabels ? "JP: ON" : "JP: OFF") {
                server.showJapaneseLabels.toggle()
            }
            .buttonStyle(.plain)
            .font(.system(size: 10, design: .monospaced))
            .foregroundStyle(SuzuriColors.faint)

            Text("·").foregroundStyle(SuzuriColors.hairline)

            Button("Quit") {
                NSApplication.shared.terminate(nil)
            }
            .buttonStyle(.plain)
            .font(.system(size: 10.5, design: .monospaced))
            .foregroundStyle(SuzuriColors.faint)
        }
        .padding(.top, 8)
        .overlay(alignment: .top) {
            Rectangle().fill(SuzuriColors.hairline).frame(height: 1)
        }
    }

    // MARK: - Target Phone Switcher

    private var targetPhoneSwitcher: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(server.showJapaneseLabels ? "送信先 · TARGET PHONE" : "TARGET PHONE")
                    .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                    .tracking(0.8)
                    .foregroundStyle(SuzuriColors.faint)
                Spacer()
                Text("Click to switch")
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundStyle(SuzuriColors.faint)
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(server.trustedPeers) { peer in
                        let isSelected = server.selectedTargetPeer?.fingerprintHex == peer.fingerprintHex
                        let isLive = server.isPeerConnected(peer.fingerprintHex)
                        let qCount = server.queuedCount(for: peer.fingerprintHex)

                        Button(action: { server.selectTargetPeer(peer.fingerprintHex) }) {
                            HStack(spacing: 6) {
                                Circle()
                                    .fill(isLive ? SuzuriColors.celadon : SuzuriColors.faint)
                                    .frame(width: 6, height: 6)

                                Text(server.displayName(for: peer))
                                    .font(.system(size: 11, weight: isSelected ? .bold : .medium))
                                    .foregroundStyle(isSelected ? SuzuriColors.ivory : SuzuriColors.mist)
                                    .lineLimit(1)

                                if qCount > 0 {
                                    Text("\(qCount)")
                                        .font(.system(size: 9, weight: .bold, design: .monospaced))
                                        .foregroundStyle(SuzuriColors.base)
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 1)
                                        .background(SuzuriColors.persimmon)
                                        .clipShape(Capsule())
                                }
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(isSelected ? SuzuriColors.persimmonSoft : SuzuriColors.surface)
                            .overlay(
                                RoundedRectangle(cornerRadius: 8)
                                    .stroke(isSelected ? SuzuriColors.persimmon : SuzuriColors.hairline, lineWidth: 1)
                            )
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    // MARK: - Queued Outbound Section

    private var queuedItemsSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(server.showJapaneseLabels
                     ? "待機中 · QUEUED (\(server.outboundQueue.count))"
                     : "QUEUED FOR PHONE (\(server.outboundQueue.count))")
                    .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                    .tracking(0.8)
                    .foregroundStyle(SuzuriColors.persimmon)
                Spacer()
                Button("CLEAR") {
                    server.clearOutboundQueue()
                }
                .buttonStyle(.plain)
                .font(.system(size: 9.5, design: .monospaced))
                .foregroundStyle(SuzuriColors.mist)
            }

            VStack(spacing: 5) {
                ForEach(server.outboundQueue.prefix(4)) { item in
                    HStack(spacing: 8) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("QUEUED → \(item.targetDeviceName) · \(item.badge)")
                                .font(.system(size: 8.5, weight: .semibold, design: .monospaced))
                                .foregroundStyle(SuzuriColors.persimmon)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(SuzuriColors.persimmonSoft)
                                .clipShape(RoundedRectangle(cornerRadius: 4))

                            switch item.payload {
                            case .clipboard(let text):
                                Text(text)
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(SuzuriColors.ivory)
                                    .lineLimit(1)
                            case .file(_, let name, let bytes):
                                Text("\(name) (\(formatBytes(bytes)))")
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(SuzuriColors.ivory)
                                    .lineLimit(1)
                            }
                        }

                        Spacer(minLength: 4)

                        Button("✕") {
                            server.removeQueuedItem(id: item.id)
                        }
                        .buttonStyle(.plain)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(SuzuriColors.mist)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 4)
                        .background(SuzuriColors.surfaceAlt)
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                    }
                    .padding(8)
                    .background(SuzuriColors.surface)
                    .overlay(RoundedRectangle(cornerRadius: 9).stroke(SuzuriColors.persimmon.opacity(0.35), lineWidth: 1))
                    .clipShape(RoundedRectangle(cornerRadius: 9))
                }

                if server.outboundQueue.count > 4 {
                    Text("+ \(server.outboundQueue.count - 4) more queued · delivers automatically when Kaze opens on Android")
                        .font(.system(size: 9.5, design: .monospaced))
                        .foregroundStyle(SuzuriColors.faint)
                }
            }
        }
    }

    // MARK: - Helpers

    private func pickAndSendFile() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        NSApp.activate(ignoringOtherApps: true)
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            Task { @MainActor in
                server.sendFileToAndroid(url: url)
            }
        }
    }

    private func handleFileDrop(providers: [NSItemProvider]) -> Bool {
        guard let provider = providers.first else { return false }
        provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
            guard let data = item as? Data,
                  let url = URL(dataRepresentation: data, relativeTo: nil) else { return }
            Task { @MainActor in
                server.sendFileToAndroid(url: url)
            }
        }
        return true
    }

    private func formatPin(_ pin: String) -> String {
        guard pin.count == 6 else { return pin }
        return "\(pin.prefix(3)) \(pin.suffix(3))"
    }

    private static let byteFormatter: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter
    }()

    private func formatBytes(_ bytes: Int64) -> String {
        Self.byteFormatter.string(fromByteCount: bytes)
    }
}

/// Isolated subview so editing `clipboardDraft` only invalidates this card rather than
/// re-evaluating the entire popover (header, target switcher, file drop zone, history).
private struct PopoverClipboardPreviewCard: View {
    @Bindable var server: KazeServer
    let formatBytes: (Int64) -> String

    var body: some View {
        let draft = server.clipboardDraft
        let hasText = !draft.allSatisfy(\.isWhitespace)
        let isUrl = hasText && {
            let lead = draft.drop(while: \.isWhitespace)
            return lead.hasPrefix("http://") || lead.hasPrefix("https://")
        }()

        VStack(alignment: .leading, spacing: 9) {
            HStack {
                HStack(spacing: 6) {
                    Text(server.showJapaneseLabels ? "クリップボード · CLIPBOARD" : "CLIPBOARD PREVIEW")
                        .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                        .tracking(0.6)
                        .foregroundStyle(SuzuriColors.mist)

                    if !server.clipboardIsConcealed && server.clipboardOversizedBytes == nil && hasText {
                        Text(isUrl ? "URL" : "\(draft.count)c")
                            .font(.system(size: 9, design: .monospaced))
                            .foregroundStyle(SuzuriColors.persimmon)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(SuzuriColors.persimmonSoft)
                            .clipShape(RoundedRectangle(cornerRadius: 4))
                    }
                }

                Spacer()

                if !server.clipboardIsConcealed && server.clipboardOversizedBytes == nil {
                    Text("CLICK TO EDIT")
                        .font(.system(size: 8.5, design: .monospaced))
                        .foregroundStyle(SuzuriColors.faint)
                }

                Button(action: { server.refreshClipboardPreview(force: true) }) {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(SuzuriColors.mist)
                }
                .buttonStyle(.plain)
                .help("Reload from Mac clipboard")
            }

            if server.clipboardIsConcealed {
                HStack(spacing: 7) {
                    Image(systemName: "lock.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(SuzuriColors.persimmon)
                    Text("Sensitive / password-manager clipboard item — hidden & blocked from push.")
                        .font(.system(size: 11))
                        .foregroundStyle(SuzuriColors.mist)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
                .background(SuzuriColors.base)
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(SuzuriColors.persimmon.opacity(0.45), lineWidth: 1))
                .clipShape(RoundedRectangle(cornerRadius: 8))
            } else if let oversized = server.clipboardOversizedBytes {
                HStack(spacing: 7) {
                    Image(systemName: "doc.badge.ellipsis")
                        .font(.system(size: 11))
                        .foregroundStyle(SuzuriColors.persimmon)
                    Text("Clipboard text is \(formatBytes(Int64(oversized))) (over 512 KB text limit) — drop as a file instead.")
                        .font(.system(size: 11))
                        .foregroundStyle(SuzuriColors.mist)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
                .background(SuzuriColors.base)
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(SuzuriColors.persimmon.opacity(0.45), lineWidth: 1))
                .clipShape(RoundedRectangle(cornerRadius: 8))
            } else {
                ZStack(alignment: .topLeading) {
                    if server.clipboardDraft.isEmpty {
                        Text("Mac clipboard is empty — copy text or click here to type a note...")
                            .font(.system(size: 11))
                            .foregroundStyle(SuzuriColors.faint)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 9)
                            .allowsHitTesting(false)
                    }
                    PlainTextClipboardEditor(text: $server.clipboardDraft, maxBytes: KazeServer.maxClipboardBytes)
                        .padding(2)
                        .frame(height: 74)
                }
                .background(SuzuriColors.base)
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(SuzuriColors.hairline, lineWidth: 1))
                .clipShape(RoundedRectangle(cornerRadius: 8))

                if hasText {
                    let targetName = server.selectedTargetName
                    let isTargetLive = server.isSelectedTargetConnected
                    Button(action: { server.pushTextToAndroid(server.clipboardDraft) }) {
                        HStack {
                            Text(isTargetLive
                                 ? (server.showJapaneseLabels ? "送る · Push Above to \(targetName)" : "Push Above to \(targetName)")
                                 : (server.showJapaneseLabels ? "待機 · Queue for \(targetName)" : "Queue for \(targetName)"))
                                .font(.system(size: 12, weight: .bold))
                                .lineLimit(1)
                            Spacer()
                            Image(systemName: isTargetLive ? "arrow.right" : "tray.and.arrow.down")
                                .font(.system(size: 11, weight: .bold))
                        }
                        .foregroundStyle(SuzuriColors.base)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 9)
                        .frame(maxWidth: .infinity)
                        .background(SuzuriColors.persimmon)
                        .clipShape(RoundedRectangle(cornerRadius: 9))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(11)
        .background(SuzuriColors.surface)
        .overlay(RoundedRectangle(cornerRadius: 11).stroke(SuzuriColors.hairline, lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 11))
    }
}
