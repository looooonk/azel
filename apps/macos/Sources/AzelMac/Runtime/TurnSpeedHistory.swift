import CryptoKit
import Foundation

/// A replay can reuse a positional turn ID (Antigravity) or omit timestamps. Match its request,
/// final reply and status before restoring a measurement. Only the digest goes on disk.
struct TurnSpeedRecord: Codable {
    let id: String
    let speed: OutputSpeed
    let durationMs: Int?
    let status: String
    let fingerprint: Data

    static func fingerprint(_ messages: ArraySlice<ChatMessage>) -> Data {
        var hash = SHA256()
        for text in [messages.first { $0.role == .user }?.text, messages.last { $0.role == .assistant }?.text] {
            let bytes = Data((text ?? "").utf8)
            withUnsafeBytes(of: UInt64(bytes.count).bigEndian) { hash.update(bufferPointer: $0) }
            hash.update(data: bytes)
        }
        return Data(hash.finalize())
    }

    func matches(_ turn: JSONObject, messages: ArraySlice<ChatMessage>) -> Bool {
        status == turn["status"] as? String && fingerprint == Self.fingerprint(messages)
    }
}

/// One atomic record per measured turn. Independent windows can save different turns concurrently.
struct TurnSpeedHistory {
    var directory: URL?

    func records(for chat: String) -> [String: TurnSpeedRecord] {
        guard let folder = folder(for: chat),
              let files = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) else { return [:] }
        var records: [String: TurnSpeedRecord] = [:]
        for file in files where file.pathExtension == "json" {
            if Task.isCancelled { break }
            if let data = try? Data(contentsOf: file), let record = try? JSONDecoder().decode(TurnSpeedRecord.self, from: data) {
                records[record.id] = record
            }
        }
        return records
    }

    func save(_ record: TurnSpeedRecord, for chat: String) {
        guard let folder = folder(for: chat) else { return }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let file = folder.appendingPathComponent(Self.key(record.id)).appendingPathExtension("json")
            try JSONEncoder().encode(record).write(to: file, options: .atomic)
        } catch { /* The live transcript keeps the measurement if saving fails. */ }
    }

    private func folder(for chat: String) -> URL? { directory?.appendingPathComponent(Self.key(chat), isDirectory: true) }
    private static func key(_ id: String) -> String { SHA256.hash(data: Data(id.utf8)).map { String(format: "%02x", $0) }.joined() }
}
