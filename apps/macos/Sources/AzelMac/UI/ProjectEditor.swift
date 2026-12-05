import AppKit
import SwiftUI

struct ProjectEditor: View {
    @EnvironmentObject private var store: DesktopStore
    @EnvironmentObject private var prefs: DesktopPreferences
    @EnvironmentObject private var navigation: DesktopNavigation
    let project: DesktopProject?
    @State private var name: String
    @State private var roots: [String]
    @State private var remove = false
    @State private var glyph = "folder"
    @State private var pickingGlyph = false
    @FocusState private var focusName: Bool

    init(project: DesktopProject?) {
        self.project = project
        _name = State(initialValue: project?.name ?? "")
        _roots = State(initialValue: project?.roots ?? [])
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            HStack {
                Text(project == nil ? "New project" : "Edit project").font(DesktopFont.font(size: 20, weight: .semibold))
                Spacer()
                SymbolButton(title: "Close project editor", symbol: "xmark", side: 23) { navigation.sheet = nil }
            }
            HStack(spacing: 9) {
                if let project {
                    SymbolButton(title: "Choose project icon", symbol: glyph, side: 23) { pickingGlyph = true }
                        .foregroundStyle(PanelColor.tint(project.color))
                        .azelPopup(isPresented: $pickingGlyph) {
                            LazyVGrid(columns: Array(repeating: GridItem(.fixed(30)), count: 4), spacing: 5) {
                                ForEach(["folder", "curlybraces", "flask", "globe", "graduationcap", "terminal", "book", "leaf",
                                         "lightbulb", "point.3.connected.trianglepath.dotted", "pencil.and.ruler", "star"], id: \.self) { item in
                                    SymbolButton(title: item, symbol: item, active: glyph == item, side: 28) {
                                        glyph = item
                                        pickingGlyph = false
                                    }
                                }
                            }.padding(8)
                        }
                } else { Image(systemName: "folder").foregroundStyle(.purple) }
                Divider().frame(height: 21)
                TextField("Project name", text: $name).textFieldStyle(.plain).focused($focusName)
                    .onSubmit(save)
            }
            .padding(10).background(PanelColor.panel, in: RoundedRectangle(cornerRadius: 10))
            .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(focusName ? Color.accentColor : PanelColor.line) }
            Text("Source folders").font(DesktopFont.font(size: 13, weight: .medium))
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(roots, id: \.self) { path in
                        HStack {
                            Image(systemName: "folder").foregroundStyle(.secondary)
                            Text(shortPath(path)).lineLimit(1).truncationMode(.middle).azelHelp(path)
                            Spacer()
                            SymbolButton(title: "Remove \(shortPath(path)) from project", symbol: "xmark", side: 22) {
                                roots.removeAll { $0 == path }
                            }
                        }.padding(8)
                        Divider()
                    }
                    SelectRow(title: "Add folder", symbol: "folder.badge.plus") {
                        navigation.filePicker = FileSelection(folder: roots.first ?? FileManager.default.homeDirectoryForCurrentUser.path) { urls in
                            guard let folder = urls.first, !roots.contains(folder.path) else { return }
                            roots.append(folder.path)
                            if name.isEmpty { name = folder.lastPathComponent }
                        }
                    }.padding(3)
                }
            }
            .frame(height: min(185, CGFloat(roots.count + 1) * 39))
            .background(PanelColor.panel, in: RoundedRectangle(cornerRadius: 10))
            .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(PanelColor.line) }
            HStack {
                if project != nil {
                    Button("Remove local project", role: .destructive) { remove = true }
                        .azelPopup(isPresented: $remove, edge: .above) {
                            VStack(alignment: .leading, spacing: 6) {
                                Text("Remove this project?").font(DesktopFont.headline)
                                Text("Chats and source folders stay on this Mac.").foregroundStyle(.secondary)
                                HStack {
                                    Spacer()
                                    Button("Cancel") { remove = false }
                                    Button("Remove project") {
                                        if let project { store.removeProject(project); navigation.sheet = nil }
                                    }.foregroundStyle(.red)
                                }.padding(.top, 4)
                            }.padding(12).frame(width: 270)
                        }
                }
                Spacer()
                Button("Cancel") { navigation.sheet = nil }.keyboardShortcut(.cancelAction)
                Button("Save", action: save).keyboardShortcut(.defaultAction)
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20).frame(width: 480)
        .onAppear { focusName = true; if let project { glyph = prefs.glyph(project.id) } }
    }

    private func save() {
        let cleaned = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return }
        if let project {
            if glyph != prefs.glyph(project.id) { prefs.setGlyph(glyph, for: project.id) }
            if cleaned != project.name { store.renameProject(project, to: cleaned) }
            if roots != project.roots { store.updateProjectRoots(project, roots: roots) }
        } else { store.createProject(name: cleaned, roots: roots) }
        navigation.sheet = nil
    }
}
