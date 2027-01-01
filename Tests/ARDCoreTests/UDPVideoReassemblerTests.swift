import XCTest
@testable import ARDCore

final class UDPVideoReassemblerTests: XCTestCase {
    private let chunk = VideoDatagramCodec.fragmentBytes

    private func video(bytes: Int) -> Data {
        VideoPacket(
            codec: .hevc, isKeyFrame: false,
            encodedWidth: 3840, encodedHeight: 2056, logicalWidth: 1920, logicalHeight: 1028,
            timestampUs: 1234, parameterSets: [], naluData: Data((19..<bytes).map { UInt8(truncatingIfNeeded: $0) })
        ).serialize()
    }

    private func fragment(_ sequence: UInt64, _ index: Int, of frame: Data) -> VideoDatagram {
        let start = index * chunk
        return .fragment(sequence: sequence, index: index, totalBytes: frame.count,
                         payload: frame[start..<min(start + chunk, frame.count)])
    }

    func testFrameAndFragmentReorderingDeliversOriginalVideoBytesExactlyOnce() {
        var receiver = UDPVideoReassembler()
        let a = video(bytes: 2 * chunk + 7)
        let b = video(bytes: chunk)
        XCTAssertFalse(receiver.hasPendingFrames)
        XCTAssertEqual(receiver.receive(fragment(2, 0, of: b), now: 0), .waiting)
        XCTAssertTrue(receiver.hasPendingFrames)
        XCTAssertEqual(receiver.receive(fragment(1, 2, of: a), now: 0.001), .waiting)
        XCTAssertEqual(receiver.receive(fragment(1, 0, of: a), now: 0.002), .waiting)
        XCTAssertEqual(receiver.receive(fragment(1, 0, of: a), now: 0.003), .waiting)
        XCTAssertEqual(receiver.lastDeliveredSequence, 0)
        XCTAssertEqual(receiver.receive(fragment(1, 1, of: a), now: 0.004), .frames([a, b]))
        XCTAssertFalse(receiver.hasPendingFrames)
        XCTAssertEqual(receiver.lastDeliveredSequence, 2)
        XCTAssertEqual(receiver.receive(fragment(2, 0, of: b), now: 0.010), .waiting)
        XCTAssertEqual(receiver.noteSent(through: 2, now: 1), .waiting)
        XCTAssertEqual(receiver.tick(now: 100), .waiting)
    }

    func testIdleAndProbesDoNotStartAGapTimer() {
        var receiver = UDPVideoReassembler()
        XCTAssertEqual(receiver.noteSent(through: 0, now: 0), .waiting)
        XCTAssertEqual(receiver.receive(.probe(12), now: 1), .waiting)
        XCTAssertEqual(receiver.receive(.probeAck(12), now: 2), .waiting)
        XCTAssertEqual(receiver.tick(now: 1000), .waiting)
    }

    func testStaleFinalFragmentFailsWithoutATimerTick() {
        var receiver = UDPVideoReassembler()
        let frame = video(bytes: chunk + 1)
        XCTAssertEqual(receiver.receive(fragment(1, 0, of: frame), now: 0), .waiting)
        XCTAssertEqual(receiver.receive(fragment(1, 0, of: frame), now: 0.070), .waiting)
        XCTAssertEqual(receiver.noteSent(through: 1, now: 0.075), .waiting)
        XCTAssertEqual(receiver.receive(fragment(1, 1, of: frame), now: 0.120), .failed)
        XCTAssertEqual(receiver.lastDeliveredSequence, 0)
        XCTAssertEqual(receiver.tick(now: 1), .failed)
    }

    func testPartiallySentFrameGetsBatchGraceButStillTimesOut() {
        let frame = video(bytes: chunk + 1)
        var receiver = UDPVideoReassembler()
        XCTAssertEqual(receiver.receive(fragment(1, 0, of: frame), now: 0), .waiting)
        XCTAssertEqual(receiver.tick(now: 0.095), .waiting)
        XCTAssertEqual(receiver.noteSent(through: 1, totalBytes: frame.count, now: 0.100), .waiting)
        XCTAssertEqual(receiver.takeRepairRequest(now: 0.116)?.indices, [1])
        XCTAssertEqual(receiver.receive(fragment(1, 1, of: frame), now: 0.130), .frames([frame]))
        XCTAssertEqual(receiver.receive(fragment(2, 0, of: frame), now: 1), .waiting)
        XCTAssertEqual(receiver.receive(fragment(2, 0, of: frame), now: 1.190), .waiting)
        XCTAssertEqual(receiver.tick(now: 1.280), .failed)
    }

