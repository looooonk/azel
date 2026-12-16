import Foundation

struct SourceLink: Identifiable, Equatable {
    var id: URL { url }
    let url: URL
    var title: String

    var hasDistinctTitle: Bool {
        !title.isEmpty && title != shortAddress && title != url.absoluteString && title != url.path
    }

    private static let home = FileManager.default.homeDirectoryForCurrentUser.path

    var shortAddress: String {
        if url.isFileURL {
            let path = url.path
            if path == Self.home { return "~" }
            if path.hasPrefix(Self.home + "/") { return "~" + path.dropFirst(Self.home.count) }
            return path
        }
        let host = url.host(percentEncoded: false) ?? ""
        let path = url.path(percentEncoded: false)
        return host + (path == "/" ? "" : path)
    }
}

struct SourceAction: Identifiable, Equatable {
    let id: String
    let label: String
    let detail: String
}

struct SourceProvider: Identifiable, Equatable {
    var id: String { name }
    let name: String
    var links: [URL: SourceLink] = [:]
    var actions: [String: SourceAction] = [:]

    var sortedLinks: [SourceLink] {
        // Path abbreviation and URL decoding are expensive inside the sort comparator.
        links.values.map { (address: $0.shortAddress, link: $0) }
            .sorted { lhs, rhs in
                if lhs.address != rhs.address { return lhs.address < rhs.address }
                return lhs.link.url.absoluteString < rhs.link.url.absoluteString
            }
            .map(\.link)
    }

    mutating func add(_ url: URL, title: String = "") {
        guard (url.isFileURL && (url.host == nil || url.host == "" || url.host == "localhost")) || (["http", "https"].contains(url.scheme?.lowercased()) && url.host != nil) else { return }
        if links[url] == nil || links[url]?.title.isEmpty == true { links[url] = SourceLink(url: url, title: title) }
    }

    private static let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
    /// Text longer than this many UTF-16 units is scanned in pieces of about this size at once.
    private static let scanPiece = 8_192

    mutating func scanText(_ text: String, title: String = "") {
        guard text.localizedCaseInsensitiveContains("http") || text.contains("www.") else { return }
        for url in Self.links(in: text) where !url.isFileURL { add(url, title: title) }
    }

    // NSDataDetector supplies http for bare domains on macOS 15 and https on
    // newer systems. Preserve explicit schemes on every version.
    private static func detectedURL(_ match: NSTextCheckingResult, in text: String) -> URL? {
        guard let url = match.url, url.scheme == "http", match.range.length >= 5 else { return match.url }
        let prefix = NSRange(location: match.range.location, length: 5)
        guard (text as NSString).compare("http:", options: .caseInsensitive, range: prefix) != .orderedSame,
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
        components.scheme = "https"
        return components.url ?? url
    }

    /// The links the data detector finds in `text`.
    ///
    /// A link never spans whitespace or a quote, so long text is scanned in pieces on all cores. Large tool
    /// results made long histories slow to open, and the detector also missed links deep into long text.
    private static func links(in text: String) -> [URL] {
        guard let detector else { return [] }
        let units = Array(text.utf16)
        guard units.count > scanPiece else {
            return detector.matches(in: text, range: NSRange(location: 0, length: units.count))
                .compactMap { detectedURL($0, in: text) }
        }
        let ranges = units.withUnsafeBufferPointer(pieces)
        // One UTF-16 copy that every piece shares, so no piece converts string indices.
        let string = NSString(characters: units, length: units.count) as String
        var links = [[URL]](repeating: [], count: ranges.count)
        links.withUnsafeMutableBufferPointer { links in
            DispatchQueue.concurrentPerform(iterations: ranges.count) { index in
                links[index] = detector.matches(in: string, range: NSRange(ranges[index]))
                    .compactMap { detectedURL($0, in: string) }
            }
        }
        return links.flatMap { $0 }
    }

    /// UTF-16 ranges of about `scanPiece` units that end at whitespace or a quote. They leave out long
    /// tokens without a dot or colon, such as base64 image data, which cannot hold a link.
    private static func pieces(_ units: UnsafeBufferPointer<UInt16>) -> [Range<Int>] {
        var ranges: [Range<Int>] = []
        var start = 0, token = 0
        var linkable = false
        for index in 0...units.count {
            // The end of the text ends its last token like a line break.
            switch index < units.count ? units[index] : 0x0A {
            case 0x09, 0x0A, 0x0D, 0x20, 0x22: // Tab, line feed, carriage return, space, quote.
                if !linkable && index - token >= 256 {
                    if token > start { ranges.append(start..<token) }
                    start = index
                } else if index + 1 - start >= scanPiece {
                    ranges.append(start..<min(index + 1, units.count))
                    start = index + 1
                }
                token = index + 1
                linkable = false
            case 0x2E: linkable = true // Period.
            // A colon before "//". The one in a data URI starts no link, and its base64 is slow to scan.
            case 0x3A where index + 2 < units.count && units[index + 1] == 0x2F && units[index + 2] == 0x2F:
                linkable = true
            default: break
            }
        }
        if start < units.count { ranges.append(start..<units.count) }
        return ranges
    }

