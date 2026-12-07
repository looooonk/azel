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
                CodeSkeleton(lines: min(12, patch.utf8.count { $0 == UInt8(ascii: "\n") } + 1))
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
                let strings = patch.split(separator: "\n").compactMap { line -> String? in
                    guard let prefix = line.first, " +-".contains(prefix) else { return nil }
                    let source = String(line.dropFirst())
                    return seen.insert(source).inserted ? source : nil
                }
                let formatted = PreviewSource(strings.joined(separator: "\n"), ext: fileExtension, dark: dark)
                return Dictionary(uniqueKeysWithValues: zip(strings, formatted.lines))
            }.value
            if !Task.isCancelled { highlighting = result }
        }
        .alert("Could not load unchanged lines", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK") { error = nil }
        } message: { Text(error ?? "") }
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
        func item(_ old: PatchLines.Line?, _ new: PatchLines.Line?) -> PatchLines.Line? {
            side == .old ? old : side == .new ? new : new ?? old
        }
        let source = DocumentSelection.lines(in: rows.indices) { index in
            switch rows[index] {
            case let .lines(old, new, _): return item(old, new)?.text
            case let .note(old, new, text): return side == .unified || (side == .old ? old : new) ? text : nil
            case .gap: return nil
            }
        }
        return ScrollView(.horizontal) {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(rows.indices, id: \.self) { index in
                    switch rows[index] {
                    case .gap(let gap):
                        gapRow(gap, side: side)
                    case let .lines(old, new, changed):
                        let item = item(old, new)
                        if let item {
                            let color: Color? = changed ? (side == .old || (side == .unified && new == nil) ? .red : .green) : nil
                            let other = changed && old != nil && new != nil ? (side == .old ? new?.text : old?.text) : nil
                            line(item.text, old: old?.number, new: new?.number, side: side, color: color, comparedTo: other, rows: source).selectionPart(index)
                        } else { emptySide }
                    case let .note(old, new, text):
                        if side == .unified || (side == .old ? old : new) {
                            SelectableCodeText(content: AttributedString(text), size: 11, rows: source).selectionPart(index)
                                .padding(.leading, gutter + 6).frame(height: 18)
                        } else { emptySide }
                    }
                }
            }
            .frame(minWidth: columnWidth(side), alignment: .leading)
        }
        .font(.system(size: 11, design: .monospaced)).frame(maxWidth: .infinity)
        .environment(\.documentSelection, side == .new ? rightSelection : leftSelection)
    }

    private func line(_ text: String, old: Int?, new: Int?, side: Side, color: Color?, comparedTo other: String?, rows: @escaping DocumentSelection.Rows) -> some View {
        HStack(spacing: 0) {
            Rectangle().fill(color ?? .clear).frame(width: 3)
            if side != .new { number(old, tint: color) }
            if side != .old { number(new, tint: color) }
            SelectableCodeText(content: styled(text, comparedTo: other, color: color), size: 11, rows: rows)
                .fixedSize().padding(.horizontal, 6)
            Spacer(minLength: 0)
        }
        .frame(minWidth: columnWidth(side), alignment: .leading)
        .frame(height: 18).background(color?.opacity(0.14) ?? .clear)
    }

    private func styled(_ text: String, comparedTo other: String?, color: Color?) -> AttributedString {
        var result = highlighting[text] ?? AttributedString(text.isEmpty ? " " : text)
        guard let other, let color, !text.isEmpty, text != other else { return result }
        let prefix = zip(text, other).prefix { $0 == $1 }.count
        let suffix = zip(text.dropFirst(prefix).reversed(), other.dropFirst(prefix).reversed()).prefix { $0 == $1 }.count
        let start = result.characters.index(result.startIndex, offsetBy: prefix)
        let end = result.characters.index(result.endIndex, offsetBy: -suffix)
        if start < end { result[start..<end].backgroundColor = color.opacity(0.24) }
        return result
    }

    private func number(_ value: Int?, tint: Color?) -> some View {
        Text(value.map(String.init) ?? "").foregroundStyle(tint ?? PanelColor.secondaryInk)
            .frame(width: gutter, alignment: .center)
    }

    private var emptySide: some View {
        Canvas { context, size in
            var hatch = Path()
            for x in stride(from: -size.height, to: size.width, by: 6) {
                hatch.move(to: CGPoint(x: x, y: size.height))
                hatch.addLine(to: CGPoint(x: x + size.height, y: 0))
            }
            context.stroke(hatch, with: .color(PanelColor.line), lineWidth: 1)
        }.frame(height: 18).accessibilityHidden(true)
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
