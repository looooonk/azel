import SwiftUI

struct RepositorySummary: View {
    @Environment(DesktopStore.self) private var store
    @Bindable var navigation: InspectorNavigation
    @State private var repositories: [DesktopRepository] = []
    @State private var loading = true
    @State private var operation: RepositoryOperation?
    @State private var actionsFor: DesktopRepository.ID?

    private struct Request: Equatable {
        let paths: [String]
        let busy: Bool
        let version: Int
    }

    var body: some View {
        Group {
            if repositories.isEmpty && loading {
                Skeleton {
                    HStack(spacing: 12) {
                        SkeletonBar(width: 14, height: 14, radius: 4)
                        SkeletonBar(fraction: 0.55, height: 8)
                    }.padding(6)
                }.accessibilityElement(children: .ignore).accessibilityLabel("Reading repository")
            } else if repositories.isEmpty {
                Text("No repository")
                    .foregroundStyle(.tertiary).padding(6).frame(maxWidth: .infinity, alignment: .leading)
            } else if repositories.count > 5 {
                ScrollView { rows }.scrollIndicators(.hidden).frame(height: 142)
            } else { rows }
        }
        .task(id: Request(paths: [store.cwd] + (store.currentProject?.roots ?? []), busy: store.busy, version: navigation.pages.gitRevision)) {
            let paths = [store.cwd] + (store.currentProject?.roots ?? [])
            loading = true
            let result = await DesktopRepository.discover(paths)
            if !Task.isCancelled { repositories = result; loading = false }
        }
        .sheet(item: $operation, onDismiss: { navigation.pages.gitRevision += 1 }) { operation in
            RepositoryActionDialog(operation: operation)
        }
    }

    private var rows: some View {
        VStack(spacing: 1) {
            ForEach(repositories) { repo in
                Button {
                    navigation.pages.repository = repo.root
                    navigation.open(.changes)
                } label: {
                    HStack(spacing: 12) {
                        InspectorMark.branch
                        Text("\(repo.name) · \(repo.branch)").lineLimit(1).truncationMode(.middle)
                        Spacer(minLength: 0)
                        if repo.added + repo.removed > 0 { ChangeCount(added: repo.added, removed: repo.removed) }
                    }.padding(6)
                }.buttonStyle(HoverButtonStyle()).linkPointer()
                    .azelHoverPanel(edge: .beside, interactive: true, popup: actionsFor != nil || operation != nil) {
                        actions(repo).panelSurface()
                    }
                    .onSecondaryClick { actionsFor = repo.id }
                    .accessibilityAction(named: "Repository actions") { actionsFor = repo.id }
                    .azelPopup(isPresented: Binding(
                        get: { actionsFor == repo.id },
                        set: { if !$0 && actionsFor == repo.id { actionsFor = nil } }
                    ), edge: .beside) { actions(repo) }
            }
        }
    }

    private func disabled(_ action: RepositoryAction, repo: DesktopRepository) -> Bool {
        if store.busy && action != .push { return true }
        switch action {
        case .commit: return repo.changedFiles == 0
        case .push: return !repo.canPush
        case .switchBranch: return !repo.branches.contains { $0 != repo.branch }
        }
    }

    private func actions(_ repo: DesktopRepository) -> some View {
        VStack(spacing: 1) {
            ForEach(RepositoryAction.allCases, id: \.self) { action in
                SelectRow(title: action.rawValue, symbol: action.symbol) {
                    actionsFor = nil
                    operation = .init(repo: repo, action: action)
                }.disabled(disabled(action, repo: repo))
            }
        }.padding(5).frame(width: 155)
    }
}

private enum RepositoryAction: String, CaseIterable {
    case commit = "Commit", push = "Push", switchBranch = "Switch branch"
    var symbol: String {
        switch self {
        case .commit: "point.topleft.down.to.point.bottomright.curvepath"
        case .push: "arrow.up"
        case .switchBranch: "arrow.triangle.branch"
        }
    }
}

