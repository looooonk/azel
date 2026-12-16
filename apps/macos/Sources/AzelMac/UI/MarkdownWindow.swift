import SwiftUI

/// Inside a single very long message the regular turn window would still
/// build every native text view. Place groups of blocks in the same scroll
/// coordinate system as the turns, so the same reading anchors work for both.
struct MarkdownWindow<Content: View>: View {
    let count: Int
    let groupSize: Int
    let spacing: CGFloat
    let estimatedRowHeight: CGFloat
    var fromStart = false
    var reuseRows = false
    @State private var pool = RowPool()
    @ViewBuilder let rows: (Range<Int>) -> Content

    @Environment(\.transcriptWindow) private var window
    @Environment(\.transcriptMessageID) private var message
    @Environment(\.markdownLayout) private var layout
    @Environment(\.selectionPath) private var path
    @Environment(\.documentSelection) private var selection

    var body: some View {
        VStack(alignment: .leading, spacing: spacing) {
            if let window, let layout, let message {
                let prefix = "\u{0}markdown:\(message):" + path.map(String.init).joined(separator: ".") + ":"
                ForEach(groups(in: window, layout: layout, prefix: prefix)) { group in
                    Group {
                        if let spacer = group.spacer {
                            Color.clear.frame(height: spacer.height)
                        } else {
                            VStack(alignment: .leading, spacing: spacing) { rows(group.range) }
                                .recordHeight(of: group.key, rowCount: group.range.count, layout: layout, in: window)
                        }
                    }
                    .transformAnchorPreference(key: TranscriptReadingAnchors.self, value: .bounds) { anchors, bounds in
                        let key: TranscriptReadingID = reuseRows ? .markdownRows(group.key) : .work(group.key)
                        anchors[key] = .init(bounds: bounds, spacer: group.spacer)
                    }
                }
            } else {
                rows(0..<count)
            }
        }
    }

    /// Hundreds of groups can lie between the reader and the opposite end
    /// of a long document. A single spacer reserves their total height,
    /// with each group's position retained for jumps and selection.
    private struct RowGroup: Identifiable {
        let range: Range<Int>
        let key: String
        enum ID: Hashable { case offset(Int), reused(Int) }

        var reuseID: Int?
        var id: ID { reuseID.map(ID.reused) ?? .offset(range.lowerBound) }
        var spacer: TranscriptSpacer?
    }

    private func groups(in window: TranscriptWindow, layout: TranscriptWindow.Layout, prefix: String) -> [RowGroup] {
        let leading = fromStart || window.opensAtTop
        let strideHeight = estimatedRowHeight + spacing
        var groups: [RowGroup] = []
        for index in stride(from: 0, to: count, by: groupSize) {
            let range = index..<min(index + groupSize, count)
            let before = CGFloat(index) * strideHeight
            let after = CGFloat(count - range.upperBound) * strideHeight
            let estimated = strideHeight * CGFloat(range.count) - spacing
            let selected = selection?.intersects(path: path, rows: range) == true
            let id = prefix + String(index)
            if let height = window.standIn(forMarkdown: id, offset: leading ? before : after,
                                           opposite: leading ? after : before, estimated: estimated,
                                           count: range.count, selected: selected, in: layout) {
                if groups.last?.spacer == nil {
                    groups.append(RowGroup(range: range, key: id, spacer: TranscriptSpacer()))
                }
                groups[groups.count - 1].spacer?.append(id, height: height, spacing: spacing)
            } else {
                groups.append(RowGroup(range: range, key: id))
            }
        }
        if reuseRows { pool.assign(&groups) }
        return groups
    }

    /// Preserve groups still in view. When scrolling replaces a distant
    /// group, update its native text views with the arriving rows.
    private final class RowPool {
        var slots = TranscriptSections.Slots()

        func assign(_ rows: inout [RowGroup]) {
            let visible = Set(rows.compactMap { $0.spacer == nil ? $0.key : nil })
            var spare = slots.leaving(visible)
            var current: [String: Int] = [:]
            for i in rows.indices where rows[i].spacer == nil {
                let key = rows[i].key
                let id = slots.assign(key, spare: &spare)
                rows[i].reuseID = id
                current[key] = id
            }
            slots.keys = current
        }
    }
}

private enum MarkdownLayoutKey: EnvironmentKey {
    static let defaultValue: TranscriptWindow.Layout? = nil
}

extension EnvironmentValues {
    var markdownLayout: TranscriptWindow.Layout? {
        get { self[MarkdownLayoutKey.self] }
        set { self[MarkdownLayoutKey.self] = newValue }
    }
}

extension TranscriptTurn {
    /// Passing a different width through the environment on every resize
    /// invalidates even short messages. Only long documents (eight segments)
    /// or dense blocks (100 rows) use it. Leave room for markup expansion
    /// and stop counting early, including on CR-only input.
    var mayWindowMarkdown: Bool {
        messages.contains { message in
            guard message.role == .assistant || message.role == .user else { return false }
            let bytes = message.text.utf8
            if bytes.count >= TranscriptSegments.minimumLength { return true }
            var breaks = 0
            for byte in bytes where byte == 10 || byte == 13 {
                breaks += 1
                if breaks == 32 { return true }
            }
            return false
        }
    }
}
