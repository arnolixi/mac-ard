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
            for seq in 1...8 {
                XCTAssertTrue(sender.enqueue(small, sequence: UInt64(seq), tier: .lanReference))
            }
            XCTAssertFalse(sender.enqueue(small, sequence: 9, tier: .lanReference))
            sender.stop()
            XCTAssertFalse(sender.enqueue(small, sequence: 9, tier: .lanReference))
            XCTAssertFalse(sender.repair(small, sequence: 1, indices: [0]))
        }
    }

    func testBytesAndTimeStillBoundTheQueueBeforeFrameLimit() {
        for (tier, bytes) in [(StreamQualityTier.lanReference, VideoDatagramCodec.maxFrameBytes),
                              (.balanced5M, 160_000)] {
            let sender = PacedUDPVideoSender(codec: codec, queue: queue, onSent: { _ in XCTFail() },
                                             onFailure: { XCTFail() }) { _, _ in XCTFail() }
            queue.sync {
                let frame = Data(repeating: 0, count: bytes)
                XCTAssertTrue(sender.enqueue(frame, sequence: 1, tier: tier))
                XCTAssertFalse(sender.enqueue(frame, sequence: 2, tier: tier))
                sender.stop()
            }
        }
    }

    func testHighSpeedBudgetCoversPayloadAndAuthenticatedDatagramHeaders() throws {
        let tier = StreamQualityTier.highSpeed12M
        let size = tier.targetAverageBitrate / 8 / tier.maxFPS
        let budget = try XCTUnwrap(PacedUDPVideoSender.transferBudget(payloadBytes: size, tier: tier))
        let chunk = VideoDatagramCodec.fragmentBytes
        var bytes = 0
        for offset in stride(from: 0, to: size, by: chunk) {
            let part = Data(repeating: 1, count: min(chunk, size - offset))
            let packet = try XCTUnwrap(codec.seal(.fragment(sequence: 1, index: offset / chunk,
                                                            totalBytes: size, payload: part)))
            bytes += packet.count + 48
        }
        XCTAssertEqual(budget.seconds, Double(bytes) / Double(budget.bytesPerSecond), accuracy: 0.0000001)
        XCTAssertLessThanOrEqual(bytes * tier.maxFPS, budget.bytesPerSecond)
        XCTAssertLessThanOrEqual(budget.bytesPerSecond, tier.peakBytesPerSecond)
    }

    func testNextHeadRepairMayArriveBeforePreviousSendCompletion() {
        let sent = DispatchSemaphore(value: 0)
        let small = Data([42])
        var received: [UInt64] = []
        let sender = PacedUDPVideoSender(codec: codec, queue: queue, onSent: { _ in sent.signal() },
                                         onFailure: { XCTFail() }) { [codec] packets, complete in
            for data in packets {
                if case let .fragment(number, _, _, _)? = codec.open(data) { received.append(number) }
                complete(true)
            }
        }
        queue.sync {
            XCTAssertTrue(sender.repair(small, sequence: 1, indices: [0]))
            XCTAssertFalse(sender.repair(small, sequence: 1, indices: [0]))
            XCTAssertTrue(sender.repair(small, sequence: 2, indices: [0]))
            XCTAssertFalse(sender.repair(small, sequence: 3, indices: [0]))
            XCTAssertTrue(sender.enqueue(small, sequence: 4, tier: .balanced5M))
        }
        XCTAssertEqual(sent.wait(timeout: .now() + 2), .success)
        queue.sync {
            sender.stop()
            XCTAssertEqual(received, [1, 2, 4])
        }
    }

    func testBatchErrorsAndStallsEachFailOnce() {
        for stall in [false, true] {
            let failed = DispatchSemaphore(value: 0)
            var failures = 0
            let sender = PacedUDPVideoSender(codec: codec, queue: queue, onFrameSent: { _, _ in XCTFail() }, onSendFailure: { reason in
                XCTAssertEqual(reason, stall ? .batchTimeout : .sendFailure)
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

    func testLargeOriginalFrameReusesFreeDatagramsButCannotOvertakeLastCompletion() {
        let payload = Data(repeating: 42, count: UDPVideoLimits.largeFrameBytes)
        let chunk = VideoDatagramCodec.fragmentBytes
        let fragments = (payload.count + chunk - 1) / chunk
        let done = DispatchSemaphore(value: 0)
        var held: (@Sendable (Bool) -> Void)?
        var pending = 0
        var received = 0
        var markers = [UInt64]()
        var failure: UDPVideoFallbackReason?
        let sender = PacedUDPVideoSender(codec: codec, queue: queue, onFrameSent: { sequence, _ in
            markers.append(sequence)
            if sequence == 2 { done.signal() }
        }, onSendFailure: { reason in
            failure = reason
            done.signal()
        }) { [codec] packets, complete in
            pending += packets.count
            XCTAssertLessThanOrEqual(pending, 16)
            for data in packets {
                guard case let .fragment(sequence, index, _, bytes)? = codec.open(data) else {
                    XCTFail("无效分片")
                    return
                }
                if sequence == 1 {
                    XCTAssertEqual(index, received)
                    XCTAssertTrue(bytes.elementsEqual(payload.dropFirst(index * chunk).prefix(chunk)))
                    received += 1
                } else {
                    XCTAssertEqual(markers, [1])
                    XCTAssertEqual(bytes, Data([5]))
                }
                if received == 1 && sequence == 1 {
                    // 保留第一批的一个回调，模拟该回调晚于后续各批到达。
                    held = complete
                } else {
                    pending -= 1
                    complete(true)
                }
            }
            if received == fragments, let finish = held {
                XCTAssertTrue(markers.isEmpty)
                XCTAssertEqual(pending, 1)
                pending -= 1
                held = nil
                finish(true)
            }
        }
        queue.sync {
            XCTAssertTrue(sender.enqueue(payload, sequence: 1, tier: .lanReference))
            XCTAssertTrue(sender.enqueue(Data([5]), sequence: 2, tier: .lanReference))
        }
        XCTAssertEqual(done.wait(timeout: .now() + 2), .success)
        queue.sync {
            sender.stop()
            XCTAssertNil(failure)
            XCTAssertEqual(received, fragments)
            XCTAssertEqual(markers, [1, 2])
            XCTAssertEqual(pending, 0)
        }
    }

    func testOldestOutstandingBatchDeadlineCannotBeResetByLaterCompletions() {
        let done = DispatchSemaphore(value: 0)
        var batches = 0
        var reason: UDPVideoFallbackReason?
        let sender = PacedUDPVideoSender(codec: codec, queue: queue, onFrameSent: { _, _ in XCTFail() },
                                         onSendFailure: { reason = $0; done.signal() }) { packets, finish in
            batches += 1
            for _ in packets.dropFirst(batches == 1 ? 1 : 0) { finish(true) }
        }
        queue.sync {
            XCTAssertTrue(sender.enqueue(Data(repeating: 1, count: UDPVideoLimits.largeFrameBytes),
                                         sequence: 1, tier: .lanReference))
        }
        XCTAssertEqual(done.wait(timeout: .now() + 2), .success)
        queue.sync {
            XCTAssertGreaterThan(batches, 1)
            XCTAssertEqual(reason, .batchTimeout)
            sender.stop()
        }
    }

    func testNarrowbandTiersStayWithinFiveMbpsCeiling() {
        let fiveMbpsWireBytesPerSec = 625_000
        for tier in [StreamQualityTier.wallPreview, .ecoLowBW, .balanced5M, .ultra5M] {
            for payloadBytes in [1_200, 24_000, 220_000] {
                let budget = PacedUDPVideoSender.transferBudget(payloadBytes: payloadBytes, tier: tier)
                XCTAssertNotNil(budget, "\(tier.rawValue) 应生成有效预算")
                if let budget {
                    XCTAssertLessThanOrEqual(budget.bytesPerSecond, fiveMbpsWireBytesPerSec)
                }
            }
        }
        let highSpeed = PacedUDPVideoSender.transferBudget(payloadBytes: 400_000, tier: .highSpeed12M)
        XCTAssertGreaterThan(highSpeed?.bytesPerSecond ?? 0, fiveMbpsWireBytesPerSec)
    }

    func testTransientCompletionJitterBelowFrameDeadlineDoesNotKillSender() {
        let sent = DispatchSemaphore(value: 0)
        var failures = 0
        var delivered: [UInt64] = []
        let frame = Data(repeating: 7, count: 2_000)
        var receiver = UDPVideoReassembler()
        var received: [Data] = []
        let sender = PacedUDPVideoSender(codec: codec, queue: queue, onSent: {
            delivered.append($0)
            sent.signal()
        }, onFailure: {
            failures += 1
        }) { [queue, codec] packets, complete in
            for data in packets {
                guard let fragment = codec.open(data, from: .agent) else { XCTFail(); continue }
                switch receiver.receive(fragment, now: ProcessInfo.processInfo.systemUptime) {
                case .failed: XCTFail("发包回调尚未超时，接收器已放弃")
                case let .frames(frames): received.append(contentsOf: frames)
                case .waiting: break
                }
            }
            queue.asyncAfter(deadline: .now() + .milliseconds(95)) {
                for _ in packets { complete(true) }
            }
        }
        queue.sync {
            XCTAssertTrue(sender.enqueue(frame, sequence: 1, tier: .balanced5M))
        }
        XCTAssertEqual(sent.wait(timeout: .now() + 2), .success)
        queue.sync {
            sender.stop()
            XCTAssertEqual(failures, 0)
            XCTAssertEqual(delivered, [1])
            XCTAssertEqual(received, [frame])
        }
    }
}
