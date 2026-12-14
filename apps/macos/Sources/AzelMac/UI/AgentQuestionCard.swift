import SwiftUI

struct AgentQuestionCard: View {
    @Environment(DesktopStore.self) private var store
    let prompt: ApprovalPrompt
    @Bindable var form: QuestionForm
    @State private var fieldsHeight: CGFloat = 240
    @State private var viewport: CGFloat = 240

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label(prompt.title, systemImage: "questionmark.bubble").font(DesktopFont.callout)
                Spacer()
                if form.questions.count > 1 {
                    Text("\(form.index + 1) of \(form.questions.count)").font(DesktopFont.caption)
                }
            }.foregroundStyle(.secondary)
            // Keep one editor alive when wrapping pushes its fields past the viewport.
            // A ViewThatFits fallback replaces the focused field at that boundary.
            ScrollViewReader { scroll in
                ScrollView {
                    fields.onGeometryChange(for: CGFloat.self) { $0.size.height } action: { fieldsHeight = ceil($0) }
                }
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { viewport = $0 }
                .onChange(of: form.note) { _, note in
                    if !note.isEmpty { scroll.scrollTo(form.current.id, anchor: .bottom) }
                }
            }
            // Fit short questions while retaining scrolling for long ones and small windows.
            .frame(minHeight: 38, maxHeight: min(fieldsHeight, form.current.options.isEmpty ? 120 : 240), alignment: .topLeading)
            HStack(spacing: 6) {
                Button("Dismiss") { store.answer(prompt.id, choice: "decline") }
                Spacer()
                if form.index > 0 { Button("Back") { form.index -= 1 } }
                Button(form.index + 1 == form.questions.count ? "Send answer" : "Next") {
                    if form.index + 1 < form.questions.count { form.index += 1 }
                    else { store.answer(prompt.id, choice: "submit") }
                }
                .buttonStyle(QuestionActionStyle(primary: true))
                .disabled(form.answers(for: form.current).isEmpty)
            }.buttonStyle(QuestionActionStyle())
        }.disabled(waitingForDelivery)
    }

    // Allow growth until the workspace constrains the scroll view.
    private var answerLines: Int {
        if viewport >= fieldsHeight { return 4 }
        return max(1, min(4, Int((viewport - 40) / 17)))
    }

    private var waitingForDelivery: Bool {
        if case .assistant = prompt.source { return store.sending || store.submitting || store.loading }
        return false
    }

    private var fields: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(form.current.title).font(DesktopFont.headline)
                .fixedSize(horizontal: false, vertical: true).textSelection(.enabled).padding(.bottom, 3)
            ForEach(form.current.options) { option in
                let checked = form.selected(option.label)
                Button { form.select(option.label) } label: {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Image(systemName: form.current.multiSelect
                              ? (checked ? "checkmark.square.fill" : "square")
                              : (checked ? "largecircle.fill.circle" : "circle"))
                            .foregroundStyle(checked ? PanelColor.accent : PanelColor.secondaryInk)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(option.label).font(DesktopFont.callout)
                            if !option.detail.isEmpty {
                                Text(option.detail).font(DesktopFont.callout).foregroundStyle(.secondary)
                            }
                        }.fixedSize(horizontal: false, vertical: true)
                    }.frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 6).padding(.vertical, 4).contentShape(Rectangle())
                }.buttonStyle(HoverButtonStyle(active: checked)).accessibilityAddTraits(checked ? .isSelected : [])
            }
            if form.current.allowsText {
                QuestionAnswerField(placeholder: form.current.options.isEmpty ? "Your answer" : "Write another answer",
                                    isSecret: form.current.isSecret, text: $form.note, lines: answerLines)
                    .padding(.top, 3).id(form.current.id)
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct QuestionAnswerField: View {
    let placeholder: String
    let isSecret: Bool
    @Binding var text: String
    let lines: Int
    @FocusState private var focused: Bool

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        let prompt = Text(placeholder).foregroundColor(PanelColor.tertiaryInk)
        Group {
            if isSecret { SecureField(placeholder, text: $text, prompt: prompt) }
            else { TextField(placeholder, text: $text, prompt: prompt, axis: .vertical).lineLimit(1...lines) }
        }
        .textFieldStyle(.plain).font(DesktopFont.callout)
        .foregroundStyle(PanelColor.ink).tint(PanelColor.accent)
        .focused($focused).focusEffectDisabled()
        .padding(.horizontal, 10).padding(.vertical, 7)
        .background { shape.fill(PanelColor.raised).onTapGesture { focused = true } }
        .overlay { shape.strokeBorder(focused ? PanelColor.accent : PanelColor.line).allowsHitTesting(false) }
        .accessibilityLabel(placeholder)
    }
}

private struct QuestionActionStyle: ButtonStyle {
    var primary = false
    @Environment(\.isEnabled) private var enabled
    @Environment(\.desktopMotion) private var motion
    @State private var hovered = false

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
        let fill = primary ? PanelColor.ink : PanelColor.hover
        return configuration.label
            .font(DesktopFont.callout.weight(.medium))
            .foregroundStyle(primary ? PanelColor.canvas : PanelColor.secondaryInk)
            .padding(.horizontal, 11).frame(height: 26)
            .background(primary || hovered || configuration.isPressed ? fill : .clear, in: shape)
            .contentShape(shape)
            .opacity(enabled ? 1 : 0.38)
            .opacity(configuration.isPressed ? 0.70 : 1)
            .opacity(primary && hovered ? 0.88 : 1)
            .animation(motion, value: hovered)
            .onHover { hovered = $0 }
    }
}
