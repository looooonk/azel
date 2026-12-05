import SwiftUI

struct FileTree: View {
    let directory: URL
    let current: URL
    let choose: (URL) -> Void
    @State private var contents: [URL] = []
    @State private var error: String?
    @State private var expanded: Set<URL> = []

    var body: some View {
        LazyVStack(alignment: .leading, spacing: 1) {
            ForEach(contents, id: \.self) { item in
                let folder = item.hasDirectoryPath
                Button {
                    if folder {
                        if !expanded.insert(item).inserted { expanded.remove(item) }
                    } else { choose(item) }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: folder ? (expanded.contains(item) ? "chevron.down" : "chevron.right") : "doc")
                            .font(.system(size: 10)).foregroundStyle(.secondary).frame(width: 12)
                        Text(item.lastPathComponent).lineLimit(1).truncationMode(.middle)
                        Spacer(minLength: 3)
                    }.padding(.horizontal, 5).frame(height: 24)
                }.buttonStyle(HoverButtonStyle(active: item.standardizedFileURL == current.standardizedFileURL))
                if expanded.contains(item) {
                    FileTree(directory: item, current: current, choose: choose).padding(.leading, 12)
                }
            }
            if let error { Text(error).foregroundStyle(.secondary) }
        }
        .task(id: directory) {
            var previous: PreviewFileVersion?
            while !Task.isCancelled {
                let version = PreviewFileVersion(directory)
                if previous != version { previous = version; await refresh() }
                do { try await Task.sleep(for: .seconds(1.5)) } catch { return }
            }
        }
    }

    private func refresh() async {
        do {
            let urls = try await Task.detached(priority: .utility) {
                try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isDirectoryKey])
                    .sorted { lhs, rhs in
                        if lhs.hasDirectoryPath != rhs.hasDirectoryPath { return lhs.hasDirectoryPath }
                        return lhs.lastPathComponent.localizedStandardCompare(rhs.lastPathComponent) == .orderedAscending
                    }
            }.value
            guard !Task.isCancelled else { return }
            contents = urls; error = nil
        } catch { if !Task.isCancelled { contents = []; self.error = error.localizedDescription } }
    }
}
