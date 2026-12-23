import AppKit
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

/// Keep actions tied to the displayed frame. A tool can replace its screenshot while the menu is open.
struct ImageOriginal {
    let data: Data
    let url: URL?

    private var type: UTType? {
        if let source = CGImageSourceCreateWithData(data as CFData, nil), let type = CGImageSourceGetType(source) {
            return UTType(type as String)
        }
        return SVGImage.recognizes(data) ? .svg : nil
    }

    var filename: String {
        if let url, !url.pathExtension.isEmpty { return url.lastPathComponent }
        let name = url?.lastPathComponent ?? "Image"
        return type?.preferredFilenameExtension.map { name + "." + $0 } ?? name
    }

    @MainActor
    func copy(to board: NSPasteboard) -> Bool {
        guard let image = NSImage(data: data) else { return false }
        board.clearContents()
        // Include the original encoding for editors and a standard image representation for other apps.
        let written = board.writeObjects([image])
        if let type { return board.setData(data, forType: .init(type.identifier)) || written }
        return written
    }

    @MainActor
    func save(error: Binding<String?>) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = filename
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        Task {
            do {
                try await Task.detached { try data.write(to: destination, options: .atomic) }.value
            } catch let failure { error.wrappedValue = failure.localizedDescription }
        }
    }
}

struct ImageActions: ViewModifier {
    let original: ImageOriginal?
    @Binding var error: String?
    /// Whether a point is on the image, for a view that also covers the space around it.
    var covers: (CGPoint) -> Bool = { _ in true }
    var onDismiss: () -> Void = {}
    @State private var point: CGPoint?

    func body(content: Content) -> some View {
        content.overlay {
            if let original {
                Color.clear
                    .onSecondaryClickAt { if covers($0) { point = $0 } }
                    .overlay {
                        if let point {
                            Color.clear.frame(width: 1, height: 1)
                                .azelPopup(isPresented: Binding(get: { self.point != nil }, set: { if !$0 { self.point = nil } })) {
                                    menu(original)
                                }
                                .position(point)
                        }
                    }
            }
        }
        .onChange(of: point) { _, value in
            if value == nil { onDismiss() }
        }
    }

    private func menu(_ original: ImageOriginal) -> some View {
        VStack(spacing: 1) {
            SelectRow(title: "Copy image", symbol: "doc.on.doc") {
                point = nil
                if !original.copy(to: .general) { error = "Could not copy the image to the clipboard." }
            }
            SelectRow(title: "Save image as…", symbol: "arrow.down.to.line") {
                point = nil
                original.save(error: $error)
            }
            if let url = original.url {
                Divider().padding(.vertical, 3)
                SelectRow(title: url.isFileURL ? "Copy file path" : "Copy image address", symbol: "link") {
                    point = nil
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(url.isFileURL ? url.path : url.absoluteString, forType: .string)
                }
                if url.isFileURL {
                    SelectRow(title: "Show in Finder", symbol: "folder") {
                        point = nil
                        NSWorkspace.shared.activateFileViewerSelecting([url])
                    }
                }
            }
        }.padding(5).frame(width: 204)
    }
}
