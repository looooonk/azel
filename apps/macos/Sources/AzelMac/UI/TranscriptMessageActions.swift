import AppKit
import AVFoundation
import Markdown
import SwiftUI

/// Only document destinations become output cards. Ordinary citations remain inline links.
private struct OutputLinkCollector: MarkupWalker {
    var assets: [TranscriptAsset] = []
    let cwd: String

    mutating func visitLink(_ link: Markdown.Link) {
        guard let raw = link.destination else { return }
        let asset = TranscriptAsset(address: raw)
        guard asset.isOutputDocument(cwd: cwd), !assets.contains(where: { $0.address == raw }) else { return }
        var output = asset
        if asset.destination(cwd: cwd)?.isFileURL == false { output.title = link.plainText }
        assets.append(output)
    }
}

struct TranscriptResponse: View {
    let message: ChatMessage
    let cwd: String
    let lastReply: Bool
    var turnAssets: [TranscriptAsset] = []
    @State private var linkedAssets: [TranscriptAsset] = []

    private var allOutputs: [TranscriptAsset] {
        var seen = Set<String>()
        return (linkedAssets + turnAssets).filter { asset in
            let identity = asset.destination(cwd: cwd)?.absoluteString ?? asset.id
            return seen.insert(identity).inserted
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            TranscriptMarkdown(text: message.text, cwd: cwd, rendersFileCitations: true)
            let assets = allOutputs
            if !assets.isEmpty { AssetCards(assets: assets, cwd: cwd) }
            if lastReply && !message.text.isEmpty {
                MessageActions(message: message)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .task(id: message.text) {
            // The streaming reply runs this on every update, so compare bytes rather than characters.
            let text = message.text
            guard text.containsBytes("](") || text.containsBytes("][") || text.containsBytes("<http") ||
                    text.containsBytes("https://docs.google.com/") else { linkedAssets = []; return }
            let assets = await Task.detached(priority: .utility) {
                var collector = OutputLinkCollector(cwd: cwd)
                collector.visit(Document(parsing: message.text))
                return collector.assets
            }.value
            if !Task.isCancelled { linkedAssets = assets }
        }
    }
}

struct CopyMessageButton: View {
    let text: String
    @State private var copied = false

    var body: some View {
        SymbolButton(title: "Copy message", symbol: copied ? "checkmark" : "square.on.square", side: 23) {
            copyMessageText(text)
            copied = true
        }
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
    @StateObject private var speech = ResponseSpeech()

    var body: some View {
        HStack(spacing: 2) {
            CopyMessageButton(text: message.text)
            SymbolButton(title: speech.speaking ? "Stop reading" : "Read aloud", symbol: "speaker.wave.2", side: 23) {
                if speech.speaking { speech.stop() } else { speech.read(plainText) }
            }
            PopupButton(title: "More message actions") {
                Image(systemName: "ellipsis").frame(width: 23, height: 23)
            } rows: { dismiss in
                SelectRow(title: "Copy Markdown", symbol: "doc.on.doc") { copyMessageText(message.text); dismiss() }
                SelectRow(title: "Copy plain text", symbol: "text.alignleft") {
                    copyMessageText(plainText); dismiss()
                }
            }
        }
        .foregroundStyle(.secondary)
        .onDisappear { speech.stop() }
    }

    private var plainText: String {
        let parsed = try? AttributedString(markdown: message.text)
        return parsed.map { String($0.characters) } ?? message.text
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
        speaking = false
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor in self.speaking = self.reader?.isSpeaking == true }
    }
}
