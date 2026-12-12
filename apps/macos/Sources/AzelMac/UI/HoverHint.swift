import SwiftUI

private struct Hint {
    let id: UUID
    let interactive: Bool
    let centered: Bool
    let panel: AnyView
    let edge: PopupEdge
    let anchor: Anchor<CGRect>
    var wrapsAtWindowEdge = false
}

/// Moving from one hinted control to the next shows the next hint sooner, as along the reference's toolbars.
@MainActor private enum HintTiming {
    static var lastHidden = Date.distantPast

    static func delay(interactive: Bool) -> Duration {
        if Date().timeIntervalSince(lastHidden) < 0.5 { return .milliseconds(120) }
        return .milliseconds(interactive ? 320 : 300)
    }
}

private struct HintKey: PreferenceKey {
    static var defaultValue: Hint? { nil }
    static func reduce(value: inout Hint?, nextValue: () -> Hint?) { value = nextValue() ?? value }
}

/// When a hover panel may open. A control's own popup replaces its panel, and the panel returns only after
/// the pointer leaves, so closing the popup from the control doesn't bring the panel straight back.
struct HoverPanelRules {
    private(set) var pointerInside = false
    private(set) var popupOpen = false
    private var dismissed = false

    /// Whether the panel should open once the pointer has rested, or stay open.
    var wantsPanel: Bool { pointerInside && !popupOpen && !dismissed }

    mutating func pointer(inside: Bool) {
        pointerInside = inside
        if !inside && !popupOpen { dismissed = false }
    }

    mutating func popup(open: Bool) {
        popupOpen = open
        dismissed = open || (pointerInside && dismissed)
    }
}

/// A plain tooltip needs a timer and an anchor only while the pointer is
/// inside its control. Most buttons in a long conversation never receive it.
private struct TooltipAnchor<Panel: View>: ViewModifier {
    let edge: PopupEdge
    @ViewBuilder let panel: () -> Panel
    @Environment(\.isEnabled) private var enabled
    @State private var hovering = false

    func body(content: Content) -> some View {
        content.onHover { hovering = $0 }
            .overlay {
                if hovering && enabled {
                    DelayedTooltip(edge: edge, panel: panel)
                }
            }
    }
}

private struct DelayedTooltip<Panel: View>: View {
    let edge: PopupEdge
    @ViewBuilder let panel: () -> Panel
    @State private var visible: UUID?

    var body: some View {
        Color.clear.allowsHitTesting(false)
            .anchorPreference(key: HintKey.self, value: .bounds) { anchor in
                visible.map {
                    Hint(id: $0, interactive: false, centered: true, panel: AnyView(panel()), edge: edge, anchor: anchor)
                }
            }
            .task {
                do { try await Task.sleep(for: HintTiming.delay(interactive: false)) } catch { return }
                visible = UUID()
            }
            .onDisappear { if visible != nil { HintTiming.lastHidden = Date() } }
    }
}

private struct HintAnchor<Panel: View>: ViewModifier {
    let edge: PopupEdge
    let interactive: Bool
    var centered = false
    var popup = false
    var showing: Binding<Bool>?
    @ViewBuilder let panel: () -> Panel
    @State private var id = UUID()
    @State private var hovering = false
    @State private var insidePanel = false
    @State private var rules = HoverPanelRules()
    @State private var visible = false
    @Environment(\.isEnabled) private var enabled

    // Reading the popup directly removes the panel in the same transaction that opens the popup.
    private var shown: Bool { visible && enabled && !popup }

