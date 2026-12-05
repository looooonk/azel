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
    @EnvironmentObject private var store: DesktopStore

    var body: some View {
        // Only `busy` is passed on, so streaming updates to the store do not re-render the diffs.
        ChangePane(model: .shared(for: cwd), busy: store.busy)
    }
}

/// State of the Changes tab for one working directory. It outlives the view, so switching tabs keeps
/// the chosen comparison, folds, and loaded diffs.
@MainActor
final class ChangeBrowserModel: ObservableObject {
    private static var models: [String: ChangeBrowserModel] = [:]
    /// Loaded diffs beyond this many bytes are dropped, least recently loaded first.
    static let diffBudget = 96 << 20

    static func shared(for cwd: String) -> ChangeBrowserModel {
        if let model = models[cwd] { return model }
        let model = ChangeBrowserModel(cwd: cwd)
        models[cwd] = model
        return model
    }

    let cwd: String
    @Published private(set) var scope = ChangeScope.worktree
    /// Branch whose commits the branch comparison shows; nil for the checked-out HEAD.
    @Published private(set) var head: String?
    /// Chosen base branch; nil for the repository's default base.
    @Published private(set) var base: String?
    @Published private(set) var refs: WorkspaceRefs?
    @Published private(set) var changes: WorkspaceChanges?
    @Published private(set) var error: String?
    @Published private(set) var loading = false
    @Published private(set) var diffs: [String: FileDiff] = [:]
    /// Increases with every list load; a diff loaded for an older list is reloaded.
    @Published private(set) var listID = 0
    @Published private(set) var folded: Set<String> = []
    /// Signature of each file when it was marked as viewed.
    @Published private(set) var viewed: [String: String] = [:]
    @Published var split = true
    @Published var filter = ""
    private var loadedIn: [String: Int] = [:]
    private var recency: [String] = []
    private var bytes = 0
    private var task: Task<Void, Never>?

    init(cwd: String) { self.cwd = cwd }

    var headLabel: String { head ?? refs?.headLabel ?? "HEAD" }
    var baseLabel: String { base ?? changes?.base ?? refs?.defaultBase(for: head) ?? "Choose base" }

    var headChoices: [String] {
        guard let refs else { return [] }
        var choices = Array(refs.local.prefix(200))
        if refs.current == nil { choices.insert("HEAD", at: 0) }
        if let head, !choices.contains(head) { choices.append(head) }
        return choices
    }

    var baseChoices: [String] {
        guard let refs else { return [] }
        let head = headLabel
        var choices = Array((refs.local + refs.remote).lazy.filter { $0 != head }.prefix(300))
        if let current = base ?? refs.defaultBase(for: self.head), !choices.contains(current) { choices.insert(current, at: 0) }
        return choices
    }

    var visibleFiles: [WorkspaceFile] {
        let files = changes?.files ?? []
        let query = filter.trimmingCharacters(in: .whitespaces)
        return query.isEmpty ? files : files.filter { $0.path.localizedCaseInsensitiveContains(query) }
    }

    var emptyMessage: String {
        switch scope {
        case .worktree: "No uncommitted changes."
        case .unstaged: "No unstaged changes."
        case .staged: "No staged changes."
        case .branch: "No changes between \(baseLabel) and \(headLabel)."
        }
    }

    func isViewed(_ file: WorkspaceFile) -> Bool { viewed[file.path] == file.signature }

    /// Reloads the file list. `reset` clears the current list first, for a different comparison.
    func reload(reset: Bool = false) {
        task?.cancel()
        if reset {
            changes = nil
            error = nil
            clearDiffs()
        }
        loading = true
        let cwd = cwd, scope = scope, head = head, base = base
        task = Task {
            var refsLoaded = false
            do {
                let refs = try await WorkspaceRefs.load(at: cwd)
                guard !Task.isCancelled else { return }
                self.refs = refs
                refsLoaded = true
                let changes = try await WorkspaceChanges.load(refs: refs, scope: scope, head: head, base: base)
                guard !Task.isCancelled else { return }
                accept(changes)
            } catch {
                guard !Task.isCancelled else { return }
                if !refsLoaded { refs = nil }
                changes = nil
                self.error = error.localizedDescription
                clearDiffs()
            }
            loading = false
        }
    }

