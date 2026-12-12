import Foundation

/// Image I/O and TIFF conversion can each take many frames. Keep a
/// single decoder so pasting a group of screenshots doesn't also allocate
/// a full-size bitmap for every image at the same time.
private actor ImageImporter {
    static let shared = ImageImporter()

    func load(_ source: ComposerImageImport.Source) -> ComposerAttachment? {
        guard !Task.isCancelled else { return nil }
        return autoreleasepool {
            switch source {
            case .file(let url): return ComposerAttachment(url: url)
            case .paste(let data): return ComposerAttachment(data)
            }
        }
    }
}

/// A draft, its history entry and a pending send can share one import.
/// Neither changing chats nor removing an attachment can redirect its result.
@MainActor @Observable
final class ComposerImageImport {
    enum Source: Sendable {
        case file(URL)
        case paste(Data)
    }

    let task: Task<ComposerAttachment?, Never>
    private(set) var image: ComposerAttachment?
    private(set) var failed = false

    init(_ source: Source) {
        task = Task { await ImageImporter.shared.load(source) }
        Task { [weak self, task] in
            let image = await task.value
            self?.image = image
            self?.failed = image == nil
        }
    }

    deinit { task.cancel() }
}
