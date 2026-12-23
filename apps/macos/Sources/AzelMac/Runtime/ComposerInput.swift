import Foundation

/// The inputs captured when the user presses Send. For the local message
/// the original image data is already available. Only the pipe writer needs
/// to turn the images into base64 URLs.
struct ComposerInput {
    private(set) var blocks: [JSONObject]

    private(set) var attachments: [ComposerAttachment]
    let mentions: [ComposerPlugin]

    func withAllocation(_ instruction: String) -> Self {
        var copy = self
        copy.blocks += DesktopStore.turnInput("[Azel allocation]\n" + instruction, attachments: [])
        return copy
    }

    /// Whether a bridged harness runs this as a slash command, which it only recognizes in a message of its own.
    func runsCommand(on harness: Harness) -> Bool {
        guard harness.bridged, let text = blocks.first?["text"] as? String else { return false }
        return text.range(of: #"^/[A-Za-z][\w:-]*(\s|$)"#, options: .regularExpression) != nil
    }

    init(blocks: [JSONObject]) {
        self.blocks = blocks
        attachments = []
        mentions = []
    }

    @MainActor init(text: String, attachments: [ComposerAttachment], mentions: [ComposerPlugin]) {
        blocks = DesktopStore.turnInput(text, attachments: [])
        self.attachments = attachments.map { $0.ready ?? $0 }
        self.mentions = mentions
    }

    var needsPreparation: Bool {
        attachments.contains {
            if case .preparing = $0.content { return true }
            return false
        }
    }

    @MainActor func prepared() async throws -> Self {
        guard needsPreparation else { return self }
        var copy = self
        for index in copy.attachments.indices {
            copy.attachments[index] = try await attachments[index].prepared()
        }
        return copy
    }

    func wireInput() throws -> [JSONObject] {
        try blocks + attachments.map { try $0.input() } + mentions.map(\.input)
    }

    @MainActor func message(id: String) -> ChatMessage? {
        guard !needsPreparation else { return nil }
        let images = attachments.compactMap(\.imageAsset)
        let media = attachments.compactMap { attachment -> JSONObject? in
            if case .file = attachment.content { return try? attachment.input() }
            return nil
        }
        return ChatMessage.outgoing(id: id, input: blocks + media + mentions.map(\.input), images: images.isEmpty ? nil : images)
    }
}
