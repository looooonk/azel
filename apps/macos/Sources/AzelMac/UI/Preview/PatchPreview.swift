import AppKit
import SwiftUI

struct PatchPreview: View {
    @StateObject private var leftSelection = DocumentSelection()
    @StateObject private var rightSelection = DocumentSelection()
    let patch: String
    let split: Bool
    var fileExtension = ""
    var loadContext: (() async throws -> [String])?
    @State private var width: CGFloat = 0
    /// Nil until the patch is first laid out off the main thread.
    @State private var rows: [PatchLines.Row]?
    @State private var expanded = Set<PatchLines.Gap>()
    @State private var context: [String]?
    @State private var loading: PatchLines.Gap?
    @State private var error: String?
    @State private var highlighting = PatchSyntax()
    @State private var requestID: UUID?
    @Environment(\.colorScheme) private var scheme
    @Environment(\.themeVariant) private var shownVariant
    @Environment(\.foldingHold) private var folding
    private var darkSource: Bool { (shownVariant ?? ThemeVariant(scheme)) == .dark }

    private let gutter: CGFloat = 36

    // Keep a single height from requesting the diff through parsing it.
    // Counting the patch's lines here also walks a large file on the UI thread.
    static var placeholder: some View { CodeSkeleton(lines: 6) }

    /// Layout, dragging and copying use the same expanded row order.
    private var visibleRows: [PatchLines.Row] {
        guard let rows else { return [] }
        guard !expanded.isEmpty, let context else { return rows }
        return rows.flatMap { row -> [PatchLines.Row] in
            guard case .gap(let gap) = row, expanded.contains(gap) else { return [row] }
            return [row] + gap.old.compactMap { index in
                guard context.indices.contains(index - 1) else { return nil }
                let text = context[index - 1]
                return .lines(old: .init(number: index, text: text),
                              new: .init(number: gap.newStart + index - gap.old.lowerBound, text: text), changed: false)
            }
        }
    }

