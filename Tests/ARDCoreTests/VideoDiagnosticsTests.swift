import Foundation
import XCTest
@testable import ARDCore

final class VideoDiagnosticsTests: XCTestCase {
    private let chunk = VideoDatagramCodec.fragmentBytes

    private func fragment(_ index: Int, count: Int = 4) -> VideoDatagram {
        .fragment(sequence: 1, index: index, totalBytes: count * chunk,
                  payload: Data(repeating: 7, count: chunk))
    }

    func testDuplicatesAndReorderingDoNotInflateRepairMetrics() {
        var stream = UDPVideoReassembler()
        XCTAssertNil(stream.diagnostics.missingPercent)
        XCTAssertNil(stream.diagnostics.repairPercent)
        XCTAssertNil(stream.diagnostics.recoveryPercent)
        _ = stream.receive(fragment(3), now: 0)
        _ = stream.receive(fragment(3), now: 0.001)
        _ = stream.receive(fragment(1), now: 0.002)
        _ = stream.noteSent(through: 1, totalBytes: 4 * chunk, now: 0.003)
        XCTAssertNil(stream.takeRepairRequest(now: 0.010))
        XCTAssertEqual(stream.diagnostics.missingFragments, 0)
        XCTAssertEqual(stream.takeRepairRequest(now: 0.020)?.indices, [0, 2])
        XCTAssertNil(stream.takeRepairRequest(now: 0.021))
        _ = stream.receive(fragment(2), now: 0.022)
        _ = stream.receive(fragment(2), now: 0.023)
        let partial = stream.diagnostics
        XCTAssertEqual(partial.expectedFragments, 4)
        XCTAssertEqual(partial.receivedFragments, 3)
        XCTAssertEqual(partial.missingFragments, 2)
        XCTAssertEqual(partial.missingPercent, 50)
        XCTAssertEqual(partial.repairRequests, 1)
        XCTAssertEqual(partial.requestedFragments, 2)
        XCTAssertEqual(partial.recoveredFragments, 1)
        XCTAssertEqual(partial.repairPercent, 50)
        XCTAssertEqual(partial.recoveryPercent, 50)
        _ = stream.receive(fragment(0), now: 0.024)
        _ = stream.receive(fragment(0), now: 0.025)
        XCTAssertEqual(stream.diagnostics.receivedFragments, 4)
        XCTAssertEqual(stream.diagnostics.recoveryPercent, 100)
    }

    func testWholeFrameReportCountsOnceAndTimeoutPreservesGap() {
        var stream = UDPVideoReassembler()
        _ = stream.noteSent(through: 1, totalBytes: chunk, now: 0)
        _ = stream.noteSent(through: 1, totalBytes: chunk, now: 0.010)
        XCTAssertEqual(stream.takeRepairRequest(now: 0.020)?.indices, [0])
        XCTAssertEqual(stream.tick(now: 0.100), .failed)
        XCTAssertEqual(stream.tick(now: 1.000), .failed)
        XCTAssertEqual(stream.failureReason, .repairTimeout)
        XCTAssertEqual(stream.diagnostics.expectedFragments, 1)
        XCTAssertEqual(stream.diagnostics.missingFragments, 1)
        XCTAssertEqual(stream.diagnostics.repairPercent, 100)
        XCTAssertEqual(stream.diagnostics.recoveryPercent, 0)
    }

    func testUnrepairableGapIsDistinctFromARepairRequest() {
        var stream = UDPVideoReassembler()
        _ = stream.receive(fragment(33, count: 34), now: 0)
        XCTAssertNil(stream.takeRepairRequest(now: 0.020))
        XCTAssertNil(stream.takeRepairRequest(now: 0.040))
        XCTAssertEqual(stream.tick(now: 0.100), .failed)
        XCTAssertEqual(stream.failureReason, .tooManyMissing)
        XCTAssertEqual(stream.diagnostics.missingFragments, 33)
        XCTAssertEqual(stream.diagnostics.repairRequests, 0)
        XCTAssertEqual(stream.diagnostics.repairPercent, 0)
        XCTAssertNil(stream.diagnostics.recoveryPercent)
    }

