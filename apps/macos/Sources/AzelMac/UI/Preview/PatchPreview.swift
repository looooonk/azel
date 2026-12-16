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
    @State private var highlighting: [String: AttributedString] = [:]
    @State private var requestID: UUID?
    @Environment(\.colorScheme) private var scheme
    @Environment(\.themeVariant) private var shownVariant
    @Environment(\.foldingHold) private var folding
    private var darkSource: Bool { (shownVariant ?? ThemeVariant(scheme)) == .dark }

    private let gutter: CGFloat = 36

    // Keep a single height from requesting the diff through parsing it.
    // Counting the patch's lines here also walks a large file on the UI thread.
    static var placeholder: some View { CodeSkeleton(lines: 6) }

    var body: some View {
        // Give expanded context the same row order for layout, dragging, and copying.
        let visible = (rows ?? []).flatMap { row -> [PatchLines.Row] in
            guard case .gap(let gap) = row, expanded.contains(gap), let context else { return [row] }
            return [row] + gap.old.compactMap { index in
                guard context.indices.contains(index - 1) else { return nil }
                let text = context[index - 1]
                return .lines(old: .init(number: index, text: text),
                              new: .init(number: gap.newStart + index - gap.old.lowerBound, text: text), changed: false)
            }
        }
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
            guard !fileExtension.isEmpty, patch.utf8.count < 300_000 else { highlighting = [:]; return }
            let dark = darkSource
            let result = await Task.detached(priority: .utility) {
                var seen = Set<String>()
                let strings = patch.gitLines.compactMap { line -> String? in
                    guard let prefix = line.first, " +-".contains(prefix) else { return nil }
                    let source = String(line.dropFirst())
                    return seen.insert(source).inserted ? source : nil
                }
                let formatted = PreviewSource(strings.joined(separator: "\n"), ext: fileExtension, dark: dark)
                let lines = formatted.lines.lazy.map { AttributedString($0) }
                return Dictionary(uniqueKeysWithValues: zip(strings, lines))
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
                texts[row] = lines.map { String($0.text.characters) }.joined(separator: "\n")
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
        func add(_ line: PatchBlock.Line?, at index: Int) {
            switch (line, segments.last?.kind) {
            case (let line?, .lines(let row, var lines)?) where lines.count < PatchBlock.maximumRows:
                lines.append(line)
                segments[segments.count - 1].kind = .lines(row: row, lines)
            case (nil, .hatch(let count)?) where count < PatchBlock.maximumRows:
                segments[segments.count - 1].kind = .hatch(count + 1)
            case (let line?, _):
                segments.append(Segment(id: index, kind: .lines(row: index, [line])))
            case (nil, _):
                segments.append(Segment(id: index, kind: .hatch(1)))
            }
        }
        for (index, row) in rows.enumerated() {
            switch row {
            case .gap(let gap):
                segments.append(Segment(id: index, kind: .gap(gap)))
            case let .lines(old, new, changed):
                guard let item = side == .old ? old : side == .new ? new : new ?? old else { add(nil, at: index); continue }
                let change: PatchBlock.Change? = changed ? (side == .old || (side == .unified && new == nil) ? .removed : .added) : nil
                let other = changed && old != nil && new != nil ? (side == .old ? new?.text : old?.text) : nil
                add(PatchBlock.Line(first: side == .new ? new?.number : old?.number, second: side == .unified ? new?.number : nil,
                                    change: change, text: styled(item.text, comparedTo: other, change: change)), at: index)
            case let .note(old, new, text):
                add(side == .unified || (side == .old ? old : new) ? PatchBlock.Line(text: AttributedString(text)) : nil, at: index)
            }
        }
        return segments
    }

    private func styled(_ text: String, comparedTo other: String?, change: PatchBlock.Change?) -> AttributedString {
        var result = code(text)
        guard let other, let change, !text.isEmpty, text != other else { return result }
        let prefix = zip(text, other).prefix { $0 == $1 }.count
        let suffix = zip(text.dropFirst(prefix).reversed(), other.dropFirst(prefix).reversed()).prefix { $0 == $1 }.count
        let start = result.characters.index(result.startIndex, offsetBy: prefix)
        let end = result.characters.index(result.endIndex, offsetBy: -suffix)
        if start < end {
            result[start..<end].appKit.backgroundColor = (change == .removed ? NSColor.systemRed : .systemGreen).withAlphaComponent(0.24)
        }
        return result
    }

    /// The highlighted line when it has exactly the line's characters, which selection and copying count.
    private func code(_ text: String) -> AttributedString {
        guard var styled = highlighting[text] else { return AttributedString(text) }
        // Highlighting drops the carriage return of a Windows line ending.
        if text.last == "\r" { styled.append(AttributedString("\r")) }
        return styled.characters.elementsEqual(text) ? styled : AttributedString(text)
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
