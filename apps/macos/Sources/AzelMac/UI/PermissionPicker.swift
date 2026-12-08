import SwiftUI

struct PermissionPicker: View {
    @Environment(DesktopStore.self) private var store
    @Environment(DesktopPreferences.self) private var prefs
    @State private var configured: ConfiguredPermissions?
    let edge: PopupEdge
    private let fullAccessColor = Color(red: 0.9, green: 0.38, blue: 0.18)
    /// The mode as menus show it.
    static func label(_ mode: String) -> String { mode == "Full Access" ? "Full access" : mode }

    var body: some View {
        PopupButton(title: "Permissions, \(store.permission)", width: 410, edge: edge, trailing: edge == .below) {
            HStack(spacing: 5) {
                if edge != .above { PermissionIcon(mode: store.permission) }
                Text(Self.label(store.permission)).lineLimit(1)
            }
            .font(DesktopFont.font(size: 12)).padding(.horizontal, 5).frame(height: 25)
            .foregroundStyle(store.permission == "Full Access" ? fullAccessColor :
                                store.permission == "Accept edits" ? prefs.accent : Color.secondary)
        } rows: { dismiss in
            HStack {
                Text("How should \(store.harness.title) actions be approved?")
                Spacer()
                let address: String? = switch store.harness {
                case .codex: "https://learn.chatgpt.com/docs/agent-approvals-security"
                case .claude: "https://code.claude.com/docs/en/permissions"
                case .antigravity: nil
                }
                if let address, let url = URL(string: address) {
                    Link(destination: url) { Text("Learn more").underline() }
                }
            }
            .font(DesktopFont.caption).foregroundStyle(.secondary).padding(8)
            .task(id: store.cwd) {
                guard store.harness == .codex else { return }
                let value = try? await store.configuredPermissions(in: store.cwd)
                if !Task.isCancelled { configured = value }
            }
            ForEach(store.permissions + (store.harness == .codex && configured != nil ? [ConfiguredPermissions.title] : []), id: \.self) { mode in
                PopupMenuButton(selected: store.permission == mode) {
                    store.selectedPermissions = mode == ConfiguredPermissions.title ? configured : nil
                    store.permission = mode
                    if store.harness.bridged { store.planMode = false }
                    dismiss()
                } label: {
                    HStack(spacing: 8) {
                        PermissionIcon(mode: mode)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(Self.label(mode))
                            Text(detail(mode)).font(DesktopFont.caption)
                                .foregroundStyle(mode == "Full Access" ? fullAccessColor : Color.secondary)
                        }
                        Spacer(minLength: 10)
                        if store.permission == mode { Image(systemName: "checkmark").font(.caption.weight(.semibold)) }
                    }
                    .foregroundStyle(mode == "Full Access" ? fullAccessColor : Color.primary)
                    .padding(.horizontal, 9).padding(.vertical, 6)
                }.buttonStyle(HoverButtonStyle())
            }
        }
        .disabled(store.loading)
        .onChange(of: store.cwd) { _, _ in configured = nil }
    }

    private func detail(_ mode: String) -> String {
        switch mode {
        case "Ask for approval": "Ask before actions that need extra permissions."
        case ConfiguredPermissions.title: "Use the permissions configured for this folder."
        case "Read only": "Allow inspection without file changes."
        case "Approve for me" where store.harness == .antigravity:
            "Approve edits and safe commands; ask before irreversible actions."
        case "Approve for me": "Automatically review actions that need approval."
        case "Full Access": "Allow unrestricted access to files and the internet."
        case "Accept edits": "Allow \(store.harness.title) to apply file edits."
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
            case ConfiguredPermissions.title: Image(systemName: "gearshape")
            case "Read only": Image(systemName: "eye")
            case "Accept edits": Image(systemName: "square.and.pencil")
            default: Image(systemName: "lock")
            }
        }
        .frame(width: 16, height: 16)
        .accessibilityHidden(true)
    }
}