    var body: some View {
        let visible = visibleRows
        Group {
            if rows == nil {
                Self.placeholder
            } else {
                HStack(alignment: .top, spacing: 0) {
                    column(visible, side: split ? .old : .unified)
                    if split {
                        Rectangle().fill(PanelColor.line).frame(width: 1)
                        column(visible, side: .new)
                    }
                }
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .onChange(of: patch) { expanded = []; context = nil; loading = nil; requestID = nil; error = nil }
        .task(id: LayoutKey(patch: patch, split: split)) {
            let parsed = await Task.detached(priority: .userInitiated) { PatchLines(patch, split: split).rows }.value
            if !Task.isCancelled { rows = parsed }
        }
        .task(id: HighlightKey(patch: patch, ext: fileExtension, dark: darkSource)) {
            guard !fileExtension.isEmpty, patch.utf8.count < 300_000 else { highlighting = PatchSyntax(); return }
            let dark = darkSource
            let result = await Task.detached(priority: .utility) {
                PatchSyntax(patch: patch, ext: fileExtension, dark: dark)
            }.value
            if !Task.isCancelled { highlighting = result }
        }
        .azelError("Could not load unchanged lines", message: $error)
    }

    private struct LayoutKey: Equatable { let patch: String; let split: Bool }
    private struct HighlightKey: Equatable { let patch: String; let ext: String; let dark: Bool }
    private enum Side { case old, new, unified }

    private func columnWidth(_ side: Side) -> CGFloat {
        // The divider can leave an odd number of points. Rounding up would add a
        // horizontal scrollbar to the narrower column even when its text fits.
        max(1, side == .unified ? width : floor((width - 1) / 2))
    }

    private func column(_ rows: [PatchLines.Row], side: Side) -> some View {
        let segments = segments(rows, side: side)
        var texts: [Int: String] = [:]
        for segment in segments {
            if case .lines(let row, let lines) = segment.kind {
                texts[row] = lines.map(\.text).joined(separator: "\n")
            }
        }
        let source = DocumentSelection.lines(in: rows.indices) { texts[$0] }
        let minWidth = columnWidth(side)
        // Inside a horizontal scroll view a lazy stack would lay out every row anyway, and a block holds a
        // hundred of them, so a plain stack has few children.
        return ScrollView(.horizontal) {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(segments) { segment in
                    switch segment.kind {
                    case .gap(let gap):
                        gapRow(gap, side: side)
                    case .lines(let row, let lines):
                        PatchBlock(content: .lines(lines), numberColumns: side == .unified ? 2 : 1, minWidth: minWidth, rows: source)
                            .selectionPart(row)
                    case .hatch(let count):
                        PatchBlock(content: .hatch(count), numberColumns: 1, minWidth: minWidth)
                    }
                }
            }
            .frame(minWidth: minWidth, alignment: .leading)
        }
        .font(.system(size: 11, design: .monospaced)).frame(maxWidth: .infinity)
        .environment(\.documentSelection, side == .new ? rightSelection : leftSelection)
    }

    private struct Segment: Identifiable {
        enum Kind {
            case gap(PatchLines.Gap)
            /// Rows with text on this side, starting at `row`.
            case lines(row: Int, [PatchBlock.Line])
            case hatch(Int)
        }

        /// The first row of the segment.
        let id: Int
        var kind: Kind
    }

    /// Groups one side's rows into gaps, runs of rows without a line on this side, and blocks of lines.
    private func segments(_ rows: [PatchLines.Row], side: Side) -> [Segment] {
        var segments: [Segment] = []
        // Appending through the last segment's enum payload copies its
        // array on every row. Keep the current block mutable until full.
        var pending: [PatchBlock.Line] = []
        func flush(before index: Int) {
            guard !pending.isEmpty else { return }
            let row = index - pending.count
            segments.append(Segment(id: row, kind: .lines(row: row, pending)))
            pending = []
        }
        func add(_ line: PatchBlock.Line?, at index: Int) {
            if let line {
                pending.append(line)
                if pending.count == PatchBlock.maximumRows { flush(before: index + 1) }
                return
            }
            flush(before: index)
            if case .hatch(let count)? = segments.last?.kind, count < PatchBlock.maximumRows {
                segments[segments.count - 1].kind = .hatch(count + 1)
            } else {
                segments.append(Segment(id: index, kind: .hatch(1)))
            }
        }
        for (index, row) in rows.enumerated() {
            switch row {
            case .gap(let gap):
                flush(before: index)
                segments.append(Segment(id: index, kind: .gap(gap)))
            case let .lines(old, new, changed):
                guard let item = side == .old ? old : side == .new ? new : new ?? old else { add(nil, at: index); continue }
                let change: PatchBlock.Change? = changed ? (side == .old || (side == .unified && new == nil) ? .removed : .added) : nil
                let other = changed && old != nil && new != nil ? (side == .old ? new?.text : old?.text) : nil
                let emphasis = other.flatMap { PatchSyntax.changedRange(in: item.text, comparedTo: $0) }
                add(PatchBlock.Line(first: side == .new ? new?.number : old?.number, second: side == .unified ? new?.number : nil,
                                    change: change, text: item.text, syntax: highlighting[item.text], emphasis: emphasis), at: index)
            case let .note(old, new, text):
                add(side == .unified || (side == .old ? old : new) ? PatchBlock.Line(text: text) : nil, at: index)
            }
        }
        flush(before: rows.count)
        return segments
    }

    @ViewBuilder private func gapRow(_ gap: PatchLines.Gap, side: Side) -> some View {
        let label = "\(gap.old.count) unmodified " + (gap.old.count == 1 ? "line" : "lines")
        if loadContext != nil, side != .new {
            Button { toggle(gap) } label: {
                HStack(spacing: 6) {
                    Image(systemName: expanded.contains(gap) ? "chevron.down" : "chevron.right")
                        .font(.system(size: 8)).frame(width: gutter)
                    Text(label)
                }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            }.buttonStyle(.plain).disabled(loading != nil)
                .accessibilityValue(expanded.contains(gap) ? "Expanded" : "Collapsed")
                .foregroundStyle(PanelColor.secondaryInk).frame(height: 18).background(PanelColor.strip)
        } else {
            Text(side == .new ? " " : label).foregroundStyle(PanelColor.secondaryInk)
                .padding(.leading, gutter + 6).frame(maxWidth: .infinity, alignment: .leading)
                .frame(height: 18).background(PanelColor.strip)
        }
    }

    private func toggle(_ gap: PatchLines.Gap) {
        folding?.hold()
        if expanded.remove(gap) != nil { return }
        if context != nil { expanded.insert(gap); return }
        guard let loadContext else { return }
        loading = gap
        let request = UUID()
        requestID = request
        Task {
            defer { if requestID == request { loading = nil } }
            do {
                let lines = try await loadContext()
                guard requestID == request else { return }
                guard lines.count >= gap.old.upperBound - 1 else { throw DesktopError("The compared file has changed.") }
                folding?.hold()
                context = lines; expanded.insert(gap)
            } catch { if requestID == request { self.error = error.localizedDescription } }
        }
    }
}
