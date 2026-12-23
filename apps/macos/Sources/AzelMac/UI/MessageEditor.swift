import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// NSTextView owns the selection, undo stack, and input method composition during streaming updates.
struct MessageEditor: NSViewRepresentable {
    @Binding var text: String
    @Binding var height: CGFloat
    var focusRequest: Int
    var dictationRequest = 0
    var sendKey: String
    var onPasteFiles: (([URL]) -> Void)?
    var onPasteAttachments: (([ComposerAttachment]) -> Void)?
    var onDictationUnavailable: () -> Void = {}
    /// While set, Tab outside a list hands the draft to this instead of inserting a tab.
    var onQueue: (() -> Void)?
    /// While set, Shift-Tab outside a nested list item calls this instead of moving the focus back.
    var onSwitchHarness: (() -> Void)?
    var onSend: () -> Void

    final class Editor: NSTextView, NSTextStorageDelegate {
        var sendKey = "Return"
        var send: (() -> Void)?
        var queue: (() -> Void)?
        var switchHarness: (() -> Void)?
        private weak var styledStorage: NSTextStorage?
        private var styledText: String?
        private var styledFont: NSFont?
        private var styledInk: NSColor?
        private var plainLine = false
        private var listTail: ComposerMarkdown.ListTail?
        private var firstChange: Int?

        nonisolated func textStorage(_ textStorage: NSTextStorage, didProcessEditing mask: NSTextStorageEditActions,
                                     range edited: NSRange, changeInLength delta: Int) {
            guard mask.contains(.editedCharacters) else { return }
            MainActor.assumeIsolated {
                firstChange = min(firstChange ?? edited.location, edited.location)
            }
        }

        /// Comparing AppKit-backed strings in SwiftUI can normalize the
        /// entire draft on each keypress, even for a one-character append.
        var draftText: String {
            guard let storage = textStorage else { return string }
            // Styling, the binding and the next SwiftUI pass all read the
            // same edit. Reuse the native string until TextKit reports a
            // character change. Never reuse it during input composition.
            if let styledText, styledStorage === storage, storage.delegate === self,
               firstChange == nil, !storage.editedMask.contains(.editedCharacters), !hasMarkedText() {
                return styledText
            }
            return storage.draftSource()
        }

        func styleDraft(font: NSFont, ink: NSColor) {
            guard !hasMarkedText(), let storage = textStorage else { return }
            if storage.delegate == nil {
                styledStorage = nil
                storage.delegate = self
            }
            let source = draftText
            let sameStyle = styledStorage === storage && styledFont == font && styledInk == ink
            let change = firstChange
            firstChange = nil
            guard change != nil || styledText != source || !sameStyle else { return }

            let stable = sameStyle && storage.delegate === self ? min(change ?? 0, storage.length) : 0
            defer {
                styledStorage = storage
                styledText = source
                styledFont = font
                styledInk = ink
                typingAttributes = ComposerMarkdown.typingAttributes(in: storage, at: selectedRange().location, font: font, ink: ink)
            }
            if let styledText, ComposerMarkdown.continueWord(in: storage, from: styledText, to: source, at: stable) {
                return
            }
            if let listTail, stable >= NSMaxRange(listTail.marker),
               !source.containsBytes("]:"), styledText?.containsBytes("]:") == false {
                var last = ComposerMarkdown(storage: storage, font: font, ink: ink, startingAt: listTail.marker.location)
                if last.styleLastItem(listTail) { return }
            }
            let start = styledText.map { ComposerMarkdown.stablePrefix(in: $0, now: source, before: stable) } ?? 0
            var markdown = ComposerMarkdown(storage: storage, font: font, ink: ink, startingAt: start)
            markdown.apply(preservingPlainPrefix: plainLine ? stable : 0)
            listTail = markdown.listTail
            plainLine = markdown.plainLine
        }

        /// Styles each edit before the change notification measures the draft. Text typed in a code block
        /// takes the draft's taller font until it is styled, so the composer grew for a frame on each key.
        override func didChangeText() {
            if let styledFont, let styledInk { styleDraft(font: styledFont, ink: styledInk) }
            super.didChangeText()
        }

        var pasteFiles: (([URL]) -> Void)?
        var pasteAttachments: (([ComposerAttachment]) -> Void)?
        var canPasteAttachments: Bool {
            pasteAttachments != nil && (NSPasteboard.general.types ?? []).contains {
                $0 == .fileURL || UTType($0.rawValue)?.conforms(to: .image) == true
            }
        }
        override func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
            if menuItem.action == #selector(paste(_:)), isEditable, canPasteAttachments { return true }
            return super.validateMenuItem(menuItem)
        }
        override var readablePasteboardTypes: [NSPasteboard.PasteboardType] {
            guard pasteAttachments != nil else { return super.readablePasteboardTypes }
            let images = [UTType.png, .jpeg, .tiff, .gif, .webP, .heic, .svg].map { NSPasteboard.PasteboardType($0.identifier) }
            return images + [.fileURL] + super.readablePasteboardTypes
        }

        override func readSelection(from board: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
            if isEditable, let pasteFiles,
               let items = board.pasteboardItems, !items.isEmpty {
                let urls = items.compactMap { $0.string(forType: .fileURL).flatMap(URL.init(string:)) }
                if urls.count == items.count, urls.allSatisfy(\.isFileURL) {
                    pasteFiles(urls)
                    return true
                }
            }
            if isEditable, let pasteAttachments {
                let images = ComposerAttachment.read(board)
                if !images.isEmpty { pasteAttachments(images); return true }
            }
            return super.readSelection(from: board, type: type)
        }
        /// Any override keeps NSTextView on its classic click tracking. The newer tracking it uses
        /// otherwise puts a click on the empty line after a trailing newline at the end of the line above.
        override func mouseDown(with event: NSEvent) { super.mouseDown(with: event) }

