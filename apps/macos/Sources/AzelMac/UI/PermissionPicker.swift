import SwiftUI

struct PermissionPicker: View {
    @EnvironmentObject private var store: DesktopStore
    @EnvironmentObject private var prefs: DesktopPreferences
    let edge: PopupEdge

    var body: some View {
        PopupButton(title: "Permissions, \(store.permission)", width: 330, edge: edge, trailing: edge == .below) {
            HStack(spacing: 5) {
                PermissionIcon(mode: store.permission)
                Text(store.permission).lineLimit(1)
            }
            .font(DesktopFont.font(size: 12)).padding(.horizontal, 5).frame(height: 25)
            .foregroundStyle(store.permission == "Full Access" ? Color.orange :
                                store.permission == "Accept edits" ? prefs.accent : Color.secondary)
        } rows: { dismiss in
            Text("How should \(store.harness.title) actions be approved?")
                .font(DesktopFont.caption).foregroundStyle(.secondary).padding(8)
            ForEach(store.permissions, id: \.self) { mode in
                Button {
                    store.permission = mode
                    dismiss()
                } label: {
                    HStack(spacing: 8) {
                        PermissionIcon(mode: mode)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(mode)
                            Text(detail(mode)).font(DesktopFont.caption)
                                .foregroundStyle(mode == "Full Access" ? Color.orange : Color.secondary)
                        }
                        Spacer(minLength: 10)
                        if store.permission == mode { Image(systemName: "checkmark").font(.caption.weight(.semibold)) }
                    }
                    .foregroundStyle(mode == "Full Access" ? Color.orange : Color.primary)
                    .padding(.horizontal, 9).padding(.vertical, 6)
                }.buttonStyle(HoverButtonStyle())
            }
        }
        .disabled(store.busy || store.loading)
    }

    private func detail(_ mode: String) -> String {
        switch mode {
        case "Ask for approval": "Ask when the harness needs permission."
        case "Read only": "Allow inspection without file changes."
        case "Approve for me": "Let the harness review requests and approve or deny them."
        case "Full Access": "Allow commands and file changes without approval prompts."
        case "Plan mode": "Explore and plan before making edits."
        case "Accept edits": "Allow Claude Code to apply file edits."
        default: mode
        }
    }
}

private struct PermissionIcon: View {
    let mode: String

    // The three shared modes follow the approval artwork in the Codex reference.
    private static let ask = NSImage(data: Data(PackageResources.AskApproval_png))!
    private static let automatic = NSImage(data: Data(PackageResources.AutoApproval_png))!
    private static let full = NSImage(data: Data(PackageResources.FullAccess_png))!

    var body: some View {
        Group {
            switch mode {
            case "Ask for approval": BrandMark.image(Self.ask, size: 15)
            case "Approve for me": BrandMark.image(Self.automatic, size: 15)
            case "Full Access": BrandMark.image(Self.full, size: 15)
            case "Read only": Image(systemName: "eye")
            case "Plan mode": Image(systemName: "checklist")
            case "Accept edits": Image(systemName: "square.and.pencil")
            default: Image(systemName: "lock")
            }
        }
        .frame(width: 16, height: 16)
        .accessibilityHidden(true)
    }
}
