import SwiftUI

struct SidebarUsageMeters: View {
    @Environment(DesktopStore.self) private var store
    @State private var pinned: Harness?
    @State private var popupGroup = UUID()

    var body: some View {
        VStack(spacing: 4) {
            ForEach(Harness.allCases) { source in
                UsageMeter(harness: source, usage: store.usage[source], pinned: $pinned)
            }
        }
        .popupControlGroup(popupGroup)
    }
}

private struct UsageMeter: View {
    let harness: Harness
    let usage: AccountUsage?
    @Environment(\.desktopMotion) private var motion
    @Environment(DesktopStore.self) private var store
    @Environment(DesktopNavigation.self) private var navigation
    @Binding var pinned: Harness?
    private var open: Bool { pinned == harness }
    @State private var previewing = false

    var body: some View {
        Button {
            // The hover panel and the popup show the same details in the same place.
            // Replace one with the other directly instead of fading the details out and back in.
            withTransaction(\.disablesAnimations, previewing) { pinned = open ? nil : harness }
        } label: {
            ZStack {
                Circle().strokeBorder(.secondary.opacity(0.28), lineWidth: 2)
                if let remaining = usage?.remaining, remaining > 0 {
                    Circle().inset(by: 1).trim(from: 0, to: CGFloat(remaining) / 100)
                        .stroke(.primary.opacity(0.76), style: StrokeStyle(lineWidth: 2, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                }
                BrandMark.harness(harness, size: 12).foregroundStyle(.secondary)
            }
            .frame(width: 24, height: 24).frame(width: 32, height: 32)
            .animation(motion, value: usage?.remaining)
        }
        .buttonStyle(HoverButtonStyle(active: open, radius: 16))
        .accessibilityLabel("\(harness.title) usage")
        .accessibilityValue(usage?.remaining.map { "\($0)% left" } ?? "Usage unavailable")
        .onHover { inside in if inside { store.refreshUsageIfNeeded(harness) } }
        .azelHoverPanel(edge: .beside, interactive: true, popup: pinned != nil, showing: $previewing) {
            UsageDetails(harness: harness, usage: usage, manage: manage).panelSurface()
        }
        .azelPopup(isPresented: Binding(get: { open }, set: { if !$0 && open { pinned = nil } }), edge: .beside) {
            UsageDetails(harness: harness, usage: usage, manage: manage)
                .contentTransition(.opacity)
        }
    }
    private func manage() {
        pinned = nil
        navigation.sidebar = true
        navigation.settings = .usage
    }
}

private struct UsageDetails: View {
    let harness: Harness
    let usage: AccountUsage?
    let manage: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 7) {
                BrandMark.harness(harness, size: 14)
                Text("\(harness.title) usage").fontWeight(.semibold)
                Spacer()
                if let plan = usage?.plan { Text(plan.capitalized).foregroundStyle(.secondary) }
            }
            Divider()
            if let primary = usage?.primary { window(primary.label(default: "Primary limit"), primary) }
            if let secondary = usage?.secondary { window(secondary.label(default: "Secondary limit"), secondary) }
            ForEach(usage?.models ?? []) { limit in
                if let primary = limit.primary { window(limit.title(primary), primary) }
                if let secondary = limit.secondary { window(limit.title(secondary), secondary) }
            }
            if let credits = usage?.credits {
                HStack { Text("Credits"); Spacer(); Text(credits).monospacedDigit() }
            }
            if usage?.remaining == nil, usage?.credits == nil, usage?.models.isEmpty ?? true {
                Text("Usage information is unavailable.").foregroundStyle(.secondary)
            }
            Divider()
            Button(action: manage) {
                Text("Manage usage").frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 4)
            }.buttonStyle(HoverButtonStyle())
        }
        .font(DesktopFont.font(size: 12)).padding(12).frame(width: 240)
    }

    private func window(_ title: String, _ value: AccountUsage.Window) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(title)
                Spacer()
                Text("\(value.remaining)% left").monospacedDigit()
            }
            if let reset = value.reset {
                TimelineView(.everyMinute) { context in
                    Text(UsageFormat.meterReset(reset, now: context.date))
                        .foregroundStyle(.secondary).font(DesktopFont.caption)
                }
            }
        }
    }
}
