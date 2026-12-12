import AppKit
import Highlightr

/// A preview can request both sides of a diff and then several more files.
/// Reuse one idle JavaScript context briefly. Parallel readers never share an
/// engine or wait for another file to finish highlighting.
final class PreviewHighlighter {
    static let shared = PreviewHighlighter()
    private let lock = NSLock()
    private var idle: Idle?

    private final class Idle {
        let engine: Highlightr
        let dark: Bool

        init(_ engine: Highlightr, dark: Bool) {
            self.engine = engine
            self.dark = dark
        }
    }

    private static let plain: Set<String> = ["txt", "text", "log", "out", "stdout", "stderr", "csv", "tsv"]
    private static let languages = [
        "py": "python", "rs": "rust", "js": "javascript", "jsx": "javascript", "mjs": "javascript",
        "cjs": "javascript", "ts": "typescript", "tsx": "typescript", "mts": "typescript", "cts": "typescript",
        "sh": "bash", "zsh": "bash", "md": "markdown", "mdown": "markdown", "tex": "latex",
        "yml": "yaml", "h": "c", "m": "objectivec", "mm": "objectivec", "jsonl": "json",
    ]

    func highlight(_ text: String, ext: String, dark: Bool) -> NSAttributedString? {
        // For an unrecognized language Highlightr tries every grammar.
        // Plain logs in particular can spend seconds on that pass.
        guard !text.isEmpty, text.utf8.count < 300_000, !Self.plain.contains(ext), !Task.isCancelled else { return nil }
        let cached = lock.withLock {
            defer { idle = nil }
            return idle
        }
        guard let engine = cached?.engine ?? Highlightr() else { return nil }
        if cached?.dark != dark, !engine.setTheme(to: dark ? "atom-one-dark" : "xcode") { return nil }
        defer { recycle(engine, dark: dark) }

        return autoreleasepool {
            guard let rich = engine.highlight(text, as: Self.languages[ext] ?? ext),
                  rich.string.utf16.elementsEqual(text.utf16) else { return nil }
            let styled = NSMutableAttributedString(attributedString: rich)
            let range = NSRange(location: 0, length: styled.length)
            styled.removeAttribute(.font, range: range)
            styled.removeAttribute(.backgroundColor, range: range)
            return styled
        }
    }

    private func recycle(_ engine: Highlightr, dark: Bool) {
        let entry = Idle(engine, dark: dark)
        lock.withLock { idle = entry }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 15) { [weak entry] in
            guard let entry else { return }
            self.lock.withLock {
                if self.idle === entry { self.idle = nil }
            }
        }
    }
}
