import SwiftUI

struct SidebarUsageMeters: View {
    @EnvironmentObject private var store: DesktopStore
    var body: some View {
        VStack(spacing: 4) {
            ForEach(Harness.allCases) { source in
                UsageMeter(harness: source, usage: store.usage[source])
            }
        }
    }
}

private struct UsageMeter: View {
    let harness: Harness
    let usage: AccountUsage?
    @Environment(\.desktopMotion) private var motion
    @EnvironmentObject private var store: DesktopStore
    @EnvironmentObject private var navigation: DesktopNavigation
    @State private var open = false
    @State private var previewing = false

    var body: some View {
        Button {
            // The hover panel and the popup show the same details in the same place.
            // Replace one with the other directly instead of fading the details out and back in.
            withTransaction(\.disablesAnimations, previewing) { open.toggle() }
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
        .azelHoverPanel(edge: .beside, interactive: true, popup: open, showing: $previewing) {
            UsageDetails(harness: harness, usage: usage, manage: manage).panelSurface()
        }
        .azelPopup(isPresented: $open, edge: .beside) {
            UsageDetails(harness: harness, usage: usage, manage: manage)
        }
    }
    private func manage() {
        open = false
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
            if let primary = usage?.primary { window(primary, fallback: "Primary limit") }
            if let secondary = usage?.secondary { window(secondary, fallback: "Secondary limit") }
            if let credits = usage?.credits {
                HStack { Text("Credits"); Spacer(); Text(credits).monospacedDigit() }
            }
            if usage?.remaining == nil, usage?.credits == nil {
                Text("Usage information is unavailable.").foregroundStyle(.secondary)
            }
            Divider()
            Button(action: manage) {
                Text("Manage usage").frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 4)
            }.buttonStyle(HoverButtonStyle())
        }
        .font(DesktopFont.font(size: 12)).padding(12).frame(width: 240)
    }

    private func window(_ value: AccountUsage.Window, fallback: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(value.label(default: fallback))
                Spacer()
                Text("\(value.remaining)% left").monospacedDigit()
            }
            if let reset = value.reset {
                Text("Resets \(reset.formatted(date: .abbreviated, time: .shortened))")
                    .foregroundStyle(.secondary).font(DesktopFont.caption)
            }
        }
    }
}