    func body(content: Content) -> some View {
        content.onHover { hovering = $0 }
        .onChange(of: enabled) { _, enabled in
            if !enabled { visible = false; hovering = false; insidePanel = false }
        }
        .onChange(of: hovering || insidePanel) { _, inside in rules.pointer(inside: inside) }
        .onChange(of: popup, initial: true) { _, open in
            rules.popup(open: open)
            if open { visible = false }
        }
        .onChange(of: shown, initial: true) { _, shown in
            if showing?.wrappedValue != shown { showing?.wrappedValue = shown }
        }
        .task(id: rules.wantsPanel) {
            if rules.wantsPanel {
                do { try await Task.sleep(for: HintTiming.delay(interactive: interactive)) } catch { return }
                visible = true
            } else if visible {
                if interactive && !rules.popupOpen {
                    do { try await Task.sleep(for: .milliseconds(220)) } catch { return }
                }
                if visible { HintTiming.lastHidden = Date() }
                visible = false
            }
        }
        .overlay {
            // Only a shown hint writes its anchor, which SwiftUI otherwise prepares for every hinted control on each
            // layout, even to make a nil preference. An overlay's preference follows its content's, as a modifier's
            // did, so the outermost shown hint still wins.
            if shown {
                Color.clear.allowsHitTesting(false).anchorPreference(key: HintKey.self, value: .bounds) { anchor in
                    Hint(id: id, interactive: interactive, centered: centered,
                         panel: AnyView(panel().onHover { if interactive { insidePanel = $0 } }), edge: edge, anchor: anchor)
                }
            }
        }
    }
}

extension View {
    /// A panel that fades in beside, above or below the view after the pointer rests on it.
    /// - Parameters:
    ///   - edge: The side of the view the panel opens on.
    ///   - interactive: Whether the pointer can move into the panel and use its controls.
    ///   - centered: Whether the panel centers on the view, as a tooltip does.
    ///   - popup: Whether the view's own popup is open. The panel steps aside for it, and stays hidden until
    ///     the pointer leaves the view.
    ///   - showing: Receives whether the panel is on screen.
    ///   - panel: The panel's content.
    func azelHoverPanel<Panel: View>(edge: PopupEdge, interactive: Bool = false, centered: Bool = false,
                                     popup: Bool = false, showing: Binding<Bool>? = nil,
                                     @ViewBuilder panel: @escaping () -> Panel) -> some View {
        modifier(HintAnchor(edge: edge, interactive: interactive, centered: centered, popup: popup, showing: showing, panel: panel))
    }

    /// A delayed tooltip centered below the view, or above it near the bottom of the window.
    /// A trailing shortcut, as in "Dictate ⇧⌘D", renders as a key chip.
    func azelHelp(_ text: String) -> some View {
        accessibilityHint(text).azelTooltip(edge: .below) { HelpTooltip(text: text) }
    }

    func azelTooltip<Panel: View>(edge: PopupEdge, @ViewBuilder panel: @escaping () -> Panel) -> some View {
        modifier(TooltipAnchor(edge: edge, panel: panel))
    }

    func hintHost() -> some View {
        modifier(HintHost())
    }
}

/// The workspace positions the tip above this point, including when it extends outside the chart.
struct BarTooltipAnchor: View {
    let point: CGPoint
    let text: String
    @State private var id = UUID()

    var body: some View {
        Color.clear.frame(width: 1, height: 1)
            .anchorPreference(key: HintKey.self, value: .bounds) { anchor in
                let label = HelpTooltip(text: text, lineLimit: nil).multilineTextAlignment(.center)
                return Hint(id: id, interactive: false, centered: true, panel: AnyView(label),
                            edge: .above, anchor: anchor, wrapsAtWindowEdge: true)
            }
            .position(point)
            .allowsHitTesting(false).accessibilityHidden(true)
    }
}

/// Fades hover panels in and out the way popups do.
private struct HintHost: ViewModifier {
    @Environment(\.desktopMotion) private var motion

    func body(content: Content) -> some View {
        content.overlayPreferenceValue(HintKey.self) { hint in
            ZStack {
                if let hint {
                    GeometryReader { proxy in
                        if hint.centered {
                            TooltipLayout(anchor: proxy[hint.anchor], edge: hint.edge, wrapsAtWindowEdge: hint.wrapsAtWindowEdge) { hint.panel }
                        } else {
                            PanelLayout(placement: PopupPlacement(anchor: proxy[hint.anchor], edge: hint.edge, trailing: false)) {
                                hint.panel
                            }
                        }
                    }
                    .allowsHitTesting(hint.interactive).accessibilityHidden(true)
                    .id(hint.id).transition(.opacity)
                }
            }
            .animation(motion, value: hint?.id)
        }
    }
}

