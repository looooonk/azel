import Foundation

/// What the Changes tab renders for one file.
enum FileDiff: Equatable {
    /// Unified hunks without Git's per-file header.
    case patch(String)
    /// Both sides of a PDF; nil when the file does not exist on that side.
    case pdf(before: Data?, after: Data?)
    /// A change that has no hunks to show, such as a binary file or a mode change.
    case note(String)

    /// Longest line kept in a patch; longer lines end with an ellipsis.
    static let lineLimit = 4_000

    /// Keeps only the hunks of a single-file `git diff`, or describes a header-only patch.
    init(patch: String) {
        var lines = patch.gitLines
        if lines.last?.isEmpty == true { lines.removeLast() }
        if let start = lines.firstIndex(where: { $0.hasPrefix("@@") }) {
            // Minified files can put the whole patch on one line, which would stall text layout.
            let limit = Self.lineLimit
            let hunks = lines[start...].lazy.map { line in
                guard line.utf8.count > limit else { return line }
                let shown = line.prefix(limit)
                return shown.endIndex == line.endIndex ? line : shown + " …"
            }
            self = .patch(hunks.joined(separator: "\n"))
            return
        }
        func value(_ prefix: String) -> Substring? {
            lines.first { $0.hasPrefix(prefix) }.map { $0.dropFirst(prefix.count) }
        }
        if lines.contains(where: { $0.hasPrefix("Binary files ") || $0 == "GIT binary patch" }) {
            self = .note("Binary file not shown.")
        } else if let old = value("old mode "), let new = value("new mode ") {
            self = .note("File mode changed from \(old) to \(new).")
        } else if value("new file mode") != nil {
            self = .note("Empty file added.")
        } else if value("deleted file mode") != nil {
            self = .note("Empty file deleted.")
        } else {
            self = .note("No content changes.")
        }
    }

    /// Approximate memory held by this value, for the browser's cache budget.
    var size: Int {
        switch self {
        case .patch(let text), .note(let text): text.utf8.count
        case .pdf(let before, let after): (before?.count ?? 0) + (after?.count ?? 0)
        }
    }
}
