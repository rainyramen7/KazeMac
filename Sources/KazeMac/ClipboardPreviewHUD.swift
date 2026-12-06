import AppKit
import SwiftUI

/// Borderless NSPanel subclass that accepts full keyboard focus so TextEditor works smoothly.
private final class KeyablePanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

/// Floating Suzuri & Persimmon editable clipboard preview HUD triggered by ⌘⇧K.
@MainActor
public final class ClipboardPreviewHUDController {
    public static let shared = ClipboardPreviewHUDController()

    private var panel: NSPanel?

    private init() {}

    public func show(server: KazeServer) {
        server.refreshClipboardPreview(force: true)
        close()

        let contentView = ClipboardPreviewHUDView(
            server: server,
            onDismiss: { [weak self] in self?.close() }
        )
        let hosting = NSHostingView(rootView: contentView)
        let panelHeight: CGFloat = server.trustedPeers.count > 1 ? 286 : 244
        hosting.frame = NSRect(x: 0, y: 0, width: 384, height: panelHeight)

        let hud = KeyablePanel(
            contentRect: hosting.frame,
            styleMask: [.borderless, .titled],
            backing: .buffered,
            defer: false
        )
        hud.titleVisibility = .hidden
        hud.titlebarAppearsTransparent = true
        hud.isOpaque = false
        hud.backgroundColor = .clear
        hud.hasShadow = true
        hud.level = .floating
        hud.collectionBehavior = [.canJoinAllSpaces, .transient, .ignoresCycle]
        hud.isMovableByWindowBackground = true
        hud.contentView = hosting

        if let screen = NSScreen.main ?? NSScreen.screens.first {
            let visible = screen.visibleFrame
            let x = visible.midX - hosting.frame.width / 2
            let y = visible.maxY - hosting.frame.height - 44
            hud.setFrameOrigin(NSPoint(x: x, y: y))
        }

        self.panel = hud
        NSApp.activate(ignoringOtherApps: true)
        hud.makeKeyAndOrderFront(nil)
    }

    public func close() {
        panel?.orderOut(nil)
        panel?.contentView = nil
        panel?.close()
        panel = nil
    }
}

private struct ClipboardPreviewHUDView: View {
    @Bindable var server: KazeServer
    let onDismiss: () -> Void