    func testProgressExtendsStallDeadlineButNotTotalLifetime() {
        var receiver = UDPVideoReassembler()
        let a = video(bytes: 3 * chunk)
        XCTAssertEqual(receiver.receive(fragment(1, 0, of: a), now: 0), .waiting)
        XCTAssertEqual(receiver.receive(fragment(1, 1, of: a), now: 0.060), .waiting)
        XCTAssertEqual(receiver.receive(fragment(1, 2, of: a), now: 0.120), .frames([a]))
        let b = video(bytes: 13 * chunk)
        for index in 0..<12 {
            XCTAssertEqual(receiver.receive(fragment(2, index, of: b), now: 1 + Double(index) * 0.05), .waiting)
        }
        XCTAssertEqual(receiver.receive(fragment(2, 12, of: b), now: 1.605), .failed)
        XCTAssertEqual(receiver.lastDeliveredSequence, 1)
    }

    func testWholeFrameMissingFromGapOrTCPReport() {
        let frame = video(bytes: 128)
        var gap = UDPVideoReassembler()
        XCTAssertEqual(gap.receive(fragment(2, 0, of: frame), now: 0), .waiting)
        XCTAssertEqual(gap.receive(fragment(3, 0, of: frame), now: 0.050), .waiting)
        XCTAssertEqual(gap.tick(now: 0.090), .failed)

        var tail = UDPVideoReassembler()
        XCTAssertEqual(tail.receive(fragment(1, 0, of: frame), now: 0), .frames([frame]))
        XCTAssertEqual(tail.noteSent(through: 2, now: 1), .waiting)
        XCTAssertTrue(tail.hasPendingFrames)
        XCTAssertEqual(tail.noteSent(through: 2, now: 1.060), .waiting)
        XCTAssertNil(tail.takeRepairRequest(now: 1.065))
        XCTAssertNil(tail.takeRepairRequest(now: 1.090))
        XCTAssertTrue(tail.hasPendingFrames)
        XCTAssertEqual(tail.tick(now: 1.090), .failed)
        XCTAssertFalse(tail.hasPendingFrames)
    }

    func testMissingFragmentsRequestedOnceAfterReorderingDelay() {
        var receiver = UDPVideoReassembler()
        let frame = video(bytes: chunk * 3 + 5)
        XCTAssertEqual(receiver.receive(fragment(1, 3, of: frame), now: 0), .waiting)
        XCTAssertEqual(receiver.receive(fragment(1, 1, of: frame), now: 0.001), .waiting)
        XCTAssertNil(receiver.takeRepairRequest(now: 0.010))
        let repair = receiver.takeRepairRequest(now: 0.015)
        XCTAssertEqual(repair?.sequence, 1)
        XCTAssertEqual(repair?.indices, [0, 2])
        XCTAssertNil(receiver.takeRepairRequest(now: 0.035))
        XCTAssertEqual(receiver.receive(fragment(1, 2, of: frame), now: 0.036), .waiting)
        XCTAssertEqual(receiver.receive(fragment(1, 0, of: frame), now: 0.037), .frames([frame]))
        XCTAssertNil(receiver.takeRepairRequest(now: 1))
    }

    func testReportCanRecoverAnEntireLostCursorFrameOnce() {
        var receiver = UDPVideoReassembler()
        let frame = video(bytes: 98)
        XCTAssertEqual(receiver.noteSent(through: 1, totalBytes: frame.count, now: 0), .waiting)
        XCTAssertNil(receiver.takeRepairRequest(now: 0.006))
        XCTAssertEqual(receiver.takeRepairRequest(now: 0.016)?.indices, [0])
        XCTAssertNil(receiver.takeRepairRequest(now: 0.03))
        XCTAssertEqual(receiver.receive(fragment(1, 0, of: frame), now: 0.04), .frames([frame]))
        XCTAssertFalse(receiver.hasPendingFrames)
        XCTAssertEqual(receiver.noteSent(through: 2, totalBytes: Int.max, now: 0.05), .failed)
    }

