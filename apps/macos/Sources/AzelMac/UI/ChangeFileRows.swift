import AppKit
import SwiftUI

/// A file's hunks, PDF pages, or a short note, with skeleton lines while its diff loads.
struct ChangeFileBody: View {
    struct Revision: Hashable {
        let path: String
        let number: Int
    }

    let diff: FileDiff?
    let split: Bool
    /// Revisions start at one for each file. The stacked views need distinct identities.
    let revision: Revision
    let fileExtension: String
    let loadContext: () async throws -> [String]
    var body: some View {
        switch diff {
        case .patch(let patch)?:
            PatchPreview(patch: patch, split: split, fileExtension: fileExtension, loadContext: loadContext).id(revision)
        case .pdf(let before, let after)?:
            PDFComparison(before: before, after: after).id(revision).frame(height: 420).padding(.horizontal, 8)
        case .note(let text)?:
            Text(text).foregroundStyle(.secondary).padding(.horizontal, 14).padding(.vertical, 6)
        case nil:
            PatchPreview.placeholder
        }
    }
}

/// Pinned title row of one file: path, fold chevron, line counts, viewed box, and file actions.
struct ChangeFileHeader: View {
    static let height: CGFloat = 32

    let file: WorkspaceFile
    let url: URL
    let folded: Bool
    let viewed: Bool
    let toggleFold: () -> Void
    let toggleViewed: () -> Void
    let open: () -> Void
    @State private var hover = false

    var body: some View {
        let slash = file.path.lastIndex(of: "/")
        let folder = slash.map { String(file.path[...$0]) } ?? ""
        let name = slash.map { String(file.path[file.path.index(after: $0)...]) } ?? file.path
        let exists = FileManager.default.fileExists(atPath: url.path)
        HStack(spacing: 6) {
            Image(systemName: "doc.fill").font(.system(size: 11)).foregroundStyle(.secondary)
            Button(action: open) {
                (Text(folder).foregroundStyle(.secondary) + Text(name).foregroundStyle(.primary))
                    .lineLimit(1).truncationMode(.head)
            }
            .buttonStyle(.plain).linkPointer().disabled(!exists)
            .azelHelp(exists ? "Open \(name)" : "\(name) is not in the working tree")
            Button(action: toggleFold) {
                Image(systemName: folded ? "chevron.right" : "chevron.down")
                    .font(.system(size: 9, weight: .semibold)).frame(width: 18, height: 20)
            }
            .buttonStyle(HoverButtonStyle(radius: 5))
            .opacity(hover || folded ? 1 : 0)
            .accessibilityLabel(folded ? "Expand \(name)" : "Collapse \(name)")
            Spacer(minLength: 8)
            if file.binary && !file.path.lowercased().hasSuffix(".pdf") {
                Text("Binary").font(DesktopFont.font(size: 11)).foregroundStyle(.secondary)
            } else {
                ChangeCount(added: file.added, removed: file.removed, font: DesktopFont.font(size: 11))
            }
            SymbolButton(title: viewed ? "Mark as not viewed" : "Mark as viewed",
                         symbol: viewed ? "checkmark.square.fill" : "square", side: 22, action: toggleViewed)
                .foregroundStyle(viewed ? Color.accentColor : .secondary)
            PopupButton(title: "File actions", width: 180, trailing: true) {
                Image(systemName: "ellipsis").font(.system(size: 12)).foregroundStyle(.secondary).frame(width: 22, height: 22)
            } rows: { dismiss in
                SelectRow(title: "Open file", symbol: "doc.text") { open(); dismiss() }.disabled(!exists)
                SelectRow(title: "Copy path", symbol: "doc.on.doc") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(file.path, forType: .string)
                    dismiss()
                }
                SelectRow(title: "Show in Finder", symbol: "folder") {
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                    dismiss()
                }.disabled(!exists)
            }
        }
        .padding(.leading, 10).padding(.trailing, 6).frame(height: Self.height)
        .contentShape(Rectangle())
        .onTapGesture(perform: toggleFold)
        .background(PanelColor.canvas)
        .onHover { hover = $0 }
    }
}

/// A compact pop-up list used for the branch and comparison selectors.
struct ChangeMenuPicker: View {
    let title: String
    let label: String
    let choices: () -> [String]
    let selected: String
    let choose: (String) -> Void

    var body: some View {
        PopupButton(title: title, width: 230) {
            HStack(spacing: 5) {
                Text(label).lineLimit(1).truncationMode(.middle)
                Image(systemName: "chevron.down").font(.system(size: 8, weight: .medium)).foregroundStyle(.secondary)
            }.padding(.horizontal, 8).frame(height: 25)
        } rows: { dismiss in
            ChangeMenuRows(choices: choices(), selected: selected) { choice in
                choose(choice)
                dismiss()
            }
        }
    }
}

private struct ChangeMenuRows: View {
    let choices: [String]
    let selected: String
    let choose: (String) -> Void
    @State private var searchID = UUID()
    @State private var query = ""

    var body: some View {
        let matches = query.isEmpty ? choices : choices.filter { $0.localizedCaseInsensitiveContains(query) }
        if choices.count > 10 {
            TextField("Find branch", text: $query)
                .textFieldStyle(.plain)
                .modifier(PopupKeyboardControl(id: searchID, search: true))
                .padding(8)
                .onSubmit {
                    if let exact = matches.first(where: { $0 == query }) { choose(exact) }
                    else if matches.count == 1, let match = matches.first { choose(match) }
                }
            Divider()
        }
        if matches.isEmpty {
            Text(query.isEmpty ? "No branches" : "No matching branches").foregroundStyle(.secondary).padding(8)
        } else {
            ScrollView {
                LazyVStack(spacing: 1) {
                    ForEach(matches, id: \.self) { choice in
                        SelectRow(title: choice, selected: choice == selected) { choose(choice) }
                            .azelHelp(choice)
                    }
                }
            }
            .frame(height: min(300, CGFloat(matches.count) * 29))
            .id(query)
        }
    }
}
