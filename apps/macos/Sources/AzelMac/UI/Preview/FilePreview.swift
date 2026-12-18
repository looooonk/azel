import AppKit
import SwiftUI

private struct OpenTranscriptFile: EnvironmentKey {
    static let defaultValue: (PreviewFile) -> Void = { file in NSWorkspace.shared.open(file.url) }
}

extension EnvironmentValues {
    var openTranscriptFile: (PreviewFile) -> Void {
        get { self[OpenTranscriptFile.self] }
        set { self[OpenTranscriptFile.self] = newValue }
    }
}

struct PreviewPosition: Equatable {
    let line: Int?
    let request: Int
}

struct FilePreview: View {
    let file: PreviewFile
    let cwd: String
    var lineRequest = 0
    @Environment(\.openTranscriptFile) private var openFile
    @Environment(\.colorScheme) private var scheme
    @Environment(\.themeVariant) private var shownVariant
    private var darkSource: Bool { (shownVariant ?? ThemeVariant(scheme)) == .dark }
    @State private var source: PreviewSource?
    @State private var pendingMarkdown: String?
    @State private var page: HTMLDocument?
    @State private var diff: PreviewDiff?
    @State private var scope = PreviewDiffScope.unstaged
    @State private var changes = false
    @State private var split = false
    @State private var raw = false
    @State private var files = false
    @State private var search = false
    @State private var workspaceSearch = false
    @State private var query = ""
    @FocusState private var findFocused: Bool
    @State private var matchIndex = 0
    @State private var hunkIndex = 0
    @State private var error: String?
    @State private var treeDirectory: URL?
    @State private var revision = 0
    @State private var activation = 0

    private var markdown: Bool { ["md", "markdown", "mdown"].contains(file.ext) }
    private var html: Bool { ["htm", "html"].contains(file.ext) }
    private var rendering: Bool { (markdown || html) && !raw && !changes && !search }
    private var rendersHTML: Bool { rendering && html }
    private var isText: Bool { file.kind == .text }
    private var root: URL { URL(fileURLWithPath: cwd, isDirectory: true).standardizedFileURL }
    private struct SearchKey: Equatable {
        let source: UUID?
        let query: String
    }

    @State private var results: (key: SearchKey, rows: [Int])?
    private var searchKey: SearchKey { SearchKey(source: source?.id, query: query) }
    private var matches: [Int] { results?.key == searchKey ? results?.rows ?? [] : [] }

