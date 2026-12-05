import AppKit
import SwiftUI

struct ComposerAddMenu: View {
    @EnvironmentObject private var store: DesktopStore
    @EnvironmentObject private var navigation: DesktopNavigation
    let plugins: [ComposerPlugin]
    let goalsEnabled: Bool
    let showGoal: () -> Void
    let close: () -> Void

    var body: some View {
        ViewThatFits(in: .vertical) {
            rows.fixedSize(horizontal: false, vertical: true)
            ScrollView { rows }.frame(height: 310)
        }
        .frame(maxHeight: 310).padding(5)
    }

    private var rows: some View {
        VStack(alignment: .leading, spacing: 1) {
            section("Add")
            row("Files and folders", symbol: "paperclip", action: addFiles)
            if store.harness == .codex && goalsEnabled {
                row("Goal", symbol: "target", detail: store.goal?.objective ?? "Set a goal to keep pursuing", action: showGoal)
                    .disabled(store.loading || store.sending || store.model.isEmpty)
            }
            row("Plan mode", symbol: "lightbulb", detail: store.planMode ? "Turn plan mode off" : "Turn plan mode on",
                selected: store.planMode) {
                store.planMode.toggle()
                close()
                navigation.composerFocus += 1
            }.disabled(store.loading)
            if !plugins.isEmpty {
                section("Plugins")
                ForEach(plugins) { plugin in
                    PopupMenuButton(selected: store.mentions.contains(plugin)) {
                        if !store.mentions.contains(plugin) { store.mentions.append(plugin) }
                        close()
                        navigation.composerFocus += 1
                    } label: {
                        HStack(spacing: 8) {
                            ComposerPluginIcon(plugin: plugin)
                            Text(plugin.title)
                            if let detail = plugin.detail { Text(detail).foregroundStyle(.secondary) }
                            Spacer(minLength: 4)
                            if store.mentions.contains(plugin) { Image(systemName: "checkmark") }
                        }.lineLimit(1).padding(.horizontal, 8).frame(height: 27)
                    }.buttonStyle(HoverButtonStyle())
                }
            }
        }
    }

    private func section(_ title: String) -> some View {
        Text(title).font(DesktopFont.caption).foregroundStyle(.secondary)
            .padding(.horizontal, 8).frame(height: 25)
    }

    private func row(_ title: String, symbol: String, detail: String? = nil, selected: Bool = false,
                     action: @escaping () -> Void) -> some View {
        PopupMenuButton(selected: selected, action: action) {
            HStack(spacing: 8) {
                Image(systemName: symbol).frame(width: 14)
                Text(title)
                if let detail { Text(detail).foregroundStyle(.secondary) }
                Spacer(minLength: 4)
                if selected { Image(systemName: "checkmark") }
            }.lineLimit(1).padding(.horizontal, 8).frame(height: 27)
        }.buttonStyle(HoverButtonStyle())
    }

    private func addFiles() {
        close()
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = true
        panel.directoryURL = URL(fileURLWithPath: store.cwd, isDirectory: true)
        panel.prompt = "Add"
        let generation = store.selectionVersion
        let harness = store.harness
        let complete: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK, store.selectionVersion == generation, store.harness == harness else { return }
            let paths = panel.urls.map(\.path).joined(separator: "\n")
            store.draft += (store.draft.isEmpty ? "" : "\n") + paths
            navigation.composerFocus += 1
        }
        if let window = NSApp.keyWindow { panel.beginSheetModal(for: window, completionHandler: complete) }
        else { panel.begin(completionHandler: complete) }
    }
}

struct ComposerPluginIcon: View {
    let plugin: ComposerPlugin

    private static let images: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 100
        return cache
    }()

    private var localIcon: NSImage? {
        guard let path = plugin.icon else { return nil }
        if let image = Self.images.object(forKey: path as NSString) { return image }
        guard let image = NSImage(contentsOfFile: path) else { return nil }
        Self.images.setObject(image, forKey: path as NSString)
        return image
    }

    var body: some View {
        Group {
            if let image = localIcon {
                Image(nsImage: image).resizable().scaledToFit()
            } else { Image(systemName: "puzzlepiece.extension") }
        }.frame(width: 14, height: 14).accessibilityHidden(true)
    }
}
