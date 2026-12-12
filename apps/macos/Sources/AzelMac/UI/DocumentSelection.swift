import AppKit
import SwiftUI

/// Each message or diff column has its own reading order. File previews can
/// supply offscreen rows from their model when SwiftUI recycles their views.
@MainActor
final class DocumentSelection: ObservableObject {
    typealias Rows = (ClosedRange<IndexPath>) -> [(IndexPath, String)]
    static func lines(in indices: Range<Int>, _ value: @escaping (Int) -> String?) -> Rows {
        { paths in
            guard let first = paths.lowerBound.first, let last = paths.upperBound.first else { return [] }
            return indices.clamped(to: first..<(last + 1)).compactMap { index in
                value(index).map { (IndexPath(index: index), $0) }
            }
        }
    }

    private let views = NSHashTable<DocumentTextView>.weakObjects()
    private var anchor: Position?
    private var extent: Position?

    // Only windowed Markdown groups observe selection coverage. Moving
    // within a line does not require changing which views stay laid out.
    @Observable fileprivate final class Coverage {
        var paths: ClosedRange<IndexPath>?
    }
    private let coverage = Coverage()

    func intersects(path: IndexPath, rows: Range<Int>) -> Bool {
        guard let selected = coverage.paths else { return false }
        return selected.upperBound >= path.appending(rows.lowerBound) &&
               selected.lowerBound < path.appending(rows.upperBound)
    }

    struct Position: Comparable {
        let path: IndexPath
        let offset: Int

        static func < (lhs: Self, rhs: Self) -> Bool {
            (lhs.path, lhs.offset) < (rhs.path, rhs.offset)
        }
    }

    func register(_ view: DocumentTextView) {
        views.add(view)
        highlight(view)
    }

    func begin(at position: Position) {
        clear()
        anchor = position
        coverage.paths = position.path...position.path
    }

    func extend(to point: NSPoint, in window: NSWindow) {
        // Use the nearest text when the drag crosses padding, a gutter, or a gap.
        let candidates = views.allObjects.filter { $0.window === window && $0.selection === self && !$0.bounds.intersection($0.visibleRect).isEmpty }
        func distance(_ view: NSView) -> (CGFloat, CGFloat) {
            let rect = view.convert(view.bounds.intersection(view.visibleRect), to: nil)
            return (max(rect.minY - point.y, point.y - rect.maxY, 0),
                    max(rect.minX - point.x, point.x - rect.maxX, 0))
        }
        guard let target = candidates.min(by: { distance($0) < distance($1) }) else { return }
        let position = target.position(at: point)
        guard position != extent else { return }
        if let anchor, position.path != extent?.path {
            coverage.paths = min(anchor.path, position.path)...max(anchor.path, position.path)
        }
        extent = position
        for view in views.allObjects where view.selection === self { highlight(view) }
    }

    private var bounds: ClosedRange<Position>? {
        guard let anchor, let extent, anchor != extent else { return nil }
        return min(anchor, extent)...max(anchor, extent)
    }

    private func range(for path: IndexPath, length: Int) -> NSRange {
        guard let bounds, (bounds.lowerBound.path...bounds.upperBound.path).contains(path) else {
            return NSRange(location: 0, length: 0)
        }
        let start = path == bounds.lowerBound.path ? min(bounds.lowerBound.offset, length) : 0
        let end = path == bounds.upperBound.path ? min(bounds.upperBound.offset, length) : length
        return NSRange(location: start, length: max(0, end - start))
    }

    private func highlight(_ view: DocumentTextView) {
        guard let storage = view.textStorage else { return }
        let selected = range(for: view.path, length: storage.length)
        if view.selectedRange() != selected { view.setSelectedRange(selected) }
    }

    func copy(to board: NSPasteboard, rows: Rows?) -> Bool {
        guard let bounds else { return false }
        let paths = bounds.lowerBound.path...bounds.upperBound.path
        let fragments: [String]
        if let rows {
            fragments = rows(paths).map { path, value in
                let text = value as NSString
                return text.substring(with: range(for: path, length: text.length))
            }
        } else {
            let selected = views.allObjects.filter { $0.selection === self && $0.window != nil && paths.contains($0.path) }
            fragments = selected.sorted { $0.path < $1.path }.compactMap { view in
                guard let storage = view.textStorage else { return nil }
                let selected = storage.attributedSubstring(from: range(for: view.path, length: storage.length))
                let plain = NSMutableString(string: selected.string)
                selected.enumerateAttribute(.selectionReplacement, in: NSRange(location: 0, length: selected.length),
                                            options: .reverse) { value, range, _ in
                    if let replacement = value as? String { plain.replaceCharacters(in: range, with: replacement) }
                }
                return plain as String
            }
        }
        board.clearContents()
        board.setString(fragments.joined(separator: "\n"), forType: .string)
        return true
    }

    var hasSelection: Bool { bounds != nil }

    /// Marks this selection's highlighted views in `window` to be drawn again.
    func redrawSelected(in window: NSWindow) {
        for view in views.allObjects where view.selection === self && view.window === window && view.selectedRange().length > 0 {
            view.needsDisplay = true
        }
    }

    func clear(except retained: DocumentTextView? = nil) {
        guard anchor != nil else { return }
        anchor = nil
        extent = nil
        coverage.paths = nil
        for view in views.allObjects where view.selection === self && view !== retained { highlight(view) }
    }
}

extension NSAttributedString.Key {
    static let selectionReplacement = Self("AzelSelectionReplacement")
}

private enum SelectionKey: EnvironmentKey {
    static let defaultValue: DocumentSelection? = nil
}
private enum SelectionPathKey: EnvironmentKey {
    static let defaultValue = IndexPath()
}

extension EnvironmentValues {
    var documentSelection: DocumentSelection? {
        get { self[SelectionKey.self] }
        set { self[SelectionKey.self] = newValue }
    }
    var selectionPath: IndexPath {
        get { self[SelectionPathKey.self] }
        set { self[SelectionPathKey.self] = newValue }
    }
}

extension View {
    func selectionPart(_ index: Int) -> some View {
        transformEnvironment(\.selectionPath) { $0.append(index) }
    }
}