    var body: some View {
        let draft = server.clipboardDraft
        let hasText = !draft.allSatisfy(\.isWhitespace)
        let isUrl = hasText && {
            let lead = draft.drop(while: \.isWhitespace)
            return lead.hasPrefix("http://") || lead.hasPrefix("https://")
        }()

        VStack(alignment: .leading, spacing: 11) {
            HStack {
                HStack(spacing: 7) {
                    KakiMotif(size: 16)
                    Text(server.showJapaneseLabels ? "確認して送る · CLIPBOARD PREVIEW" : "CLIPBOARD PREVIEW")
                        .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                        .tracking(0.8)
                        .foregroundStyle(SuzuriColors.ivory)
                }
                Spacer()
                if !server.clipboardIsConcealed && server.clipboardOversizedBytes == nil && hasText {
                    Text(isUrl ? "URL" : "\(draft.count)c")
                        .font(.system(size: 9.5, design: .monospaced))
                        .foregroundStyle(SuzuriColors.persimmon)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(SuzuriColors.persimmonSoft)
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                }
            }

            // Multi-phone quick switcher in ⌘⇧K HUD (click or press ⌘1 / ⌘2 / ...)
            if server.trustedPeers.count > 1 {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(Array(server.trustedPeers.enumerated()), id: \.element.id) { index, peer in
                            let isSelected = server.selectedTargetPeer?.fingerprintHex == peer.fingerprintHex
                            let isLive = server.isPeerConnected(peer.fingerprintHex)
                            Button(action: { server.selectTargetPeer(peer.fingerprintHex) }) {
                                HStack(spacing: 5) {
                                    Circle()
                                        .fill(isLive ? SuzuriColors.celadon : SuzuriColors.faint)
                                        .frame(width: 6, height: 6)
                                    Text(server.displayName(for: peer))
                                        .font(.system(size: 10.5, weight: isSelected ? .bold : .medium))
                                        .foregroundStyle(isSelected ? SuzuriColors.ivory : SuzuriColors.mist)
                                    if index < 9 {
                                        Text("⌘\(index + 1)")
                                            .font(.system(size: 9, design: .monospaced))
                                            .foregroundStyle(SuzuriColors.faint)
                                    }
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 5)
                                .background(isSelected ? SuzuriColors.persimmonSoft : SuzuriColors.surface)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 7)
                                        .stroke(isSelected ? SuzuriColors.persimmon : SuzuriColors.hairline, lineWidth: 1)
                                )
                                .clipShape(RoundedRectangle(cornerRadius: 7))
                            }
                            .buttonStyle(.plain)
                            .modifier(DigitShortcutModifier(index: index))
                        }
                    }
                }
            }

            if server.clipboardIsConcealed {
                HStack(spacing: 8) {
                    Image(systemName: "lock.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(SuzuriColors.persimmon)
                    Text("Sensitive / password-manager clipboard item — hidden & blocked.")
                        .font(.system(size: 11.5))
                        .foregroundStyle(SuzuriColors.mist)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(11)
                .background(SuzuriColors.surface)
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(SuzuriColors.persimmon.opacity(0.5), lineWidth: 1))
                .clipShape(RoundedRectangle(cornerRadius: 10))
            } else if let oversized = server.clipboardOversizedBytes {
                HStack(spacing: 8) {
                    Image(systemName: "doc.badge.ellipsis")
                        .font(.system(size: 12))
                        .foregroundStyle(SuzuriColors.persimmon)
                    Text("Clipboard text is \(ByteCountFormatter.string(fromByteCount: Int64(oversized), countStyle: .file)) (over 512 KB text limit) — drop as a file instead.")
                        .font(.system(size: 11.5))
                        .foregroundStyle(SuzuriColors.mist)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(11)
                .background(SuzuriColors.surface)
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(SuzuriColors.persimmon.opacity(0.5), lineWidth: 1))
                .clipShape(RoundedRectangle(cornerRadius: 10))
            } else {
                ZStack(alignment: .topLeading) {
                    if server.clipboardDraft.isEmpty {
                        Text("Mac clipboard is empty — type a note to push...")
                            .font(.system(size: 11.5))
                            .foregroundStyle(SuzuriColors.faint)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 9)
                            .allowsHitTesting(false)
                    }
                    PlainTextClipboardEditor(text: $server.clipboardDraft, maxBytes: KazeServer.maxClipboardBytes)
                        .padding(2)
                        .frame(height: 86)
                }
                .background(SuzuriColors.surface)
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(SuzuriColors.hairline, lineWidth: 1))
                .clipShape(RoundedRectangle(cornerRadius: 10))
            }

            HStack(spacing: 8) {
                if !server.clipboardIsConcealed && server.clipboardOversizedBytes == nil && hasText {
                    let targetName = server.selectedTargetName
                    let isLive = server.isSelectedTargetConnected
                    Button(action: {
                        server.pushTextToAndroid(server.clipboardDraft)
                        onDismiss()
                    }) {
                        HStack {
                            Text(isLive ? "Push to \(targetName)" : "Queue for \(targetName)")
                                .font(.system(size: 12, weight: .bold))
                            Spacer()
                            Text("⌘↵")
                                .font(.system(size: 10.5, design: .monospaced))
                                .opacity(0.8)
                        }
                        .foregroundStyle(SuzuriColors.base)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .frame(maxWidth: .infinity)
                        .background(SuzuriColors.persimmon)
                        .clipShape(RoundedRectangle(cornerRadius: 9))
                    }
                    .buttonStyle(.plain)
                    .keyboardShortcut(.return, modifiers: [.command])
                }

                Button(action: onDismiss) {
                    Text("Cancel (Esc)")
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(SuzuriColors.mist)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(SuzuriColors.surface)
                        .overlay(RoundedRectangle(cornerRadius: 9).stroke(SuzuriColors.hairline, lineWidth: 1))
                        .clipShape(RoundedRectangle(cornerRadius: 9))
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.cancelAction)
            }
        }
        .padding(14)
        .frame(width: 384)
        .background {
            SuzuriGridBackground()
        }
        .clipShape(RoundedRectangle(cornerRadius: 16))
        .overlay(
            RoundedRectangle(cornerRadius: 16)
                .stroke(SuzuriColors.hairline, lineWidth: 1)
        )
        .preferredColorScheme(.dark)
    }
}

private struct DigitShortcutModifier: ViewModifier {
    let index: Int

    func body(content: Content) -> some View {
        if index >= 0 && index < 9, let scalar = String(index + 1).first {
            content.keyboardShortcut(KeyEquivalent(scalar), modifiers: [.command])
        } else {
            content
        }
    }
}
