import PDFKit
import SwiftUI

struct PDFComparison: View {
    let before: Data?
    let after: Data?
    var body: some View {
        HStack(spacing: 1) {
            ForEach([false, true], id: \.self) { modified in
                VStack(alignment: .leading, spacing: 5) {
                    Text(modified ? "After" : "Before").font(DesktopFont.caption).foregroundStyle(.secondary)
                    if let data = modified ? after : before {
                        PDFBytes(data: data)
                    } else { Text("No file").foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity) }
                }.frame(maxWidth: .infinity)
            }
        }
    }

    private struct PDFBytes: NSViewRepresentable {
        let data: Data
        final class Coordinator { var data: Data? }
        func makeCoordinator() -> Coordinator { Coordinator() }
        func makeNSView(context: Context) -> PDFView {
            let view = PDFView()
            view.autoScales = true
            return view
        }
        func updateNSView(_ view: PDFView, context: Context) {
            guard context.coordinator.data != data else { return }
            context.coordinator.data = data
            view.document = PDFDocument(data: data)
        }
    }
}
