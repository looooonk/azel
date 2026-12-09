import SwiftUI

struct SidebarUsageMeters: View {
    @Environment(DesktopStore.self) private var store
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
    @Environment(DesktopStore.self) private var store
    @Environment(DesktopNavigation.self) private var navigation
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
            if let usage, let primary = usage.primary {
                window(usage.title(primary, for: harness, default: "Primary limit"), primary)
            }
            if let usage, let secondary = usage.secondary {
                window(usage.title(secondary, for: harness, default: "Secondary limit"), secondary)
            }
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
        // Wide enough for the longest window title, "Claude and GPT 5-hour limit", on one line.
        .font(DesktopFont.font(size: 12)).padding(12).frame(width: 264)
    }

    private func window(_ title: String, _ value: AccountUsage.Window) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(title)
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