    func select(scope next: ChangeScope) {
        guard next != scope else { return }
        scope = next
        // Uncommitted changes exist only for the checked-out branch.
        if next != .branch { head = nil }
        reload(reset: true)
    }

    func select(head name: String) {
        let value = name == refs?.current || (name == "HEAD" && refs?.current == nil) ? nil : name
        guard value != head else { return }
        head = value
        if value != nil { scope = .branch }
        if base == name { base = nil }
        reload(reset: true)
    }

    func select(base name: String) {
        guard name != baseLabel else { return }
        base = name
        reload(reset: true)
    }

    func toggleFold(_ path: String) {
        if folded.remove(path) == nil { folded.insert(path) }
    }

    func setAllFolded(_ value: Bool) {
        folded = value ? Set(changes?.files.map(\.path) ?? []) : []
    }

    /// Marking a file as viewed folds it; un-marking unfolds it.
    func toggleViewed(_ file: WorkspaceFile) {
        if isViewed(file) {
            viewed[file.path] = nil
            folded.remove(file.path)
        } else {
            viewed[file.path] = file.signature
            folded.insert(file.path)
        }
    }

    /// Loads the diff of a visible file unless it is current for this list.
    func loadDiff(_ file: WorkspaceFile) async {
        guard let changes, loadedIn[file.path] != listID else { return }
        let list = listID
        let result: FileDiff
        do {
            result = try await changes.diff(for: file)
        } catch is CancellationError {
            return
        } catch {
            result = .note(error.localizedDescription)
        }
        guard list == listID else { return }
        store(result, for: file.path)
        loadedIn[file.path] = list
    }

    private func accept(_ next: WorkspaceChanges) {
        let signatures = Dictionary(next.files.map { ($0.path, $0.signature) }, uniquingKeysWith: { first, _ in first })
        // A file that changed after it was reviewed comes back unfolded.
        for (path, signature) in viewed where signatures[path] != signature {
            viewed[path] = nil
            folded.remove(path)
        }
        folded = folded.filter { signatures[$0] != nil }
        for path in diffs.keys where signatures[path] == nil { evict(path) }
        listID += 1
        changes = next
        error = nil
    }

    private func store(_ diff: FileDiff, for path: String) {
        if let old = diffs[path] { bytes -= old.size }
        diffs[path] = diff
        bytes += diff.size
        recency.removeAll { $0 == path }
        recency.append(path)
        while bytes > Self.diffBudget, recency.count > 1 { evict(recency[0]) }
    }

    private func evict(_ path: String) {
        if let old = diffs.removeValue(forKey: path) { bytes -= old.size }
        loadedIn[path] = nil
        recency.removeAll { $0 == path }
    }

    private func clearDiffs() {
        diffs = [:]
        loadedIn = [:]
        recency = []
        bytes = 0
    }
}