    var body: some View {
        VStack(spacing: 0) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 5) { breadcrumb; Spacer(minLength: 0); reviewControls; fileControls }
                VStack(alignment: .leading, spacing: 3) {
                    ViewThatFits(in: .horizontal) {
                        breadcrumb
                        ScrollView(.horizontal) { breadcrumb }
                            .defaultScrollAnchor(.trailing).scrollIndicators(.never).clipShape(Capsule())
                    }
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 3) { reviewControls; fileControls }
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 3) { reviewControls }
                            HStack(spacing: 3) { fileControls }
                        }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }.font(DesktopFont.font(size: 13)).padding(.horizontal, 7).padding(.vertical, 5)
            Divider()
            if search {
                HStack {
                    Image(systemName: "magnifyingglass")
                    TextField("Find in file", text: $query).textFieldStyle(.plain).focused($findFocused)
                        .onAppear { findFocused = true }
                        .onSubmit { step($matchIndex, 1, count: matches.count) }
                    Text("\(matches.isEmpty ? 0 : matchIndex + 1)/\(matches.count)").monospacedDigit()
                    Group {
                        SymbolButton(title: "Previous match", symbol: "chevron.up", side: 21) { step($matchIndex, -1, count: matches.count) }
                        SymbolButton(title: "Next match", symbol: "chevron.down", side: 21) { step($matchIndex, 1, count: matches.count) }
                    }.disabled(matches.isEmpty)
                    SymbolButton(title: "Close find", symbol: "xmark", side: 21, action: closeFind)
                }.padding(6).workspaceEscape(closeFind)
            }
            GeometryReader { geometry in
                // A split diff needs room for both gutters. On narrow tabs
                // reveal a temporary browser without rewrapping either side.
                let compact = geometry.size.width < 500
                content.frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(.trailing, files && !compact ? 179 : 0)
                    .overlay(alignment: .trailing) {
                        if files {
                            fileBrowser(width: geometry.size.width, compact: compact)
                        }
                    }
            }
        }
        .font(DesktopFont.callout)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if changes { activation += 1 }
        }
        .task(id: LoadKey(url: file.url, dark: !rendersHTML && darkSource, html: rendersHTML,
                          changes: changes, scope: scope, activation: activation)) {
            var urls = [file.url]
            if changes {
                let path = await Task.detached(priority: .utility) {
                    try? WorkspaceChanges.git(file.url.deletingLastPathComponent().path,
                                              ["rev-parse", "--path-format=absolute", "--git-path", "index"])
                }.value?.trimmingCharacters(in: .whitespacesAndNewlines)
                if let path, !path.isEmpty { urls.append(URL(fileURLWithPath: path)) }
            }

            await PreviewFileVersion.observe(urls, every: .seconds(1)) { refresh, readable in
                if refresh { revision += 1 }
                await loadPreview(readable: readable)
            }
        }
        .task(id: searchKey) {
            let key = searchKey
            matchIndex = 0
            guard let source, !key.query.isEmpty else { results = nil; return }
            let worker = Task.detached(priority: .userInitiated) { source.matchingLines(key.query) }
            let rows = await withTaskCancellationHandler(operation: { await worker.value }, onCancel: { worker.cancel() })
            if !Task.isCancelled { results = (key, rows) }
        }
        .onChange(of: PreviewPosition(line: file.line, request: lineRequest), initial: true) { _, position in
            // A search hit targets source coordinates, even in a rendered
            // document or an already-open tab displaying its diff.
            guard let line = position.line, line > 0 else { return }
            raw = markdown || html
            changes = false
            closeFind()
        }
        .onChange(of: changes) { hunkIndex = 0 }
        .onChange(of: scope) { hunkIndex = 0 }
        .background {
            if isText {
                Button("Find in file") { search = true; findFocused = true }
                    .keyboardShortcut("f", modifiers: .command).opacity(0).frame(width: 0, height: 0).accessibilityHidden(true)
            }
        }
    }

    private func fileBrowser(width: CGFloat, compact: Bool) -> some View {
        ZStack(alignment: .trailing) {
            if compact {
                Color.black.opacity(0.25).onTapGesture { files = false }
                    .workspaceEscape { files = false }
            }
            ScrollView {
                FileTree(directory: root, current: file.id) { url in
                    if compact { files = false }
                    openFile(PreviewFile(url: url))
                }.padding(5)
            }
            .frame(width: compact ? min(270, width * 0.8) : 178)
            .background(PanelColor.canvas)
            .overlay(alignment: .leading) { Color(nsColor: .separatorColor).frame(width: 1) }
        }
    }

    private struct LoadKey: Equatable {
        let url: URL
        let dark: Bool
        let html: Bool
        let changes: Bool
        let scope: PreviewDiffScope
        let activation: Int
    }

    private func loadPreview(readable: Bool) async {
        let dark = darkSource, currentScope = scope, showChanges = changes
        defer {
            if !Task.isCancelled, pendingMarkdown != nil { pendingMarkdown = nil }
        }
        if !rendersHTML || !readable { page = nil }
        if !showChanges && !readable {
            source = nil
            diff = nil
            error = "This file is missing or cannot be read."
            return
        }
        guard isText else { error = nil; return }
        do {
            if rendersHTML {
                // Defer line indexing and syntax highlighting until a source view needs them.
                let directory = root
                let document = try await Task.detached(priority: .userInitiated) {
                    try HTMLDocument(file: file, workspace: directory)
                }.value
                guard !Task.isCancelled else { return }
                page = document
                source = nil
                diff = nil
            } else if showChanges {
                let document = try await Task.detached(priority: .userInitiated) {
                    try PreviewDiff.load(file: file, scope: currentScope, dark: dark)
                }.value
                guard !Task.isCancelled else { return }
                diff = document; source = document.after
                hunkIndex = min(hunkIndex, max(0, document.hunks.count - 1))
            } else {
                let text = try await Task.detached(priority: .userInitiated) {
                    try PreviewSource.read(file.url)
                }.value
                guard !Task.isCancelled else { return }
                // Render the document while the source view prepares syntax colors
                // and line numbers. Keep the same scroll view when it finishes.
                if markdown, rendering, source == nil {
                    pendingMarkdown = text
                    error = nil
                }
                let document = await Task.detached(priority: .userInitiated) {
                    PreviewSource(text, ext: file.ext, dark: dark)
                }.value
                guard !Task.isCancelled else { return }
                source = document; diff = nil
            }
            error = nil
        } catch {
            guard !Task.isCancelled else { return }
            source = nil
            page = nil
            diff = nil
            self.error = error.localizedDescription
        }
    }

    @ViewBuilder private var content: some View {
        if let error {
            Text(error).foregroundStyle(.secondary).padding()
        } else if file.kind == .directory {
            ScrollView { FileTree(directory: file.url, current: file.url) { openFile(PreviewFile(url: $0)) }.padding(8) }
        } else if file.kind == .image {
            LocalImagePreview(url: file.url).id(revision)
        } else if file.kind == .pdf {
            PDFPreview(source: .file(file.url, revision: revision))
        } else if file.kind == .quickLook {
            QuickLookPreview(url: file.url).id(revision)
        } else if rendersHTML, let page {
            HTMLPreview(document: page) { raw = true }
        } else if rendering, markdown, let text = source?.text ?? pendingMarkdown {
            MarkdownPreview(text: text, cwd: file.url.deletingLastPathComponent().path)
        } else if let source, !rendering {
            PreviewCode(source: source, diff: diff, split: split, target: targetLine,
                        hunk: changes && !search ? hunkIndex : nil, lineRequest: lineRequest)
                .id(diff == nil ? "source" : (split ? "split" : "unified"))
        } else if rendering {
            ProseSkeleton(lines: 16).frame(maxWidth: 820, alignment: .leading).padding(16)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading).clipped()
        } else {
            CodeSkeleton(lines: 48, rowHeight: 16).frame(maxHeight: .infinity, alignment: .top).clipped()
        }
    }

    private var targetLine: Int? {
        if search { return matches.indices.contains(matchIndex) ? matches[matchIndex] : nil }
        guard !changes, let line = file.line, line > 0 else { return nil }
        return line - 1
    }

    @ViewBuilder private var reviewControls: some View {
        if isText {
            if changes {
                ChangeMenuPicker(title: "Diff scope", label: scope.rawValue, choices: { PreviewDiffScope.allCases.map(\.rawValue) },
                                 selected: scope.rawValue) { name in
                    if let choice = PreviewDiffScope(rawValue: name) { scope = choice }
                }.fixedSize().background(PanelColor.strip, in: Capsule())
                SymbolButton(title: "Hide changes", symbol: "xmark", side: 23) { changes = false }
                if !search {
                    let count = diff?.hunks.count ?? 0
                    HStack(spacing: 1) {
                        SymbolButton(title: "Previous change", symbol: "chevron.up", side: 20) { step($hunkIndex, -1, count: count) }
                        Text("\(count == 0 ? 0 : hunkIndex + 1)/\(count)").font(DesktopFont.caption.monospacedDigit()).fixedSize()
                        SymbolButton(title: "Next change", symbol: "chevron.down", side: 20) { step($hunkIndex, 1, count: count) }
                    }.disabled(count == 0)
                }
            } else {
                Button { changes = true; closeFind() } label: { Label("Show changes", systemImage: "plusminus.rectangle") }
                    .buttonStyle(HoverButtonStyle()).fixedSize()
            }
        }
    }

    @ViewBuilder private var fileControls: some View {
        if isText {
            SymbolButton(title: "Search in files", symbol: "doc.text.magnifyingglass", active: workspaceSearch, side: 23) {
                workspaceSearch.toggle()
            }.azelPopup(isPresented: $workspaceSearch, trailing: true) {
                PreviewSearch(root: cwd) { selection in workspaceSearch = false; openFile(selection) }
            }
            if changes {
                SymbolButton(title: split ? "Unified diff" : "Side-by-side diff", symbol: "rectangle.split.2x1", active: split, side: 23) { split.toggle() }
            } else if markdown || html {
                Button(rendering ? "View source" : "Preview") {
                    raw = rendering
                    closeFind()
                }.buttonStyle(HoverButtonStyle()).fixedSize()
            }
        }
        PreviewOpenMenu(url: file.url)
        SymbolButton(title: "Show files", symbol: "folder", active: files, side: 23) { files.toggle() }
    }

    private var breadcrumb: some View {
        let ancestors = ancestorsOfFile
        return HStack(spacing: 2) {
            ForEach(ancestors, id: \.self) { part in
                if part != ancestors.first { Text("/").foregroundStyle(.tertiary) }
                Button {
                    treeDirectory = part
                } label: { Text(part.lastPathComponent).lineLimit(1) }
                    .buttonStyle(.plain).foregroundStyle(part == file.url ? .primary : .secondary)
                    .azelPopup(isPresented: Binding(get: {
                        treeDirectory == part
                    }, set: { if !$0 { treeDirectory = nil } })) {
                        let directory = part == ancestors.first && part.hasDirectoryPath ? part : part.deletingLastPathComponent()
                        BreadcrumbFiles(directory: directory, selection: part) { url in
                            treeDirectory = nil
                            openFile(PreviewFile(url: url))
                        }
                    }
            }
        }.fixedSize().padding(.horizontal, 7).padding(.vertical, 4).background(PanelColor.strip, in: Capsule())
    }

    private var ancestorsOfFile: [URL] {
        var urls = [file.url]
        var current = file.id.deletingLastPathComponent()
        while current.path != "/" && urls.count < 8 {
            urls.insert(current, at: 0)
            if current.standardizedFileURL.path == root.path { break }
            current = current.deletingLastPathComponent()
        }
        return urls
    }

    private func closeFind() {
        findFocused = false
        search = false
        query = ""
    }

    private func step(_ index: Binding<Int>, _ direction: Int, count: Int) {
        if count > 0 { index.wrappedValue = (index.wrappedValue + count + direction) % count }
    }
}

