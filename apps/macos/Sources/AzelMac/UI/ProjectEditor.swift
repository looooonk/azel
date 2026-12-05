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
    @State private var color: String
    @State private var pickingGlyph = false
    @State private var saving = false
    @State private var visible = false
    @State private var saveError: String?
    @FocusState private var focusName: Bool

    init(project: DesktopProject?) {
        self.project = project
        _color = State(initialValue: project.map { $0.color.isEmpty ? "indigo" : $0.color } ?? "gray")
        _name = State(initialValue: project?.name ?? "")
        _roots = State(initialValue: project?.roots ?? [])
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            HStack {
                Text(project == nil ? "Create project" : "Edit project").font(DesktopFont.font(size: 18, weight: .semibold))
                Spacer()
                SymbolButton(title: "Close project editor", symbol: "xmark", side: 23) { navigation.sheet = nil }
            }
            HStack(spacing: 9) {
                Button { pickingGlyph.toggle() } label: {
                    ProjectIconMark(icon: glyph).foregroundStyle(ProjectPalette.color(color)).frame(width: 26, height: 26)
                }
                .buttonStyle(HoverButtonStyle(active: pickingGlyph))
                .accessibilityLabel("Choose project icon and color").azelHelp("Choose project icon and color")
                .azelPopup(isPresented: $pickingGlyph) { ProjectAppearancePicker(icon: $glyph, color: $color) }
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
                            Text(URL(fileURLWithPath: path).lastPathComponent).lineLimit(1).truncationMode(.middle).azelHelp(path)
                            Spacer()
                            SymbolButton(title: "Remove \(shortPath(path)) from project", symbol: "xmark", side: 22) {
                                roots.removeAll { $0 == path }
                            }
                        }.padding(8)
                        Divider()
                    }
                    if roots.isEmpty {
                        ProjectFolderSource { chooseFolder(starting: $0) }
                    } else {
                        SelectRow(title: "Add folder", symbol: "folder.badge.plus") { chooseFolder(starting: roots.first) }.padding(3)
                    }
                }
            }
            .frame(height: roots.isEmpty ? 96 : min(185, CGFloat(roots.count + 1) * 39))
            .background(PanelColor.panel, in: RoundedRectangle(cornerRadius: 10))
            .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(PanelColor.line) }
            if let saveError { Text(saveError).foregroundStyle(.red).font(DesktopFont.callout) }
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
                Button(action: save) {
                    Text(project == nil ? "Create project" : "Save").fontWeight(.medium).padding(.horizontal, 13).frame(height: 29)
                        .foregroundStyle(PanelColor.canvas).background(Color.primary, in: RoundedRectangle(cornerRadius: 8))
                }.buttonStyle(.plain).keyboardShortcut(.defaultAction)
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20).frame(width: 510)
        .disabled(saving)
        .onAppear {
            visible = true
            focusName = true
            if let project { glyph = prefs.projectIcon(project) }
        }
        .onDisappear { visible = false }
    }

    private func chooseFolder(starting path: String?) {
        navigation.filePicker = FileSelection(folder: path ?? FileManager.default.homeDirectoryForCurrentUser.path) { urls in
            guard let folder = urls.first, !roots.contains(folder.path) else { return }
            roots.append(folder.path)
            if name.isEmpty { name = folder.lastPathComponent }
        }
    }

    private func save() {
        let cleaned = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !saving, !cleaned.isEmpty else { return }
        saving = true
        let sheetID = navigation.sheet?.id
        Task {
            do {
                try await store.saveProject(project, name: cleaned, roots: roots, icon: glyph, color: color)
                if let project { prefs.clearLegacyGlyph(project.id) }
                if visible && navigation.sheet?.id == sheetID { navigation.sheet = nil }
            } catch {
                saveError = error.localizedDescription
            }
            saving = false
        }
    }
}

private struct ProjectFolderSource: View {
    let choose: (String?) -> Void
    @State private var volume: URL?
    @State private var volumes: [URL] = []

    var body: some View {
        VStack(spacing: 7) {
            PopupButton(title: "Choose source computer", width: 215) {
                HStack(spacing: 5) {
                    Text("Add a folder on \(volume?.lastPathComponent ?? "this computer")")
                    Image(systemName: "chevron.down").font(.system(size: 8))
                }.padding(5)
            } rows: { dismiss in
                SelectRow(title: "This computer", symbol: "laptopcomputer", selected: volume == nil) { volume = nil; dismiss() }
                ForEach(volumes, id: \.self) { url in
                    SelectRow(title: url.lastPathComponent, symbol: "network", selected: volume == url) { volume = url; dismiss() }
                }
                SelectRow(title: "Browse network", symbol: "network") { dismiss(); choose(FileManager.default.fileExists(atPath: "/Network") ? "/Network" : "/Volumes") }
            }
            Button { choose(volume?.path) } label: {
                Label("Add", systemImage: "folder.badge.plus").padding(.horizontal, 7).frame(height: 24)
            }.buttonStyle(HoverButtonStyle(active: true))
        }.frame(maxWidth: .infinity, minHeight: 94)
            .onAppear {
                volumes = (FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: [.volumeIsLocalKey], options: [.skipHiddenVolumes]) ?? [])
                    .filter { (try? $0.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal) == false }
            }
    }
}
