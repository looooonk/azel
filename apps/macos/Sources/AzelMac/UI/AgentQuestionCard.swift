import SwiftUI

struct AgentQuestionCard: View {
    @Environment(DesktopStore.self) private var store
    let prompt: ApprovalPrompt
    @Bindable var form: QuestionForm

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label(prompt.title, systemImage: "questionmark.bubble").font(DesktopFont.callout)
                Spacer()
                if form.questions.count > 1 {
                    Text("\(form.index + 1) of \(form.questions.count)").font(DesktopFont.caption)
                }
            }.foregroundStyle(.secondary)
            ViewThatFits(in: .vertical) {
                fields.fixedSize(horizontal: false, vertical: true)
                ScrollView { fields }.id(form.index)
            }.frame(maxHeight: 240, alignment: .topLeading).fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Dismiss") { store.answer(prompt.id, choice: "decline") }
                Spacer()
                if form.index > 0 { Button("Back") { form.index -= 1 } }
                Button(form.index + 1 == form.questions.count ? "Send answer" : "Next") {
                    if form.index + 1 < form.questions.count { form.index += 1 }
                    else { store.answer(prompt.id, choice: "submit") }
                }.disabled(form.answers(for: form.current).isEmpty)
            }.controlSize(.small)
        }.disabled(waitingForDelivery)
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
                let placeholder = form.current.options.isEmpty ? "Your answer" : "Write another answer"
                Group {
                    if form.current.isSecret { SecureField(placeholder, text: $form.note) }
                    else { TextField(placeholder, text: $form.note, axis: .vertical).lineLimit(1...4) }
                }.textFieldStyle(.roundedBorder).font(DesktopFont.callout).padding(.top, 3)
                    .accessibilityLabel(placeholder)
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}
