import SwiftUI

struct PreviewCode: View {
    @StateObject private var leadingSelection = DocumentSelection()
    @StateObject private var trailingSelection = DocumentSelection()
    let source: PreviewSource
    let diff: PreviewDiff?
    let split: Bool
    let target: Int?
    let hunk: Int?

    var body: some View {
        GeometryReader { geometry in
            ScrollViewReader { reader in
                ScrollView(diff != nil && split ? .vertical : [.horizontal, .vertical]) {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        if let diff {
                            if diff.hunks.isEmpty {
                                Text("No changes").foregroundStyle(.secondary).padding(8)
                            }
                            let rows = diff.rows(split: split)
                            let before = DocumentSelection.lines(in: rows.indices) { diff.before.lineText(at: rows[$0].before) }
                            let after = DocumentSelection.lines(in: rows.indices) { diff.after.lineText(at: rows[$0].after) }
                            let unified = DocumentSelection.lines(in: rows.indices) { index in
                                let row = rows[index]
                                return row.after != nil ? diff.after.lineText(at: row.after) : diff.before.lineText(at: row.before)
                            }
                            ForEach(rows) { row in
                                if split {
                                    HStack(spacing: 0) {
                                        cell(row.before, in: diff.before, rows: before, kind: row.kind == .context ? .context : .removed)
                                            .frame(width: max(1, (geometry.size.width - 1) / 2), alignment: .leading)
                                        Divider()
                                        cell(row.after, in: diff.after, rows: after, kind: row.kind == .context ? .context : .added)
                                            .environment(\.documentSelection, trailingSelection)
                                            .frame(width: max(1, (geometry.size.width - 1) / 2), alignment: .leading)
                                    }.selectionPart(row.id).id(row.id)
                                } else {
                                    cell(row.after ?? row.before, in: row.after != nil ? diff.after : diff.before, rows: unified, kind: row.kind)
                                        .selectionPart(row.id)
                                        .frame(minWidth: geometry.size.width, alignment: .leading).id(row.id)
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
                .task(id: "\(target ?? -1)|\(hunk ?? -1)|\(split)|\(diff?.hunks.count ?? -1)") {
                    var row = target
                    if let diff {
                        let rows = diff.rows(split: split)
                        if let hunk, diff.hunks.indices.contains(hunk), target == nil {
                            let change = diff.hunks[hunk]
                            row = rows.first { $0.kind != .context && ($0.before == change.before.lowerBound || $0.after == change.after.lowerBound) }?.id
                        } else if let target { row = rows.first { $0.after == target }?.id }
                    }
                    if let row { await Task.yield(); reader.scrollTo(row, anchor: .center) }
                }
            }
        }
    }

    private func cell(_ number: Int?, in source: PreviewSource, rows: @escaping DocumentSelection.Rows, kind: PreviewDiff.Row.Kind) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 9) {
            Text(number.map { String($0 + 1) } ?? "").foregroundStyle(.tertiary).frame(width: 37, alignment: .trailing)
            if let number, source.lines.indices.contains(number) {
                SelectableCodeText(content: source.lines[number], size: 11, rows: rows)
                    .fixedSize(horizontal: !(diff != nil && split), vertical: true)
                    .alignmentGuide(.firstTextBaseline) { _ in NSFont.monospacedSystemFont(ofSize: 11, weight: .regular).ascender }
            }
            Spacer(minLength: 10)
        }
        .font(.system(size: 11, design: .monospaced))
        .frame(minHeight: 16)
        .background(kind == .added ? Color.green.opacity(0.14) : kind == .removed ? Color.red.opacity(0.15) : .clear)
    }
}
