import AppKit
import SwiftUI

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

/// Each sidebar tracks its own headers, including those in other sections.
@Observable
final class ProjectDrag {
    struct Target: Equatable {
        let id: String
        let placement: SidebarOptions.Placement
    }

    var source: String?
    var target: Target?
    fileprivate let headers = NSHashTable<ProjectHeaderInput.Surface>.weakObjects()
}

/// Handle the press and the drag together so the disclosure button can't consume
/// the start of a reorder. The action buttons sit above this surface.
struct ProjectHeaderInput: NSViewRepresentable {
    let id: String
    let drag: ProjectDrag
    let toggle: () -> Void
    let move: (ProjectDrag.Target) -> Void

    func makeNSView(context: Context) -> Surface {
        let view = Surface(input: self)
        drag.headers.add(view)
        return view
    }

    func updateNSView(_ view: Surface, context: Context) { view.input = self }

    final class Surface: NSView {
        var input: ProjectHeaderInput
        private var press: CGPoint?
        private var escapeMonitor: Any?

        init(input: ProjectHeaderInput) {
            self.input = input
            super.init(frame: .zero)
        }

        required init?(coder: NSCoder) { nil }

        override var isFlipped: Bool { true }
        override var mouseDownCanMoveWindow: Bool { false }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func mouseDown(with event: NSEvent) {
            press = event.locationInWindow
        }

        override func mouseDragged(with event: NSEvent) {
            guard let press else { return }
            let point = event.locationInWindow
            let drag = input.drag
            if drag.source == nil {
                guard hypot(point.x - press.x, point.y - press.y) >= 4 else { return }
                drag.source = input.id
                NSCursor.closedHand.push()
                escapeMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] key in
                    guard key.keyCode == 53, let self, key.window === self.window else { return key }
                    self.cancel()
                    return nil
                }
            }
            autoscroll(with: event)
            let target = destination(at: point)
            if drag.target != target { drag.target = target }
        }

        private func destination(at point: CGPoint) -> ProjectDrag.Target? {
            for header in input.drag.headers.allObjects where header !== self && header.window === window {
                let local = header.convert(point, from: nil)
                // SwiftUI's hosting view can expose the entire scroll viewport as visibleRect.
                // Include half of the one-point gap between adjacent rows.
                guard header.bounds.insetBy(dx: 0, dy: -0.5).contains(local),
                      header.visibleRect.contains(local) else { continue }
                return ProjectDrag.Target(id: header.input.id, placement: local.y < header.bounds.midY ? .before : .after)
            }
            return nil
        }

        override func mouseUp(with event: NSEvent) {
            guard press != nil else { return }
            defer { cancel() }
            let point = event.locationInWindow
            if input.drag.source == input.id {
                if let target = destination(at: point) { input.move(target) }
            } else if bounds.contains(convert(point, from: nil)) {
                input.toggle()
            }
        }

        private func cancel() {
            press = nil
            guard input.drag.source == input.id else { return }
            if let escapeMonitor { NSEvent.removeMonitor(escapeMonitor) }
            self.escapeMonitor = nil
            NSCursor.pop()
            input.drag.source = nil
            input.drag.target = nil
        }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            cancel()
            super.viewWillMove(toWindow: newWindow)
        }
    }
}
