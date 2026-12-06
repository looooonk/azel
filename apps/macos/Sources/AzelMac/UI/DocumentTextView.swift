import AppKit
import SwiftUI

/// Leave clicks, links and word selection to TextKit. Track a plain mouse drag
/// across sibling text views until mouse-up, keeping controls and gutters separate.
final class DocumentTextView: NSTextView {
    weak var selection: DocumentSelection?
    var path = IndexPath()
    var rows: DocumentSelection.Rows?
    private(set) var trackingSelection = false
    private var dragEvent: NSEvent?
    private var autoscrollTimer: Timer?

    func bind(_ group: DocumentSelection?, path: IndexPath) {
        guard group !== selection || path != self.path else { return }
        selection = group
        self.path = path
        group?.register(self)
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func position(at windowPoint: NSPoint) -> DocumentSelection.Position {
        let point = convert(windowPoint, from: nil)
        let offset: Int
        if point.y < bounds.minY { offset = 0 }
        else if point.y > bounds.maxY { offset = textStorage?.length ?? 0 }
        else { offset = characterIndexForInsertion(at: point) }
        return .init(path: path, offset: offset)
    }

    override func mouseDown(with event: NSEvent) {
        selection?.clear(except: event.modifierFlags.contains(.shift) ? self : nil)
        guard let selection, let window, event.clickCount == 1,
              event.modifierFlags.intersection([.shift, .option, .control, .command]).isEmpty,
              window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp], until: .distantFuture,
                               inMode: .eventTracking, dequeue: false)?.type == .leftMouseDragged else {
            super.mouseDown(with: event)
            return
        }
        window.makeFirstResponder(self)
        trackingSelection = true
        selection.begin(at: position(at: event.locationInWindow))
    }

    override func mouseDragged(with event: NSEvent) {
        guard trackingSelection, let window else { super.mouseDragged(with: event); return }
        selection?.extend(to: event.locationInWindow, in: window)
        dragEvent = event
        autoscroll()
        guard autoscrollTimer == nil else { return }
        // Keep scrolling even if the pointer stops just outside the viewport.
        let timer = Timer(timeInterval: 0.05, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self, self.window != nil else { timer.invalidate(); return }
                self.autoscroll()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        autoscrollTimer = timer
    }

    private func autoscroll() {
        guard let dragEvent, let window else { return }
        var scroll = enclosingScrollView
        while let current = scroll {
            if current.documentView?.autoscroll(with: dragEvent) == true {
                selection?.extend(to: dragEvent.locationInWindow, in: window)
            }
            scroll = current.superview?.enclosingScrollView
        }
    }

    private func endTracking() {
        trackingSelection = false
        dragEvent = nil
        autoscrollTimer?.invalidate()
        autoscrollTimer = nil
    }

    override func mouseUp(with event: NSEvent) {
        guard trackingSelection else { super.mouseUp(with: event); return }
        if let window { selection?.extend(to: event.locationInWindow, in: window) }
        endTracking()
    }

    override func writeSelection(to pboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
        if type == .string, selection?.copy(to: pboard, rows: rows) == true { return true }
        return super.writeSelection(to: pboard, type: type)
    }

    override func copy(_ sender: Any?) {
        if selection?.copy(to: .general, rows: rows) != true { super.copy(sender) }
    }

    override func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(copy(_:)), selection?.hasSelection == true { return true }
        return super.validateMenuItem(menuItem)
    }

    override func keyDown(with event: NSEvent) {
        selection?.clear(except: self)
        super.keyDown(with: event)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        let center = NotificationCenter.default
        let changes = [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification]
        for name in changes { center.removeObserver(self, name: name, object: nil) }
        guard let window else { return }
        for name in changes { center.addObserver(self, selector: #selector(windowKeyChanged), name: name, object: window) }
    }

    /// The views of a shared selection draw in the first responder's color, which
    /// follows the window's key status.
    @objc private func windowKeyChanged(_ notification: Notification) {
        if selectedRange().length > 0 { needsDisplay = true }
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned {
            endTracking()
            selection?.clear()
        }
        return resigned
    }
}

extension DocumentTextView {
    static func readOnly() -> DocumentTextView {
        let text = DocumentTextView(usingTextLayoutManager: false)
        text.textContainer?.replaceLayoutManager(DocumentLayoutManager())
        // Selected text keeps its own color, as it does in the views that are not first responder.
        text.selectedTextAttributes = [.backgroundColor: NSColor.selectedTextBackgroundColor]
        text.isEditable = false
        text.isSelectable = true
        text.drawsBackground = false
        text.isHorizontallyResizable = false
        text.isVerticallyResizable = false
        text.minSize = .zero
        text.maxSize = CGSize(width: 1_000_000, height: 1_000_000)
        text.textContainerInset = .zero
        text.textContainer?.lineFragmentPadding = 0
        text.textContainer?.widthTracksTextView = true
        text.textContainer?.heightTracksTextView = false
        return text
    }

    func measured(_ proposal: ProposedViewSize) -> CGSize? {
        guard let storage = textStorage else { return nil }
        let width = min(1_000_000, max(1, proposal.width ?? 1_000_000))
        let rect = storage.boundingRect(with: CGSize(width: width, height: .greatestFiniteMagnitude),
                                        options: [.usesLineFragmentOrigin, .usesFontLeading])
        return CGSize(width: min(width, max(1, ceil(rect.width))), height: max(1, ceil(rect.height)))
    }
}
