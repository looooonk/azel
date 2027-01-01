import SwiftUI

struct AgentTimeline: View {
    let agent: DesktopAgent
    let transcript: AgentTranscript?
    let error: String?
    let open: (Int) -> Void

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                if let error {
                    Text(error).foregroundStyle(.secondary).padding(.bottom, 12)
                }
                ForEach(agent.assignments) { assignment in
                    if assignment.id > 1, let start = assignment.startedAt,
                       let end = agent.assignments[assignment.id - 2].endedAt,
                       start.timeIntervalSince(end) >= 60 {
                        let gap = TranscriptPresentation.compactDuration(seconds: Int(start.timeIntervalSince(end)))
                        Text("Idle for \(gap)").font(DesktopFont.font(size: 11)).foregroundStyle(.secondary)
                            .padding(.leading, 20).padding(.bottom, 8)
                            .background(alignment: .leading) {
                                TimelineLine(color: agent.tint)
                            }
                    }
                    AgentTimelineEntry(assignment: assignment, section: transcript?.sections[assignment.id],
                                       color: agent.tint, last: assignment.id == agent.assignments.count) {
                        open(assignment.id)
                    }
                }
            }
            .padding(.horizontal, 14).padding(.vertical, 12)
        }
    }
}

private struct TimelineLine: View {
    static let diameter: CGFloat = 7
    static let centerY: CGFloat = 12

    let color: Color
    var first = false
    var last = false

    var body: some View {
        Rectangle().fill(color.opacity(0.28))
            .frame(width: 1)
            .padding(.top, first ? Self.centerY : 0)
            .frame(width: Self.diameter, height: last ? Self.centerY : nil, alignment: .top)
    }
}

private struct AgentTimelineEntry: View {
    let assignment: AgentAssignment
    let section: AgentTranscript.Section?
    let color: Color
    let last: Bool
    let open: () -> Void
    @State private var expanded = false

    private var task: String {
        assignment.task.isEmpty ? section?.task ?? "" : assignment.task
    }

    private var status: String {
        switch assignment.status {
        case .running: "Working"
        default: assignment.status.rawValue.capitalized
        }
    }

    var body: some View {
        HStack(alignment: .top, spacing: 9) {
            Circle().fill(color).frame(width: TimelineLine.diameter, height: TimelineLine.diameter)
                .frame(height: 2 * TimelineLine.centerY)
                .accessibilityElement().accessibilityLabel("Task \(assignment.id)")
            VStack(alignment: .leading, spacing: 6) {
                Button { expanded.toggle() } label: {
                    VStack(alignment: .leading, spacing: 5) {
                        HStack(spacing: 5) {
                            Text(status).fontWeight(.medium)
                            if let duration = assignment.duration {
                                Text("· " + TranscriptPresentation.compactDuration(seconds: Int(duration.rounded())))
                                    .foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 0)
                            if let start = assignment.startedAt ?? section?.startedAt {
                                ViewThatFits(in: .horizontal) {
                                    Text(start.formatted(.dateTime.month(.abbreviated).day().hour().minute()))
                                    Text(start, style: .time)
                                }
                                .font(DesktopFont.font(size: 11)).foregroundStyle(.secondary)
                                .azelHelp(start.formatted(date: .abbreviated, time: .standard))
                            }
                            Image(systemName: expanded ? "chevron.down" : "chevron.right")
                                .font(.system(size: 9)).foregroundStyle(.secondary)
                        }
                        if !expanded {
                            AgentPreview(text: assignment.result.isEmpty ? task : assignment.result)
                        }
                    }.padding(4)
                }.buttonStyle(HoverButtonStyle()).linkPointer()
                    .accessibilityValue(expanded ? "Expanded" : "Collapsed")
                if expanded {
                    VStack(alignment: .leading, spacing: 10) {
                        if !task.isEmpty { block("Task", text: task) }
                        ForEach(assignment.messages, id: \.sequence) { message in
                            block("\(message.from) → \(message.to)", text: message.text, time: message.sentAt)
                        }
                        if !assignment.result.isEmpty {
                            block(assignment.status == .failed ? "Error" : "Report", text: assignment.result, time: assignment.endedAt)
                        }
                    }.padding(.horizontal, 4)
                }
                HStack(spacing: 8) {
                    if let section {
                        Button(action: open) {
                            HStack(spacing: 4) {
                                Text("View transcript")
                                Image(systemName: "arrow.up.right").font(.system(size: 9))
                            }.foregroundStyle(color).padding(.horizontal, 4).padding(.vertical, 2)
                        }.buttonStyle(HoverButtonStyle()).linkPointer()
                        if section.toolCount > 0 {
                            Text(section.toolCount == 1 ? "1 tool call" : "\(section.toolCount) tool calls")
                        }
                    }
                    let count = assignment.messages.count
                    if count > 0 { Text(count == 1 ? "1 message" : "\(count) messages") }
                }.font(DesktopFont.font(size: 11)).foregroundStyle(.secondary)
            }
            .padding(.bottom, 10)
        }
        .background(alignment: .topLeading) {
            TimelineLine(color: color, first: assignment.id == 1, last: last)
        }
    }

    private func block(_ title: String, text: String, time: Date? = nil) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(title).fontWeight(.medium)
                if let time { Text(time, style: .time) }
            }.font(DesktopFont.font(size: 11)).foregroundStyle(.secondary)
            Text(text).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
    }
}
