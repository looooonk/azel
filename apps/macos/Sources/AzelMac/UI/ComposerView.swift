import AppKit
import SwiftUI

struct ComposerView: View {
    @EnvironmentObject private var store: DesktopStore
    @EnvironmentObject private var prefs: DesktopPreferences
    @EnvironmentObject private var navigation: DesktopNavigation
    @State private var open: Popover?
    @State private var editorHeight: CGFloat = 38

    private enum Popover { case location, project, harness, add, permission, model }
    private func showing(_ popover: Popover) -> Binding<Bool> {
        Binding(get: { open == popover }, set: { if !$0 && open == popover { open = nil } })
    }
    private var isExisting: Bool { store.selected != nil || store.busy || store.loading }
    private var model: ModelChoice? { store.models.first { $0.id == store.model } }
    private var canSend: Bool {
        !store.loading && !store.busy && !store.model.isEmpty && !store.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(spacing: -8) {
            HStack(spacing: 4) {
                stripButton("This computer", symbol: "laptopcomputer", popover: .location)
                    .azelPopup(isPresented: showing(.location), edge: .above) { location }
                stripButton(store.currentProject?.name ?? "Choose project", symbol: "folder", popover: .project)
                    .foregroundStyle(store.currentProject == nil ? .secondary : .primary)
                    .azelPopup(isPresented: showing(.project), edge: .above) { ProjectPicker(close: { open = nil }) }
                    .disabled(isExisting)
                Spacer(minLength: 4)
                Button { open = .harness } label: {
                    HStack(spacing: 5) {
                        BrandMark.harness(store.harness)
                        Text(store.harness.title)
                    }.font(.system(size: 12)).padding(.horizontal, 6).frame(height: 25)
                }.buttonStyle(HoverButtonStyle(active: open == .harness))
                    .azelPopup(isPresented: showing(.harness), edge: .above, trailing: true) {
                        VStack(alignment: .leading, spacing: 1) {
                            Text("Harness").font(.caption).foregroundStyle(.secondary).padding(7)
                            ForEach(Harness.allCases) { harness in
                                Button {
                                    store.setHarness(harness); open = nil
                                } label: {
                                    HStack(spacing: 8) {
                                        BrandMark.harness(harness)
                                        Text(harness.title); Spacer()
                                        if harness == store.harness { Image(systemName: "checkmark").font(.caption) }
                                    }.padding(7)
                                }.buttonStyle(HoverButtonStyle())
                            }
                        }.padding(5).frame(width: 190)
                    }
                    .disabled(isExisting)
            }
            .padding(.horizontal, 9).padding(.top, 5).padding(.bottom, 11)
            .background(PanelColor.strip, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .padding(.horizontal, 12)

            VStack(alignment: .leading, spacing: 7) {
                ZStack(alignment: .topLeading) {
                    if store.draft.isEmpty {
                        Text("Do anything").foregroundStyle(.tertiary)
                            .font(.system(size: 14)).allowsHitTesting(false).accessibilityHidden(true)
                    }
                    MessageEditor(text: $store.draft, height: $editorHeight, focusRequest: navigation.composerFocus,
                                  sendKey: prefs.sendKey) { if canSend { store.send() } }
                        .frame(height: editorHeight)
                }.padding(.horizontal, 5).padding(.top, 4)
                HStack(spacing: 2) {
                    SymbolButton(title: "Add to message", symbol: "plus", active: open == .add, side: 26) { open = .add }
                        .azelPopup(isPresented: showing(.add), edge: .above) { addMenu }
                    Button { open = .permission } label: {
                        Text(store.permission).font(.system(size: 12)).lineLimit(1).padding(.horizontal, 5).frame(height: 25)
                    }.buttonStyle(HoverButtonStyle(active: open == .permission))
                        .foregroundStyle(store.permission == "Accept edits" ? prefs.accent : .secondary)
                        .accessibilityLabel("Permissions, \(store.permission)")
                        .disabled(store.busy || store.loading)
                        .azelPopup(isPresented: showing(.permission), edge: .above) { permissionMenu }
                    Spacer(minLength: 2)
                    Button { open = .model } label: {
                        HStack(spacing: 3) {
                            if store.fastMode { BrandMark.image(BrandMark.filledBolt, size: 12) }
                            Text(model?.name ?? "Model").lineLimit(1)
                            if !store.effort.isEmpty { Text(effortName(store.effort)).lineLimit(1).foregroundStyle(.secondary) }
                            Image(systemName: "chevron.down").font(.system(size: 8, weight: .medium)).foregroundStyle(.secondary)
                        }.font(.system(size: 12)).padding(.horizontal, 6).frame(height: 25)
                    }.buttonStyle(HoverButtonStyle(active: open == .model))
                        .accessibilityLabel("Model and effort, \(model?.name ?? "Loading models"), \(effortName(store.effort))")
                        .disabled(store.models.isEmpty || store.busy || store.loading)
                        .azelPopup(isPresented: showing(.model), edge: .above, trailing: true) { ModelPopover() }
                    Button {
                        if store.busy { store.stop() } else if canSend { store.send() }
                    } label: {
                        Image(systemName: store.busy ? "stop.fill" : "arrow.up")
                            .font(.system(size: store.busy ? 11 : 14, weight: .semibold))
                            .frame(width: 28, height: 28)
                            .foregroundStyle(PanelColor.canvas)
                            .background(Color.primary.opacity(canSend || store.busy ? 1 : 0.38), in: Circle())
                    }.buttonStyle(.plain).disabled(!store.busy && !canSend)
                        .padding(.leading, 5)
                        .accessibilityLabel(store.busy ? "Stop response" : "Send message")
                        .azelHelp(store.busy ? "Stop response" : "Send message (\(prefs.sendKey))")
                }
            }
            .padding(8).padding(.top, 4)
            .background(PanelColor.raised, in: RoundedRectangle(cornerRadius: 19, style: .continuous))
            .overlay { RoundedRectangle(cornerRadius: 19, style: .continuous).strokeBorder(PanelColor.line.opacity(0.85)) }
            .shadow(color: .black.opacity(0.055), radius: 7, y: 2)
        }
    }

    private func stripButton(_ text: String, symbol: String, popover: Popover) -> some View {
        Button { open = popover } label: {
            HStack(spacing: 5) {
                Image(systemName: symbol); Text(text).lineLimit(1)
            }.font(.system(size: 12)).padding(.horizontal, 6).frame(height: 25)
        }.buttonStyle(HoverButtonStyle(active: open == popover))
    }

    private var location: some View {
        VStack(alignment: .leading, spacing: 7) {
            Label("Working folder", systemImage: "laptopcomputer").fontWeight(.medium)
            Text(shortPath(store.cwd)).textSelection(.enabled).foregroundStyle(.secondary).lineLimit(3)
            Divider()
            if !isExisting {
                SelectRow(title: "Choose folder…", symbol: "folder") {
                    open = nil
                    navigation.filePicker = FileSelection(folder: store.cwd) { if let url = $0.first { store.cwd = url.path } }
                }
            }
            SelectRow(title: "Reveal in Finder", symbol: "arrow.up.forward.app") {
                open = nil
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: store.cwd)])
            }
        }.padding(10).frame(width: 280)
    }

    private var addMenu: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("Add").font(.caption).foregroundStyle(.secondary).padding(7)
            SelectRow(title: "Files and folders", symbol: "paperclip", subtitle: "Insert local paths into your message") {
                open = nil
                navigation.filePicker = FileSelection(folder: store.cwd, multiple: true) { urls in
                    let paths = urls.map(\.path).joined(separator: "\n")
                    store.draft += (store.draft.isEmpty ? "" : "\n") + paths
                    navigation.composerFocus += 1
                }
            }
            SelectRow(title: "Work in a project", symbol: "folder") {
                open = nil
                DispatchQueue.main.async { open = .project }
            }.disabled(isExisting)
        }.padding(5).frame(width: 300)
    }

    private var permissionMenu: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text("How should \(store.harness.title) actions be approved?").font(.caption)
                .foregroundStyle(.secondary).padding(8)
            ForEach(store.permissions, id: \.self) { permission in
                SelectRow(title: permission, symbol: permission == "Read only" ? "eye" : "hand.raised",
                          subtitle: permissionDetail(permission), selected: store.permission == permission) {
                    store.permission = permission; open = nil
                }
            }
        }.padding(5).frame(width: 330)
    }
    private func permissionDetail(_ value: String) -> String? {
        switch value {
        case "Ask for approval": "Ask when the harness needs permission."
        case "Read only": "Allow inspection without file changes."
        case "Approve for me": "Let the harness review requests and approve or deny them."
        case "Full Access": "Allow commands and file changes without approval prompts."
        case "Plan mode": "Explore and plan before making edits."
        case "Accept edits": "Allow Claude Code to apply file edits."
        default: nil
        }
    }
}

