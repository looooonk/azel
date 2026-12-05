import AppKit
import SwiftUI

/// NSTextView owns the selection, undo stack, and input method composition during streaming updates.
struct MessageEditor: NSViewRepresentable {
    @Binding var text: String
    @Binding var height: CGFloat
    var focusRequest: Int
    var dictationRequest = 0
    var sendKey: String
    var onDictationUnavailable: () -> Void = {}
    var onSend: () -> Void

    final class Editor: NSTextView {
        var sendKey = "Return"
        var send: (() -> Void)?
        override func keyDown(with event: NSEvent) {
            let flags = event.modifierFlags.intersection([.command, .option, .shift, .control])
            let isReturn = event.keyCode == 36 || event.keyCode == 76
            let submits = sendKey == "Return" ? flags.isEmpty : flags == .command
            if isReturn, submits, !hasMarkedText() { send?(); return }
            super.keyDown(with: event)
        }
    }

    @MainActor final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: MessageEditor
        var focusRequest: Int?
        var dictationRequest: Int?
        init(_ parent: MessageEditor) { self.parent = parent }
        func textDidChange(_ notification: Notification) {
            guard let editor = notification.object as? Editor else { return }
            parent.text = editor.string
            measure(editor)
        }
        func measure(_ editor: Editor) {
            guard let layout = editor.layoutManager, let container = editor.textContainer else { return }
            layout.ensureLayout(for: container)
            let measured = min(166, max(38, ceil(layout.usedRect(for: container).height) + 4))
            if abs(parent.height - measured) > 0.9 {
                DispatchQueue.main.async { [weak self] in self?.parent.height = measured }
            }
        }
    }
    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        let editor = Editor(frame: .zero)
        editor.isRichText = false
        editor.isAutomaticQuoteSubstitutionEnabled = false
        editor.isAutomaticDashSubstitutionEnabled = false
        editor.isAutomaticTextReplacementEnabled = false
        editor.drawsBackground = false
        editor.font = DesktopFont.editorFont(size: 14)
        editor.textColor = .labelColor
        editor.allowsUndo = true
        editor.textContainerInset = .zero
        editor.textContainer?.lineFragmentPadding = 0
        editor.textContainer?.widthTracksTextView = true
        editor.isVerticallyResizable = true
        editor.isHorizontallyResizable = false
        editor.autoresizingMask = [.width]
        editor.delegate = context.coordinator
        editor.setAccessibilityLabel("Message")
        scroll.documentView = editor
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let editor = scroll.documentView as? Editor else { return }
        let coordinator = context.coordinator
        coordinator.parent = self
        let enabled = context.environment.isEnabled
        editor.isEditable = enabled
        editor.isSelectable = enabled
        editor.send = enabled ? onSend : nil
        editor.sendKey = sendKey
        if editor.string != text && !editor.hasMarkedText() {
            editor.string = text
            editor.setSelectedRange(NSRange(location: (text as NSString).length, length: 0))
            editor.undoManager?.removeAllActions(withTarget: editor)
        }
        coordinator.measure(editor)
        if let previous = coordinator.dictationRequest, previous != dictationRequest, enabled {
            DispatchQueue.main.async { [weak editor] in
                guard let editor, let window = editor.window, window.makeFirstResponder(editor),
                      NSApp.sendAction(NSSelectorFromString("startDictation:"), to: NSApp, from: editor) else {
                    onDictationUnavailable()
                    return
                }
            }
        }
        coordinator.dictationRequest = dictationRequest
        if coordinator.focusRequest != focusRequest {
            coordinator.focusRequest = focusRequest
            DispatchQueue.main.async { [weak editor] in
                if let editor, editor.isEditable, let window = editor.window {
                    window.makeFirstResponder(editor)
                }
            }
        }
    }
}
