import SwiftUI
import UniformTypeIdentifiers

extension DesktopPreferences {
    /// Flatten the same sections and pins the sidebar displays for the shared catalog.
    func projectGroups(_ projects: [DesktopProject]) -> [(section: String, projects: [DesktopProject])] {
        let options = sidebarOptions
        let ordered = projects.filter { isPinned($0.id) } + projects.filter { !isPinned($0.id) }
        let grouped = Dictionary(grouping: ordered) { options.assignment[$0.id] ?? "" }
        return ([""] + options.sections).compactMap { section in
            grouped[section].map { (section, $0) }
        }
    }

    func adoptGroup(of target: String, for project: String) {
        if isPinned(project) != isPinned(target) { togglePin(project) }
        sidebarOptions.assignment[project] = sidebarOptions.assignment[target]
    }
}

extension DesktopStore {
    func moveProject(_ id: String, relativeTo target: String, placement: SidebarOptions.Placement,
                     prefs: DesktopPreferences) async {
        var ordered = prefs.projectGroups(projects).flatMap(\.projects)
        guard id != target, let source = ordered.firstIndex(where: { $0.id == id }) else { return }
        let project = ordered.remove(at: source)
        guard let index = ordered.firstIndex(where: { $0.id == target }) else { return }
        ordered.insert(project, at: placement == .before ? index : index + 1)

        let expected = projects.map(\.id)
        do {
            let peer = try await connect(.claude)
            do {
                _ = try await peer.request("project/reorder", ["expected": expected, "ordered": ordered.map(\.id)])
                prefs.adoptGroup(of: target, for: id)
                if projects.map(\.id) == expected { projects = ordered }
            } catch {
                notice = error.localizedDescription
            }
            // On a conflict, refresh from the other client's order before the next drag.
            try await fetchProjects(peer)
        } catch { notice = error.localizedDescription }
    }
}

struct ProjectDrag: ViewModifier {
    @Environment(DesktopStore.self) private var store
    @Environment(DesktopPreferences.self) private var prefs
    @State private var placement: SidebarOptions.Placement?
    let id: String

    // A MIME tag round-trips through the pasteboard even in an unbundled development build.
    static let type = UTType(mimeType: "application/x-azel-project")!

    func body(content: Content) -> some View {
        content
            .onDrag {
                let provider = NSItemProvider()
                provider.registerDataRepresentation(for: Self.type, visibility: .ownProcess) { complete in
                    complete(Data(id.utf8), nil)
                    return nil
                }
                return provider
            }
            .onDrop(of: [Self.type], delegate: ProjectDrop(placement: $placement) { source, edge in
                await store.moveProject(source, relativeTo: id, placement: edge, prefs: prefs)
            })
            .overlay(alignment: placement == .before ? .top : .bottom) {
                if placement != nil {
                    Capsule().fill(prefs.accent).frame(height: 2).allowsHitTesting(false)
                }
            }
    }
}

private struct ProjectDrop: DropDelegate {
    @Binding var placement: SidebarOptions.Placement?
    let move: @MainActor (String, SidebarOptions.Placement) async -> Void

    func dropUpdated(info: DropInfo) -> DropProposal? {
        placement = info.location.y < 15 ? .before : .after
        return DropProposal(operation: .move)
    }

    func dropExited(info: DropInfo) { placement = nil }

    func performDrop(info: DropInfo) -> Bool {
        placement = nil
        guard let provider = info.itemProviders(for: [ProjectDrag.type]).first else { return false }
        let edge: SidebarOptions.Placement = info.location.y < 15 ? .before : .after
        _ = provider.loadDataRepresentation(for: ProjectDrag.type) { data, _ in
            guard let data, let source = String(data: data, encoding: .utf8) else { return }
            Task { await move(source, edge) }
        }
        return true
    }
}
