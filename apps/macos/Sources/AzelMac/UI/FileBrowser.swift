import Foundation
import SwiftUI

struct FileSelection: Identifiable {
    let id = UUID()
    let folder: String
    var multiple = false
    let choose: ([URL]) -> Void
}

struct FileBrowser: View {
    private struct Entry: Identifiable {
        let url: URL
        let directory: Bool
        var id: URL { url }
    }

    let request: FileSelection
    let finish: ([URL]?) -> Void
    @State private var directory: URL
    @State private var path: String
    @State private var entries: [Entry] = []
    @State private var selection: Set<URL> = []
    @State private var hidden = false
    @State private var creating = false
    @State private var folderName = ""
    @State private var error: String?

    init(request: FileSelection, finish: @escaping ([URL]?) -> Void) {
        self.request = request
        self.finish = finish
        let initial = URL(fileURLWithPath: request.folder, isDirectory: true)
        let dir = FileManager.default.fileExists(atPath: initial.path) ? initial : FileManager.default.homeDirectoryForCurrentUser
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
                                    Text(entry.url.lastPathComponent).lineLimit(1)
                                    Spacer()
                                    if selection.contains(entry.url) { Image(systemName: "checkmark") }
                                }.padding(6).contentShape(Rectangle())
                            }.buttonStyle(HoverButtonStyle(active: selection.contains(entry.url)))
                                .simultaneousGesture(TapGesture(count: 2).onEnded {
                                    if entry.directory { enter(entry.url) }
                                    else if request.multiple { finish([entry.url]) }
                                })
                            if entry.directory {
                                SymbolButton(title: "Open \(entry.url.lastPathComponent)", symbol: "chevron.right", side: 24) { enter(entry.url) }
                            }
                        }
                    }
                    if entries.isEmpty && error == nil { Text("Empty folder").foregroundStyle(.secondary).padding() }
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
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
                Button(request.multiple ? "Insert paths" : "Choose folder") {
                    finish(selection.isEmpty ? [directory] : selection.sorted { $0.path < $1.path })
                }.disabled(request.multiple && selection.isEmpty)
            }
        }
        .padding(16).frame(width: 520, height: 410)
        .task(id: "\(directory.path)|\(hidden)") {
            let folder = directory, showHidden = hidden, files = request.multiple
            do {
                let result = try await Task.detached(priority: .userInitiated) {
                    let urls = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isDirectoryKey],
                                                                          options: showHidden ? [] : .skipsHiddenFiles)
                    return urls.compactMap { url -> Entry? in
                        let isDirectory = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
                        return files || isDirectory ? Entry(url: url, directory: isDirectory) : nil
                    }.sorted {
                        if $0.directory != $1.directory { return $0.directory }
                        return $0.url.lastPathComponent.localizedStandardCompare($1.url.lastPathComponent) == .orderedAscending
                    }
                }.value
                if !Task.isCancelled { entries = result; error = nil }
            } catch { if !Task.isCancelled { entries = []; self.error = error.localizedDescription } }
        }
    }

    private func enter(_ url: URL) {
        directory = url.standardizedFileURL
        path = directory.path
        creating = false
        if !request.multiple { selection = [] }
    }

    private func openPath() {
        let expanded = (path as NSString).expandingTildeInPath
        let url = URL(fileURLWithPath: expanded, relativeTo: directory).standardizedFileURL
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else { error = "Path does not exist."; return }
        if isDirectory.boolValue { enter(url) }
        else if request.multiple { enter(url.deletingLastPathComponent()); selection.insert(url) }
        else { error = "Choose a folder."; return }
        error = nil
    }

    private func createFolder() {
        guard !folderName.isEmpty, ![".", ".."].contains(folderName), !folderName.contains("/") else { error = "Enter a folder name."; return }
        let url = directory.appendingPathComponent(folderName, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
            enter(url)
        } catch { self.error = error.localizedDescription }
    }
}
