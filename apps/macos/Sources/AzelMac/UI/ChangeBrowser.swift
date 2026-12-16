import AppKit
import SwiftUI

struct ChangeCount: View {
    let added: Int
    let removed: Int
    var font = DesktopFont.caption
    var body: some View {
        HStack(spacing: 3) {
            Text("+\(added)").foregroundStyle(.green)
            Text("−\(removed)").foregroundStyle(.red)
        }.font(font.monospacedDigit())
    }
}

/// The Changes tab: every changed file of the repository that contains `cwd`, as stacked diffs.
struct ChangeBrowser: View {
    let cwd: String
    @Environment(DesktopStore.self) private var store

    var body: some View {
        // Only `busy` is passed on, so streaming updates to the store do not re-render the diffs.
        ChangePane(model: .shared(for: cwd), busy: store.busy).id(cwd)
    }
}

private struct ChangePane: View {
    @Bindable var model: ChangeBrowserModel
    let busy: Bool
    @Environment(\.openTranscriptFile) private var openFile
    @FocusState private var filterFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            if model.finding { filterBar }
            Divider()
            content.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .font(DesktopFont.font(size: 12))
        .background(PanelColor.canvas)
        .onAppear { model.reload() }
        .onChange(of: busy) { _, busy in if !busy { model.reload() } }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            model.reload()
        }
    }

    private struct DiffRequest: Equatable {
        let list: Int
        let path: String
    }

    // MARK: Toolbar

    /// One row when it fits; narrower panes wrap the base selector and actions onto later rows.
    private var toolbar: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 6) { comparisonCapsule; baseCapsule; Spacer(minLength: 4); actions }
            VStack(alignment: .leading, spacing: 6) {
                comparisonCapsule
                HStack(spacing: 6) { baseCapsule; Spacer(minLength: 4); actions }
            }
            VStack(alignment: .leading, spacing: 6) {
                comparisonCapsule
                baseCapsule
                HStack { Spacer(minLength: 0); actions }
            }
        }
        .padding(.horizontal, 8).padding(.vertical, 7)
    }

    private var comparisonCapsule: some View {
        HStack(spacing: 0) {
            ChangeMenuPicker(title: "Head branch", label: model.headLabel, choices: { model.headChoices },
                             selected: model.headLabel) { model.select(head: $0) }
            ChangeMenuPicker(title: "Compare", label: model.scope.rawValue, choices: { ChangeScope.allCases.map(\.rawValue) },
                             selected: model.scope.rawValue) { if let scope = ChangeScope(rawValue: $0) { model.select(scope: scope) } }
            if let changes = model.changes {
                ChangeCount(added: changes.added, removed: changes.removed, font: DesktopFont.font(size: 12))
                    .padding(.leading, 2).padding(.trailing, 9)
            }
        }
        .padding(2).background(PanelColor.strip, in: Capsule())
    }

    @ViewBuilder private var baseCapsule: some View {
        if model.scope == .branch {
            HStack(spacing: 4) {
                Text(model.headLabel).lineLimit(1).padding(.leading, 9)
                Image(systemName: "arrow.right").font(.system(size: 9, weight: .medium)).foregroundStyle(.secondary)
                    .accessibilityLabel("compared with")
                ChangeMenuPicker(title: "Base branch", label: model.baseLabel, choices: { model.baseChoices },
                                 selected: model.baseLabel) { model.select(base: $0) }
            }
            .padding(2).background(PanelColor.strip, in: Capsule())
        }
    }

    private var actions: some View {
        HStack(spacing: 1) {
            PopupButton(title: "More actions", width: 180, trailing: true) {
                Image(systemName: "ellipsis").font(.system(size: 13)).frame(width: 24, height: 24)
            } rows: { dismiss in
                SelectRow(title: "Expand all files", symbol: "chevron.down") { model.setAllFolded(false); dismiss() }
                SelectRow(title: "Collapse all files", symbol: "chevron.right") { model.setAllFolded(true); dismiss() }
            }
            SymbolButton(title: "Filter changed files", symbol: "doc.text.magnifyingglass", active: model.finding, side: 24) {
                model.finding ? closeFilter() : openFilter()
            }
            SymbolButton(title: "Refresh changes", symbol: "arrow.clockwise", side: 24,
                         glyphVisible: !model.loading) { model.reload() }
                .overlay { if model.loading { LoadingOrbit(compact: true).allowsHitTesting(false) } }
            SymbolButton(title: model.split ? "Show unified diff" : "Show side-by-side diff", symbol: "rectangle.split.2x1",
                         active: model.split, side: 24) { model.split.toggle() }
        }
        .padding(2).background(PanelColor.strip, in: Capsule())
    }

    private var filterBar: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField("Filter changed files", text: $model.filter)
                .textFieldStyle(.plain).focused($filterFocused)
                .onExitCommand(perform: closeFilter)
                .onAppear { filterFocused = true }
            if !model.filter.isEmpty, let total = model.changes?.files.count {
                Text("\(model.visibleFiles.count)/\(total)").monospacedDigit().foregroundStyle(.secondary)
            }
            SymbolButton(title: "Close filter", symbol: "xmark", side: 21, action: closeFilter)
        }
        .padding(.leading, 12).padding(.trailing, 8).padding(.bottom, 5)
    }

    private func openFilter() {
        model.finding = true
    }

    private func closeFilter() {
        model.finding = false
        model.filter = ""
    }

    // MARK: Content

    @ViewBuilder private var content: some View {
        if let error = model.error {
            message(error)
        } else if let changes = model.changes {
            let files = model.visibleFiles
            if changes.files.isEmpty {
                message(model.emptyMessage)
            } else if files.isEmpty {
                message("No changed files match “\(model.filter)”.")
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                            ForEach(files) { file in
                                Section {
                                    if !model.folded.contains(file.path) { fileBody(file, changes: changes) }
                                } header: {
                                    header(file, root: changes.root)
                                }
                            }
                        }
                        .backgroundPreferenceValue(ChangeRowAnchors.self) { anchors in
                            GeometryReader { geometry in
                                ChangeReadingAnchor(frames: anchors.mapValues { geometry[$0] }, files: files, model: model)
                            }
                        }
                    }
                    .environment(\.foldingHold, model.folding)
                    // A one-time scroll: a bound scroll position would also re-anchor every refresh, one
                    // pinned header off whenever files are added or removed above.
                    .onAppear { if let anchor = model.anchor { proxy.scrollTo(anchor, anchor: .top) } }
                }
            }
        } else {
            ChangeListSkeleton().frame(maxHeight: .infinity, alignment: .top).clipped()
        }
    }

    private func fileBody(_ file: WorkspaceFile, changes: WorkspaceChanges) -> some View {
        let diff = model.diffs[file.path]
        return ChangeFileBody(diff: diff, split: model.split,
                              revision: .init(path: file.path, number: model.version(of: file.path)),
                              fileExtension: (file.path as NSString).pathExtension.lowercased(),
                              loadContext: { try await changes.contextLines(for: file) })
            .padding(.bottom, 14)
            .anchorPreference(key: ChangeRowAnchors.self, value: .bounds) { [ChangeRow(path: file.path, isHeader: false): $0] }
            .onAppear { model.beginViewing(file.path) }
            .onDisappear { model.endViewing(file.path) }
            .task(id: DiffRequest(list: model.listID, path: file.path)) {
                await model.loadDiff(file)
            }
    }

    private func header(_ file: WorkspaceFile, root: String) -> some View {
        let url = URL(fileURLWithPath: root, isDirectory: true).appendingPathComponent(file.path)
        return ChangeFileHeader(file: file, url: url, folded: model.folded.contains(file.path), viewed: model.isViewed(file),
                                toggleFold: { model.toggleFold(file.path) }, toggleViewed: { model.toggleViewed(file) },
                                open: { openFile(PreviewFile(url: url)) })
            .anchorPreference(key: ChangeRowAnchors.self, value: .bounds) { [ChangeRow(path: file.path, isHeader: true): $0] }
    }

    private func message(_ text: String) -> some View {
        Text(text).foregroundStyle(.secondary).multilineTextAlignment(.center).padding(20)
    }
}

/// File headers and diff lines while the first list of changed files loads.
private struct ChangeListSkeleton: View {
    private static let paths: [CGFloat] = [0.46, 0.32, 0.58]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Self.paths.indices, id: \.self) { index in
                Skeleton {
                    HStack(spacing: 6) {
                        SkeletonBar(width: 10, height: 12, radius: 2)
                        SkeletonBar(fraction: Self.paths[index], height: 8)
                        SkeletonBar(width: 46, height: 7)
                    }.padding(.leading, 10).padding(.trailing, 56).frame(height: 32)
                }
                CodeSkeleton(lines: 6 + index * 2).padding(.bottom, 14)
            }
        }
        .accessibilityElement(children: .ignore).accessibilityLabel("Loading changes")
    }
}
