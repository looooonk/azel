import AppKit
import SwiftUI

/// Leave clicks, links and word selection to TextKit. Track a plain mouse drag
/// across sibling text views until mouse-up, keeping controls and gutters separate.
final class DocumentTextView: NSTextView, NSTextStorageDelegate {
    weak var selection: DocumentSelection?
    var path = IndexPath()
    var rows: DocumentSelection.Rows?
    private(set) var trackingSelection = false
    private var dragEvent: NSEvent?
    private var autoscrollTimer: Timer?
    /// Sizes measured for the current text, by proposed width. SwiftUI asks again on every layout pass,
    /// and typesetting a paragraph each time made long transcripts slow to update.
    private var measurements: [CGFloat: CGSize] = [:]
    /// A text view made around an existing container does not keep its text system alive.
    private var storage: NSTextStorage?

    func bind(_ group: DocumentSelection?, path: IndexPath) {
        guard group !== selection || path != self.path else { return }
        if group !== selection && trackingSelection { endTracking() }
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
        if window != nil { _ = Self.keyObservers }
        // SwiftUI adds the view to its host before the host joins a window.
        stopWatchingFrames()
    }

    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        // Joining a superview already in a window, the view moved to the window before AppKit started watching.
        guard window != nil else { return }
        DispatchQueue.main.async { [weak self] in self?.stopWatchingFrames() }
    }

    /// Stops AppKit calling the view whenever any view in the app changes its frame.
    ///
    /// Outside a clip view, a text view watches every view's frame for a clip view to scroll in. Every view that
    /// moved then called every text view: unfolding a long turn's work moves hundreds of views past dozens of
    /// text views. AppKit starts watching once the view has joined its superview, after `viewDidMoveToSuperview`.
    private func stopWatchingFrames() {
        guard !(superview is NSClipView) else { return }
        NotificationCenter.default.removeObserver(self, name: NSView.frameDidChangeNotification, object: nil)
    }

    /// The views of a shared selection draw in the first responder's color, which follows the window's
    /// key status. One observer for every window, since registering each of thousands of text views made
    /// adding and removing them slower the more there were.
    private static let keyObservers = [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification].map { name in
        NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { notification in
            MainActor.assumeIsolated {
                // Other views draw their own selection the same way whether or not the window is key.
                guard let window = notification.object as? NSWindow,
                      let responder = window.firstResponder as? DocumentTextView else { return }
                responder.selection?.redrawSelected(in: window)
            }
        }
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
        // Building the text system first skips the layout manager a plain text view would make and
        // discard. Each discarded one unregisters observers, which grows slower with every text view.
        let storage = NSTextStorage()
        let manager = DocumentLayoutManager()
        storage.addLayoutManager(manager)
        let container = NSTextContainer(size: CGSize(width: 1_000_000, height: 1_000_000))
        manager.addTextContainer(container)
        let text = DocumentTextView(frame: .zero, textContainer: container)
        text.storage = storage
        storage.delegate = text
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

    func measured(_ proposal: ProposedViewSize, scale: CGFloat, plainCode: Bool = false) -> CGSize? {
        guard let storage = textStorage else { return nil }
        let width = Self.columnWidth(proposal, scale: scale)
        if let size = measurements[width] { return size }
        let size: CGSize
        if plainCode, let unwrapped = Self.codeSize(storage), unwrapped.width <= width {
            size = unwrapped
        } else {
            size = Self.textSize(storage, width: width)
        }
        // A resizing window proposes a new width on every frame; keep only the latest few.
        if measurements.count >= 4 { measurements.removeAll(keepingCapacity: true) }
        measurements[width] = size
        return size
    }

    nonisolated static func columnWidth(_ proposal: ProposedViewSize, scale: CGFloat) -> CGFloat {
        // SwiftUI aligns both edges of the native view to pixels. A fraction
        // of a point lost there can wrap a whole word onto the next row.
        let proposed = min(1_000_000, max(1, proposal.width ?? 1_000_000))
        return (proposed * scale).rounded(.down) / scale
    }

    nonisolated static func textSize(_ text: NSAttributedString, width: CGFloat) -> CGSize {
        let rect = text.boundingRect(with: CGSize(width: width, height: .greatestFiniteMagnitude),
                                     options: [.usesLineFragmentOrigin, .usesFontLeading])
        return CGSize(width: min(width, max(1, ceil(rect.width))), height: max(1, ceil(rect.height)))
    }

    /// Monospaced printable ASCII fits a uniform grid. When the whole block
    /// fits the column we can measure a single glyph and keep TextKit's
    /// full layout for drawing, selection and any narrower proposal.
    static func codeSize(_ text: NSAttributedString) -> CGSize? {
        guard text.length >= 2_048, let font = text.attribute(.font, at: 0, effectiveRange: nil) as? NSFont else { return nil }
        let bytes = text.string.nativeUTF8.utf8
        // Trailing whitespace on the last line has special layout rules.
        guard let last = bytes.last, last > 0x20 else { return nil }
        var columns = 0, longest = 0, lines = 1
        for byte in bytes {
            if byte == UInt8(ascii: "\n") {
                longest = max(columns, longest)
                columns = 0
                lines += 1
            } else {
                guard byte >= 0x20, byte < 0x7f else { return nil }
                columns += 1
            }
        }
        let cell = NSAttributedString(string: "M", attributes: [.font: font])
            .boundingRect(with: CGSize(width: 1_000, height: CGFloat.greatestFiniteMagnitude),
                          options: [.usesLineFragmentOrigin, .usesFontLeading])
        return CGSize(width: ceil(cell.width * CGFloat(max(columns, longest))), height: ceil(cell.height * CGFloat(lines)))
    }

    nonisolated func textStorage(_ textStorage: NSTextStorage, didProcessEditing editedMask: NSTextStorageEditActions,
                                 range editedRange: NSRange, changeInLength delta: Int) {
        MainActor.assumeIsolated { measurements.removeAll(keepingCapacity: true) }
    }
}
