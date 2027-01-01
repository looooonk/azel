import SwiftUI

struct AgentDetail: View {
    @Environment(DesktopStore.self) private var store
    let agent: DesktopAgent
    let parent: DesktopSession
    var opensTranscript = false
    let back: () -> Void
    @State private var transcript: AgentTranscript?
    @State private var error: String?

    private struct ReadKey: Equatable {
        let thread: String?
        let status: String
        let count: Int
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                SymbolButton(title: opensTranscript ? "Back to messages" : "All subagents",
                             symbol: "arrow.left", side: 24, action: back)
                AgentIdentity(agent: agent)
            }.padding(.leading, 8).padding(.trailing, 14).padding(.vertical, 10)
            Divider()
            if let run = store.agentRuns[parent.id],
               let slot = run.record.slots.first(where: { run.record.key($0) == agent.id }),
               slot.status.active || slot.status == .completed || slot.status == .failed {
                AgentControls(run: run, slot: slot)
                Divider()
            }
            AgentHistoryView(agent: agent, cwd: parent.cwd, transcript: transcript, error: error,
                             page: opensTranscript ? .transcript : .timeline)
        }
        .task(id: ReadKey(thread: agent.agentThread, status: agent.status, count: agent.taskCount)) {
            repeat {
                do {
                    let history = try await store.readAgent(agent, parent: parent)
                    guard !Task.isCancelled else { return }
                    let previous = transcript?.turns ?? []
                    let updated = await Task.detached(priority: .userInitiated) { [agent] in
                        AgentTranscript(history, agent: agent, previous: previous)
                    }.value
                    guard !Task.isCancelled else { return }
                    if transcript != updated { transcript = updated }
                    if error != nil { error = nil }
                } catch {
                    guard !Task.isCancelled else { return }
                    self.error = error.localizedDescription
                }
                if !agent.active { break }
                do { try await Task.sleep(for: .seconds(2)) } catch { break }
            } while !Task.isCancelled
        }
    }
}

struct AgentHistoryView: View {
    let agent: DesktopAgent
    let cwd: String
    let transcript: AgentTranscript?
    let error: String?

    enum Page: Hashable { case timeline, transcript, task(Int) }
    @State var page = Page.timeline

    var body: some View {
        if agent.assignments.isEmpty {
            conversation()
        } else {
            VStack(spacing: 0) {
                HStack(spacing: 4) {
                    tab("Timeline", page: .timeline)
                    tab("Transcript", page: .transcript)
                    Spacer(minLength: 0)
                    Text(agent.taskCountLabel).font(DesktopFont.font(size: 11)).foregroundStyle(.secondary)
                }.padding(.horizontal, 10).padding(.vertical, 7)
                Divider()
                switch page {
                case .timeline:
                    AgentTimeline(agent: agent, transcript: transcript, error: error) { page = .task($0) }
                case .transcript:
                    conversation()
                case .task(let number):
                    HStack {
                        Button { page = .transcript } label: {
                            Label("All tasks", systemImage: "chevron.left")
                                .padding(.horizontal, 6).padding(.vertical, 4)
                        }.buttonStyle(HoverButtonStyle())
                        Spacer()
                        Text("Task \(number) of \(agent.assignments.count)").monospacedDigit()
                        SymbolButton(title: "Previous task", symbol: "chevron.up", side: 22) { page = .task(number - 1) }
                            .disabled(transcript?.sections[number - 1] == nil)
                            .opacity(transcript?.sections[number - 1] == nil ? 0.35 : 1)
                        SymbolButton(title: "Next task", symbol: "chevron.down", side: 22) { page = .task(number + 1) }
                            .disabled(transcript?.sections[number + 1] == nil)
                            .opacity(transcript?.sections[number + 1] == nil ? 0.35 : 1)
                    }.padding(.horizontal, 10).padding(.top, 6)
                    conversation(number: number).id(number)
                }
            }
        }
    }

    private func tab(_ title: String, page target: Page) -> some View {
        let selected = target == .timeline ? page == .timeline : page != .timeline
        return Button { page = target } label: {
            Text(title).fontWeight(.medium).padding(.horizontal, 7).padding(.vertical, 5)
                .foregroundStyle(selected ? .primary : .secondary)
        }
        .buttonStyle(HoverButtonStyle(active: selected))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    @ViewBuilder private func conversation(number: Int? = nil) -> some View {
        if let transcript, let number, let section = transcript.sections[number] {
            SubagentTranscript(agent: agent, turns: Array(transcript.turns[section.turns]), cwd: cwd, error: error,
                               showsActivity: number == agent.assignments.count)
        } else if number != nil || (transcript?.turns.isEmpty == true && !agent.active) || (transcript == nil && error != nil) {
            Text(error ?? "No transcript is available for this task.")
                .foregroundStyle(.secondary).padding(16).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        } else {
            SubagentTranscript(agent: agent, turns: transcript?.turns, cwd: cwd, error: error)
        }
    }
}
