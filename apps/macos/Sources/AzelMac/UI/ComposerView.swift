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
        !store.loading && !store.busy && !store.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(spacing: -8) {
            HStack(spacing: 4) {
                stripButton("This computer", symbol: "laptopcomputer", popover: .location)
                    .popover(isPresented: showing(.location)) { location }
                stripButton(store.currentProject?.name ?? "Choose project", symbol: "folder", popover: .project)
                    .foregroundStyle(store.currentProject == nil ? .secondary : .primary)
                    .popover(isPresented: showing(.project)) { ProjectPicker(close: { open = nil }) }
                    .disabled(isExisting)
                Spacer(minLength: 4)
                stripButton(store.harness.title, symbol: "terminal", popover: .harness)
                    .popover(isPresented: showing(.harness)) {
                        VStack(alignment: .leading, spacing: 1) {
                            Text("Harness").font(.caption).foregroundStyle(.secondary).padding(7)
                            ForEach(Harness.allCases) { harness in
                                SelectRow(title: harness.title, selected: harness == store.harness) {
                                    store.setHarness(harness); open = nil
                                }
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
                        .popover(isPresented: showing(.add)) { addMenu }
                    Button { open = .permission } label: {
                        Text(store.permission).font(.system(size: 12)).lineLimit(1).padding(.horizontal, 5).frame(height: 25)
                    }.buttonStyle(HoverButtonStyle(active: open == .permission))
                        .foregroundStyle(store.permission == "Accept edits" ? prefs.accent : .secondary)
                        .accessibilityLabel("Permissions, \(store.permission)")
                        .disabled(store.busy || store.loading)
                        .popover(isPresented: showing(.permission)) { permissionMenu }
                    Spacer(minLength: 2)
                    Button { open = .model } label: {
                        HStack(spacing: 3) {
                            Text(model?.name ?? "Model").lineLimit(1)
                            if !store.effort.isEmpty { Text(effortName(store.effort)).lineLimit(1).foregroundStyle(.secondary) }
                            Image(systemName: "chevron.down").font(.system(size: 8, weight: .medium)).foregroundStyle(.secondary)
                        }.font(.system(size: 12)).padding(.horizontal, 6).frame(height: 25)
                    }.buttonStyle(HoverButtonStyle(active: open == .model))
                        .accessibilityLabel("Model and effort, \(model?.name ?? "Loading models"), \(effortName(store.effort))")
                        .disabled(store.models.isEmpty || store.busy || store.loading)
                        .popover(isPresented: showing(.model)) { ModelPopover(close: { open = nil }) }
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
                        .help(store.busy ? "Stop response" : "Send message (\(prefs.sendKey))")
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
                    if let url = chooseDirectory(initial: store.cwd) { store.cwd = url.path }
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
                let panel = NSOpenPanel()
                panel.allowsMultipleSelection = true
                panel.canChooseDirectories = true
                panel.canChooseFiles = true
                panel.directoryURL = URL(fileURLWithPath: store.cwd)
                panel.prompt = "Insert paths"
                if panel.runModal() == .OK {
                    let paths = panel.urls.map(\.path).joined(separator: "\n")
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

func effortName(_ value: String) -> String {
    switch value.lowercased() {
    case "xhigh": "Extra High"
    default: value.capitalized
    }
}

private struct ModelPopover: View {
    @EnvironmentObject private var store: DesktopStore
    @EnvironmentObject private var prefs: DesktopPreferences
    @State private var list = false
    let close: () -> Void
    private var selected: ModelChoice? { store.models.first { $0.id == store.model } }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            if list || selected == nil {
                Text("Select model").font(.caption).foregroundStyle(.secondary).padding(7)
                ScrollView {
                    VStack(spacing: 1) {
                        ForEach(store.models) { model in
                            SelectRow(title: model.name, selected: model.id == store.model) {
                                store.chooseModel(model.id); list = false
                            }
                        }
                    }
                }.frame(height: min(315, CGFloat(store.models.count) * 32))
            } else if let selected {
                HStack {
                    Image(systemName: "bolt").foregroundStyle(.secondary)
                    Spacer()
                    VStack(spacing: 1) {
                        Text(store.effort.isEmpty ? "Model" : effortName(store.effort))
                            .font(.system(size: 14, weight: .semibold)).foregroundStyle(prefs.accent)
                        Button { list = true } label: {
                            HStack(spacing: 3) { Text(selected.name); Image(systemName: "chevron.right").font(.caption2) }
                                .padding(3)
                        }.buttonStyle(HoverButtonStyle()).foregroundStyle(.secondary)
                            .accessibilityLabel("Choose model, \(selected.name)")
                    }
                    Spacer()
                    if selected.efforts.contains(selected.defaultEffort) {
                        SymbolButton(title: "Reset to \(effortName(selected.defaultEffort)) effort", symbol: "arrow.counterclockwise", side: 22) {
                            store.effort = selected.defaultEffort
                        }
                    }
                }.padding(.horizontal, 6)
                if !selected.efforts.isEmpty {
                    EffortSlider(values: selected.efforts, selection: $store.effort)
                        .padding(.top, 5)
                }
            }
        }.padding(8).frame(width: list ? 248 : 232)
    }
}

private struct EffortSlider: View {
    let values: [String]
    @Binding var selection: String
    @EnvironmentObject private var prefs: DesktopPreferences
    private var index: Int { values.firstIndex(of: selection) ?? 0 }
    private func step(_ offset: Int) { selection = values[min(values.count - 1, max(0, index + offset))] }

    var body: some View {
        GeometryReader { frame in
            let inset: CGFloat = 13
            let track = max(1, frame.size.width - 2 * inset)
            let denominator = CGFloat(max(1, values.count - 1))
            let x = inset + CGFloat(index) * track / denominator
            ZStack(alignment: .leading) {
                Capsule().fill(PanelColor.hover)
                Capsule().fill(prefs.accent).frame(width: min(frame.size.width, x + inset))
                ForEach(values.indices, id: \.self) { i in
                    Circle().fill(Color.primary.opacity(0.27)).frame(width: 3, height: 3)
                        .position(x: inset + CGFloat(i) * track / denominator, y: 13)
                }
                Circle().fill(.white).frame(width: 24, height: 24)
                    .shadow(color: .black.opacity(0.26), radius: 1.5, y: 1).position(x: x, y: 13)
            }.contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0).onChanged { event in
                    let step = Int(((event.location.x - inset) * denominator / track).rounded())
                    selection = values[min(values.count - 1, max(0, step))]
                })
        }
        .frame(height: 26).focusable()
        .onKeyPress(.leftArrow) { step(-1); return .handled }
        .onKeyPress(.rightArrow) { step(1); return .handled }
        .accessibilityElement(children: .ignore).accessibilityLabel("Reasoning effort")
        .accessibilityValue(effortName(selection))
        .accessibilityAdjustableAction { direction in step(direction == .increment ? 1 : -1) }
    }
}
