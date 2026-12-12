import SwiftUI

extension View {
    func workspaceDialogs(_ navigation: DesktopNavigation) -> some View {
        modifier(WorkspaceDialogs(navigation: navigation))
    }
}

private struct WorkspaceDialogs: ViewModifier {
    @Environment(\.desktopMotion) private var motion
    @Bindable var navigation: DesktopNavigation
    func body(content: Content) -> some View {
        content
            .disabled(navigation.sheet != nil || navigation.filePicker != nil)
            .accessibilityHidden(navigation.sheet != nil || navigation.filePicker != nil)
            .overlay {
                if let sheet = navigation.sheet {
                    dialog(close: { navigation.sheet = nil }) {
                        switch sheet {
                        case .search: ChatSearch()
                        case .projects: ChatSearch(initial: .projects)
                        case .archive: ChatSearch(initial: .archive)
                        case .createProject: ProjectEditor(project: nil)
                        case .editProject(let project): ProjectEditor(project: project)
                        }
                    }.id(sheet.id)
                    .disabled(navigation.filePicker != nil)
                    .accessibilityHidden(navigation.filePicker != nil)
                }
            }
            .overlay {
                if let request = navigation.filePicker {
                    dialog(close: { navigation.filePicker = nil }) {
                        FileBrowser(request: request) { urls in
                            navigation.filePicker = nil
                            if let urls { request.choose(urls) }
                        }
                    }.id(request.id)
                }
            }
            .animation(motion, value: navigation.sheet?.id)
            .animation(motion, value: navigation.filePicker?.id)
    }

    private func dialog<Panel: View>(close: @escaping () -> Void, @ViewBuilder panel: () -> Panel) -> some View {
        ZStack {
            Color.black.opacity(0.28).ignoresSafeArea().onTapGesture(perform: close)
            Color.clear.allowsHitTesting(false).workspaceEscape(close)
            panel().buttonStyle(ActionButtonStyle()).panelSurface()
                .accessibilityAddTraits(.isModal)
                .transition(.scale(scale: 0.985).combined(with: .opacity))
        }
        .popupHost()
        .onExitCommand(perform: close)
    }
}