/// The tooltip capsule and key chip, measured from the reference recording at 69.8 s ("New tab ⌘T")
/// and 183 s ("Dictate ⇧⌘D"): a 29 pt capsule with 13 pt text and a 16 pt chip inset like a nested capsule.
private struct HelpTooltip: View {
    let text: String
    var lineLimit: Int? = 3

    var body: some View {
        let parts = HelpText.split(text)
        // Circular corners clamp to a true capsule on one line; continuous ones flatten its ends.
        let shape = RoundedRectangle(cornerRadius: 14.5, style: .circular)
        HStack(spacing: 9) {
            Text(parts.label).lineLimit(lineLimit)
            if let shortcut = parts.shortcut {
                Text(shortcut).font(DesktopFont.font(size: 12)).fixedSize()
                    .padding(.horizontal, 6.5).frame(height: 16)
                    .background(Color.primary.opacity(0.25), in: Capsule())
            }
        }
        .font(DesktopFont.font(size: 13)).foregroundStyle(.primary)
        .padding(.vertical, 6).padding(.leading, 13).padding(.trailing, parts.shortcut == nil ? 13 : 6.5)
        .background(PanelColor.raised, in: shape)
        .overlay { shape.strokeBorder(PanelColor.line) }
    }
}

/// Centers a tooltip on its control and keeps it inside the window, flipping to the other side when needed.
private struct TooltipLayout: Layout {
    let anchor: CGRect
    let edge: PopupEdge
    let wrapsAtWindowEdge: Bool

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        proposal.replacingUnspecifiedDimensions()
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let tip = subviews.first else { return }
        let gap: CGFloat = 5, margin: CGFloat = 6
        // Chart tips wrap within the space on either side of the bar so even edge bars stay centered.
        let availableWidth = wrapsAtWindowEdge ? 2 * min(anchor.midX, bounds.width - anchor.midX) : bounds.width
        // Reuse the measuring proposal for placement so rounding cannot truncate a shortcut or drop a line.
        let wrap = ProposedViewSize(width: max(1, min(320, availableWidth - 2 * margin)), height: nil)
        let fitted = tip.sizeThatFits(wrap)
        let size = CGSize(width: fitted.width, height: min(fitted.height, bounds.height - 2 * margin))
        let below = anchor.maxY + gap
        let above = anchor.minY - gap - size.height
        let fitsBelow = below + size.height <= bounds.height - margin
        let fitsAbove = above >= margin
        let y = edge == .above ? (fitsAbove || !fitsBelow ? above : below) : (fitsBelow || !fitsAbove ? below : above)
        let x = min(max(margin, anchor.midX - size.width / 2), bounds.width - margin - size.width)
        tip.place(at: CGPoint(x: bounds.minX + x, y: bounds.minY + min(max(margin, y), bounds.height - margin - size.height)),
                  anchor: .topLeading, proposal: wrap)
    }
}

/// Separates a tooltip's trailing keyboard shortcut from its label.
enum HelpText {
    private static let modifiers: Set<Character> = ["⌃", "⌥", "⇧", "⌘"]

    /// Splits "Dictate ⇧⌘D" into "Dictate" and "⇧⌘D".
    /// - Parameter text: The tooltip text.
    /// - Returns: The label and the shortcut, or the whole text and `nil` when it doesn't end with modifiers followed by a key.
    static func split(_ text: String) -> (label: String, shortcut: String?) {
        guard let space = text.lastIndex(of: " ") else { return (text, nil) }
        let token = text[text.index(after: space)...]
        let key = token.drop { modifiers.contains($0) }
        let label = text[..<space].trimmingCharacters(in: .whitespaces)
        guard key.count < token.count, !key.isEmpty, !key.contains(where: modifiers.contains), !label.isEmpty else {
            return (text, nil)
        }
        return (label, String(token))
    }
}
