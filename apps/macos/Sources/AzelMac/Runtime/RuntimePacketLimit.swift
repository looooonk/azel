import Foundation

/// The client must finish a request even when it cannot keep the response.
/// Keep only the envelope while draining to the next newline. Both helpers
/// put the ID first on successful replies. Errors may serialize it last.
struct RuntimePacketLimit: LocalizedError {
    static let bytes = 64 * 1024 * 1024
    static let notification = "desktop/oversizedPacket"

    static var explanation: String {
        "A runtime message exceeded the \(Self.bytes / 1_048_576) MiB limit."
    }

    var errorDescription: String? { Self.explanation }

    private let prefix: String
    private var suffix: [UInt8]

    init(_ data: Data) {
        prefix = String(decoding: data.prefix(512), as: UTF8.self)
        suffix = Array(data.suffix(128))
    }

    mutating func append(_ bytes: ArraySlice<UInt8>) {
        let last = bytes.suffix(128)
        suffix.removeFirst(max(0, suffix.count + last.count - 128))
        suffix.append(contentsOf: last)
    }

    /// Only recognize a top-level response envelope. Request IDs in server
    /// approvals and item IDs nested in notifications can collide with ours.
    var failure: JSONObject {
        if let match = prefix.firstMatch(of: #/^\s*\{\s*"id"\s*:\s*([0-9]+)\s*,\s*"(?:result|error)"\s*:/#),
           let id = Int(match.1) {
            return ["id": id, "error": self]
        }
        if prefix.firstMatch(of: #/^\s*\{\s*"(?:result|error)"\s*:/#) != nil,
           let match = String(decoding: suffix, as: UTF8.self).firstMatch(of: #/,\s*"id"\s*:\s*([0-9]+)\s*\}\s*$/#),
           let id = Int(match.1) {
            return ["id": id, "error": self]
        }

        var notice: JSONObject = ["method": Self.notification]
        // A server request needs an error reply of its own. Never treat it
        // as a response or show an approval with truncated parameters.
        if let end = prefix.firstMatch(of: #/,\s*"params"\s*:/#)?.range.lowerBound,
           let fields = try? JSONSerialization.jsonObject(with: Data((prefix[..<end] + "}").utf8)) as? JSONObject,
           fields["method"] is String, let id = fields["id"], id is String || id is Int {
            notice["id"] = id
        }
        return notice
    }
}
