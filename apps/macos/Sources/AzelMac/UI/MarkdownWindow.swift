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
                ForEach(Array(stride(from: 0, to: count, by: groupSize)), id: \.self) { index in
                    let range = index..<min(index + groupSize, count)
                    let leading = fromStart || window.opensAtTop
                    let before = CGFloat(index) * (estimatedRowHeight + spacing)
                    let after = CGFloat(count - range.upperBound) * (estimatedRowHeight + spacing)
                    let estimated = (estimatedRowHeight + spacing) * CGFloat(range.count) - spacing
                    let selected = selection?.intersects(path: path, rows: range) == true
                    let id = prefix + String(index)
                    Group {
                        if let height = window.standIn(forMarkdown: id, offset: leading ? before : after,
                                                       opposite: leading ? after : before, estimated: estimated,
                                                       selected: selected, in: layout) {
                            Color.clear.frame(height: height)
                        } else {
                            VStack(alignment: .leading, spacing: spacing) { rows(range) }
                                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                                    window.record(id, height: height, in: layout)
                                }
                        }
                    }
                    .transformAnchorPreference(key: TranscriptReadingAnchors.self, value: .bounds) { anchors, bounds in
                        anchors[.work(id)] = .init(bounds: bounds)
                    }
                }
            } else {
                rows(0..<count)
            }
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
