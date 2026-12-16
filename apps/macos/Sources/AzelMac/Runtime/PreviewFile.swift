import Foundation
import UniformTypeIdentifiers

/// An atomic replacement can preserve both byte count and modification date.
struct PreviewFileVersion: Equatable {
    private let modified: Date?
    private let size: UInt64?
    private let inode: UInt64?
    private let permissions: Int?

    init(_ url: URL) {
        let manager = FileManager.default
        var info = try? manager.attributesOfItem(atPath: url.path)
        if info?[.type] as? FileAttributeType == .typeSymbolicLink {
            info = try? manager.attributesOfItem(atPath: url.resolvingSymlinksInPath().path)
        }
        modified = info?[.modificationDate] as? Date
        size = (info?[.size] as? NSNumber)?.uint64Value
        inode = (info?[.systemFileNumber] as? NSNumber)?.uint64Value
        permissions = info?[.posixPermissions] as? Int
    }

    /// Snapshot before each read so an atomic save during the load is picked
    /// up next time. File metadata can block on a network or removable volume.
    static func observe(_ urls: [URL], every interval: Duration,
                        change: @MainActor (_ refresh: Bool, _ readable: Bool) async -> Void) async {
        guard let file = urls.first else { return }
        var previous: [Self]?
        while !Task.isCancelled {
            let last = previous
            let update = await Task.detached(priority: last == nil ? .userInitiated : .utility) { () -> ([Self], Bool)? in
                let versions = urls.map(Self.init)
                guard versions != last else { return nil }
                return (versions, FileManager.default.isReadableFile(atPath: file.path))
            }.value
            guard !Task.isCancelled else { return }
            if let (versions, readable) = update {
                previous = versions
                await change(last != nil, readable)
            }
            do { try await Task.sleep(for: interval, tolerance: .milliseconds(100)) } catch { return }
        }
    }
}

struct PreviewFile: Identifiable, Hashable {
    let url: URL
    let line: Int?
    let id: URL
    var name: String { url.lastPathComponent }
    var ext: String { url.pathExtension.lowercased() }
    var isImage: Bool { kind == .image }
    let kind: Kind

    enum Kind {
        case directory, image, text, pdf, quickLook

        init(url: URL) {
            let ext = url.pathExtension.lowercased()
            if url.hasDirectoryPath {
                self = .directory
            } else if ext == "pdf" {
                self = .pdf
            } else if PreviewFile.isImage(url) {
                self = .image
            } else {
                // Only send known media to Quick Look. Launch Services also
                // identifies some source files (notably .ts) as video.
                switch ext {
                case "doc", "docx", "ppt", "pptx", "xls", "xlsx", "key", "pages", "numbers",
                     "rtf", "odt", "ods", "odp", "mov", "mp4", "m4v", "webm", "avi",
                     "mp3", "wav", "m4a", "ogg", "aif", "aiff", "flac", "aac", "caf":
                    self = .quickLook
                default:
                    self = .text
                }
            }
        }
    }

    static func isImage(_ url: URL) -> Bool { UTType(filenameExtension: url.pathExtension)?.conforms(to: .image) == true }

    init(url: URL, line: Int? = nil) {
        let fragment = url.fragment ?? ""
        let digits = fragment.dropFirst(fragment.first == "l" || fragment.first == "L" ? 1 : 0).prefix(while: \.isNumber)
        let fragmentLine = Int(digits).flatMap { $0 > 0 ? $0 : nil }
        var path = url.path
        var colonLine: Int?
        if url.isFileURL, let last = Self.coordinate(path), !FileManager.default.fileExists(atPath: path) {
            // Preserve a literal numbered filename if it exists. Otherwise
            // the second coordinate is a column, not the destination line.
            if let first = Self.coordinate(last.path), first.number > 0,
               !FileManager.default.fileExists(atPath: last.path) {
                path = first.path
                colonLine = first.number
            } else if last.number > 0 {
                path = last.path
                colonLine = last.number
            }
        }
        self.url = url.isFileURL ? URL(fileURLWithPath: path).standardizedFileURL : url
        self.id = self.url.isFileURL ? self.url.resolvingSymlinksInPath() : self.url
        self.line = line ?? fragmentLine ?? colonLine
        self.kind = Kind(url: self.url)
    }

