import AppKit
import SwiftUI

enum PopupEdge { case above, below, beside }

/// Keep the panel in the workspace, even when its content changes size.
struct PopupPlacement {
    let anchor: CGRect
    let edge: PopupEdge
    let trailing: Bool
    func origin(panel: CGSize, window: CGSize) -> CGPoint {
        let gap: CGFloat = 6
        let right = anchor.maxX + gap
        let below = anchor.maxY + gap
        let above = anchor.minY - gap - panel.height
        var x = trailing ? anchor.maxX - panel.width : anchor.minX
        var y = below
        switch edge {
        case .above: if above >= gap || below + panel.height > window.height - gap { y = above }
        case .below: if below + panel.height > window.height - gap && above >= gap { y = above }
        case .beside:
            x = right + panel.width <= window.width - gap ? right : anchor.minX - gap - panel.width
            y = anchor.minY
        }
        return CGPoint(x: max(gap, min(x, window.width - gap - panel.width)),
                       y: max(gap, min(y, window.height - gap - panel.height)))
    }
}

private struct PopupEntry {
    let id: UUID
    let anchor: Anchor<CGRect>
    let edge: PopupEdge
    let trailing: Bool
    let dismiss: () -> Void
    let panel: AnyView
    var controls: (id: UUID, bounds: Anchor<CGRect>)?
    var presentationID: UUID { controls?.id ?? id }
}

private struct PopupKey: PreferenceKey {
    static var defaultValue: [PopupEntry] { [] }
    static func reduce(value: inout [PopupEntry], nextValue: () -> [PopupEntry]) { value += nextValue() }
}

private struct PopupAnchor<Panel: View>: ViewModifier {
    @Binding var visible: Bool
    @State private var id = UUID()
    let edge: PopupEdge
    let trailing: Bool
    @ViewBuilder let panel: () -> Panel
    func body(content: Content) -> some View {
        content.overlay {
            // Only a shown popup writes its anchor, which SwiftUI prepares for every writer on each layout, shown or
            // not. An overlay's entry follows its content's, as a modifier's did, so the outermost popup shows.
            if visible {
                Color.clear.allowsHitTesting(false).anchorPreference(key: PopupKey.self, value: .bounds) { anchor in
                    [PopupEntry(id: id, anchor: anchor, edge: edge, trailing: trailing,
                                dismiss: { visible = false }, panel: AnyView(panel()))]
                }
            }
        }
    }
}

struct PanelLayout: Layout {
    let placement: PopupPlacement
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        proposal.replacingUnspecifiedDimensions()
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let child = subviews.first else { return }
        let ideal = child.sizeThatFits(.unspecified)
        let size = CGSize(width: min(ideal.width, bounds.width - 12), height: min(ideal.height, bounds.height - 12))
        let origin = placement.origin(panel: size, window: bounds.size)
        child.place(at: CGPoint(x: bounds.minX + origin.x, y: bounds.minY + origin.y),
                    anchor: .topLeading, proposal: ProposedViewSize(size))
    }
}

extension View {
    func azelPopup<Panel: View>(isPresented: Binding<Bool>, edge: PopupEdge = .below, trailing: Bool = false,
                                @ViewBuilder content: @escaping () -> Panel) -> some View {
        modifier(PopupAnchor(visible: isPresented, edge: edge, trailing: trailing, panel: content))
    }

    /// Sibling controls stay clickable while their popups crossfade.
    func popupControlGroup(_ id: UUID) -> some View {
        transformAnchorPreference(key: PopupKey.self, value: .bounds) { entries, bounds in
            for index in entries.indices { entries[index].controls = (id, bounds) }
        }
    }

    func popupHost() -> some View {
        modifier(PopupHost())
    }

    func panelSurface() -> some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        return background(PanelColor.raised, in: shape)
            .clipShape(shape)
            .overlay { shape.strokeBorder(PanelColor.line).allowsHitTesting(false) }
            .shadow(color: .black.opacity(0.24), radius: 12, y: 4)
    }

    func onSecondaryClick(_ action: @escaping () -> Void) -> some View {
        overlay { SecondaryClick(action: action).accessibilityHidden(true) }
    }
}

