import PDFKit
import SwiftUI

/// Patch content for the all-files browser. Preserve each file's own hunk coordinates.
struct PatchPreview: View {
    let patch: String
    let split: Bool

    private struct Line { var left: String?; var right: String? }
    private var rows: [Line] {
        let lines = patch.components(separatedBy: "\n")
        guard split else { return lines.map { Line(left: $0) } }
        var result: [Line] = [], removed: [String] = [], added: [String] = []
        func flush() {
            for i in 0..<max(removed.count, added.count) {
                result.append(Line(left: removed.indices.contains(i) ? removed[i] : nil,
                                   right: added.indices.contains(i) ? added[i] : nil))
            }
            removed = []; added = []
        }
        for line in lines {
            if line.hasPrefix("-") && !line.hasPrefix("--- ") { removed.append(line) }
            else if line.hasPrefix("+") && !line.hasPrefix("+++ ") { added.append(line) }
            else {
                flush()
                result.append(Line(left: line, right: line))
            }
        }
        flush()
        return result
    }

    var body: some View {
        let rows = rows
        return LazyVStack(alignment: .leading, spacing: 0) {
            ForEach(rows.indices, id: \.self) { index in
                let row = rows[index]
                HStack(spacing: 0) {
                    cell(row.left)
                    if split { Divider(); cell(row.right) }
                }
            }
        }.font(.system(size: 10, design: .monospaced)).textSelection(.enabled)
    }

    private func cell(_ text: String?) -> some View {
        let value = text ?? ""
        let added = value.hasPrefix("+") && !value.hasPrefix("+++ ")
        let removed = value.hasPrefix("-") && !value.hasPrefix("--- ")
        return Text(verbatim: value.isEmpty ? " " : value)
            .padding(.horizontal, 6).padding(.vertical, 1)
            .frame(maxWidth: .infinity, alignment: .leading)
            .foregroundStyle(value.hasPrefix("@@") ? .secondary : .primary)
            .background(added ? Color.green.opacity(0.14) : removed ? Color.red.opacity(0.15) : .clear)
    }
}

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
