import AppKit
import SwiftUI

private final class TextMenuRequest {
    weak var editor: NSTextView?
    let point: CGPoint
    let secure: Bool
    init(_ editor: NSTextView, point: CGPoint, secure: Bool) {
        self.editor = editor
        self.point = point
        self.secure = secure
    }
}

/// Intercept the field editor's contextual menu only inside this workspace window.
/// Editing actions still go through NSTextView, preserving selection and undo.
private struct TextMenuMonitor: NSViewRepresentable {
    let open: (TextMenuRequest) -> Void
    final class Monitor: NSView {
        override var isFlipped: Bool { true }
        var open: ((TextMenuRequest) -> Void)?
        var token: Any?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stop()
            guard window != nil else { return }
            token = NSEvent.addLocalMonitorForEvents(matching: [.rightMouseDown, .leftMouseDown]) { [weak self] event in
                guard let self, let window = self.window, window === event.window,
                      event.type == .rightMouseDown || event.modifierFlags.contains(.control),
                      let content = window.contentView,
                      let hit = content.hitTest(content.convert(event.locationInWindow, from: nil)) else { return event }
                var view: NSView? = hit
                while let candidate = view {
                    var editor = candidate as? NSTextView
                    if let field = candidate as? NSTextField, field.isEditable || field.isSelectable {
                        if field.currentEditor() == nil { window.makeFirstResponder(field) }
                        editor = field.currentEditor() as? NSTextView
                    }
                    if let editor, editor.isSelectable {
                        window.makeFirstResponder(editor)
                        self.open?(TextMenuRequest(editor, point: self.convert(event.locationInWindow, from: nil),
                                                   secure: candidate is NSSecureTextField || editor.delegate is NSSecureTextField
                                                       || editor.accessibilitySubrole() == .secureTextField))
                        return nil
                    }
                    view = candidate.superview
                }
                return event
            }
        }
        func stop() { if let token { NSEvent.removeMonitor(token); self.token = nil } }
    }
    func makeNSView(context: Context) -> Monitor { Monitor() }
    func updateNSView(_ view: Monitor, context: Context) { view.open = open }
    static func dismantleNSView(_ view: Monitor, coordinator: ()) { view.stop() }
}

private struct TextMenus: ViewModifier {
    @State private var request: TextMenuRequest?

    func body(content: Content) -> some View {
        content.background { TextMenuMonitor { request = $0 }.allowsHitTesting(false) }
            .overlay {
                if let request, let editor = request.editor {
                    GeometryReader { _ in
                        Color.clear.frame(width: 1, height: 1)
                            .azelPopup(isPresented: Binding(get: { self.request != nil }, set: { if !$0 { self.request = nil } })) {
                                VStack(alignment: .leading, spacing: 1) {
                                    if !request.secure {
                                        SelectRow(title: "Cut", symbol: "scissors") { editor.cut(nil); self.request = nil }
                                            .disabled(!editor.isEditable || editor.selectedRange().length == 0)
                                        SelectRow(title: "Copy", symbol: "doc.on.doc") { editor.copy(nil); self.request = nil }
                                            .disabled(editor.selectedRange().length == 0)
                                    }
                                    SelectRow(title: "Paste", symbol: "clipboard") {
                                        if editor is MessageEditor.Editor { editor.paste(nil) } else { editor.pasteAsPlainText(nil) }
                                        self.request = nil
                                    }
                                        .disabled(!editor.isEditable || (NSPasteboard.general.availableType(from: [.string]) == nil && (editor as? MessageEditor.Editor)?.canPasteAttachments != true))
                                    SelectRow(title: "Select all", symbol: "selection.pin.in.out") { editor.selectAll(nil); self.request = nil }
                                }.padding(5).frame(width: 155)
                            }
                            .position(request.point)
                    }.popupHost()
                }
            }
    }
}

extension View {
    func textEditingMenus() -> some View { modifier(TextMenus()) }
}
