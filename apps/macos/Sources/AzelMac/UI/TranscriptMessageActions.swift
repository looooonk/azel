import AppKit
import AVFoundation
import SwiftUI

struct TranscriptResponse: View {
    @Environment(\.streamingReplyID) private var streamingReplyID
    @Environment(DesktopPreferences.self) private var prefs
    let message: ChatMessage
    let cwd: String
    let lastReply: Bool
    var turnAssets: [TranscriptAsset] = []
    @State private var scanner: OutputLinks.Scanner?
    @State private var linked: (id: String, assets: [TranscriptAsset])?
    private struct Lookup: Equatable {
        let id: String
        let links: OutputLinks
    }

    private var allOutputs: [TranscriptAsset] {
        let linkedAssets = linked?.id == message.id ? linked?.assets ?? [] : []
        if turnAssets.isEmpty { return linkedAssets }
        var seen = Set<String>()
        return (linkedAssets + turnAssets).filter { asset in
            let identity = asset.destination(cwd: cwd)?.absoluteString ?? asset.id
            return seen.insert(identity).inserted
        }
    }

    var body: some View {
        let search = OutputLinks(text: message.text, cwd: cwd)
        VStack(alignment: .leading, spacing: 8) {
            StreamingReplyLayout(replyID: streamingReplyID == message.id ? message.id : nil,
                                 textSize: prefs.textSize) {
                TranscriptMarkdown(text: message.text, cwd: cwd, rendersFileCitations: true)
                    .environment(\.transcriptMessageID, message.id)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            let assets = allOutputs
            if !assets.isEmpty { AssetCards(assets: assets, cwd: cwd).id(message.id) }
            if lastReply && !message.text.isEmpty {
                MessageActions(message: message, cwd: cwd)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .task(id: Lookup(id: message.id, links: search), priority: .utility) {
            guard !Task.isCancelled else { return }
            guard search.mayHaveLinks else {
                if scanner != nil { scanner = nil }
                if linked != nil { linked = nil }
                return
            }
            let reader = scanner ?? OutputLinks.Scanner()
            if scanner == nil { scanner = reader }
            let assets = await reader.collect(search)
            guard !Task.isCancelled else { return }
            if assets.isEmpty {
                if linked != nil { linked = nil }
            } else if linked?.assets != assets || linked?.id != message.id {
                linked = (message.id, assets)
            }
        }
    }
}

struct CopyMessageButton: View {
    let text: String
    @State private var copied = false
    let messageID: String

    var body: some View {
        SymbolButton(title: "Copy message", symbol: copied ? "checkmark" : "square.on.square", side: 23) {
            copyMessageText(text)
            copied = true
        }
        .onChange(of: messageID) { copied = false }
        .task(id: copied) {
            guard copied else { return }
            do { try await Task.sleep(for: .seconds(1.2)); copied = false } catch {}
        }
    }
}

func copyMessageText(_ text: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(text, forType: .string)
}

private struct MessageActions: View {
    let message: ChatMessage
    let cwd: String
    @StateObject private var speech = ResponseSpeech()
    @State private var menuMessage: String?

    var body: some View {
        HStack(spacing: 2) {
            CopyMessageButton(text: message.text, messageID: message.id)
            SymbolButton(title: speech.speaking ? "Stop reading" : "Read aloud", symbol: "speaker.wave.2", side: 23) {
                if speech.speaking { speech.stop() } else { speech.read(plainText) }
            }
            // A reused row can keep the button but must close the old menu.
            let presented = Binding(get: { menuMessage == message.id },
                                    set: { menuMessage = $0 ? message.id : nil })
            PopupButton(title: "More message actions", presentation: presented) {
                Image(systemName: "ellipsis").frame(width: 23, height: 23)
            } rows: { dismiss in
                SelectRow(title: "Copy Markdown", symbol: "doc.on.doc") { copyMessageText(message.text); dismiss() }
                SelectRow(title: "Copy plain text", symbol: "text.alignleft") {
                    copyMessageText(plainText); dismiss()
                }
            }
        }
        .foregroundStyle(.secondary)
        .onChange(of: message.id) {
            menuMessage = nil
            speech.stop()
        }
        .onDisappear { speech.stop() }
    }

    private var plainText: String {
        TranscriptPlainText.render(message.text, cwd: cwd)
    }
}


@MainActor
private final class ResponseSpeech: NSObject, ObservableObject, AVSpeechSynthesizerDelegate {
    @Published private(set) var speaking = false
    private var reader: AVSpeechSynthesizer?

    func read(_ text: String) {
        let reader = reader ?? AVSpeechSynthesizer()
        self.reader = reader
        reader.delegate = self
        speaking = true
        reader.speak(AVSpeechUtterance(string: text))
    }

    func stop() {
        reader?.stopSpeaking(at: .immediate)
        if speaking { speaking = false }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor in self.speaking = self.reader?.isSpeaking == true }
    }
}