    private static func coordinate(_ path: String) -> (path: String, number: Int)? {
        guard let colon = path.lastIndex(of: ":") else { return nil }
        let suffix = path[path.index(after: colon)...]
        guard let number = Int(suffix), suffix.first?.isNumber == true else { return nil }
        return (String(path[..<colon]), number)
    }

    /// Anchor breadcrumbs, file search, and the file tree to the closest containing project root.
    func workspaceDirectory(in paths: [String]) -> String {
        let roots = paths.filter { !$0.isEmpty }.map {
            URL(fileURLWithPath: $0, isDirectory: true).standardizedFileURL.resolvingSymlinksInPath()
        }
        let components = id.pathComponents
        return roots.filter { components.starts(with: $0.pathComponents) }
            .max { $0.pathComponents.count < $1.pathComponents.count }?.path ?? id.deletingLastPathComponent().path
    }
}

struct TranscriptAsset: Identifiable, Equatable {
    let address: String
    var title = ""
    var mime = ""
    var bytes: Data?
    var generatedImage = false
    var id: String { address }

    private static let literalPathCharacters = CharacterSet.urlPathAllowed.subtracting(CharacterSet(charactersIn: "#?%:"))

    /// Runtime path fields are literal filenames. A hash or question mark in a tool
    /// result must not become a URL fragment or query when the same file is opened.
    static func path(_ raw: String, mime: String = "") -> Self {
        if raw.hasPrefix("~/") {
            return Self(address: URL(fileURLWithPath: (raw as NSString).expandingTildeInPath).absoluteString, mime: mime)
        }
        return Self(address: raw.addingPercentEncoding(withAllowedCharacters: literalPathCharacters) ?? raw, mime: mime)
    }

    /// A bare filename followed by a line number can be a valid URL scheme.
    /// Only disambiguate filename-like schemes with numeric coordinates so
    /// links such as tel:, mailto: and custom app URLs keep their meaning.
    static func linkURL(_ address: String, cwd: String) -> URL? {
        // Absolute links need neither a workspace base nor a scan for
        // filename coordinates. A streamed reply can contain hundreds.
        if address.hasPrefix("https://") || address.hasPrefix("http://") || address.hasPrefix("file://") {
            return URL(string: address)
        }
        if address.hasPrefix("~/") {
            let home = FileManager.default.homeDirectoryForCurrentUser
            return URL(string: "./" + address.dropFirst(2), relativeTo: home)?.absoluteURL
        }
        let base = URL(fileURLWithPath: cwd, isDirectory: true)
        // On macOS 15 a scheme with no slashes can have an empty URL.path.
        // Inspect the original coordinates before Foundation parses the URL.
        if let colon = address.firstIndex(of: ":") {
            let name = address[..<colon]
            let suffix = address[address.index(after: colon)...].prefix { $0 != "#" && $0 != "?" }
            if !name.contains("/"), name.contains(".") || ["readme", "makefile", "dockerfile", "justfile"].contains(name.lowercased()),
               suffix.wholeMatch(of: #/[0-9]+(?::[0-9]+)?/#) != nil {
                return URL(string: "./" + address, relativeTo: base)?.absoluteURL
            }
        }
        return URL(string: address, relativeTo: base)?.absoluteURL
    }

    func destination(cwd: String) -> URL? {
        guard bytes == nil, let url = Self.linkURL(address, cwd: cwd),
              url.isFileURL || ["http", "https"].contains(url.scheme?.lowercased()) else { return nil }
        return url
    }

    func isImage(cwd: String) -> Bool {
        mime.hasPrefix("image/") || destination(cwd: cwd).map(PreviewFile.isImage) == true
    }

    static func webLabel(_ url: URL) -> String {
        if url.host?.lowercased() == "docs.google.com" {
            if url.path.hasPrefix("/presentation/") { return "Google Slides" }
            if url.path.hasPrefix("/document/") { return "Google Docs" }
            if url.path.hasPrefix("/spreadsheets/") { return "Google Sheets" }
        }
        return url.host ?? "Link"
    }

