import Foundation

/// A read becomes both a file in the transcript and a link in the Workspace
/// inspector. Resolve its path once, even when replaying thousands of calls.
struct CommandActions {
    let actions: [JSONObject]
    private(set) var assets: [TranscriptAsset] = []

    init(_ item: JSONObject, cwd: String? = nil, record: (URL) -> Void = { _ in }) {
        actions = item["commandActions"] as? [JSONObject] ?? []
        guard !actions.isEmpty else { return }
        let directory = item["cwd"] as? String
        let root = directory ?? cwd
        for action in actions where action["type"] as? String == "read" {
            guard let path = action["path"] as? String else { continue }
            // A tool supplies a filename. Avoid asking today's filesystem
            // whether an old read was a directory.
            let url: URL?
            let absolute = path.hasPrefix("/")
            if absolute {
                url = URL(fileURLWithPath: path, isDirectory: path.hasSuffix("/"))
            } else if let root {
                let base = URL(fileURLWithPath: root, isDirectory: true)
                url = URL(fileURLWithPath: path, isDirectory: path.hasSuffix("/"), relativeTo: base).standardizedFileURL
            } else {
                url = nil
            }
            if let url, !path.isEmpty, absolute || root?.hasPrefix("/") == true {
                record(url)
            }

            // Without an explicit command directory the asset remains
            // relative to its viewer, even if the inspector knows a cwd.
            let asset: TranscriptAsset
            if let url, directory != nil {
                let resolved = absolute ? url.standardizedFileURL : url
                asset = TranscriptAsset(address: resolved.absoluteString)
            } else {
                asset = .path(path)
            }
            if !asset.address.isEmpty, !assets.contains(where: { $0.id == asset.id }) { assets.append(asset) }
        }
    }
}
