import Foundation

/// A picker and a preview tree should agree about what's a folder. The URL
/// returned by enumeration describes a symlink itself, even for a directory
/// target. Keep the link's path when navigating through it.
struct DirectoryEntry: Identifiable, Equatable {
    let url: URL
    let directory: Bool
    let name: String
    var id: URL { url }

    static func list(_ folder: URL, includeFiles: Bool = true, includeHidden: Bool = true) async throws -> [Self] {
        let task = Task.detached(priority: .userInitiated) {
            let manager = FileManager.default
            let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey]
            let target = folder.resolvingSymlinksInPath()
            let throughLink = folder.path != target.path
            let urls = try manager.contentsOfDirectory(at: target, includingPropertiesForKeys: Array(keys),
                                                       options: includeHidden ? [] : .skipsHiddenFiles)
            var result: [Self] = []
            if includeFiles { result.reserveCapacity(urls.count) }
            for url in urls {
                try Task.checkCancellation()
                let flags = try? url.resourceValues(forKeys: keys)
                var directory = flags?.isDirectory ?? url.hasDirectoryPath
                if flags?.isSymbolicLink == true {
                    var target: ObjCBool = false
                    directory = manager.fileExists(atPath: url.path, isDirectory: &target) && target.boolValue
                }
                guard directory || includeFiles else { continue }
                let name = url.lastPathComponent
                let path = throughLink || directory != url.hasDirectoryPath
                    ? folder.appendingPathComponent(name, isDirectory: directory) : url
                result.append(Self(url: path, directory: directory, name: name))
            }
            try result.sort {
                try Task.checkCancellation()
                if $0.directory != $1.directory { return $0.directory }
                return $0.name.localizedStandardCompare($1.name) == .orderedAscending
            }
            return result
        }
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }
}
