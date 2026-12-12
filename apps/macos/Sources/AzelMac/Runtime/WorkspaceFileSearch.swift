import Foundation

struct WorkspaceSearchHit: Identifiable {
    let url: URL
    let context: String
    let line: Int?
    let modified: Date
    var id: URL { url }
}

enum WorkspaceFileSearch {
    /// Search only explicitly selected workspace roots, skipping package contents, hidden files and build output.
    static func find(_ query: String, roots: [String], text: Bool) async -> [WorkspaceSearchHit] {
        guard !text || !query.isEmpty else { return [] }
        let worker = Task.detached(priority: .utility) { () -> [WorkspaceSearchHit] in
            enumerate(query, roots: roots, text: text)
        }
        return await withTaskCancellationHandler(operation: { await worker.value }, onCancel: { worker.cancel() })
    }

    private static let skipped: Set<String> = [
        "node_modules", "target", "dist", "build", "DerivedData", "__pycache__", "Pods", "vendor"
    ]
    private static let textExtensions: Set<String> = [
        "swift", "rs", "py", "js", "jsx", "mjs", "cjs", "ts", "tsx", "cts", "mts", "css", "html",
        "md", "mdown", "markdown", "txt", "tex", "json", "jsonl", "yaml", "yml", "toml", "xml", "c",
        "h", "cc", "hpp", "cxx", "cpp", "m", "mm", "go", "rb", "java", "kt", "sql", "sh", "fish",
        "zsh", "bash", "csv", "tsv", "r", "scala", "lua", "zig", "dart", "ex", "exs", "cs", "svelte",
        "vue", "proto", "bazel", "bzl",
    ]

    private static func enumerate(_ query: String, roots: [String], text: Bool) -> [WorkspaceSearchHit] {
        var keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey]
        if text { keys.insert(.fileSizeKey) }
        let search = text ? TextQuery(query) : nil
        var hits: [WorkspaceSearchHit] = []
        var seen = Set<URL>()
        var oldest: Date?
        var searched = Set<URL>()
        var visits = 0
        rootsLoop: for root in roots where root.hasPrefix("/") {
            let base = URL(fileURLWithPath: root, isDirectory: true).resolvingSymlinksInPath().standardizedFileURL
            guard searched.insert(base).inserted,
                  let files = FileManager.default.enumerator(at: base, includingPropertiesForKeys: Array(keys),
                                                             options: [.skipsHiddenFiles, .skipsPackageDescendants],
                                                             errorHandler: { _, _ in true }) else { continue }
            while let url = files.nextObject() as? URL {
                if Task.isCancelled { return [] }
                visits += 1
                // Bound the lifetime of temporary Foundation objects on long scans.
                autoreleasepool {
                    guard let resource = try? url.resourceValues(forKeys: keys) else { return }
                    if resource.isDirectory == true {
                        if skipped.contains(url.lastPathComponent) || resource.isSymbolicLink == true { files.skipDescendants() }
                        return
                    }
                    guard resource.isRegularFile == true, resource.isSymbolicLink != true else { return }
                    let modified = resource.contentModificationDate ?? .distantPast
                    if let oldest, modified <= oldest { return }
                    // The enumerator can report /private/var for a /var root.
                    let relative = url.pathComponents.suffix(files.level).joined(separator: "/")
                    let detail: String
                    var line: Int?
                    if let search {
                        guard let match = match(in: url, size: resource.fileSize, search: search) else { return }
                        detail = match.context
                        line = match.line
                    } else {
                        detail = relative
                        if !query.isEmpty && !detail.localizedCaseInsensitiveContains(query) { return }
                    }
                    let destination = base.appendingPathComponent(relative, isDirectory: false)
                    guard seen.insert(destination).inserted else { return }
                    hits.append(WorkspaceSearchHit(url: destination, context: detail, line: line, modified: modified))
                }
                if query.isEmpty, hits.count >= 200 {
                    // Keep a bounded candidate set for Recent files. A newer
                    // file late in the traversal can still displace an older one.
                    hits.sort { $0.modified > $1.modified }
                    hits.removeLast(hits.count - 100)
                    seen = Set(hits.map(\.url))
                    oldest = hits.last?.modified
                }
                if visits >= 30_000 || (!query.isEmpty && hits.count >= 120) { break rootsLoop }
            }
        }
        return Array(hits.sorted { $0.modified > $1.modified }.prefix(100))
    }

    private static func match(in url: URL, size: Int?, search: TextQuery) -> (context: String, line: Int)? {
        guard textExtensions.contains(url.pathExtension.lowercased())
            || ["README", "Makefile", "Dockerfile", "justfile"].contains(url.lastPathComponent),
              let size, size < 256_000, let data = try? Data(contentsOf: url),
              let contents = WorkspaceText.decode(data),
              let match = search.firstRange(in: contents) else { return nil }
        // Match the preview's line boundaries, including CRLF. Counting
        // graphemes here also counted form feeds and vertical tabs.
        let source = contents as NSString
        let start = match.lowerBound.utf16Offset(in: contents)
        var line = 1, offset = 0
        while offset < start {
            source.getLineStart(nil, end: &offset, contentsEnd: nil, for: NSRange(location: offset, length: 0))
            if offset <= start { line += 1 }
        }
        let context = String(contents[contents.lineRange(for: match)].prefix(170)).trimmingCharacters(in: .whitespacesAndNewlines)
        return (context, line)
    }
}
