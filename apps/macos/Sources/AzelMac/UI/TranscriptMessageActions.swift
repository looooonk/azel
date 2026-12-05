import AppKit
import AVFoundation
import CryptoKit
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
        var urls = Set<URL>()
        return (linkedAssets + turnAssets).filter {
            guard let url = $0.destination(cwd: cwd) else { return false }
            return urls.insert(url).inserted
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            TranscriptMarkdown(text: message.text, cwd: cwd)
            let assets = allOutputs
            if !assets.isEmpty { AssetCards(assets: assets, cwd: cwd) }
            if lastReply && !message.text.isEmpty {
                MessageActions(message: message)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .task(id: message.text) {
            guard message.text.contains("](") || message.text.contains("][") || message.text.contains("<http") ||
                    message.text.contains("https://docs.google.com/") else { linkedAssets = []; return }
            let assets = await Task.detached(priority: .utility) {
                var collector = OutputLinkCollector(cwd: cwd)
                collector.visit(Document(parsing: message.text))
                return collector.assets
            }.value
            if !Task.isCancelled { linkedAssets = assets }
        }
    }
}

private struct MessageActions: View {
    let message: ChatMessage
    @State private var copied = false
    @State private var speaking = false
    @State private var speech: AVSpeechSynthesizer?

    var body: some View {
        HStack(spacing: 2) {
            SymbolButton(title: "Copy message", symbol: copied ? "checkmark" : "square.on.square", side: 23) {
                copy(message.text); copied = true
            }
            PopupButton(title: "Rate response") {
                Image(systemName: "hand.thumbsup").frame(width: 22, height: 23)
            } rows: { dismiss in
                ForEach(["Helpful", "Unhelpful"], id: \.self) { rating in
                    SelectRow(title: rating,
                              symbol: UserDefaults.standard.string(forKey: feedbackKey) == rating ? "checkmark" :
                                (rating == "Helpful" ? "hand.thumbsup" : "hand.thumbsdown")) {
                        UserDefaults.standard.set(rating, forKey: feedbackKey); dismiss()
                    }
                }
            }.accessibilityHint("Saved on this Mac")
            SymbolButton(title: speaking && speech?.isSpeaking == true ? "Stop reading" : "Read aloud", symbol: "speaker.wave.2", side: 23) {
                if let speech, speech.isSpeaking { speech.stopSpeaking(at: .immediate); speaking = false }
                else {
                    let reader = speech ?? AVSpeechSynthesizer()
                    speech = reader; speaking = true
                    reader.speak(AVSpeechUtterance(string: message.text))
                }
            }
            PopupButton(title: "More message actions") {
                Image(systemName: "ellipsis").frame(width: 23, height: 23)
            } rows: { dismiss in
                SelectRow(title: "Copy Markdown", symbol: "doc.on.doc") { copy(message.text); dismiss() }
                SelectRow(title: "Copy plain text", symbol: "text.alignleft") {
                    let text = (try? AttributedString(markdown: message.text))?.characters
                    copy(text.map(String.init) ?? message.text); dismiss()
                }
            }
        }
        .foregroundStyle(.secondary)
        .onDisappear { speech?.stopSpeaking(at: .immediate) }
    }

    private var feedbackKey: String {
        let input = Data((message.id + "\u{0}" + message.text).utf8)
        return "message-feedback." + SHA256.hash(data: input).map { String(format: "%02x", $0) }.joined()
    }
    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}
