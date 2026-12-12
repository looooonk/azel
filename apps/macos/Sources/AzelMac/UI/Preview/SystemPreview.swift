import PDFKit
import Quartz
import SwiftUI

struct QuickLookPreview: NSViewRepresentable {
    let url: URL

    func makeNSView(context: Context) -> NSView {
        guard let view = QLPreviewView(frame: .zero, style: .normal) else {
            return NSTextField(wrappingLabelWithString: "Quick Look is unavailable.")
        }
        view.autostarts = false
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        guard let preview = view as? QLPreviewView, preview.previewItem?.previewItemURL != url else { return }
        preview.previewItem = url as NSURL
    }

    static func dismantleNSView(_ view: NSView, coordinator: ()) {
        (view as? QLPreviewView)?.close()
    }
}

struct PDFPreview: View {
    enum Source: Equatable {
        case file(URL, revision: Int)
        case bytes(Data)

        func read() -> PDFDocument? {
            switch self {
            case .file(let url, _): PDFDocument(url: url)
            case .bytes(let data): PDFDocument(data: data)
            }
        }
    }

    let source: Source
    @State private var document: PDFDocument?
    @State private var failed = false

    var body: some View {
        Group {
            if let document {
                PDFReader(document: document)
            } else if failed {
                Text("This PDF could not be read.").foregroundStyle(.secondary)
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .task(id: source) {
            let next = await Task.detached(priority: .userInitiated) { source.read() }.value
            guard !Task.isCancelled else { return }
            document = next
            failed = next == nil
        }
    }
}

private struct PDFReader: NSViewRepresentable {
    let document: PDFDocument

    func makeNSView(context: Context) -> PDFView {
        let view = PDFView()
        view.autoScales = true
        return view
    }

    func updateNSView(_ view: PDFView, context: Context) {
        guard view.document !== document else { return }
        // An atomic save often changes the document while the reader is
        // several pages in. Keep the page and any manually chosen zoom.
        let page = view.currentPage.flatMap { view.document?.index(for: $0) }
        let scale = view.autoScales ? nil : view.scaleFactor
        view.document = document
        if let scale { view.scaleFactor = scale }
        if let page, page != NSNotFound, document.pageCount > 0,
           let target = document.page(at: min(page, document.pageCount - 1)) {
            view.go(to: target)
        }
    }
}
