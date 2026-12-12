import Foundation
import SwiftUI

struct FileSelection: Identifiable {
    let id = UUID()
    let folder: String
    var multiple = false
    let choose: ([URL]) -> Void
}

struct FileBrowser: View {
    let request: FileSelection
    let finish: ([URL]?) -> Void
    @State private var directory: URL
    @State private var path: String
    @State private var entries: [DirectoryEntry] = []
    @State private var listing = true
    @State private var checkedInitial = false
    @State private var navigation: Task<Void, Never>?
    @State private var selection: Set<URL> = []
    @State private var hidden = false
    @State private var creating = false
    @State private var folderName = ""
    @State private var error: String?

    init(request: FileSelection, finish: @escaping ([URL]?) -> Void) {
        self.request = request
        self.finish = finish
        let dir = URL(fileURLWithPath: request.folder, isDirectory: true).standardizedFileURL
        _directory = State(initialValue: dir)
        _path = State(initialValue: dir.path)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(request.multiple ? "Add files and folders" : "Choose folder").font(DesktopFont.headline)
                Spacer()
                SymbolButton(title: "Close", symbol: "xmark", side: 24) { finish(nil) }
            }
            HStack(spacing: 5) {
                SymbolButton(title: "Parent folder", symbol: "arrow.up", side: 24) { enter(directory.deletingLastPathComponent()) }
                    .disabled(directory.path == "/")
                SymbolButton(title: "Home folder", symbol: "house", side: 24) { enter(FileManager.default.homeDirectoryForCurrentUser) }
                TextField("Path", text: $path).textFieldStyle(.plain).onSubmit(openPath)
                SymbolButton(title: "Go to path", symbol: "arrow.right", side: 24, action: openPath)
                SymbolButton(title: "Show hidden files", symbol: "eye", active: hidden, side: 24) { hidden.toggle() }
            }.padding(5).background(PanelColor.strip, in: RoundedRectangle(cornerRadius: 8))
            ScrollView {
                LazyVStack(spacing: 1) {
                    ForEach(entries) { entry in
                        HStack(spacing: 4) {
                            Button {
                                if !request.multiple { selection = [entry.url] }
                                else if !selection.insert(entry.url).inserted { selection.remove(entry.url) }
                            } label: {
                                HStack {
                                    Image(systemName: entry.directory ? "folder" : "doc").frame(width: 18)
                                    Text(entry.name).lineLimit(1)
                                    Spacer()
                                    if selection.contains(entry.url) { Image(systemName: "checkmark") }
                                }.padding(6).contentShape(Rectangle())
                            }.buttonStyle(HoverButtonStyle(active: selection.contains(entry.url)))
                                .simultaneousGesture(TapGesture(count: 2).onEnded {
                                    if entry.directory { enter(entry.url) }
                                    else if request.multiple { finish([entry.url]) }
                                })
                            if entry.directory {
                                SymbolButton(title: "Open \(entry.name)", symbol: "chevron.right", side: 24) { enter(entry.url) }
                            }
                        }
                    }
                    if listing {
                        Text("Loading…").foregroundStyle(.secondary).padding()
                    } else if entries.isEmpty && error == nil {
                        Text("Empty folder").foregroundStyle(.secondary).padding()
                    }
                }
            }
            .id(directory)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            if let error { Text(error).foregroundStyle(.secondary).font(DesktopFont.caption) }
            if creating {
                HStack {
                    TextField("Folder name", text: $folderName).textFieldStyle(.plain).onSubmit(createFolder)
                    Button("Create", action: createFolder)
                    Button("Cancel") { creating = false }
                }.padding(6)
            }
            HStack {
                Button("New folder") { creating.toggle(); folderName = "" }
                Spacer()
                Button("Cancel") { finish(nil) }.keyboardShortcut(.cancelAction)
                Button(request.multiple ? "Insert paths" : "Choose folder", action: choose)
                    .disabled((request.multiple && selection.isEmpty) || listing)
            }
        }
        .padding(16).frame(width: 520, height: 410)
        .disabled(navigation != nil)
        .onDisappear { navigation?.cancel() }
        .onChange(of: path) {
            if path != directory.path, !request.multiple { selection = [] }
        }
        .task(id: "\(directory.path)|\(hidden)") {
            let folder = directory
            if !checkedInitial {
                let valid = await Task.detached(priority: .userInitiated) {
                    var isFolder: ObjCBool = false
                    return FileManager.default.fileExists(atPath: folder.path, isDirectory: &isFolder) && isFolder.boolValue
                }.value
                guard !Task.isCancelled else { return }
                checkedInitial = true
                if !valid, folder != FileManager.default.homeDirectoryForCurrentUser {
                    enter(FileManager.default.homeDirectoryForCurrentUser)
                    return
                }
            }
            listing = true
            do {
                let result = try await DirectoryEntry.list(folder, includeFiles: request.multiple, includeHidden: hidden)
                guard !Task.isCancelled else { return }
                entries = result
                if !request.multiple, let selected = selection.first, !result.contains(where: { $0.url == selected }) {
                    selection = []
                }
                error = nil
            } catch {
                guard !Task.isCancelled else { return }
                entries = []
                self.error = error.localizedDescription
            }
            listing = false
        }
    }

    private func enter(_ url: URL) {
        let next = url.standardizedFileURL
        if directory != next {
            entries = []
            listing = true
            directory = next
        }
        path = directory.path
        error = nil
        creating = false
        if !request.multiple { selection = [] }
    }

    private func choose() {
        if request.multiple {
            finish(selection.sorted { $0.path < $1.path })
        } else {
            // Validate again in case a selected folder disappeared while the
            // picker was open. A typed path need not have been submitted yet.
            resolve(selection.first?.path ?? path, chooseFolder: true)
        }
    }

    private func openPath() {
        resolve(path, chooseFolder: false)
    }

    private func resolve(_ input: String, chooseFolder: Bool) {
        let base = directory
        guard !input.isEmpty else { error = "Enter a path."; return }
        navigate {
            let expanded = (input as NSString).expandingTildeInPath
            let url = URL(fileURLWithPath: expanded, relativeTo: base).standardizedFileURL
            var folder: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &folder) else {
                throw DesktopError("Path does not exist.")
            }
            return URL(fileURLWithPath: url.path, isDirectory: folder.boolValue)
        } then: { url in
            if url.hasDirectoryPath {
                if chooseFolder { finish([url]) } else { enter(url) }
            } else if request.multiple {
                enter(url.deletingLastPathComponent())
                selection.insert(url)
            } else { error = "Choose a folder." }
        }
    }

    private func createFolder() {
        guard !folderName.isEmpty, ![".", ".."].contains(folderName), !folderName.contains("/") else { error = "Enter a folder name."; return }
        let url = directory.appendingPathComponent(folderName, isDirectory: true)
        navigate {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
            return url
        } then: { enter($0) }
    }

    private func navigate(_ work: @escaping @Sendable () throws -> URL, then apply: @escaping (URL) -> Void) {
        guard navigation == nil else { return }
        navigation = Task {
            defer { navigation = nil }
            do {
                let url = try await Task.detached(priority: .userInitiated, operation: work).value
                if !Task.isCancelled { apply(url) }
            } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
        }
    }
}