    func testTCPReportAllowsRepairOfMissingLastFragmentOnlyAtHead() {
        var receiver = UDPVideoReassembler()
        let a = video(bytes: 75)
        let b = video(bytes: chunk + 123)
        XCTAssertEqual(receiver.receive(fragment(2, 0, of: b), now: 0), .waiting)
        XCTAssertNil(receiver.takeRepairRequest(now: 0.015))
        XCTAssertEqual(receiver.noteSent(through: 2, now: 0.020), .waiting)
        XCTAssertNil(receiver.takeRepairRequest(now: 0.038))
        XCTAssertEqual(receiver.receive(fragment(1, 0, of: a), now: 0.040), .frames([a]))
        let repair = receiver.takeRepairRequest(now: 0.041)
        XCTAssertEqual(repair?.sequence, 2)
        XCTAssertEqual(repair?.indices, [1])
        XCTAssertEqual(receiver.receive(fragment(2, 1, of: b), now: 0.050), .frames([b]))
    }

    private func missingTail(of frame: Data, missingCount: Int = 1) -> UDPVideoReassembler {
        var receiver = UDPVideoReassembler()
        let parts = (frame.count + chunk - 1) / chunk
        for index in 0..<(parts - missingCount) {
            _ = receiver.receive(fragment(1, index, of: frame), now: 0)
        }
        return receiver
    }

    func testOneLostTailOfLargeFrameCanBeRepairedBeforeDelayedTCPReport() {
        let large = Data(repeating: 7, count: UDPVideoLimits.largeFrameBytes)
        let small = video(bytes: 100)
        let last = (large.count - 1) / chunk
        var receiver = missingTail(of: large)
        XCTAssertNil(receiver.takeRepairRequest(now: 0.035, rtt: 0.060))
        XCTAssertEqual(receiver.receive(fragment(2, 0, of: small), now: 0.040), .waiting)
        XCTAssertNil(receiver.takeRepairRequest(now: 0.075, rtt: 0.060))
        let repair = receiver.takeRepairRequest(now: 0.105, rtt: 0.060)
        XCTAssertEqual(repair?.sequence, 1)
        XCTAssertEqual(repair?.indices, [last])
        // 晚到的 TCP 标记不重复补发，也不能让正在途中的补片提前过期。
        XCTAssertEqual(receiver.noteSent(through: 1, totalBytes: large.count, now: 0.108), .waiting)
        XCTAssertNil(receiver.takeRepairRequest(now: 0.140, rtt: 0.060))
        XCTAssertEqual(receiver.receive(fragment(1, last, of: large), now: 0.170), .frames([large, small]))
        XCTAssertEqual(receiver.receive(fragment(1, last, of: large), now: 0.200), .waiting)
        XCTAssertEqual(receiver.diagnostics.requestedFragments, 1)
        XCTAssertEqual(receiver.diagnostics.recoveredFragments, 1)
        XCTAssertEqual(receiver.diagnostics.missingFragments, 1)
    }

    func testPartialNextFrameAndReorderedTailDoNotSpendOnlyRepair() {
        let large = Data(repeating: 7, count: UDPVideoLimits.largeFrameBytes)
        let next = video(bytes: chunk + 9)
        var receiver = missingTail(of: large)
        XCTAssertEqual(receiver.receive(fragment(2, 0, of: next), now: 0.020), .waiting)
        XCTAssertNil(receiver.takeRepairRequest(now: 0.090))
        XCTAssertEqual(receiver.receive(fragment(2, 1, of: next), now: 0.095), .waiting)
        XCTAssertNil(receiver.takeRepairRequest(now: 0.115))
        let tail = fragment(1, (large.count - 1) / chunk, of: large)
        XCTAssertEqual(receiver.receive(tail, now: 0.116), .frames([large, next]))
        XCTAssertEqual(receiver.diagnostics.repairRequests, 0)
        XCTAssertEqual(receiver.diagnostics.missingFragments, 0)

        var multiple = missingTail(of: large, missingCount: 2)
        _ = multiple.receive(fragment(2, 0, of: video(bytes: 42)), now: 0.010)
        XCTAssertNil(multiple.takeRepairRequest(now: 0.060))
        _ = multiple.noteSent(through: 1, totalBytes: large.count, now: 0.065)
        XCTAssertEqual(multiple.takeRepairRequest(now: 0.080)?.indices.count, 2)
    }

