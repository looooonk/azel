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

    init(reader: FileHandle, limit: Int) {
        let permits = permits
        let (batches, stream) = AsyncStream.makeStream(of: Batch.self)
        self.batches = batches
        self.stream = stream
        // A consumer may go away while the producer is waiting for space.
        stream.onTermination = { _ in permits.signal() }
        DispatchQueue.global(qos: .userInitiated).async {
            var decoder = Decoder(limit: limit)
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
        private var oversized: RuntimePacketLimit?
        private let limit: Int

        init(limit: Int = RuntimePacketLimit.bytes) { self.limit = limit }

        private mutating func append(_ bytes: ArraySlice<UInt8>) {
            if oversized != nil {
                oversized?.append(bytes)
                return
            }
            if tail.count + bytes.count > limit {
                // Avoid growing a full 64 MiB allocation just to discard it.
                let head = bytes.prefix(max(0, 512 - tail.count))
                tail.append(contentsOf: head)
                oversized = RuntimePacketLimit(tail)
                oversized?.append(bytes.dropFirst(head.count))
                tail.removeAll()
            } else {
                tail.append(contentsOf: bytes)
            }
        }

        // A resumed chat can span hundreds of pipe reads. Scan each
        // remaining byte range at native speed, preserving slice indices.
        private func newline(in bytes: ArraySlice<UInt8>) -> Int? {
            bytes.withUnsafeBufferPointer { buffer in
                guard let base = buffer.baseAddress, let match = memchr(base, 10, buffer.count) else { return nil }
                return bytes.startIndex + UnsafeRawPointer(base).distance(to: match)
            }
        }

        mutating func read(_ bytes: ArraySlice<UInt8>) -> [[JSONObject]] {
            var groups: [[JSONObject]] = []
            var deltas: [JSONObject] = []
            var start = bytes.startIndex
            while let index = newline(in: bytes[start...]) {
                append(bytes[start..<index])
                let packet = oversized?.failure ?? ((try? JSONSerialization.jsonObject(with: tail)) as? JSONObject)
                if let packet {
                    if packet["id"] == nil, let method = packet["method"] as? String,
                       method.hasSuffix("/delta") || method.hasSuffix("/outputDelta") {
                        deltas.append(packet)
                        if deltas.count == 64 { groups.append(deltas); deltas = [] }
                    } else {
                        if !deltas.isEmpty { groups.append(deltas); deltas = [] }
                        groups.append([packet])
                    }
                }
                start = index + 1
                tail.removeAll(keepingCapacity: tail.count <= 64 * 1024)
                oversized = nil
            }
            if start < bytes.endIndex { append(bytes[start...]) }
            if !deltas.isEmpty { groups.append(deltas) }
            return groups
        }
    }
}
