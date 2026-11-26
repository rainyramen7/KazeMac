import AppKit
import SwiftUI

/// Floating Suzuri & Persimmon clipboard preview HUD triggered by ⌘⇧K so Mac never pushes blindly.
@MainActor
public final class ClipboardPreviewHUDController {
    public static let shared = ClipboardPreviewHUDController()

    private var panel: NSPanel?

    private init() {}

    public func show(server: KazeServer) {
        server.refreshClipboardPreview()
        close()

        let contentView = ClipboardPreviewHUDView(
            server: server,
            onDismiss: { [weak self] in self?.close() }
        )
        let hosting = NSHostingView(rootView: contentView)
        hosting.frame = NSRect(x: 0, y: 0, width: 376, height: 224)

        let hud = NSPanel(
            contentRect: hosting.frame,
            styleMask: [.borderless, .nonactivatingPanel, .titled],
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

        // Position near top-center of active screen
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
        panel = nil
    }
}

private struct ClipboardPreviewHUDView: View {
    @ObservedObject var server: KazeServer
    let onDismiss: () -> Void

    var body: some View {
        ZStack {
            SuzuriGridBackground()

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
                    if case .text(let s) = server.clipboardPreview {
                        let isUrl = s.hasPrefix("http://") || s.hasPrefix("https://")
                        Text(isUrl ? "URL" : "\(s.count)c")
                            .font(.system(size: 9.5, design: .monospaced))
                            .foregroundStyle(SuzuriColors.persimmon)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(SuzuriColors.persimmonSoft)
                            .clipShape(RoundedRectangle(cornerRadius: 4))
                    }
                }

                // Preview box
                Group {
                    switch server.clipboardPreview {
                    case .empty:
                        Text("Mac clipboard is empty. Copy text or a link first.")
                            .font(.system(size: 11.5))
                            .foregroundStyle(SuzuriColors.faint)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(11)
                            .background(SuzuriColors.surface)
                            .overlay(RoundedRectangle(cornerRadius: 10).stroke(SuzuriColors.hairline, lineWidth: 1))
                            .clipShape(RoundedRectangle(cornerRadius: 10))

                    case .concealedBlocked:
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

                    case .text(let text):
                        Text(text)
                            .font(.system(size: 11.5, design: .monospaced))
                            .foregroundStyle(SuzuriColors.ivory)
                            .lineLimit(4)
                            .frame(maxWidth: .infinity, minHeight: 54, alignment: .topLeading)
                            .padding(10)
                            .background(SuzuriColors.surface)
                            .overlay(RoundedRectangle(cornerRadius: 10).stroke(SuzuriColors.hairline, lineWidth: 1))
                            .clipShape(RoundedRectangle(cornerRadius: 10))
                    }
                }

                HStack(spacing: 8) {
                    if case .text(let text) = server.clipboardPreview {
                        let canPush = server.isConnected
                        Button(action: {
                            server.pushTextToAndroid(text)
                            onDismiss()
                        }) {
                            HStack {
                                Text(canPush ? "Push to \(server.connectedPeerName ?? "Phone")" : "Phone Not Connected")
                                    .font(.system(size: 12, weight: .bold))
                                Spacer()
                                Text("↵")
                                    .font(.system(size: 11, design: .monospaced))
                                    .opacity(0.8)
                            }
                            .foregroundStyle(canPush ? SuzuriColors.base : SuzuriColors.faint)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .frame(maxWidth: .infinity)
                            .background(canPush ? SuzuriColors.persimmon : SuzuriColors.surfaceAlt)
                            .clipShape(RoundedRectangle(cornerRadius: 9))
                        }
                        .buttonStyle(.plain)
                        .disabled(!canPush)
                        .keyboardShortcut(.defaultAction)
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
        }
        .frame(width: 376)
        .clipShape(RoundedRectangle(cornerRadius: 16))
        .overlay(
            RoundedRectangle(cornerRadius: 16)
                .stroke(SuzuriColors.hairline, lineWidth: 1)
        )
        .preferredColorScheme(.dark)
    }
}