        override func keyDown(with event: NSEvent) {
            let flags = event.modifierFlags.intersection([.command, .option, .shift, .control])
            let isReturn = event.keyCode == 36 || event.keyCode == 76
            let submits = sendKey == "Return" ? flags.isEmpty : flags == .command
            if isReturn, submits, !hasMarkedText() { send?(); return }
            // In a list, Tab nests the item instead.
            if event.keyCode == 48, flags.isEmpty, let queue, isEditable, !hasMarkedText() {
                if !editTab(nesting: true) { queue() }
                return
            }
            super.keyDown(with: event)
        }

        override func insertNewline(_ sender: Any?) {
            if !apply(lists.newline()) { super.insertNewline(sender) }
        }
        override func deleteBackward(_ sender: Any?) {
            let range = selectedRange()
            if range.length == 0, let storage = textStorage,
               ComposerLists.mayRemoveMarker(in: storage.mutableString, at: range.location),
               apply(lists.deleteBackward()) { return }
            super.deleteBackward(sender)
        }
        override func insertTab(_ sender: Any?) {
            if !editTab(nesting: true) { super.insertTab(sender) }
        }
        override func insertBacktab(_ sender: Any?) {
            if let switchHarness, isEditable, !hasMarkedText() {
                if !apply(lists.unnest()) { switchHarness() }
                return
            }
            if !editTab(nesting: false) { super.insertBacktab(sender) }
        }

        /// A list owns Tab even when the first item cannot move any further.
        private func editTab(nesting: Bool) -> Bool {
            guard isEditable, !hasMarkedText() else { return false }
            let draft = lists
            guard draft.selectsItem else { return false }
            apply(nesting ? draft.nest() : draft.unnest())
            return true
        }

        private var lists: ComposerLists { ComposerLists(string, selection: selectedRange()) }

        /// Apply the edit as one undoable change, leaving IME composition alone.
        @discardableResult
        private func apply(_ change: @autoclosure () -> ComposerListEdit?) -> Bool {
            guard isEditable, !hasMarkedText(), let edit = change() else { return false }
            breakUndoCoalescing()
            guard shouldChangeText(in: edit.range, replacementString: edit.replacement) else { return true }
            replaceCharacters(in: edit.range, with: edit.replacement)
            didChangeText()
            setSelectedRange(edit.selection)
            scrollRangeToVisible(edit.selection)
            return true
        }
    }

    @MainActor final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: MessageEditor
        var focusRequest: Int?
        var dictationRequest: Int?
        private var pendingHeight: CGFloat?

        init(_ parent: MessageEditor) { self.parent = parent }
        func textDidChange(_ notification: Notification) {
            guard let editor = notification.object as? Editor else { return }
            parent.text = editor.draftText
            // An edit is not a view update, so the editor grows in the pass that draws the new line. Growing
            // later drew a frame with the draft scrolled up a line to show the caret, then dropped it back.
            measure(editor, deferred: false)
        }
        /// Reports the height the draft needs.
        /// - Parameter deferred: Whether to report it after the current view update, which must not change state.
        func measure(_ editor: Editor, deferred: Bool = true) {
            guard let layout = editor.layoutManager, let container = editor.textContainer else { return }
            layout.ensureLayout(for: container)
            let measured = min(166, max(38, ceil(layout.usedRect(for: container).height) + 4))
            // A paste, resize or chat switch can queue a measurement just
            // before the user edits again, even back to the current height.
            let queued = pendingHeight != nil
            pendingHeight = nil
            guard abs(parent.height - measured) > 0.9 else { return }
            if !deferred {
                parent.height = measured
                return
            }
            pendingHeight = measured
            guard !queued else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, let height = pendingHeight else { return }
                pendingHeight = nil
                parent.height = height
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
        let editor = Editor(usingTextLayoutManager: false)
        editor.textContainer?.replaceLayoutManager(DocumentLayoutManager())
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
        if editor.isEditable != enabled { editor.isEditable = enabled }
        if editor.isSelectable != enabled { editor.isSelectable = enabled }
        if !enabled, editor.window?.firstResponder === editor {
            DispatchQueue.main.async { [weak editor] in
                guard let editor, !editor.isEditable, let window = editor.window, window.firstResponder === editor else { return }
                window.makeFirstResponder(nil)
            }
        }
        editor.send = enabled ? onSend : nil
        editor.queue = enabled ? onQueue : nil
        editor.switchHarness = enabled ? onSwitchHarness : nil
        editor.sendKey = sendKey
        editor.pasteFiles = onPasteFiles
        editor.pasteAttachments = onPasteAttachments
        if !editor.hasMarkedText(), editor.draftText != text {
            editor.string = text
            editor.setSelectedRange(NSRange(location: (text as NSString).length, length: 0))
            editor.undoManager?.removeAllActions(withTarget: editor)
        }
        editor.styleDraft(font: DesktopFont.editorFont(size: 14) ?? .systemFont(ofSize: 14),
                          ink: context.environment.themePalette.ink.nsColor)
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
        if enabled, coordinator.focusRequest != focusRequest {
            coordinator.focusRequest = focusRequest
            DispatchQueue.main.async { [weak editor] in
                if let editor, editor.isEditable, let window = editor.window {
                    window.makeFirstResponder(editor)
                }
            }
        }
    }
}