    func testInferredRepairRetainsOriginalPendingBatchTimeoutAndSmallFramePolicy() {
        let large = Data(repeating: 7, count: UDPVideoLimits.largeFrameBytes)
        let second = fragment(2, 0, of: video(bytes: 100))
        var receiver = missingTail(of: large)
        _ = receiver.receive(second, now: 0.020)
        XCTAssertNotNil(receiver.takeRepairRequest(now: 0.050, rtt: 0.012))
        XCTAssertEqual(receiver.tick(now: 0.260), .waiting)
        XCTAssertEqual(receiver.tick(now: 0.275), .failed)
        XCTAssertEqual(receiver.failureReason, .repairTimeout)

        var small = missingTail(of: video(bytes: chunk + 8))
        _ = small.receive(second, now: 0.020)
        XCTAssertNil(small.takeRepairRequest(now: 0.050, rtt: 0.012))
    }

    func testRepairLimitAndTimeoutAfterUnsuccessfulRepair() {
        var receiver = UDPVideoReassembler()
        let frame = video(bytes: chunk * 34)
        XCTAssertEqual(receiver.receive(fragment(1, 33, of: frame), now: 0), .waiting)
        XCTAssertNil(receiver.takeRepairRequest(now: 0.020))
        XCTAssertEqual(receiver.receive(fragment(1, 0, of: frame), now: 0.021), .waiting)
        XCTAssertEqual(receiver.takeRepairRequest(now: 0.040)?.indices, Array(1...32))
        XCTAssertEqual(receiver.tick(now: 0.110), .failed)
    }

    func testWindowAndAggregateMemoryLimits() {
        var receiver = UDPVideoReassembler()
        let payload = Data(repeating: 42, count: chunk)
        for sequence in UInt64(1)...2 {
            let part = VideoDatagram.fragment(sequence: sequence, index: 0,
                                              totalBytes: VideoDatagramCodec.maxFrameBytes, payload: payload)
            XCTAssertEqual(receiver.receive(part, now: 0), .waiting)
        }
        XCTAssertEqual(receiver.receive(fragment(3, 0, of: video(bytes: 80)), now: 0), .failed)

        var window = UDPVideoReassembler()
        XCTAssertEqual(window.noteSent(through: 12, now: 0), .waiting)
        XCTAssertEqual(window.noteSent(through: 13, now: 0), .failed)
    }

    func testRepairAtHighRTTCanHoldTheFullSenderWindow() {
        var receiver = UDPVideoReassembler()
        let first = video(bytes: chunk + 80)
        XCTAssertEqual(receiver.receive(fragment(1, 1, of: first), now: 0), .waiting)
        XCTAssertEqual(receiver.takeRepairRequest(now: 0.015, rtt: 0.180)?.indices, [0])
        var expected = [first]
        for number in 2...StreamQualityTier.lanReference.maxInFlightFramesWatermark {
            let next = video(bytes: 128 + number)
            let at = Double(number - 1) / 60
            XCTAssertEqual(receiver.receive(fragment(UInt64(number), 0, of: next), now: at), .waiting)
            expected.append(next)
        }
        XCTAssertEqual(receiver.receive(fragment(1, 0, of: first), now: 0.195), .frames(expected))
        XCTAssertFalse(receiver.hasPendingFrames)
    }