struct PreviewOpenMenu: View {
    let url: URL
    var primary: (() -> Void)?
    var body: some View {
        HStack(spacing: 0) {
            Button("Open") { if let primary { primary() } else { NSWorkspace.shared.open(url) } }
                .buttonStyle(.plain).padding(.leading, 8)
            PopupButton(title: "Open options", width: 228, trailing: true) {
                Image(systemName: "chevron.down").font(.system(size: 9)).frame(width: 22, height: 20)
            } rows: { dismiss in
                SelectRow(title: "Open in default app", symbol: "arrow.up.forward.app") {
                    dismiss()
                    NSWorkspace.shared.open(url)
                }
                if url.isFileURL {
                    ForEach(NSWorkspace.shared.urlsForApplications(toOpen: url).prefix(8), id: \.self) { app in
                        SelectRow(title: "Open in " + app.deletingPathExtension().lastPathComponent, symbol: "app") {
                            dismiss()
                            NSWorkspace.shared.open([url], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
                        }
                    }
                    Divider()
                    SelectRow(title: "Show in Finder", symbol: "folder") {
                        dismiss()
                        NSWorkspace.shared.activateFileViewerSelecting([url])
                    }
                }
                SelectRow(title: url.isFileURL ? "Copy path" : "Copy link", symbol: "doc.on.doc") {
                    dismiss()
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(url.isFileURL ? url.path : url.absoluteString, forType: .string)
                }
            }
        }.fixedSize().padding(.vertical, 3).background(PanelColor.strip, in: Capsule())
    }
}

private struct LocalImagePreview: View {
    let url: URL
    @State private var original: ImageOriginal?
    @State private var error: String?
    // Keep the step at both limits so the reverse path always reaches Fit.
    @State private var step = 0
    private var zoom: CGFloat { min(4, max(0.5, pow(1.5, CGFloat(step)))) }

