import SwiftUI

struct ComposerGoalBanner: View {
    @Environment(DesktopStore.self) private var store
    let goal: ComposerGoal
    let showDetails: () -> Void

    private var title: String {
        switch goal.status {
        case "active": "Pursuing goal"
        case "paused": "Goal paused"
        case "complete": "Goal complete"
        default: "Goal · \(goal.statusLabel)"
        }
    }

    private var runningSince: Date? {
        guard goal.status == "active", store.busy || store.selected?.active == true else { return nil }
        return store.liveTurnStarted ?? goal.updatedAt
    }

    var body: some View {
        HStack(spacing: 4) {
            Button(action: showDetails) {
                HStack(spacing: 4) {
                    Image(systemName: "target").foregroundStyle(.secondary)
                    Text(title).fontWeight(.medium).fixedSize()
                    Text(goal.objective).foregroundStyle(.secondary).lineLimit(1)
                    Spacer(minLength: 0)
                }.padding(.horizontal, 3).frame(height: 23)
            }.buttonStyle(HoverButtonStyle()).accessibilityHint("Show goal details")
            Group {
                if let runningSince {
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        Text(goal.elapsed(at: context.date, runningSince: runningSince))
                    }
                } else {
                    Text(goal.elapsed(at: .now, runningSince: nil))
                }
            }.monospacedDigit().foregroundStyle(.secondary).fixedSize()
            SymbolButton(title: "Clear goal", symbol: "trash", side: 22) { change(.clear) }
                .imageScale(.small).foregroundStyle(.secondary)
                .disabled(!store.canChangeChat || store.loading)
            if goal.status != "complete" {
                let active = goal.status == "active"
                SymbolButton(title: active ? "Pause goal" : "Resume goal", symbol: active ? "pause.circle" : "play.circle", side: 22) {
                    change(.status(active ? "paused" : "active"))
                }.imageScale(.small).foregroundStyle(.secondary).disabled(!store.canChangeChat || store.loading)
            }
            SymbolButton(title: "Goal details", symbol: "arrow.up.left.and.arrow.down.right", side: 22, action: showDetails)
                .imageScale(.small).foregroundStyle(.secondary)
        }
        .font(DesktopFont.font(size: 12))
        .padding(.horizontal, 7).padding(.top, 4).padding(.bottom, 10)
        .background(PanelColor.strip, in: RoundedRectangle(cornerRadius: 13, style: .continuous))
        .padding(.horizontal, 13)
    }

    private func change(_ change: GoalChange) {
        let generation = store.selectionVersion
        Task {
            guard generation == store.selectionVersion else { return }
            do { try await store.changeGoal(change) }
            catch { store.notice = error.localizedDescription }
        }
    }
}
