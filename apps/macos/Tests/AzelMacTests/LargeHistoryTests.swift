import Foundation
import XCTest
@testable import AzelMac

final class LargeHistoryTests: XCTestCase {
    func testOversizedPacketsFailOnlyMatchingRequestsAndKeepTheNextPacket() throws {
        let payload = String(repeating: "long text", count: 200)
        let packets = [
            #"{"id":42,"result":{"thread":{"id":9,"text":"\#(payload)"}}}"#,
            #"{"error":{"message":"\#(payload)"}, "id": 46}"#,
            #"{"method":"notify","params":{"id":42,"result":"\#(payload)"}}"#,
            #"{"id":"approve","method":"approval","params":{"id":46,"result":"\#(payload)"}}"#,
            #"{"method":"item/agentMessage/delta","params":{"delta":"after"}}"#,
            #"{"id":44,"result":{}}"#,
        ]
        let bytes = Array((packets.joined(separator: "\n") + "\n").utf8)
        for size in [1, 15, 128, 513, bytes.count] {
            var decoder = RuntimePackets.Decoder(limit: 512)
            var messages: [JSONObject] = []
            for index in stride(from: 0, to: bytes.count, by: size) {
                let chunk = bytes[index..<min(index + size, bytes.count)]
                messages.append(contentsOf: decoder.read(chunk).flatMap { $0 })
            }
            XCTAssertEqual(messages.count, packets.count)
            guard messages.count == packets.count else { continue }
            XCTAssertEqual(messages.compactMap { $0["id"] as? Int }, [42, 46, 44])
            XCTAssertTrue(messages[0]["error"] is RuntimePacketLimit)
            XCTAssertTrue(messages[1]["error"] is RuntimePacketLimit)
            XCTAssertNil(messages[2]["id"])
            XCTAssertEqual(messages[2]["method"] as? String, RuntimePacketLimit.notification)
            XCTAssertEqual(messages[3]["id"] as? String, "approve")
            XCTAssertEqual(messages[3]["method"] as? String, RuntimePacketLimit.notification)
            XCTAssertEqual(messages[4]["method"] as? String, "item/agentMessage/delta")
        }
    }
}
