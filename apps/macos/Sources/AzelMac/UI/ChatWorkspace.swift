import AppKit
import SwiftUI

struct ChatWorkspace: View {
    @Environment(DesktopPreferences.self) private var prefs
    @Environment(DesktopStore.self) private var store
    @Environment(DesktopNavigation.self) private var navigation

    @Environment(\.desktopMotion) private var motion
    let inspector: InspectorNavigation
    @State private var fraction: CGFloat = 0.5
    @State private var startFraction: CGFloat?

    var body: some View {
        GeometryReader { bounds in
            let width = bounds.size.width
            let docked = inspector.pages.visible
            let focused = docked && (inspector.pages.maximized || width < 720)
            let rightWidth = focused ? width : min(max(324, width * fraction), max(324, width - 365))
            let chatWidth = docked && !focused ? width - rightWidth - 1 : width
            ZStack(alignment: .trailing) {
                // Keep the same transcript and editor alive behind a full-width inspector.
                // Resolve the new text width once, outside the panel's transition.
                conversation(width: chatWidth, height: bounds.size.height, obscured: focused)
                    .frame(width: chatWidth)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .opacity(focused ? 0 : 1)
                    .disabled(focused)
                    .allowsHitTesting(!focused)
                    .accessibilityHidden(focused)
                HStack(spacing: 0) {
                    if docked {
                        if !focused { resizeHandle(width: width, right: rightWidth) }
                        ConversationInspector(navigation: inspector, canExpand: width >= 720)
                            .id(store.selected?.id)
                            .frame(width: rightWidth)
                            .transition(.opacity)
                    }
                }
                // On close the chat immediately uses this space. Keeping
                // an outgoing panel over it clips the editor and transcript.
                .animation(docked ? motion : nil, value: docked)
            }
            .onChange(of: navigation.revealComposer, initial: true) {
                guard navigation.revealComposer else { return }
                navigation.revealComposer = false
                guard focused else { return }
                inspector.pages.maximized = false
                if width < 720 { inspector.pages.visible = false }
            }
        }
        .environment(\.openTranscriptFile, { inspector.open(.file($0)) })
        .environment(\.openTranscriptAgent, { inspector.open(.agents, agent: $0) })
        .onChange(of: store.activity.agents.isEmpty && !store.loading, initial: true) { _, empty in
            if empty { inspector.pages.close(.agents) }
        }
    }

    private func resizeHandle(width: CGFloat, right: CGFloat) -> some View {
        Rectangle().fill(PanelColor.line).frame(width: 1).overlay {
            Color.clear.frame(width: 8).contentShape(Rectangle())
                .onHover { inside in if inside { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() } }
                .gesture(DragGesture(coordinateSpace: .global)
                    .onChanged { value in
                        guard width > 0 else { return }
                        let start = startFraction ?? right / width
                        startFraction = start
                        fraction = min(1 - 365 / width, max(324 / width, start - value.translation.width / width))
                    }.onEnded { _ in startFraction = nil })
                .onTapGesture(count: 2) { fraction = 0.5 }
        }.zIndex(1)
    }

    private func conversation(width: CGFloat, height: CGFloat, obscured: Bool) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                if let selected = store.selected {
                    if let project = store.currentProject {
                        ProjectGlyph(project: project).azelHelp(project.name).accessibilityLabel(project.name)
                    }
                    Text(selected.title).lineLimit(1).font(DesktopFont.font(size: 13, weight: .medium))
                        .azelHelp(selected.title)
                }
                Spacer()
                HistoryLoadingIndicator()
                if store.selected != nil {
                    ConversationActions()
                }
                Button { inspector.summaryVisible.toggle() } label: {
                    InspectorMark.details.frame(width: 28, height: 28)
                }.buttonStyle(HoverButtonStyle(active: inspector.summaryVisible, radius: 14))
                    .accessibilityLabel("Conversation details").azelHelp("Conversation details")
                if !inspector.pages.visible {
                    SymbolButton(title: "Show details pane", symbol: "sidebar.right", side: 28) { inspector.pages.toggleVisibility() }
                }
            }.padding(.horizontal, 10).frame(height: 40)
            VStack(spacing: 0) {
                if let notice = store.notice {
                    HStack {
                        Image(systemName: "exclamationmark.circle")
                        let message = Text(notice).font(DesktopFont.callout).textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        ViewThatFits(in: .vertical) {
                            message
                            ScrollView { message }
                        }.frame(maxHeight: height < 600 && store.approval != nil ? 32 : 48, alignment: .topLeading).fixedSize(horizontal: false, vertical: true)
                        SymbolButton(title: "Dismiss message", symbol: "xmark", side: 24) { store.notice = nil }
                    }
                    .padding(8).background(PanelColor.strip, in: RoundedRectangle(cornerRadius: 10))
                    .padding(.horizontal, 20).frame(maxWidth: 790)
                }

                ConversationContent()
                // Fade in the first request only. Keeping an outgoing card
                // alive can put its instructions over a new set of buttons.
                VStack(spacing: 0) {
                    if let prompt = store.approval {
                        ApprovalCard(prompt: prompt, detailHeight: height < 600 ? 90 : 190)
                            .id(prompt.id).padding(.horizontal, 20).frame(maxWidth: 776)
                            .transition(.opacity)
                    }
                }
                .animation(store.approval == nil ? nil : motion, value: store.approval != nil)
                .layoutPriority(1)
                ComposerView(windowHeight: height)
                    .padding(.horizontal, 20).padding(.top, 8).padding(.bottom, 16)
                    .frame(maxWidth: 776)
            }
            .padding(.trailing, inspector.summaryVisible && width >= 980 && width < 1360 ? 300 : 0)
            .overlay(alignment: .topTrailing) {
                if inspector.summaryVisible && !obscured {
                    InspectorSummary(navigation: inspector)
                        .workspaceEscape { inspector.summaryVisible = false }
                        .panelSurface().padding(.trailing, 7).padding(.top, 6)
                        .transition(.scale(scale: 0.98, anchor: .topTrailing).combined(with: .opacity))
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity).background(PanelColor.canvas)
    }
}

/// The transcript, or the greeting of an empty chat. Its own view, because it reads the messages,
/// which change with every streamed update, while the rest of the conversation column does not.
private struct ConversationContent: View {
    @Environment(DesktopStore.self) private var store
    @Environment(\.desktopMotion) private var motion

    var body: some View {
        if store.turns.isEmpty && !store.busy && !store.loading {
            let greeting = VStack(spacing: 18) {
                OrbitLogo().foregroundStyle(.primary)
                Text(store.currentProject.map { "What should we build in \($0.name)?" } ?? "What should we build?")
                    .font(DesktopFont.font(size: 25, weight: .regular))
                    .multilineTextAlignment(.center).padding(.horizontal, 16)
                    .id(store.currentProject?.id).transition(.opacity)
            }.animation(motion, value: store.currentProject?.id)
            ViewThatFits(in: .vertical) {
                // Opening the thumbnail strip grows the composer upward.
                // Keep the greeting stationary while there is room for both.
                greeting.padding(.top, store.attachments.isEmpty ? 0 : ComposerImageStrip.side + 7)
                greeting
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            TranscriptView()
                .id(store.selected?.id)
                .transition(.identity)
        }
    }
}

/// A spinner beside the title while a chat that already shows messages rereads its history.
/// An empty transcript draws its own skeleton instead.
private struct HistoryLoadingIndicator: View {
    @Environment(DesktopStore.self) private var store

    var body: some View {
        if store.loading && !store.turns.isEmpty { ProgressView().controlSize(.small).accessibilityLabel("Loading chats") }
    }
}