    func testThirdIncompleteFrameDoesNotExpireWhenFirstRepairAdvancesHead() {
        var receiver = UDPVideoReassembler()
        let frame = video(bytes: chunk + 80)
        XCTAssertEqual(receiver.receive(fragment(1, 1, of: frame), now: 0), .waiting)
        XCTAssertEqual(receiver.takeRepairRequest(now: 0.015, rtt: 0.110)?.sequence, 1)
        XCTAssertEqual(receiver.receive(fragment(2, 1, of: frame), now: 0.017), .waiting)
        XCTAssertEqual(receiver.receive(fragment(3, 1, of: frame), now: 0.033), .waiting)
        XCTAssertEqual(receiver.receive(fragment(1, 0, of: frame), now: 0.125), .frames([frame]))
        XCTAssertEqual(receiver.tick(now: 0.126), .waiting)
        XCTAssertEqual(receiver.takeRepairRequest(now: 0.130, rtt: 0.110)?.sequence, 2)
        XCTAssertEqual(receiver.receive(fragment(2, 0, of: frame), now: 0.240), .frames([frame]))
        XCTAssertEqual(receiver.takeRepairRequest(now: 0.245, rtt: 0.110)?.sequence, 3)
        XCTAssertEqual(receiver.receive(fragment(3, 0, of: frame), now: 0.355), .frames([frame]))
        XCTAssertFalse(receiver.hasPendingFrames)
    }

    func testRejectsInvalidBoundariesAndConflictingDuplicates() {
        let payload = Data(repeating: 1, count: chunk)
        let invalid: [VideoDatagram] = [
            .fragment(sequence: 0, index: 0, totalBytes: chunk, payload: payload),
            .fragment(sequence: .max, index: 0, totalBytes: chunk, payload: payload),
            .fragment(sequence: 1, index: .max, totalBytes: chunk, payload: payload),
            .fragment(sequence: 1, index: -1, totalBytes: chunk, payload: payload),
            .fragment(sequence: 1, index: 0, totalBytes: .max, payload: payload),
            .fragment(sequence: 1, index: 0, totalBytes: 0, payload: Data()),
            .fragment(sequence: 1, index: 1, totalBytes: chunk + 1, payload: payload),
            .fragment(sequence: 1, index: 0, totalBytes: chunk + 1, payload: Data())
        ]
        for datagram in invalid {
            var receiver = UDPVideoReassembler()
            XCTAssertEqual(receiver.receive(datagram, now: 0), .failed)
        }
        let frame = video(bytes: chunk + 2)
        let conflicts: [VideoDatagram] = [
            .fragment(sequence: 1, index: 0, totalBytes: frame.count, payload: payload),
            .fragment(sequence: 1, index: 0, totalBytes: frame.count + 1, payload: frame.prefix(chunk))
        ]
        for changed in conflicts {
            var receiver = UDPVideoReassembler()
            XCTAssertEqual(receiver.receive(fragment(1, 0, of: frame), now: 0), .waiting)
            XCTAssertEqual(receiver.receive(changed, now: 0), .failed)
        }
    }

    func testWANHighRTTRepairAndConsecutiveMissingFragmentsRecoverCleanly() {
        var receiver = UDPVideoReassembler()
        let wanRTT: TimeInterval = 0.110
        let frame1 = video(bytes: chunk + 64)
        let frame2 = video(bytes: chunk + 80)

        // 连续两帧在 t=0..0.002 各丢第 0 片，跨网 RTT 为 110ms（超过原 80ms 停滞上限）
        XCTAssertEqual(receiver.receive(fragment(1, 1, of: frame1), now: 0.000), .waiting)
        XCTAssertEqual(receiver.receive(fragment(2, 1, of: frame2), now: 0.002), .waiting)

        let repair1 = receiver.takeRepairRequest(now: 0.015, rtt: wanRTT)
        XCTAssertEqual(repair1?.sequence, 1)
        XCTAssertEqual(repair1?.indices, [0])

        // 等待队首补片往返期间（> 80ms），队首与排队中的第 2 帧均不应误超时
        XCTAssertEqual(receiver.tick(now: 0.095), .waiting)
        XCTAssertEqual(receiver.tick(now: 0.130), .waiting)
        XCTAssertEqual(receiver.receive(fragment(1, 0, of: frame1), now: 0.135), .frames([frame1]))

        // 第 2 帧晋升队首后立即发起补片，并在第二个 WAN RTT 后完整交付
        let repair2 = receiver.takeRepairRequest(now: 0.140, rtt: wanRTT)
        XCTAssertEqual(repair2?.sequence, 2)
        XCTAssertEqual(repair2?.indices, [0])
        XCTAssertEqual(receiver.tick(now: 0.240), .waiting)
        XCTAssertEqual(receiver.receive(fragment(2, 0, of: frame2), now: 0.255), .frames([frame2]))
        XCTAssertFalse(receiver.hasPendingFrames)
    }
}