    var body: some View {
        GeometryReader { proxy in
            ScrollView([.horizontal, .vertical]) {
                AssetImage(asset: TranscriptAsset(address: url.absoluteString), cwd: "/",
                           pixels: Int(max(proxy.size.width, proxy.size.height) * 2 * zoom),
                           onSnapshot: { snapshot in
                               original = snapshot.map { ImageOriginal(data: $0.data, url: $0.url) }
                           })
                    .frame(width: max(1, proxy.size.width) * zoom, height: max(1, proxy.size.height) * zoom)
                    .modifier(ImageActions(original: original, error: $error))
                    .frame(minWidth: proxy.size.width, minHeight: proxy.size.height)
            }
            .azelError("Image action failed", message: $error)
            .defaultScrollAnchor(.center)
            .overlay(alignment: .bottomTrailing) {
                HStack {
                    SymbolButton(title: "Zoom out", symbol: "minus", side: 24) { step = max(-2, step - 1) }
                    Button("\(Int((zoom * 100).rounded()))%") { step = 0 }
                        .buttonStyle(.plain).monospacedDigit().frame(minWidth: 40)
                    SymbolButton(title: "Zoom in", symbol: "plus", side: 24) { step = min(4, step + 1) }
                }.padding(5).panelSurface().padding(8)
            }
        }
    }
}