private struct ProjectPicker: View {
    @EnvironmentObject private var store: DesktopStore
    @EnvironmentObject private var navigation: DesktopNavigation
    @EnvironmentObject private var prefs: DesktopPreferences
    @State private var query = ""
    let close: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack { Image(systemName: "magnifyingglass"); TextField("Search projects", text: $query).textFieldStyle(.plain) }
                .padding(8)
            Divider()
            ScrollView {
                VStack(spacing: 1) {
                    if store.currentProject != nil {
                        SelectRow(title: "No project", symbol: "laptopcomputer") { choose(nil) }
                    }
                    ForEach(store.projects.filter { query.isEmpty || $0.name.localizedCaseInsensitiveContains(query) }) { project in
                        Button { choose(project) } label: {
                            HStack {
                                ProjectGlyph(project: project); Text(project.name)
                                if let root = project.roots.first {
                                    Text(URL(fileURLWithPath: root).lastPathComponent).foregroundStyle(.secondary)
                                }
                                Spacer()
                                if store.currentProject?.id == project.id { Image(systemName: "checkmark") }
                            }.lineLimit(1).padding(7)
                        }.buttonStyle(HoverButtonStyle())
                    }
                }
            }.frame(height: min(190, CGFloat(max(1, store.projects.count + 1)) * 31))
            Divider()
            SelectRow(title: "New project", symbol: "plus") { close(); navigation.sheet = .createProject }
        }.padding(5).frame(width: 295)
    }
    private func choose(_ project: DesktopProject?) {
        let draft = store.draft
        navigation.newChat(project, store: store, prefs: prefs)
        store.draft = draft
        close()
    }
}
