import SwiftUI

/// State of the Changes tab for one working directory. It outlives the view, so switching tabs keeps
/// the chosen comparison, folds, and loaded diffs.
@MainActor
@Observable
final class ChangeBrowserModel {
    /// Keep recent repository comparisons handy without retaining every patch and PDF ever opened.
    private static var recentModels: [ChangeBrowserModel] = []
    private static let repositoryLimit = 4
    /// Loaded diffs beyond this many bytes, across every remembered repository, are dropped: those of
    /// repositories not on screen first, then the least recently loaded.
    static let diffBudget = 96 << 20

    static func shared(for cwd: String) -> ChangeBrowserModel {
        if let current = recentModels.last, current.cwd == cwd { return current }
        let model: ChangeBrowserModel
        if let index = recentModels.firstIndex(where: { $0.cwd == cwd }) {
            model = recentModels.remove(at: index)
        } else {
            model = ChangeBrowserModel(cwd: cwd)
            if recentModels.count == repositoryLimit { recentModels.removeFirst() }
        }
        recentModels.append(model)
        return model
    }

    let cwd: String
    private(set) var scope = ChangeScope.worktree
    /// Branch whose commits the branch comparison shows; nil for the checked-out HEAD.
    private(set) var head: String?
    /// Chosen base branch; nil for the repository's default base.
    private(set) var base: String?
    private(set) var refs: WorkspaceRefs?
    private(set) var changes: WorkspaceChanges?
    private(set) var error: String?
    private(set) var loading = false
    private(set) var diffs: [String: FileDiff] = [:]
    /// Increases with every list load; a diff loaded for an older list is reloaded.
    private(set) var listID = 0
    private(set) var folded: Set<String> = []
    /// Signature of each file when it was marked as viewed.
    private(set) var viewed: [String: String] = [:]
    var split = true {
        didSet { folding.hold() }
    }
    var finding = false
    var filter = "" {
        didSet { folding.hold() }
    }
    /// File at the top of the list when the tab was last left, so returning restores the scroll position.
    @ObservationIgnored var anchor: String?
    /// Set while the reader's own folds, filters, and layout changes reshape the list.
    @ObservationIgnored let folding = FoldingHold()
    @ObservationIgnored private var loadedIn: [String: Int] = [:]
    private var revisions: [String: Int] = [:]
    @ObservationIgnored private var recency: [String] = []
    @ObservationIgnored private var bytes = 0
    /// A model can be shared by more than one window. Protect only the
    /// diffs still in use, even when one large PDF fills half the budget.
    @ObservationIgnored private var viewers: [String: Int] = [:]
    @ObservationIgnored private var task: Task<Void, Never>?

    init(cwd: String) { self.cwd = cwd }

    var headLabel: String { head ?? refs?.headLabel ?? "HEAD" }
    var baseLabel: String { base ?? changes?.base ?? refs?.defaultBase(for: head) ?? "Choose base" }

    var headChoices: [String] {
        guard let refs else { return [] }
        var choices = Array(refs.local.prefix(200))
        if let current = refs.current, !choices.contains(current) { choices.insert(current, at: 0) }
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

    /// Changes whenever different content is stored for `path`, so views that cache it can rebuild.
    func version(of path: String) -> Int { revisions[path] ?? 0 }

    /// Reloads the file list. `reset` clears the current list first, for a different comparison.
    func reload(reset: Bool = false) {
        task?.cancel()
        if reset {
            changes = nil
            error = nil
            clearDiffs()
            // Diffs still loading for the previous comparison must not land in the next one.
            listID += 1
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
                listID += 1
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
        folding.hold()
        if folded.remove(path) == nil { folded.insert(path) }
    }

    func setAllFolded(_ value: Bool) {
        folding.hold()
        folded = value ? Set(changes?.files.map(\.path) ?? []) : []
    }

    /// Marking a file as viewed folds it; un-marking unfolds it.
    func toggleViewed(_ file: WorkspaceFile) {
        folding.hold()
        if isViewed(file) {
            viewed[file.path] = nil
            folded.remove(file.path)
        } else {
            viewed[file.path] = file.signature
            folded.insert(file.path)
        }
    }

    func beginViewing(_ path: String) {
        viewers[path, default: 0] += 1
    }

    func endViewing(_ path: String) {
        guard let count = viewers[path] else { return }
        if count > 1 { viewers[path] = count - 1 }
        else {
            viewers[path] = nil
            trimCache()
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
        guard !Task.isCancelled, list == listID else { return }
        store(result, for: file.path)
        loadedIn[file.path] = list
        trimCache()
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
        recency.removeAll { $0 == path }
        recency.append(path)
        // A refresh usually finds the same content; keeping the stored value avoids redrawing it.
        if diffs[path] == diff { return }
        if let old = diffs[path] { bytes -= old.size }
        diffs[path] = diff
        revisions[path, default: 0] += 1
        bytes += diff.size
    }

    private func trimCache() {
        let others = Self.recentModels.filter { $0 !== self }
        var total = others.reduce(bytes) { $0 + $1.bytes }
        guard total > Self.diffBudget else { return }
        for model in others + [self] {
            for path in model.recency where model.viewers[path] == nil {
                total -= model.diffs[path]?.size ?? 0
                model.evict(path)
                if total <= Self.diffBudget { return }
            }
        }
    }

    private func evict(_ path: String) {
        if let old = diffs.removeValue(forKey: path) { bytes -= old.size }
        loadedIn[path] = nil
        revisions[path] = nil
        recency.removeAll { $0 == path }
    }

    private func clearDiffs() {
        diffs = [:]
        loadedIn = [:]
        revisions = [:]
        recency = []
        bytes = 0
    }
}
