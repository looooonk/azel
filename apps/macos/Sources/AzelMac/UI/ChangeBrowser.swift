import SwiftUI

struct ChangeCount: View {
    let added: Int
    let removed: Int
    var body: some View {
        HStack(spacing: 3) {
            Text("+\(added)").foregroundStyle(.green)
            Text("−\(removed)").foregroundStyle(.red)
        }.font(DesktopFont.caption.monospacedDigit())
    }
}

struct ChangeBrowser: View {
    let cwd: String
    @State private var scope = ChangeScope.worktree
    @State private var changes: WorkspaceChanges?
    @State private var error: String?
    @State private var generation = 0
    @State private var expanded: String?
    @State private var patch = ""
    @State private var loading = false

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                ChoiceMenu(value: Binding(get: { scope.rawValue }, set: { if let next = ChangeScope(rawValue: $0) { scope = next } }),
                           choices: ChangeScope.allCases.map(\.rawValue))
                if let changes {
                    ChangeCount(added: changes.added, removed: changes.removed)
                    Text(changes.branch).lineLimit(1).foregroundStyle(.secondary)
                }
                Spacer()
                SymbolButton(title: "Refresh changes", symbol: "arrow.clockwise", side: 24) { generation += 1 }
            }.font(DesktopFont.caption).padding(8)
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if loading { ProgressView().controlSize(.small).padding() }
                    if let error { Text(error).foregroundStyle(.secondary).padding() }
                    if let changes {
                        if changes.files.isEmpty { Text("No changes").foregroundStyle(.secondary).padding() }
                        ForEach(changes.files) { file in
                            Button {
                                expanded = expanded == file.path ? nil : file.path
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: expanded == file.path ? "chevron.down" : "chevron.right")
                                        .font(.system(size: 9))
                                    Image(systemName: "doc.text")
                                    Text(file.path).lineLimit(1).truncationMode(.middle); Spacer()
                                    if file.untracked { Text("New").foregroundStyle(.green).font(DesktopFont.caption) }
                                    else { ChangeCount(added: file.added, removed: file.removed) }
                                }.padding(.vertical, 7).padding(.horizontal, 10)
                            }.buttonStyle(HoverButtonStyle())
                            if expanded == file.path {
                                if patch.isEmpty { ProgressView().controlSize(.small).padding(8) }
                                else { DiffLines(patch: patch) }
                            }
                            Divider()
                        }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .task(id: "\(cwd)|\(scope.rawValue)|\(generation)") {
            loading = true
            changes = nil
            error = nil
            expanded = nil
            do {
                let result = try await WorkspaceChanges.load(at: cwd, scope: scope)
                guard !Task.isCancelled else { return }
                changes = result
                expanded = result.files.first?.path
            } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
            if !Task.isCancelled { loading = false }
        }
        .task(id: "\(expanded ?? "")|\(generation)|\(scope.rawValue)|\(cwd)") {
            patch = ""
            guard let changes, let file = changes.files.first(where: { $0.path == expanded }) else { return }
            do {
                let value = try await changes.patch(file, cwd: cwd)
                if !Task.isCancelled { patch = value.isEmpty ? "Empty file" : value }
            } catch { if !Task.isCancelled { patch = error.localizedDescription } }
        }
    }
}

private struct DiffLines: View {
    let patch: String
    var body: some View {
        let lines = patch.components(separatedBy: "\n")
        LazyVStack(alignment: .leading, spacing: 0) {
            ForEach(lines.indices, id: \.self) { index in
                let line = lines[index]
                let addition = line.hasPrefix("+") && !line.hasPrefix("+++")
                let removal = line.hasPrefix("-") && !line.hasPrefix("---")
                HStack(alignment: .top, spacing: 7) {
                    Rectangle().fill(addition ? Color.green : removal ? .red : .clear).frame(width: 2)
                    Text(line.isEmpty ? " " : line).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                }
                .font(DesktopFont.font(size: 11))
                .foregroundStyle(line.hasPrefix("@@") ? Color.secondary : .primary)
                .background(addition ? Color.green.opacity(0.15) : removal ? Color.red.opacity(0.13) : .clear)
            }
        }
    }
}
