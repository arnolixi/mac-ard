import Dispatch
import Foundation
import XCTest
@testable import ARDCore

final class PacedUDPVideoSenderTests: XCTestCase {
    private let queue = DispatchQueue(label: "com.macard.tests.paced-sender")
    private let codec = VideoDatagramCodec(sessionID: UUID(), passcode: "test", challenge: "test", clientID: "test")

    func testSlicesOrderingAndSelectiveRepairWithoutExtraMarker() {
        let size = VideoDatagramCodec.fragmentBytes
        let frame = Data((0..<(size * 17 + 20)).map { UInt8(truncatingIfNeeded: $0) }).dropFirst(13)
        let sent = DispatchSemaphore(value: 0)
        var markers: [UInt64] = []
        var received: [VideoDatagram] = []
        let sender = PacedUDPVideoSender(codec: codec, queue: queue, onSent: {
            markers.append($0)
            sent.signal()
        }, onFailure: { XCTFail("发送失败") }) { [codec] packets, complete in
            XCTAssertTrue((1...16).contains(packets.count))
            for packet in packets {
                if let fragment = codec.open(packet, from: .agent) { received.append(fragment) }
                complete(true)
            }
        }
        queue.sync {
            XCTAssertTrue(sender.enqueue(frame, sequence: 1, tier: .lanReference))
        }
        XCTAssertEqual(sent.wait(timeout: .now() + 2), .success)
        queue.sync {
            XCTAssertTrue(sender.enqueue(Data([42]), sequence: 2, tier: .balanced5M))
            XCTAssertTrue(sender.repair(frame, sequence: 1, indices: [17, 0]))
        }
        XCTAssertEqual(sent.wait(timeout: .now() + 2), .success)
        queue.sync {
            sender.stop()
            XCTAssertEqual(markers, [1, 2])
            var expected = (Array(0...17) + [17, 0]).map { index in
                VideoDatagram.fragment(sequence: 1, index: index, totalBytes: frame.count,
                                       payload: frame.dropFirst(index * size).prefix(size))
            }
            expected.append(.fragment(sequence: 2, index: 0, totalBytes: 1, payload: Data([42])))
            XCTAssertEqual(received, expected)
        }
    }

    func testRejectsInvalidOrExcessWorkSynchronouslyAndStopsWithoutFailure() {
        let sender = PacedUDPVideoSender(codec: codec, queue: queue, onSent: { _ in XCTFail() },
                                         onFailure: { XCTFail() }) { _, _ in XCTFail() }
        queue.sync {
            let small = Data([1])
            let large = Data(repeating: 1, count: VideoDatagramCodec.maxFrameBytes)
            XCTAssertFalse(sender.enqueue(Data(), sequence: 1, tier: .lanReference))
            XCTAssertFalse(sender.enqueue(small, sequence: 0, tier: .lanReference))
            XCTAssertFalse(sender.enqueue(small, sequence: 1, tier: .idle))
            XCTAssertFalse(sender.enqueue(large, sequence: 1, tier: .ecoLowBW))
            XCTAssertFalse(sender.enqueue(large + small, sequence: 1, tier: .lanReference))
            for indices in [[], [0, 0], [-1], [1], Array(0...32)] {
                XCTAssertFalse(sender.repair(small, sequence: 1, indices: indices))
            }
            for seq in 1...4 {
                XCTAssertTrue(sender.enqueue(small, sequence: UInt64(seq), tier: .lanReference))
            }
            XCTAssertFalse(sender.enqueue(small, sequence: 5, tier: .lanReference))
            sender.stop()
            XCTAssertFalse(sender.enqueue(small, sequence: 5, tier: .lanReference))
            XCTAssertFalse(sender.repair(small, sequence: 1, indices: [0]))
        }
    }

    func testBatchErrorsAndStallsEachFailOnce() {
        for stall in [false, true] {
            let failed = DispatchSemaphore(value: 0)
            var failures = 0
            let sender = PacedUDPVideoSender(codec: codec, queue: queue, onSent: { _ in XCTFail() }, onFailure: {
                failures += 1
                failed.signal()
            }) { packets, complete in
                if !stall {
                    for _ in packets { complete(false) }
                }
            }
            queue.sync {
                XCTAssertTrue(sender.enqueue(Data(repeating: 1, count: 4_096), sequence: 1, tier: .lanReference))
            }
            XCTAssertEqual(failed.wait(timeout: .now() + 2), .success)
            queue.sync {
                XCTAssertEqual(failures, 1)
                XCTAssertFalse(sender.enqueue(Data([1]), sequence: 2, tier: .lanReference))
                sender.stop()
            }
        }
    }
}
