import SwiftUI
import UniformTypeIdentifiers

struct BreadcrumbFiles: View {
    let directory: URL
    let selection: URL
    let choose: (URL) -> Void
    @State private var height: CGFloat = 40

    var body: some View {
        ScrollView {
            FileTree(directory: directory, current: selection,
                     expanded: selection.hasDirectoryPath ? [selection.standardizedFileURL.path] : [], choose: choose)
                .padding(5)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
        }
        .frame(width: 300, height: min(320, max(28, height)))
        .scrollBounceBehavior(.basedOnSize)
        .font(DesktopFont.font(size: 13))
    }
}

struct FileTree: View {
    let directory: URL
    let current: URL
    let choose: (URL) -> Void
    @State private var contents: [URL] = []
    @State private var error: String?
    @State private var expanded: Set<String> = []

    init(directory: URL, current: URL, expanded: Set<String> = [], choose: @escaping (URL) -> Void) {
        self.directory = directory
        self.current = current
        self.choose = choose
        _expanded = State(initialValue: expanded)
    }

    var body: some View {
        Group {
            if contents.count <= 64 {
                VStack(alignment: .leading, spacing: 1) { rows }
            } else {
                LazyVStack(alignment: .leading, spacing: 1) { rows }
            }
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

    @ViewBuilder private var rows: some View {
        ForEach(contents, id: \.self) { item in
            let folder = item.hasDirectoryPath
            let path = item.standardizedFileURL.path
            let selected = path == current.standardizedFileURL.path
            PopupMenuButton(selected: selected) {
                if folder {
                    if !expanded.insert(path).inserted { expanded.remove(path) }
                } else { choose(item) }
            } label: {
                HStack(spacing: 5) {
                    if folder {
                        Image(systemName: expanded.contains(path) ? "chevron.down" : "chevron.right")
                            .font(.system(size: 9)).foregroundStyle(.secondary).frame(width: 13)
                    } else {
                        FileTreeIcon(url: item).frame(width: 13)
                    }
                    Text(item.lastPathComponent).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 3)
                }.padding(.horizontal, 5).frame(height: 24)
            }.buttonStyle(HoverButtonStyle(active: selected, radius: 5))
            if expanded.contains(path) {
                FileTree(directory: item, current: current, choose: choose).padding(.leading, 12)
            }
        }
        if let error { Text(error).foregroundStyle(.secondary) }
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

private struct FileTreeIcon: View {
    let url: URL

    private var appearance: (String, Color) {
        if url.lastPathComponent.hasPrefix(".git") { return ("diamond.fill", .red) }
        let ext = url.pathExtension.lowercased()
        switch ext {
        case "swift": return ("swift", .orange)
        case "js", "jsx", "ts", "tsx", "py", "rs", "c", "cpp", "h", "go", "sh": return ("chevron.left.forwardslash.chevron.right", .teal)
        case "md", "markdown": return ("text.document", .secondary)
        case "pdf": return ("document.fill", .red)
        case "json", "yml", "yaml", "toml": return ("curlybraces", .yellow)
        default:
            if UTType(filenameExtension: ext)?.conforms(to: .image) == true { return ("photo.fill", .pink) }
            return ("doc.fill", .secondary)
        }
    }

    var body: some View {
        let (symbol, color) = appearance
        return Image(systemName: symbol).font(.system(size: 12)).foregroundStyle(color)
    }
}