private struct PopupHost: ViewModifier {
    @Environment(\.desktopMotion) private var motion

    func body(content: Content) -> some View {
        content.overlayPreferenceValue(PopupKey.self) { entries in
            ZStack {
                if let popup = entries.last {
                    GeometryReader { proxy in
                        let backdrop = Path { path in
                            path.addRect(CGRect(origin: .zero, size: proxy.size))
                            if let controls = popup.controls { path.addRect(proxy[controls.bounds]) }
                        }
                        Color.clear.contentShape(backdrop, eoFill: true).onTapGesture { popup.dismiss() }
                        ZStack {
                            PanelLayout(placement: PopupPlacement(anchor: proxy[popup.anchor], edge: popup.edge, trailing: popup.trailing)) {
                                popup.panel
                                    .font(DesktopFont.font(size: 13))
                                    .modifier(PopupKeyboardNavigation())
                                    .panelSurface()
                                    .workspaceEscape(popup.dismiss)
                                    .onExitCommand(perform: popup.dismiss)
                                    .background { Button("Close menu", action: popup.dismiss).keyboardShortcut(.cancelAction).hidden() }
                            }
                            .id(popup.id)
                            .transition(.opacity)
                        }
                        .animation(motion?.speed(0.5), value: popup.id)
                    }.id(popup.presentationID)
                    .transition(.opacity)
                }
            }
            .animation(motion, value: entries.last?.presentationID)
            .allowsHitTesting(!entries.isEmpty)
        }
        .transformPreference(PopupKey.self) { $0 = [] }
    }
}

private struct SecondaryClick: NSViewRepresentable {
    let action: () -> Void
    final class Surface: NSView {
        var action: (() -> Void)?
        override func hitTest(_ point: NSPoint) -> NSView? {
            guard let event = NSApp.currentEvent,
                  event.type == .rightMouseDown || (event.type == .leftMouseDown && event.modifierFlags.contains(.control))
            else { return nil }
            return super.hitTest(point)
        }
        override func rightMouseDown(with event: NSEvent) { action?() }
        override func mouseDown(with event: NSEvent) { action?() }
    }
    func makeNSView(context: Context) -> Surface { Surface() }
    func updateNSView(_ view: Surface, context: Context) { view.action = action }
}

struct PopupButton<Label: View, Rows: View>: View {
    @State private var open = false
    let title: String
    var width: CGFloat = 206
    var edge: PopupEdge = .below
    var trailing = false
    @ViewBuilder let label: () -> Label
    @ViewBuilder let rows: (_ dismiss: @escaping () -> Void) -> Rows

    var body: some View {
        Button { open.toggle() } label: { label() }
            .buttonStyle(HoverButtonStyle(active: open)).accessibilityLabel(title)
            .azelPopup(isPresented: $open, edge: edge, trailing: trailing) {
                VStack(alignment: .leading, spacing: 1) { rows { open = false } }
                    .padding(5).frame(width: width)
            }
    }
}

struct ChoiceMenu: View {
    @Binding var value: String
    let choices: [String]
    var width: CGFloat = 206
    var title: (String) -> String = { $0 }
    var harness: (String) -> Harness? = { _ in nil }
    var body: some View {
        PopupButton(title: title(value), width: width, trailing: true) {
            HStack(spacing: 6) {
                if let mark = harness(value) { BrandMark.harness(mark) }
                Text(title(value)).lineLimit(2).fixedSize(horizontal: false, vertical: true).multilineTextAlignment(.leading)
                Image(systemName: "chevron.down").font(.system(size: 8, weight: .medium)).foregroundStyle(.secondary)
            }.padding(.horizontal, 8).frame(minHeight: 25)
        } rows: { dismiss in
            ScrollView {
                VStack(spacing: 1) {
                    ForEach(choices, id: \.self) { choice in
                        SelectRow(title: title(choice), harness: harness(choice), selected: value == choice) { value = choice; dismiss() }
                    }
                }
            }.frame(height: min(300, CGFloat(choices.count) * 28))
        }
    }
}
