import SwiftUI

extension DesktopAgent {
    // Spread neighboring slots across the palette. Assigning a new task or sorting
    // an agent into the finished group must not change its color.
    var swatch: String {
        let colors = ["blue", "orange", "mint", "purple", "red", "cyan", "amber", "magenta",
                      "green", "indigo", "pink", "lime", "teal", "yellow", "gray"]
        if let slotID, let number = Int(slotID.dropFirst()), number > 0 {
            return colors[(number - 1) % colors.count]
        }
        return colors[id.utf8.reduce(0) { ($0 * 31 + Int($1)) % colors.count }]
    }

    var tint: Color { ProjectPalette.color(swatch) }

    var stateLabel: String {
        switch status {
        case "pendingInit": "Starting"
        case "inProgress", "running", "started", "interacted": "Working"
        case "errored": "Failed"
        case "notFound": "Unavailable"
        default: status.capitalized
        }
    }

    var taskCountLabel: String {
        taskCount == 1 ? "1 task" : "\(taskCount) tasks"
    }

    var activeTime: String? {
        let finished = assignments.filter { !$0.status.active }
        let durations = finished.compactMap(\.duration)
        guard !durations.isEmpty, durations.count == finished.count else { return nil }
        return TranscriptPresentation.compactDuration(seconds: Int(durations.reduce(0, +).rounded()))
    }
}

struct AgentMark: View {
    let agent: DesktopAgent
    var size: CGFloat = 12

    var body: some View {
        Group {
            if let harness = agent.agentHarness {
                BrandMark.harness(harness, size: size)
            } else {
                let symbols = ["hexagon.fill", "ladybug.fill", "diamond.fill", "seal.fill", "hourglass", "sparkle"]
                let index = agent.id.utf8.reduce(0) { ($0 * 31 + Int($1)) % symbols.count }
                Image(systemName: symbols[index]).font(.system(size: size))
            }
        }.foregroundStyle(agent.tint).accessibilityHidden(true)
    }
}

struct AgentPreview: View {
    @Environment(DesktopStore.self) private var store
    let text: String

    static func summary(_ text: String, cwd: String) -> String {
        let source = text.drop(while: \.isWhitespace).prefix(500)
        return TranscriptPlainText.render(String(source), cwd: cwd)
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    var body: some View {
        let preview = Self.summary(text, cwd: store.cwd)
        if !preview.isEmpty {
            Text(preview).lineLimit(2).multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

struct AgentIdentity: View {
    let agent: DesktopAgent

    var body: some View {
        HStack(spacing: 9) {
            AgentMark(agent: agent, size: 17)
                .frame(width: 20)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(agent.displayName).font(DesktopFont.headline).foregroundStyle(agent.tint)
                        .lineLimit(1).truncationMode(.middle).azelHelp(agent.displayName)
                    if let slot = agent.slotID, slot != agent.displayName {
                        Text(slot).font(DesktopFont.caption).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                    Text(agent.stateLabel).font(DesktopFont.font(size: 11))
                        .foregroundStyle(agent.active ? agent.tint : .secondary)
                        .fixedSize()
                }
                let model = [ModelChoice.historyName(agent.model), effortName(agent.effort)]
                    .filter { !$0.isEmpty }.joined(separator: " · ")
                if !model.isEmpty {
                    Text(model).font(DesktopFont.font(size: 11)).foregroundStyle(.secondary).lineLimit(1).azelHelp(model)
                }
            }
        }
    }
}

struct AgentList: View {
    let agents: [DesktopAgent]
    let select: (String) -> Void

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach([true, false], id: \.self) { active in
                    let group = agents.filter { $0.active == active }.sorted { lhs, rhs in
                        let left = lhs.assignments.last?.startedAt ?? .distantPast
                        let right = rhs.assignments.last?.startedAt ?? .distantPast
                        if left != right { return left > right }
                        return lhs.id.localizedStandardCompare(rhs.id) == .orderedAscending
                    }
                    if !group.isEmpty {
                        if active {
                            Text("Active · \(group.count)")
                                .font(DesktopFont.callout.weight(.medium)).foregroundStyle(.secondary)
                                .padding(.horizontal, 6).padding(.top, 12).padding(.bottom, 4)
                        } else if agents.contains(where: \.active) {
                            Divider().padding(.horizontal, 6)
                        }
                        ForEach(group) { agent in
                            Button { select(agent.id) } label: {
                                VStack(alignment: .leading, spacing: 6) {
                                    AgentIdentity(agent: agent)
                                    if !agent.summary.isEmpty { AgentPreview(text: agent.summary) }
                                    HStack(spacing: 5) {
                                        if agent.taskCount > 0 {
                                            Text(agent.taskCountLabel).monospacedDigit()
                                            if let time = agent.activeTime {
                                                Text("· \(time) active").lineLimit(1)
                                            }
                                        } else {
                                            Text("View transcript")
                                        }
                                        Spacer()
                                        Image(systemName: "chevron.right").font(.system(size: 9))
                                    }.font(DesktopFont.font(size: 11)).foregroundStyle(.secondary)
                                }.padding(.vertical, 9).padding(.horizontal, 6)
                            }.buttonStyle(HoverButtonStyle()).linkPointer()
                            if agent.id != group.last?.id { Divider().padding(.horizontal, 6) }
                        }
                    }
                }
            }.padding(.horizontal, 10).padding(.bottom, 12)
        }
    }
}