    mutating func scanMarkdown(_ text: String, cwd: String?) {
        // A bridged JSON string otherwise falls back to a Foundation search
        // for each of the citation and link markers.
        var text = text
        text.makeContiguousUTF8()
        let directory = cwd.flatMap { $0.hasPrefix("/") ? $0 : nil }
        let source = directory.map { TranscriptFileCitations.markdown(text, cwd: $0) } ?? text
        guard source.containsBytes("]") || source.localizedCaseInsensitiveContains("http"),
              let document = try? AttributedString(markdown: source) else { return }
        for run in document.runs {
            let code = run.inlinePresentationIntent?.contains(.code) == true || run.presentationIntent?.components.contains {
                if case .codeBlock = $0.kind { return true }
                return false
            } == true
            guard !code else { continue }
            let label = String(document[run.range].characters)
            if let url = run.link {
                // Keep the raw spelling until the transcript resolver can disambiguate
                // filename:line:column from a custom URL scheme and expand ~/.
                if let directory {
                    if let destination = TranscriptAsset.linkURL(url.relativeString, cwd: directory) {
                        add(destination, title: label)
                    }
                } else {
                    add(url.absoluteURL, title: label)
                }
            } else {
                scanText(label)
            }
        }
    }

    /// Results may be nested in search batches, MCP structured content, or text blocks.
    mutating func collect(_ value: Any?, title: String = "") {
        switch value {
        case let array as [Any]:
            for element in array { collect(element, title: title) }
        case let object as JSONObject:
            let label = object["title"] as? String ?? object["name"] as? String ?? title
            for (key, value) in object {
                if let raw = value as? String {
                    switch key.lowercased() {
                    case "url", "uri", "href", "link", "webviewlink", "permalink", "web_url", "html_url", "resourceuri":
                        if let url = URL(string: raw) { add(url, title: label) }
                    case "text", "content", "output", "snippet", "result", "source": scanText(raw, title: label)
                    default: break
                    }
                } else { collect(value, title: label) }
            }
        case let text as String: scanText(text, title: title)
        default: break
        }
    }
}

struct ConversationSources: Equatable {
    private(set) var providers: [String: SourceProvider] = [:]
    var sortedProviders: [SourceProvider] { providers.values.sorted { $0.name < $1.name } }

    /// Tool results may include very large binary attachments. Only retain their readable fields.
    private static func actionDetail(_ value: Any?, fallback: String) -> String {
        var remaining = 8_000
        var lines: [String] = []
        func collect(_ value: Any, key: String? = nil, depth: Int = 0) {
            guard remaining > 0, depth < 8 else { return }
            switch value {
            case let fields as JSONObject:
                for name in fields.keys.sorted() where remaining > 0 {
                    guard !["data", "base64", "image_url", "imageUrl"].contains(name), let item = fields[name] else { continue }
                    collect(item, key: name, depth: depth + 1)
                }
            case let items as [Any]:
                for item in items.prefix(64) where remaining > 0 { collect(item, key: key, depth: depth + 1) }
            default:
                let string = (value as? String) ?? (value as? NSNumber)?.stringValue
                guard let string, !string.isEmpty, !string.hasPrefix("data:") else { return }
                let line = (key.map { $0 + ": " } ?? "") + string.prefix(remaining)
                lines.append(String(line.prefix(remaining)))
                remaining -= min(remaining, line.count + 1)
            }
        }
        if let value { collect(value) }
        return lines.isEmpty ? fallback : lines.joined(separator: "\n")
    }

    mutating func record(_ item: JSONObject, cwd: String? = nil) {
        let name: String
        switch item["type"] as? String {
        case "webSearch": name = "Web search"
        case "mcpToolCall":
            guard let server = item["server"] as? String else { return }
            name = ["codex_apps", "chatgpt_apps"].contains(server) ? "ChatGPT App Tools" : server
        case "dynamicToolCall":
            guard let tool = item["tool"] as? String, ["webfetch", "websearch", "web.run"].contains(tool.lowercased()) else { return }
            name = "Web search"
        case "commandExecution": name = "Workspace"
        case "agentMessage": name = "Cited links"
        default: return
        }

        // Mutate the stored dictionary in place to avoid copying a long history's links per item.
        defer {
            if providers[name]?.links.isEmpty == true && providers[name]?.actions.isEmpty == true { providers[name] = nil }
        }
        switch item["type"] as? String {
        case "commandExecution":
            for action in item["commandActions"] as? [JSONObject] ?? [] {
                guard action["type"] as? String == "read", let path = action["path"] as? String, !path.isEmpty else { continue }
                let url: URL
                // Saying the path is a file keeps Foundation from checking the disk for each read in a history.
                if path.hasPrefix("/") { url = URL(fileURLWithPath: path, isDirectory: false) }
                else if let cwd = (item["cwd"] as? String) ?? cwd, cwd.hasPrefix("/") {
                    url = URL(fileURLWithPath: cwd, isDirectory: true).appendingPathComponent(path, isDirectory: false).standardizedFileURL
                } else { continue }
                providers[name, default: SourceProvider(name: name)].add(url, title: url.lastPathComponent)
            }
        case "agentMessage":
            if let text = item["text"] as? String {
                providers[name, default: SourceProvider(name: name)].scanMarkdown(text, cwd: cwd)
            }
        default:
            var call = SourceProvider(name: name)
            for field in ["action", "results", "result", "arguments", "contentItems", "appContext"] {
                if let value = item[field] { call.collect(value) }
            }
            for link in call.links.values { providers[name, default: SourceProvider(name: name)].add(link.url, title: link.title) }
            if let tool = item["tool"] as? String {
                let context = item["appContext"] as? JSONObject
                let action = context?["actionName"] as? String ?? tool
                let label = [context?["appName"] as? String, action].compactMap { $0 }.joined(separator: " · ")
                let id = item["id"] as? String ?? label
                if call.links.isEmpty {
                    let result = item["result"] ?? item["contentItems"] ?? item["arguments"]
                    let detail = Self.actionDetail(result, fallback: tool)
                    providers[name, default: SourceProvider(name: name)].actions[id] = SourceAction(id: id, label: label, detail: detail)
                } else {
                    providers[name]?.actions[id] = nil
                }
            }
        }
    }
}