    private static let outputExtensions: Set<String> = [
        "pdf", "docx", "pptx", "xlsx", "csv", "pages", "key", "numbers", "zip"
    ]

    func isOutputDocument(cwd: String) -> Bool {
        destination(cwd: cwd).map(Self.isOutputDocument) == true
    }

    static func isOutputDocument(_ url: URL) -> Bool {
        if url.isFileURL { return outputExtensions.contains(url.pathExtension.lowercased()) }
        return url.host?.lowercased() == "docs.google.com" &&
            ["/presentation/", "/document/", "/spreadsheets/"].contains { url.path.hasPrefix($0) }
    }

    static func extract(from item: JSONObject, commandActions: [JSONObject]? = nil) -> [Self] {
        let identity = item["id"] as? String ?? ""
        var assets: [Self] = []
        func insert(_ asset: Self) {
            guard !asset.address.isEmpty, !assets.contains(where: { $0.id == asset.id }) else { return }
            assets.append(asset)
        }
        func content(_ blocks: [JSONObject]) {
            for (index, block) in blocks.enumerated() {
                let type = block["type"] as? String
                if ["resource_link", "resourceLink"].contains(type), let uri = block["uri"] as? String {
                    insert(Self(address: uri, title: (block["name"] ?? block["title"]) as? String ?? "",
                                mime: block["mimeType"] as? String ?? ""))
                } else if ["image", "input_image", "inputImage", "localImage"].contains(type) {
                    if let path = block["path"] as? String {
                        insert(Self.path(path, mime: "image/unknown"))
                    } else if let path = (block["imageUrl"] ?? block["image_url"] ?? block["url"]) as? String,
                       !path.hasPrefix("data:") {
                        insert(Self(address: path, mime: "image/unknown"))
                    } else if let raw = (block["data"] ?? block["imageUrl"] ?? block["image_url"] ?? block["url"]) as? String {
                        let value = raw.hasPrefix("data:image/") ? raw.split(separator: ",", maxSplits: 1).last.map(String.init) : raw
                        if let value, let data = Data(base64Encoded: value), !data.isEmpty {
                            insert(Self(address: "embedded-\(identity)-\(index)", title: "Image \(index + 1)",
                                        mime: block["mimeType"] as? String ?? "image/unknown", bytes: data))
                        }
                    }
                }
            }
        }
        switch item["type"] as? String {
        case "userMessage": content(item["content"] as? [JSONObject] ?? [])
        case "imageView", "imageGeneration":
            if let path = (item["path"] ?? item["savedPath"]) as? String { insert(Self.path(path, mime: "image/unknown")) }
            else if let image = item["result"] as? String { content([["type": "image", "data": image]]) }
        case "dynamicToolCall": content(item["contentItems"] as? [JSONObject] ?? [])
        case "functionCallOutput": content(item["output"] as? [JSONObject] ?? [])
        case "mcpToolCall":
            let result = item["result"] as? JSONObject
            content(result?["content"] as? [JSONObject] ?? [])
        case "fileChange":
            for change in item["changes"] as? [JSONObject] ?? [] {
                if let path = change["path"] as? String { insert(Self.path(path)) }
            }
        case "commandExecution":
            let actions = commandActions ?? (item["commandActions"] as? [JSONObject]) ?? []
            for action in actions where action["type"] as? String == "read" {
                guard let path = action["path"] as? String else { continue }
                if let cwd = item["cwd"] as? String {
                    let base = URL(fileURLWithPath: cwd, isDirectory: true)
                    // Replaying a read must not ask the current filesystem
                    // whether its target is a directory.
                    let url = URL(fileURLWithPath: path, isDirectory: path.hasSuffix("/"), relativeTo: base)
                    insert(Self(address: url.standardizedFileURL.absoluteString))
                } else {
                    insert(Self.path(path))
                }
            }
        default: break
        }
        if item["type"] as? String == "imageGeneration" || item["name"] as? String == "imagegen" || item["tool"] as? String == "imagegen" {
            for index in assets.indices where assets[index].mime.hasPrefix("image/") { assets[index].generatedImage = true }
        }
        return assets
    }
}