private struct ChangePane: View {
    @ObservedObject var model: ChangeBrowserModel
    let busy: Bool
    @Environment(\.openTranscriptFile) private var openFile
    @State private var finding = false
    @FocusState private var filterFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            if finding { filterBar }
            Divider()
            content.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .font(DesktopFont.font(size: 12))
        .onAppear { model.reload() }
        .onChange(of: busy) { _, busy in if !busy { model.reload() } }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            model.reload()
        }
    }

    private struct DiffRequest: Equatable {
        let list: Int
        let path: String
        let present: Bool
    }

    // MARK: Toolbar

    private var toolbar: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 6) { selectors; Spacer(minLength: 4); actions }
            VStack(alignment: .leading, spacing: 6) {
                ViewThatFits(in: .horizontal) {
                    selectors
                    VStack(alignment: .leading, spacing: 6) { comparisonCapsule; baseCapsule }
                }
                HStack { Spacer(minLength: 0); actions }
            }
        }
        .padding(.horizontal, 8).padding(.vertical, 7)
    }

    private var selectors: some View {
        HStack(spacing: 6) { comparisonCapsule; baseCapsule }
    }

    private var comparisonCapsule: some View {
        HStack(spacing: 0) {
            MenuPicker(title: "Head branch", label: model.headLabel, choices: model.headChoices,
                       selected: model.headLabel) { model.select(head: $0) }
            MenuPicker(title: "Compare", label: model.scope.rawValue, choices: ChangeScope.allCases.map(\.rawValue),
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
                MenuPicker(title: "Base branch", label: model.baseLabel, choices: model.baseChoices,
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
            SymbolButton(title: "Filter changed files", symbol: "doc.text.magnifyingglass", active: finding, side: 24) {
                finding ? closeFilter() : openFilter()
            }
            SymbolButton(title: "Refresh changes", symbol: "arrow.clockwise", side: 24,
                         glyphVisible: !model.loading) { model.reload() }
                .overlay { if model.loading { ProgressView().controlSize(.mini).allowsHitTesting(false) } }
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
            if !model.filter.isEmpty, let total = model.changes?.files.count {
                Text("\(model.visibleFiles.count)/\(total)").monospacedDigit().foregroundStyle(.secondary)
            }
            SymbolButton(title: "Close filter", symbol: "xmark", side: 21, action: closeFilter)
        }
        .padding(.leading, 12).padding(.trailing, 8).padding(.bottom, 5)
    }

    private func openFilter() {
        finding = true
        filterFocused = true
    }

    private func closeFilter() {
        finding = false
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
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                        ForEach(files) { file in
                            Section {
                                if !model.folded.contains(file.path) { fileBody(file) }
                            } header: {
                                header(file, root: changes.root)
                            }
                        }
                    }
                }
            }
        } else {
            ProgressView().controlSize(.small)
        }
    }

    private func fileBody(_ file: WorkspaceFile) -> some View {
        let diff = model.diffs[file.path]
        return FileDiffView(diff: diff, split: model.split)
            .padding(.bottom, 14)
            .task(id: DiffRequest(list: model.listID, path: file.path, present: diff != nil)) {
                await model.loadDiff(file)
            }
    }

    private func header(_ file: WorkspaceFile, root: String) -> some View {
        let url = URL(fileURLWithPath: root, isDirectory: true).appendingPathComponent(file.path)
        return FileHeader(file: file, url: url, folded: model.folded.contains(file.path), viewed: model.isViewed(file),
                          toggleFold: { model.toggleFold(file.path) }, toggleViewed: { model.toggleViewed(file) },
                          open: { openFile(PreviewFile(url: url)) })
    }

    private func message(_ text: String) -> some View {
        Text(text).foregroundStyle(.secondary).multilineTextAlignment(.center).padding(20)
    }
}

/// A file's hunks, PDF pages, or a short note, while it is loading.
private struct FileDiffView: View {
    let diff: FileDiff?
    let split: Bool
    var body: some View {
        switch diff {
        case .patch(let patch)?:
            PatchPreview(patch: patch, split: split)
        case .pdf(let before, let after)?:
            PDFComparison(before: before, after: after).frame(height: 420).padding(.horizontal, 8)
        case .note(let text)?:
            Text(text).foregroundStyle(.secondary).padding(.horizontal, 14).padding(.vertical, 6)
        case nil:
            ProgressView().controlSize(.small).frame(maxWidth: .infinity).padding(10)
        }
    }
}

