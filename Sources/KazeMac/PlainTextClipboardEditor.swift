import AppKit
import SwiftUI

/// Plain-text-only NSTextView that disables rich text, HTML pasteboard parsing,
/// Writing Tools / Apple Intelligence XPC, spell/grammar checking, and Data Detectors
/// so clipboard editing is instant, memory-light, and never corrupts code or URLs.
private final class KazePlainTextView: NSTextView {
    override var readablePasteboardTypes: [NSPasteboard.PasteboardType] {
        [.string]
    }

    override func paste(_ sender: Any?) {
        pasteAsPlainText(sender)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard flags == .command,
              window?.firstResponder === self,
              let chars = event.charactersIgnoringModifiers?.lowercased() else {
            return super.performKeyEquivalent(with: event)
        }
        switch chars {
        case "v":
            pasteAsPlainText(nil)
            return true
        case "c":
            copy(nil)
            return true
        case "x":
            cut(nil)
            return true
        case "a":
            selectAll(nil)
            return true
        case "z":
            undoManager?.undo()
            return true
        default:
            return super.performKeyEquivalent(with: event)
        }
    }
}

/// Lightweight SwiftUI wrapper around a plain-text NSScrollView + NSTextView.
public struct PlainTextClipboardEditor: NSViewRepresentable {
    @Binding var text: String
    var maxBytes: Int = 512 * 1024

    public init(text: Binding<String>, maxBytes: Int = 512 * 1024) {
        self._text = text
        self.maxBytes = maxBytes
    }

    public func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    public func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true

        let textStorage = NSTextStorage()
        let layoutManager = NSLayoutManager()
        textStorage.addLayoutManager(layoutManager)
        let textContainer = NSTextContainer(containerSize: NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        textContainer.widthTracksTextView = true
        layoutManager.addTextContainer(textContainer)

        let textView = KazePlainTextView(frame: .zero, textContainer: textContainer)
        textView.delegate = context.coordinator
        textView.drawsBackground = false
        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsImageEditing = false
        textView.isEditable = true
        textView.isSelectable = true
        textView.allowsUndo = true
        textView.usesFindBar = false
        textView.usesFindPanel = false

        // Disable heavy macOS text services (NLP, DataDetectors, Spellcheck, WritingTools)
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticDataDetectionEnabled = false
        textView.isAutomaticLinkDetectionEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isContinuousSpellCheckingEnabled = false
        textView.isGrammarCheckingEnabled = false
        textView.isAutomaticTextCompletionEnabled = false
        textView.smartInsertDeleteEnabled = false
        if #available(macOS 15.0, *) {
            textView.writingToolsBehavior = .none
        }

        textView.font = NSFont.monospacedSystemFont(ofSize: 11.5, weight: .regular)
        textView.textColor = NSColor(srgbRed: 0xF2 / 255.0, green: 0xEF / 255.0, blue: 0xE9 / 255.0, alpha: 1.0)
        textView.insertionPointColor = NSColor(srgbRed: 0xE0 / 255.0, green: 0x5A / 255.0, blue: 0x3A / 255.0, alpha: 1.0)
        textView.selectedTextAttributes = [
            .backgroundColor: NSColor(srgbRed: 0xE0 / 255.0, green: 0x5A / 255.0, blue: 0x3A / 255.0, alpha: 0.30),
            .foregroundColor: NSColor(srgbRed: 0xF2 / 255.0, green: 0xEF / 255.0, blue: 0xE9 / 255.0, alpha: 1.0)
        ]
        textView.textContainerInset = NSSize(width: 4, height: 6)
        textView.minSize = NSSize(width: 0, height: 0)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]

        textView.string = text
        scrollView.documentView = textView
        return scrollView
    }

    public func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let textView = scrollView.documentView as? NSTextView else { return }
        if !context.coordinator.isUpdatingFromTextView && textView.string != text {
            textView.string = text
        }
    }

    public final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: PlainTextClipboardEditor
        var isUpdatingFromTextView = false

        init(_ parent: PlainTextClipboardEditor) {
            self.parent = parent
        }

        public func textDidChange(_ notification: Notification) {
            guard let textView = notification.object as? NSTextView else { return }
            let value = textView.string
            if value.utf8.count > parent.maxBytes {
                let capped = String(value.utf8.prefix(parent.maxBytes)) ?? String(value.prefix(parent.maxBytes / 4))
                if textView.string != capped {
                    textView.string = capped
                }
                isUpdatingFromTextView = true
                parent.text = capped
                isUpdatingFromTextView = false
                return
            }
            isUpdatingFromTextView = true
            parent.text = value
            isUpdatingFromTextView = false
        }
    }
}