    func testNewAssociationKeepsCountsButNotOldProbeRTTOrInFlightWork() {
        let id = UUID()
        let codec = VideoDatagramCodec(sessionID: id, passcode: "test", challenge: "test", clientID: "test")
        let queue = DispatchQueue(label: "test.video-diagnostics")
        var previous = VideoReceiverDiagnostics()
        previous.recordFallback(.probeTimeout)
        previous.recordFallback(.unsubscribed)
        previous.udpRTTMs = 10
        previous.isActive = true
        previous.expectedFragments = 42
        let receiver = UDPVideoReceiver(id: id, codec: codec, queue: queue, previousDiagnostics: previous,
                                        sendControl: { _ in }, onVideo: { _, _ in }, onFallback: {})
        var history = VideoSenderDiagnostics()
        history.inFlightFrames = 2
        history.inFlightBytes = 3_000
        history.queueRejections = 2
        history.fallbackCount = 1
        history.queueMs = 33
        let sender = UDPVideoPublisher(id: id, codec: codec, queue: queue, previousDiagnostics: history,
                                       sendControl: { _ in }, onFeedback: {}, onFallback: { _ in })
        queue.sync {
            XCTAssertFalse(receiver.diagnostics.isActive)
            XCTAssertNil(receiver.diagnostics.udpRTTMs)
            XCTAssertEqual(receiver.diagnostics.expectedFragments, 42)
            XCTAssertEqual(receiver.diagnostics.fallbackCount, 1)
            XCTAssertEqual(receiver.diagnostics.lastFallbackReason, UDPVideoFallbackReason.probeTimeout.rawValue)
            XCTAssertEqual(sender.diagnostics.inFlightFrames, 0)
            XCTAssertEqual(sender.diagnostics.inFlightBytes, 0)
            XCTAssertEqual(sender.diagnostics.queueRejections, 2)
            XCTAssertNil(sender.diagnostics.queueMs)
            sender.fallback(reason: .unsubscribed)
            XCTAssertEqual(sender.diagnostics.fallbackCount, 1)
            receiver.stop()
        }
    }

    func testEncodingTimingSizeAndBackwardCompatibleTelemetry() throws {
        let key = VideoPacket(codec: .hevc, isKeyFrame: true, encodedWidth: 2000, encodedHeight: 1000,
                              logicalWidth: 1000, logicalHeight: 500, timestampUs: 123,
                              parameterSets: [Data([1]), Data([2]), Data([3])],
                              naluData: Data("synthetic-video".utf8))
        let polish = VideoPacket(codec: .hevc, isKeyFrame: false, encodedWidth: 2000, encodedHeight: 1000,
                                 logicalWidth: 1000, logicalHeight: 500, timestampUs: 456,
                                 parameterSets: [], naluData: Data(repeating: 0, count: 512))
        var sample = VideoEncodingDiagnostics()
        let start = DispatchTime.now()
        sample.record(key, submittedAt: start, completedAt: start + .milliseconds(12))
        sample.record(polish, submittedAt: start + .milliseconds(420), completedAt: start + .milliseconds(424),
                      polishStage: 2, sampledAt: start)
        XCTAssertEqual(sample.keyFrameBytes, key.serialize().count)
        XCTAssertEqual(sample.polishBytes, polish.serialize().count)
        XCTAssertEqual(sample.polishMs, 4)
        XCTAssertEqual(sample.polishElapsedMs, 424)
        XCTAssertEqual(sample.polishStage, 2)
        XCTAssertEqual(sample.encodeMs, 11)
        var info = SystemTelemetry(deviceId: "", hostName: "", userName: "", osVersion: "", chipModel: "",
                                   cpuUsagePercent: 0, memoryUsedGB: 0, memoryTotalGB: 0, screenRecordingGranted: true,
                                   accessibilityGranted: true, curtainModeActive: false, activeControllerCount: 1, displays: [])
        let old = try JSONEncoder().encode(info)
        XCTAssertNil(try JSONDecoder().decode(SystemTelemetry.self, from: old).videoSenderDiagnostics)
        var sender = VideoSenderDiagnostics()
        sender.encoding = sample
        info.videoSenderDiagnostics = sender
        let update = ControlEnvelope.telemetryUpdate(info)
        let data = try update.encodeFrame().payload
        XCTAssertEqual(try ControlEnvelope.decode(from: data), update)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains(key.naluData.base64EncodedString()))
    }

    func testMotionCostIsIndependentOfKeyFramesAndPolish() throws {
        let start = DispatchTime.now()
        var stats = VideoEncodingDiagnostics()
        XCTAssertNil(stats.motionEncodeMs)
        for i in 0..<3 {
            let frame = VideoPacket(codec: .hevc, isKeyFrame: i == 0, encodedWidth: 5120,
                                    encodedHeight: 2880, logicalWidth: 2560, logicalHeight: 1440,
                                    timestampUs: UInt64(i), parameterSets: [], naluData: Data([1]))
            stats.record(frame, submittedAt: start + .milliseconds(4),
                         completedAt: start + .milliseconds([120, 39, 90][i]),
                         polishStage: i == 2 ? 1 : nil, queuedAt: start)
        }
        XCTAssertEqual(stats.motionEncodeMs, 35)
        XCTAssertEqual(stats.queueMs, 4)
        XCTAssertEqual(stats.polishMs, 86)
        stats.chromaRetryCount = 2
        stats.encoderProfile = "Main444"
        stats.verifiedChroma = "4:4:4"
        stats.coalescedSamples = 4
        let data = try JSONEncoder().encode(stats)
        XCTAssertEqual(try JSONDecoder().decode(VideoEncodingDiagnostics.self, from: data), stats)
    }
}