/// Pinned title row of one file: path, fold chevron, line counts, viewed box, and file actions.
private struct FileHeader: View {
    let file: WorkspaceFile
    let url: URL
    let folded: Bool
    let viewed: Bool
    let toggleFold: () -> Void
    let toggleViewed: () -> Void
    let open: () -> Void
    @State private var hover = false

    var body: some View {
        let slash = file.path.lastIndex(of: "/")
        let folder = slash.map { String(file.path[...$0]) } ?? ""
        let name = slash.map { String(file.path[file.path.index(after: $0)...]) } ?? file.path
        let exists = FileManager.default.fileExists(atPath: url.path)
        HStack(spacing: 6) {
            Image(systemName: "doc.fill").font(.system(size: 11)).foregroundStyle(.secondary)
            Button(action: open) {
                (Text(folder).foregroundStyle(.secondary) + Text(name).foregroundStyle(.primary))
                    .lineLimit(1).truncationMode(.head)
            }
            .buttonStyle(.plain).disabled(!exists)
            .azelHelp(exists ? "Open \(name)" : "\(name) is not in the working tree")
            Button(action: toggleFold) {
                Image(systemName: folded ? "chevron.right" : "chevron.down")
                    .font(.system(size: 9, weight: .semibold)).frame(width: 18, height: 20)
            }
            .buttonStyle(HoverButtonStyle(radius: 5))
            .opacity(hover || folded ? 1 : 0)
            .accessibilityLabel(folded ? "Expand \(name)" : "Collapse \(name)")
            Spacer(minLength: 8)
            if file.binary && !file.path.lowercased().hasSuffix(".pdf") {
                Text("Binary").font(DesktopFont.font(size: 11)).foregroundStyle(.secondary)
            } else {
                ChangeCount(added: file.added, removed: file.removed, font: DesktopFont.font(size: 11))
            }
            SymbolButton(title: viewed ? "Mark as not viewed" : "Mark as viewed",
                         symbol: viewed ? "checkmark.square.fill" : "square", side: 22, action: toggleViewed)
                .foregroundStyle(viewed ? Color.accentColor : .secondary)
            PopupButton(title: "File actions", width: 180, trailing: true) {
                Image(systemName: "ellipsis").font(.system(size: 12)).foregroundStyle(.secondary).frame(width: 22, height: 22)
            } rows: { dismiss in
                SelectRow(title: "Open file", symbol: "doc.text") { open(); dismiss() }.disabled(!exists)
                SelectRow(title: "Copy path", symbol: "doc.on.doc") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(file.path, forType: .string)
                    dismiss()
                }
                SelectRow(title: "Show in Finder", symbol: "folder") {
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                    dismiss()
                }.disabled(!exists)
            }
        }
        .padding(.leading, 10).padding(.trailing, 6).frame(height: 32)
        .contentShape(Rectangle())
        .onTapGesture(perform: toggleFold)
        .background(PanelColor.canvas)
        .onHover { hover = $0 }
    }
}

/// A compact pop-up list used for the branch and comparison selectors.
private struct MenuPicker: View {
    let title: String
    let label: String
    let choices: [String]
    let selected: String
    let choose: (String) -> Void

    var body: some View {
        PopupButton(title: title, width: 230) {
            HStack(spacing: 5) {
                Text(label).lineLimit(1).truncationMode(.middle)
                Image(systemName: "chevron.down").font(.system(size: 8, weight: .medium)).foregroundStyle(.secondary)
            }.padding(.horizontal, 8).frame(height: 25)
        } rows: { dismiss in
            if choices.isEmpty {
                Text("No branches").foregroundStyle(.secondary).padding(8)
            } else {
                ScrollView {
                    LazyVStack(spacing: 1) {
                        ForEach(choices, id: \.self) { choice in
                            SelectRow(title: choice, selected: choice == selected) { choose(choice); dismiss() }
                        }
                    }
                }.frame(height: min(300, CGFloat(choices.count) * 29))
            }
        }
    }
}