private struct RepositoryOperation: Identifiable {
    let id = UUID()
    let repo: DesktopRepository
    let action: RepositoryAction
}

private struct RepositoryActionDialog: View {
    @Environment(\.dismiss) private var dismiss
    let operation: RepositoryOperation
    @State private var message = ""
    @State private var branch = ""
    @State private var includeAll = false
    @State private var running = false
    @State private var error: String?

    private var repo: DesktopRepository { operation.repo }
    private var enabled: Bool {
        switch operation.action {
        case .commit: return (includeAll || repo.hasStaged) && !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .push: return repo.canPush
        case .switchBranch: return !branch.isEmpty && branch != repo.branch
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            Text(operation.action.rawValue).font(DesktopFont.headline)
            Text(repo.name + " · " + repo.branch).foregroundStyle(.secondary)
            switch operation.action {
            case .commit:
                TextField("Commit message", text: $message, axis: .vertical).lineLimit(2...5).azelInput()
                Toggle("Include unstaged and untracked changes", isOn: $includeAll)
                    .toggleStyle(AzelSwitchStyle(showsLabel: true))
                if !repo.hasStaged && !includeAll { Text("No changes staged.").foregroundStyle(.secondary) }
            case .push:
                Text("Push \(repo.ahead) \(repo.ahead == 1 ? "commit" : "commits") to \(repo.remote ?? "")/\(repo.remoteBranch?.dropFirst("refs/heads/".count) ?? "")?")
            case .switchBranch:
                RepositoryBranchSelector(branch: $branch, choices: repo.branches)
            }
            if let error { ScrollView { Text(error).textSelection(.enabled) }.frame(maxHeight: 80) }
            HStack {
                if running { LoadingOrbit() }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(operation.action.rawValue) { perform() }.keyboardShortcut(.defaultAction).disabled(!enabled)
            }
        }.font(DesktopFont.callout).padding(20).frame(width: 380)
            .background(PanelColor.panel)
            .buttonStyle(ActionButtonStyle())
            .disabled(running).interactiveDismissDisabled(running)
            .onAppear { branch = repo.branch }
    }

    private func perform() {
        guard !running && enabled else { return }
        running = true
        Task {
            defer { running = false }
            do {
                switch operation.action {
                case .commit: try await repo.commit(message: message, includeAll: includeAll)
                case .push: try await repo.push()
                case .switchBranch: try await repo.switchTo(branch)
                }
                dismiss()
            } catch { self.error = error.localizedDescription }
        }
    }
}

/// The branch list sits inside the confirmation sheet, so even long lists fit in the window.
private struct RepositoryBranchSelector: View {
    @Binding var branch: String
    let choices: [String]
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("Branch").font(DesktopFont.caption).foregroundStyle(.secondary)
            ScrollViewReader { scroll in
                ScrollView {
                    LazyVStack(spacing: 1) {
                        ForEach(choices, id: \.self) { name in
                            SelectRow(title: name, selected: name == branch) {
                                branch = name
                                focused = true
                            }
                            .accessibilityAddTraits(name == branch ? .isSelected : [])
                            .id(name)
                        }
                    }.padding(4)
                }
                .focusable().focused($focused)
                .onAppear { focused = true }
                .onChange(of: branch, initial: true) { _, name in scroll.scrollTo(name) }
                .onKeyPress(keys: [.upArrow, .downArrow]) { event in
                    guard !choices.isEmpty else { return .ignored }
                    let index = choices.firstIndex(of: branch) ?? -1
                    let next = index + (event.key == .downArrow ? 1 : -1)
                    branch = choices[min(choices.count - 1, max(0, next))]
                    return .handled
                }
            }
            .frame(height: min(180, CGFloat(choices.count) * 29 + 8))
            .background(PanelColor.strip, in: RoundedRectangle(cornerRadius: 8))
        }
    }
}
