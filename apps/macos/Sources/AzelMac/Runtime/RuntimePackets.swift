import Darwin
import Foundation

/// A pipe read can contain hundreds of tiny deltas. Deliver adjacent deltas in
/// bounded batches, preserving individual timestamps and protocol boundaries.
struct RuntimePackets {
    final class Batch {
        let messages: [JSONObject]
        let receivedAt: TimeInterval
        private let permits: DispatchSemaphore

        init(messages: [JSONObject], receivedAt: TimeInterval, permits: DispatchSemaphore) {
            self.messages = messages
            self.receivedAt = receivedAt
            self.permits = permits
        }

        // Return the slot even when cancellation discards unread batches.
        deinit { permits.signal() }
    }

    private let permits = DispatchSemaphore(value: 8)
    private let stream: AsyncStream<Batch>.Continuation
    let batches: AsyncStream<Batch>

    init(reader: FileHandle) {
        let permits = permits
        let (batches, stream) = AsyncStream.makeStream(of: Batch.self)
        self.batches = batches
        self.stream = stream
        // A consumer may go away while the producer is waiting for space.
        stream.onTermination = { _ in permits.signal() }
        DispatchQueue.global(qos: .userInitiated).async {
            var decoder = Decoder()
            var buffer = [UInt8](repeating: 0, count: 64 * 1024)
            defer { stream.finish() }
            while true {
                // Foundation can wait for a full buffer instead of returning a small reply.
                let count = Darwin.read(reader.fileDescriptor, &buffer, buffer.count)
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { return }
                let receivedAt = ProcessInfo.processInfo.systemUptime
                let groups = autoreleasepool { decoder.read(buffer[..<count]) }
                for messages in groups {
                    permits.wait()
                    let batch = Batch(messages: messages, receivedAt: receivedAt, permits: permits)
                    if case .terminated = stream.yield(batch) { return }
                }
            }
        }
    }

    func cancel() { stream.finish() }

    struct Decoder {
        private var tail = Data()
        private var oversized = false
        private let limit = 64 * 1024 * 1024

        mutating func read(_ bytes: ArraySlice<UInt8>) -> [[JSONObject]] {
            var groups: [[JSONObject]] = []
            var deltas: [JSONObject] = []
            var start = bytes.startIndex
            for index in bytes.indices where bytes[index] == 10 {
                if !oversized {
                    tail.append(contentsOf: bytes[start..<index])
                    if let packet = (try? JSONSerialization.jsonObject(with: tail)) as? JSONObject {
                        if packet["id"] == nil, let method = packet["method"] as? String,
                           method.hasSuffix("/delta") || method.hasSuffix("/outputDelta") {
                            deltas.append(packet)
                            if deltas.count == 64 { groups.append(deltas); deltas = [] }
                        } else {
                            if !deltas.isEmpty { groups.append(deltas); deltas = [] }
                            groups.append([packet])
                        }
                    }
                }
                start = index + 1
                tail.removeAll(keepingCapacity: tail.count <= 64 * 1024)
                oversized = false
            }
            if !oversized {
                tail.append(contentsOf: bytes[start...])
                if tail.count > limit {
                    tail.removeAll()
                    oversized = true
                }
            }
            if !deltas.isEmpty { groups.append(deltas) }
            return groups
        }
    }
}
