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

    private static func enumerate(_ query: String, roots: [String], text: Bool) -> [WorkspaceSearchHit] {
        var hits: [WorkspaceSearchHit] = []
        let manager = FileManager.default
        let skip: Set<String> = ["node_modules", "target", "dist", "build", "DerivedData", "__pycache__", "Pods", "vendor"]
        let textExtensions: Set<String> = ["swift", "rs", "py", "js", "jsx", "ts", "tsx", "css", "html", "md", "txt", "tex",
            "json", "jsonl", "yaml", "yml", "toml", "xml", "c", "h", "cpp", "m", "mm", "go", "rb", "java", "kt", "sql", "sh", "fish",
            "zsh", "bash", "csv", "tsv", "r", "scala", "lua", "zig", "dart", "ex", "exs", "cs", "svelte", "vue", "proto", "bazel", "bzl"]
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .isPackageKey, .fileSizeKey, .contentModificationDateKey]
        var visits = 0
        for root in roots where root.hasPrefix("/") {
            let base = URL(fileURLWithPath: root).resolvingSymlinksInPath().standardizedFileURL
            guard let files = manager.enumerator(at: base, includingPropertiesForKeys: Array(keys),
                                                 options: [.skipsHiddenFiles, .skipsPackageDescendants],
                                                 errorHandler: { _, _ in true }) else { continue }
            for case let url as URL in files {
                if Task.isCancelled { return [] }
                visits += 1
                if visits > 30_000 { break }
                guard let resource = try? url.resourceValues(forKeys: keys) else { continue }
                if resource.isDirectory == true {
                    if skip.contains(url.lastPathComponent) || resource.isSymbolicLink == true { files.skipDescendants() }
                    continue
                }
                guard resource.isRegularFile == true, resource.isSymbolicLink != true else { continue }
                // A macOS directory enumerator can report /private/var for a /var root.
                let relative = url.pathComponents.suffix(files.level).joined(separator: "/")
                var detail = relative
                var line: Int?
                if text {
                    guard textExtensions.contains(url.pathExtension.lowercased()) || ["README", "Makefile", "Dockerfile", "justfile"].contains(url.lastPathComponent) else { continue }
                    guard let size = resource.fileSize, size < 256_000, let data = try? Data(contentsOf: url),
                          !data.prefix(1024).contains(0), let contents = String(data: data, encoding: .utf8),
                          let match = contents.range(of: query, options: [.caseInsensitive]) else { continue }
                    line = contents[..<match.lowerBound].reduce(1) { count, character in character.isNewline ? count + 1 : count }
                    detail = String(contents[contents.lineRange(for: match)].prefix(170)).trimmingCharacters(in: .whitespacesAndNewlines)
                } else if !query.isEmpty, !relative.localizedCaseInsensitiveContains(query) { continue }
                hits.append(WorkspaceSearchHit(url: base.appendingPathComponent(relative), context: detail, line: line,
                                               modified: resource.contentModificationDate ?? .distantPast))
                if !query.isEmpty, hits.count >= 120 { break }
            }
            if visits > 30_000 || (!query.isEmpty && hits.count >= 120) { break }
        }
        var seen = Set<URL>()
        return Array(hits.sorted { $0.modified > $1.modified }.filter { seen.insert($0.url).inserted }.prefix(100))
    }
}
