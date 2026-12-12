import Foundation

extension PreviewDiff {
    /// Index spans of unchanged, removed and added lines. A file with a few
    /// edits needs a few ranges, regardless of how many lines surround them.
    struct Rows: RandomAccessCollection {
        private struct Run {
            let firstRow: Int
            let before: Range<Int>
            let after: Range<Int>
            let kind: Row.Kind
        }

        let startIndex = 0
        private(set) var endIndex = 0
        private var runs: [Run] = []
        private var hunkRows: [Int] = []

        init(_ diff: PreviewDiff, split: Bool) {
            var left = 0, right = 0
            for hunk in diff.hunks {
                let context = Swift.min(hunk.before.lowerBound - left, hunk.after.lowerBound - right)
                if context > 0 {
                    append(left..<(left + context), right..<(right + context), .context)
                }
                hunkRows.append(endIndex)
                if split {
                    append(hunk.before, hunk.after, .added)
                } else {
                    append(hunk.before, 0..<0, .removed)
                    append(0..<0, hunk.after, .added)
                }
                left = hunk.before.upperBound
                right = hunk.after.upperBound
            }
            let trailing = diff.after.lineCount - right
            if trailing > 0 {
                let available = Swift.min(trailing, Swift.max(0, diff.before.lineCount - left))
                append(left..<(left + available), right..<(right + trailing), .context)
            }
        }

        private mutating func append(_ before: Range<Int>, _ after: Range<Int>, _ kind: Row.Kind) {
            let count = Swift.max(before.count, after.count)
            guard count > 0 else { return }
            runs.append(Run(firstRow: endIndex, before: before, after: after, kind: kind))
            endIndex += count
        }

        subscript(position: Int) -> Row {
            precondition(indices.contains(position))
            var low = 0, high = runs.count
            while high - low > 1 {
                let mid = (low + high) / 2
                if runs[mid].firstRow <= position { low = mid } else { high = mid }
            }
            let run = runs[low]
            let offset = position - run.firstRow
            func line(_ range: Range<Int>) -> Int? { offset < range.count ? range.lowerBound + offset : nil }
            return Row(id: position, before: line(run.before), after: line(run.after), kind: run.kind)
        }

        func destination(line: Int?, hunk: Int?) -> Int? {
            if let line {
                guard let run = runs.first(where: { $0.after.contains(line) }) else { return nil }
                return run.firstRow + line - run.after.lowerBound
            }
            guard let hunk, hunkRows.indices.contains(hunk) else { return nil }
            return hunkRows[hunk]
        }
    }

    func rows(split: Bool) -> Rows { Rows(self, split: split) }
}
