import SwiftUI

func effortName(_ value: String) -> String {
    switch value.lowercased() {
    case "xhigh": "Extra High"
    default: value.capitalized
    }
}

struct ModelPopover: View {
    @Environment(DesktopStore.self) private var store
    @Environment(\.desktopMotion) private var motion
    @State private var list = false
    private var selected: ModelChoice? { store.models.first { $0.id == store.model } }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            if list || selected == nil {
                Text("Select model").font(DesktopFont.caption).foregroundStyle(.secondary).padding(7)
                ModelList(models: store.models, selected: store.model) { id in
                    store.chooseModel(id)
                    list = false
                }
            } else if let selected {
                ZStack(alignment: .top) {
                    PopupMenuButton(selected: true, showsFocusRing: false) { list = true } label: {
                        VStack(spacing: 1) {
                            Text(store.effort.isEmpty ? "Model" : effortName(store.effort))
                                .font(DesktopFont.font(size: 14, weight: .semibold)).ultraColor(effort: store.effort)
                            HStack(spacing: 3) {
                                Text(selected.name).lineLimit(1)
                                Image(systemName: "chevron.right").font(.caption2)
                            }.foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, 5).padding(.vertical, 3)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(HoverButtonStyle())
                    .accessibilityLabel("Choose model, \(selected.name), \(effortName(store.effort)) effort")
                    .padding(.horizontal, 31)
                    HStack(alignment: .top) {
                        PopupMenuButton { store.fastMode.toggle() } label: {
                            BrandMark.image(store.fastMode ? BrandMark.filledBolt : BrandMark.bolt, size: 16)
                                .frame(width: 27, height: 27).contentShape(Rectangle())
                        }
                        .buttonStyle(HoverButtonStyle()).foregroundStyle(store.fastMode ? .primary : .secondary)
                        .disabled(selected.fastTier == nil)
                        .accessibilityLabel("Fast mode").accessibilityValue(store.fastMode ? "On" : "Off")
                        .azelHelp(selected.fastTier == nil ? "Fast mode is unavailable for this model" : "Toggle fast mode")
                        Spacer()
                        if selected.efforts.contains(selected.defaultEffort) {
                            PopupMenuButton {
                                store.effort = selected.defaultEffort
                            } label: {
                                Image(systemName: "arrow.counterclockwise").font(.system(size: 14))
                                    .frame(width: 24, height: 24)
                            }
                            .buttonStyle(HoverButtonStyle(radius: 8))
                            .accessibilityLabel("Reset to \(effortName(selected.defaultEffort)) effort")
                            .azelHelp("Reset to \(effortName(selected.defaultEffort)) effort")
                        }
                    }
                }
                if !selected.efforts.isEmpty {
                    EffortSlider(values: selected.efforts, selection: Bindable(store).effort)
                        .padding(.horizontal, 5).padding(.top, 5)
                }
            }
        }
        .padding(list || selected == nil ? 8 : 3).padding(.bottom, list || selected == nil ? 0 : 5)
        .frame(width: 248).textSelection(.disabled)
        .animation(motion, value: list)
        .animation(motion, value: store.fastMode)
    }
}

struct ModelList: View {
    let models: [ModelChoice]
    let selected: String
    let choose: (String) -> Void
    private let heightLimit: CGFloat = 315

    var body: some View {
        ViewThatFits(in: .vertical) {
            rows.fixedSize(horizontal: false, vertical: true)
            ScrollView { rows }.frame(height: heightLimit)
        }
        .frame(maxHeight: heightLimit)
    }

    private var rows: some View {
        VStack(spacing: 1) {
            if let recommended = models.first(where: \.isDefault), recommended.id != "default" {
                SelectRow(title: "Default", subtitle: "Recommended model · \(recommended.name)") { choose(recommended.id) }
            }
            ForEach(models) { model in
                SelectRow(title: model.name, selected: model.id == selected) { choose(model.id) }
            }
        }
    }
}

private struct EffortSlider: View {
    let values: [String]
    @Binding var selection: String
    @Environment(\.desktopMotion) private var motion
    @State private var pointer: CGPoint?
    @Environment(\.popupRowFocus) private var focus
    @State private var id = UUID()
    private var index: Int { values.firstIndex(of: selection) ?? 0 }
    private func step(_ offset: Int) {
        // AppKit can deliver an arrow or accessibility action during a SwiftUI focus update.
        DispatchQueue.main.async {
            selection = values[min(values.count - 1, max(0, index + offset))]
        }
    }

    var body: some View {
        GeometryReader { frame in
            let inset: CGFloat = 13
            let track = max(1, frame.size.width - 2 * inset)
            let denominator = CGFloat(max(1, values.count - 1))
            let x = inset + CGFloat(index) * track / denominator
            let overThumb = pointer.map { hypot($0.x - x, $0.y - 13) <= 14 } ?? false
            ZStack(alignment: .leading) {
                Capsule().fill(PanelColor.hover)
                Capsule().ultraColor(effort: selection).frame(width: min(frame.size.width, x + inset))
                ForEach(values.indices, id: \.self) { i in
                    Circle().fill(Color.primary.opacity(0.27)).frame(width: 3, height: 3)
                        .position(x: inset + CGFloat(i) * track / denominator, y: 13)
                }
                Circle().fill(.white).frame(width: 24, height: 24)
                    .scaleEffect(overThumb ? 1.12 : 1)
                    .animation(motion, value: overThumb)
                    .shadow(color: .black.opacity(0.26), radius: 1.5, y: 1).position(x: x, y: 13)
            }
                .animation(motion, value: index)
                .contentShape(Rectangle())
                .onContinuousHover { phase in
                    switch phase {
                    case .active(let location):
                        NSCursor.arrow.set()
                        pointer = location
                    case .ended: pointer = nil
                    }
                }
                .gesture(DragGesture(minimumDistance: 0).onChanged { event in
                    focus?.wrappedValue = id
                    let step = Int(((event.location.x - inset) * denominator / track).rounded())
                    selection = values[min(values.count - 1, max(0, step))]
                })
        }
        .frame(height: 26).focusable().focusEffectDisabled().textSelection(.disabled)
        .modifier(PopupKeyboardControl(id: id))
        .overlay {
            if focus?.wrappedValue == id {
                Capsule().strokeBorder(PanelColor.accent).allowsHitTesting(false)
            }
        }
        .onKeyPress(.leftArrow) { step(-1); return .handled }
        .onKeyPress(.rightArrow) { step(1); return .handled }
        .accessibilityElement(children: .ignore).accessibilityLabel("Reasoning effort")
        .accessibilityValue(effortName(selection))
        .accessibilityAdjustableAction { direction in step(direction == .increment ? 1 : -1) }
    }
}

private extension View {
    func ultraColor(effort: String) -> some View { modifier(EffortColor(ultra: ["ultra", "ultracode"].contains(effort))) }
}

private struct EffortColor: ViewModifier {
    let ultra: Bool
    @Environment(DesktopPreferences.self) private var prefs
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        if ultra {
            TimelineView(.animation(minimumInterval: 1 / 30, paused: reduceMotion || prefs.reduceMotion)) { frame in
                let phase = reduceMotion || prefs.reduceMotion ? 0 : frame.date.timeIntervalSinceReferenceDate / 4
                let colors = (0...8).map { stop in
                    let hue = Double(stop) / 8 - phase
                    return Color(hue: hue - floor(hue),
                          saturation: 0.66, brightness: 0.96)
                }
                content.foregroundStyle(LinearGradient(colors: colors, startPoint: .leading, endPoint: .trailing))
            }
        } else { content.foregroundStyle(prefs.accent) }
    }
}
