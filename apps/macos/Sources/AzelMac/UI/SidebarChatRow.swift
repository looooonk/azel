import AppKit
import SwiftUI

struct ChatRow: View {
    @Environment(DesktopStore.self) private var store
    @Environment(DesktopPreferences.self) private var prefs
    let session: DesktopSession
    var preview = false
    @State private var actions = false
    @State private var moving = false

    private var project: DesktopProject? {
        guard let id = session.projectID else { return nil }
        return store.projects.first { $0.id == id }
    }

    var body: some View {
        ChatRowButton(session: session, preview: preview, project: preview ? project : nil)
        .azelHoverPanel(edge: .beside, popup: actions) {
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text(session.title).lineLimit(2)
                    Spacer(minLength: 6)
                    if session.updatedAt.timeIntervalSince1970 > 0 {
                        TimelineView(.periodic(from: session.updatedAt, by: 60)) { tick in
                            Text(Self.elapsed(since: session.updatedAt, at: tick.date))
                                .foregroundStyle(.secondary).fixedSize()
                                .accessibilityLabel("Updated \(session.updatedAt.formatted())")
                        }
                    }
                }
                HStack(spacing: 5) {
                    BrandMark.harness(session.harness, size: 12)
                    Text(session.harness.title).fixedSize()
                    if let project {
                        Text("·")
                        ProjectGlyph(project: project)
                        Text(project.name).lineLimit(1)
                    }
                }.foregroundStyle(.secondary)
                if !session.cwd.isEmpty { Label(shortPath(session.cwd), systemImage: "folder").foregroundStyle(.secondary).lineLimit(1) }
            }.font(DesktopFont.font(size: 12)).padding(10).frame(width: 300).panelSurface()
        }
        .onSecondaryClick { moving = false; actions = true }
        .accessibilityAction(named: prefs.isPinned(session.id) ? "Unpin chat" : "Pin chat") { prefs.togglePin(session.id) }
        .accessibilityAction(named: "Archive chat") { if !session.active { store.archive([session.id]) } }
        .accessibilityAction(named: "Chat actions") { moving = false; actions = true }
        .azelPopup(isPresented: $actions, edge: .beside) {
            VStack(spacing: 1) {
                if moving {
                    SelectRow(title: "No project", selected: session.projectID == nil) { store.assign(session, to: nil); actions = false }
                    PopupScrollView(limit: 250) {
                        VStack(spacing: 1) {
                            ForEach(store.projects) { project in
                                SelectRow(title: project.name, selected: session.projectID == project.id) {
                                    store.assign(session, to: project); actions = false
                                }
                            }
                        }
                    }.scrollIndicators(.hidden)
                } else {
                    SelectRow(title: prefs.isPinned(session.id) ? "Unpin" : "Pin", symbol: "pin") { prefs.togglePin(session.id); actions = false }
                    SelectRow(title: "Move to project", symbol: "folder") { moving = true }
                    SelectRow(title: "Copy chat title", symbol: "doc.on.doc") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(session.title, forType: .string)
                        actions = false
                    }
                    SelectRow(title: "Archive chat", symbol: "archivebox") { store.archive([session.id]); actions = false }.disabled(session.active || !store.canArchive(session.id))
                }
            }.padding(5).frame(width: 200)
        }
        .draggable(session.id)
        .dropDestination(for: String.self) { ids, point in
            guard let first = ids.first, store.sessions.contains(where: { $0.id == first }) else { return false }
            prefs.sidebarOptions.move(first, relativeTo: session.id, placement: point.y < (preview ? 22 : 14) ? .before : .after, among: store.sessions)
            return true
        }
    }

    static func elapsed(since date: Date, at now: Date) -> String {
        let seconds = now.timeIntervalSince(date)
        guard seconds >= 60 else { return "now" }
        return Duration.seconds(seconds).formatted(.units(allowed: [.weeks, .days, .hours, .minutes], width: .narrow,
                                                          maximumUnitCount: 1, fractionalPart: .hide(rounded: .down)))
    }
}

struct InputRequestMark: View {
    let prompt: ApprovalPrompt

    var body: some View {
        let question = prompt.form != nil
        let label = question ? "Answer needed" : "Permission needed"
        Image(systemName: question ? "questionmark.bubble.fill" : "lock.shield.fill")
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(question ? Color.blue : Color.orange)
            .accessibilityLabel(label)
            .azelHelp(label)
    }
}

/// Marks a chat whose turn finished while it wasn't open, in the place of the spinner that ran during the turn.
struct UnreadDot: View {
    @Environment(DesktopPreferences.self) private var prefs

    var body: some View {
        Circle().fill(prefs.accent).frame(width: 7, height: 7)
            // The mini spinner's footprint, so the dot replaces it without moving the row's text.
            .frame(width: 10, height: 10)
            .accessibilityLabel("Unread")
    }
}

/// Updating the pointer only changes the button label and its action area.
/// Leave the drag target, preview and context menu attached to the row.
private struct ChatRowButton: View {
    @Environment(DesktopStore.self) private var store
    @Environment(DesktopNavigation.self) private var navigation
    @Environment(DesktopPreferences.self) private var prefs
    @State private var hover = false
    private let markSize: CGFloat = 12
    private let spacing: CGFloat = 6
    let session: DesktopSession
    let preview: Bool
    let project: DesktopProject?

    var body: some View {
        Button { navigation.visit(session, store: store) } label: {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: spacing) {
                    BrandMark.harness(session.harness, size: markSize).foregroundStyle(.secondary)
                    SessionTitle(session: session)
                    Spacer(minLength: 0)
                    if preview, let project {
                        Text(project.name).font(DesktopFont.callout).foregroundStyle(.secondary).lineLimit(1)
                    }
                    if let prompt = store.pendingPrompt(for: session) { InputRequestMark(prompt: prompt) }
                    else if !hover, session.active { LoadingOrbit(compact: true) }
                    else if !hover, store.unread.contains(session.id) { UnreadDot() }
                    else if !hover, prefs.isPinned(session.id) { Image(systemName: "pin").font(.caption2).foregroundStyle(.secondary) }
                }
                if preview, !session.preview.isEmpty {
                    HStack(spacing: spacing) {
                        Color.clear.frame(width: markSize, height: 1)
                        Text(session.preview).font(DesktopFont.caption).foregroundStyle(.secondary).lineLimit(2)
                    }
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
                .padding(.leading, 9).padding(.trailing, hover ? 48 : 9).frame(minHeight: preview ? 45 : 29)
        }
        .buttonStyle(HoverButtonStyle(active: store.selected?.id == session.id))
        .accessibilityValue(session.harness.title)
        .overlay(alignment: .trailing) {
            if hover {
                HStack(spacing: 0) {
                    SymbolButton(title: prefs.isPinned(session.id) ? "Unpin chat" : "Pin chat", symbol: "pin", side: 22) {
                        prefs.togglePin(session.id)
                    }
                    SymbolButton(title: "Archive chat", symbol: "archivebox", side: 22) {
                        store.archive([session.id])
                    }.disabled(session.active || !store.canArchive(session.id))
                }.transition(.identity)
            }
        }
        .disabled(!store.canChangeChat)
        .onHover { hover = $0 }
    }
}
