import SwiftUI

struct PreviewCode: View {
    @StateObject private var leadingSelection = DocumentSelection()
    @StateObject private var trailingSelection = DocumentSelection()
    let source: PreviewSource
    let diff: PreviewDiff?
    let split: Bool
    let target: Int?
    let hunk: Int?
    var lineRequest = 0

    var body: some View {
        let rows = diff?.rows(split: split)
        let destination = rows.map { $0.destination(line: target, hunk: hunk) } ?? target
        GeometryReader { geometry in
            ScrollViewReader { reader in
                ScrollView(diff != nil && split ? .vertical : [.horizontal, .vertical]) {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        if let diff, let rows {
                            if diff.hunks.isEmpty {
                                Text("No changes").foregroundStyle(.secondary).padding(8)
                            }
                            let before = DocumentSelection.lines(in: rows.indices) { diff.before.lineText(at: rows[$0].before) }
                            let after = DocumentSelection.lines(in: rows.indices) { diff.after.lineText(at: rows[$0].after) }
                            let unified = DocumentSelection.lines(in: rows.indices) { index in
                                let row = rows[index]
                                return row.after != nil ? diff.after.lineText(at: row.after) : diff.before.lineText(at: row.before)
                            }
                            ForEach(rows.indices, id: \.self) { index in
                                let row = rows[index]
                                if split {
                                    HStack(alignment: .top, spacing: 0) {
                                        cell(row.before, in: diff.before, rows: before, kind: row.kind == .context ? .context : .removed)
                                            .frame(width: max(1, (geometry.size.width - 1) / 2), alignment: .leading)
                                        Divider()
                                        cell(row.after, in: diff.after, rows: after, kind: row.kind == .context ? .context : .added)
                                            .environment(\.documentSelection, trailingSelection)
                                            .background(target != nil && row.after == target ? Color.yellow.opacity(0.13) : .clear)
                                            .frame(width: max(1, (geometry.size.width - 1) / 2), alignment: .leading)
                                    }.fixedSize(horizontal: false, vertical: true).selectionPart(row.id).id(row.id)
                                } else {
                                    cell(row.after ?? row.before, in: row.after != nil ? diff.after : diff.before, rows: unified, kind: row.kind)
                                        .selectionPart(row.id)
                                        .frame(minWidth: geometry.size.width, alignment: .leading)
                                        .background(target != nil && row.after == target ? Color.yellow.opacity(0.13) : .clear).id(row.id)
                                }
                            }
                        } else {
                            let lines = DocumentSelection.lines(in: source.lines.indices) { source.lineText(at: $0) }
                            ForEach(source.lines.indices, id: \.self) { index in
                                cell(index, in: source, rows: lines, kind: .context).selectionPart(index)
                                    .frame(minWidth: geometry.size.width, alignment: .leading)
                                    .background(index == target ? Color.yellow.opacity(0.13) : .clear).id(index)
                            }
                        }
                    }.padding(.vertical, 7).environment(\.documentSelection, leadingSelection)
                }
                .task(id: PreviewPosition(line: destination, request: lineRequest)) {
                    guard let row = destination else { return }
                    await Task.yield()
                    if !Task.isCancelled { reader.scrollTo(row, anchor: .center) }
                }
            }
        }
    }

    private func cell(_ number: Int?, in source: PreviewSource, rows: @escaping DocumentSelection.Rows, kind: PreviewDiff.Row.Kind) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 9) {
            Text(number.map { String($0 + 1) } ?? "").foregroundStyle(.tertiary)
                .lineLimit(1).frame(width: source.lines.count >= 100_000 ? 49 : 37, alignment: .trailing)
            if let number, source.lines.indices.contains(number) {
                SelectableCodeText(content: source.lines[number], size: 11, rows: rows)
                    .fixedSize(horizontal: !(diff != nil && split), vertical: true)
                    .alignmentGuide(.firstTextBaseline) { _ in NSFont.monospacedSystemFont(ofSize: 11, weight: .regular).ascender }
            }
            Spacer(minLength: 10)
        }
        .font(.system(size: 11, design: .monospaced))
        .frame(minHeight: 16, maxHeight: diff != nil && split ? .infinity : nil, alignment: .topLeading)
        .background(kind == .added ? Color.green.opacity(0.14) : kind == .removed ? Color.red.opacity(0.15) : .clear)
    }
}
