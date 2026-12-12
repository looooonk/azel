import Foundation

/// The inputs captured when the user presses Send. For the local message
/// the original image data is already available. Only the pipe writer needs
/// to turn the images into base64 URLs.
struct ComposerInput {
    let blocks: [JSONObject]
    let attachments: [ComposerAttachment]
    let mentions: [ComposerPlugin]

    init(blocks: [JSONObject]) {
        self.blocks = blocks
        attachments = []
        mentions = []
    }

    init(text: String, attachments: [ComposerAttachment], mentions: [ComposerPlugin]) {
        blocks = DesktopStore.turnInput(text, attachments: [])
        self.attachments = attachments
        self.mentions = mentions
    }

    var wireInput: [JSONObject] {
        blocks + attachments.map(\.input) + mentions.map(\.input)
    }

    func message(id: String) -> ChatMessage? {
        let images = attachments.compactMap(\.imageAsset)
        guard !images.isEmpty else { return ChatMessage.outgoing(id: id, input: wireInput) }
        let media = attachments.compactMap { attachment -> JSONObject? in
            if case .file = attachment.content { return attachment.input }
            return nil
        }
        return ChatMessage.outgoing(id: id, input: blocks + media + mentions.map(\.input), images: images)
    }
}
