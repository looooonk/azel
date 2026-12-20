import SwiftUI

/// The default for text actions. Icon buttons and menu rows use their own hover surfaces.
struct ActionButtonStyle: ButtonStyle {
    var prominent = false
    @Environment(\.isEnabled) private var enabled
    @Environment(\.keyboardShortcut) private var shortcut
    @Environment(\.desktopMotion) private var motion
    @Environment(\.controlSize) private var size
    @State private var hovered = false

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        let primary = prominent || shortcut == .defaultAction
        let ink = configuration.role == .destructive ? Color.red : PanelColor.ink
        return configuration.label
            .font(DesktopFont.callout.weight(.medium))
            .foregroundStyle(primary ? PanelColor.canvas : ink)
            .padding(.horizontal, size == .small ? 9 : 11)
            .frame(minHeight: size == .small ? 25 : 28)
            .background(primary ? PanelColor.ink : PanelColor.strip, in: shape)
            .overlay { if !primary { shape.strokeBorder(hovered ? PanelColor.tertiaryInk : PanelColor.line) } }
            .contentShape(shape)
            .opacity(!enabled ? 0.4 : configuration.isPressed ? 0.65 : primary && hovered ? 0.86 : 1)
            .animation(motion, value: hovered)
            .onHover { hovered = $0 }
    }
}

struct AzelSwitchStyle: ToggleStyle {
    var showsLabel = false
    @Environment(\.isEnabled) private var enabled
    @Environment(\.desktopMotion) private var motion
    @State private var hovered = false

    func makeBody(configuration: Configuration) -> some View {
        Button { configuration.isOn.toggle() } label: {
            HStack(spacing: 8) {
                Capsule()
                    .fill(configuration.isOn ? PanelColor.accent : PanelColor.ink.opacity(0.2))
                    .overlay(alignment: configuration.isOn ? .trailing : .leading) {
                        Circle()
                            .fill(configuration.isOn ? PanelColor.onAccent : PanelColor.ink)
                            .frame(width: 12, height: 12)
                            .scaleEffect(hovered ? 1.1 : 1)
                            .padding(3)
                    }
                    .frame(width: 32, height: 18)
                if showsLabel { configuration.label }
            }
            .frame(minHeight: 25)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(enabled ? 1 : 0.4)
        .animation(motion, value: configuration.isOn)
        .animation(motion, value: hovered)
        .onHover { hovered = $0 }
        .accessibilityRepresentation {
            Toggle(isOn: configuration.$isOn) { configuration.label }.toggleStyle(.switch)
        }
    }
}

extension View {
    func azelInput() -> some View {
        let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
        return textFieldStyle(.plain).padding(8)
            .background(PanelColor.strip, in: shape)
            .overlay { shape.strokeBorder(PanelColor.line).allowsHitTesting(false) }
    }
}

/// Use Azel's existing Core Animation orbit in place of a system spinner.
struct LoadingOrbit: View {
    var compact = false

    var body: some View {
        ActivityOrbit()
            .foregroundStyle(PanelColor.secondaryInk)
            .scaleEffect(compact ? 0.8 : 1)
            .frame(width: compact ? 10 : 15, height: compact ? 10 : 15)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Loading")
    }
}

struct ActionDialog<Actions: View>: View {
    let title: String
    let message: String
    @ViewBuilder let actions: () -> Actions

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(DesktopFont.headline)
            Text(message).foregroundStyle(PanelColor.secondaryInk).fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                actions()
            }.padding(.top, 4)
        }
        .font(DesktopFont.callout)
        .foregroundStyle(PanelColor.ink)
        .buttonStyle(ActionButtonStyle())
        .padding(20).frame(width: 380)
        .background(PanelColor.panel)
    }
}

extension View {
    func azelError(_ title: String, message: Binding<String?>) -> some View {
        sheet(isPresented: Binding(get: { message.wrappedValue != nil }, set: { if !$0 { message.wrappedValue = nil } })) {
            ActionDialog(title: title, message: message.wrappedValue ?? "") {
                Button("OK") { message.wrappedValue = nil }.keyboardShortcut(.defaultAction)
            }.onExitCommand { message.wrappedValue = nil }
        }
    }
}
