import SwiftUI
import WebKit

/// A static page has no access to the file system. The custom origin serves only
/// styles, fonts and images inside the same workspace, including relative URLs.
struct HTMLDocument {
    static let scheme = "azel-preview"
    let id = UUID()
    let root: URL
    let base: URL
    let markup: String

    init(file: PreviewFile, workspace: URL) throws {
        let directory = workspace.resolvingSymlinksInPath()
        root = file.id.pathComponents.starts(with: directory.pathComponents) ? directory : file.id.deletingLastPathComponent()
        let path = file.id.pathComponents.dropFirst(root.pathComponents.count).joined(separator: "/")
        var components = URLComponents()
        components.scheme = Self.scheme
        components.host = "local"
        components.path = "/" + path
        guard let url = components.url else { throw DesktopError("This file path cannot be previewed.") }
        base = url
        let text = try PreviewSource.read(file.url)
        markup = """
        <!doctype html>
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; base-uri 'none'; form-action 'none';
            style-src 'unsafe-inline' \(Self.scheme):; img-src data: \(Self.scheme):; font-src data: \(Self.scheme):">
        <meta http-equiv="x-dns-prefetch-control" content="off">
        <style>*, *::before, *::after { animation: none !important; transition: none !important }</style>
        """ + text
    }
}

struct HTMLPreview: NSViewRepresentable {
    let document: HTMLDocument
    let failed: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        config.setURLSchemeHandler(context.coordinator, forURLScheme: HTMLDocument.scheme)
        let web = WKWebView(frame: .zero, configuration: config)
        web.navigationDelegate = context.coordinator
        web.allowsLinkPreview = false
        return web
    }

    func updateNSView(_ web: WKWebView, context: Context) {
        let coordinator = context.coordinator
        coordinator.failed = failed
        guard document.id != coordinator.id else { return }
        coordinator.cancel()
        coordinator.id = document.id
        coordinator.resources = HTMLResources(root: document.root)
        coordinator.base = document.base
        coordinator.opening = true
        web.loadHTMLString(document.markup, baseURL: document.base)
    }

    static func dismantleNSView(_ web: WKWebView, coordinator: Coordinator) {
        web.navigationDelegate = nil
        web.stopLoading()
        coordinator.cancel()
    }

    @MainActor final class Coordinator: NSObject, WKNavigationDelegate, WKURLSchemeHandler {
        var id: UUID?
        var resources: HTMLResources?
        var base: URL?
        var opening = false
        var failed: (() -> Void)?
        private var reads: [ObjectIdentifier: Task<Void, Never>] = [:]

        func cancel() {
            for read in reads.values { read.cancel() }
            reads.removeAll()
        }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            guard action.targetFrame?.isMainFrame == true, let url = action.request.url else {
                decisionHandler(.cancel)
                return
            }
            if opening && (url == base || url.absoluteString == "about:blank") {
                opening = false
                decisionHandler(.allow)
            } else if action.navigationType == .linkActivated, url.fragment != nil,
                      url.absoluteString.split(separator: "#").first.map(String.init) == base?.absoluteString {
                decisionHandler(.allow)
            } else {
                decisionHandler(.cancel)
            }
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { failed?() }

        func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
            guard let url = task.request.url, let resources else {
                task.didFailWithError(URLError(.badURL))
                return
            }
            let key = ObjectIdentifier(task)
            reads[key] = Task {
                let asset = try? await resources.read(url)
                guard !Task.isCancelled else { return }
                reads[key] = nil
                guard let (data, mime) = asset else {
                    task.didFailWithError(URLError(.resourceUnavailable))
                    return
                }
                task.didReceive(URLResponse(url: url, mimeType: mime, expectedContentLength: data.count, textEncodingName: nil))
                task.didReceive(data)
                task.didFinish()
            }
        }

        func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) {
            reads.removeValue(forKey: ObjectIdentifier(task))?.cancel()
        }
    }
}

/// Serialize disk access off the UI thread and cap the total work for a page.
actor HTMLResources {
    private let root: URL
    private var remainingBytes = 16_000_000
    private var remainingFiles = 96
    private static let types = [
        "css": "text/css", "png": "image/png", "jpg": "image/jpeg", "jpeg": "image/jpeg",
        "gif": "image/gif", "webp": "image/webp", "avif": "image/avif", "svg": "image/svg+xml",
        "woff": "font/woff", "woff2": "font/woff2", "ttf": "font/ttf", "otf": "font/otf"
    ]

    init(root: URL) { self.root = root }

    func read(_ url: URL) throws -> (Data, String)? {
        guard !Task.isCancelled, remainingFiles > 0, remainingBytes > 0,
              url.host == "local", url.scheme == HTMLDocument.scheme else { return nil }
        remainingFiles -= 1
        let file = root.appendingPathComponent(url.path(percentEncoded: false)).standardizedFileURL.resolvingSymlinksInPath()
        guard file.pathComponents.starts(with: root.pathComponents),
              let mime = Self.types[file.pathExtension.lowercased()] else { return nil }
        let limit = min(8_000_000, remainingBytes)
        let info = try file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard info.isRegularFile == true, let size = info.fileSize, size <= limit else { return nil }
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        guard let data = try handle.read(upToCount: limit + 1), data.count <= limit else { return nil }
        remainingBytes -= data.count
        return (data, mime)
    }
}
