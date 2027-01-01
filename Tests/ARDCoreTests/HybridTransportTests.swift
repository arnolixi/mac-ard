import Foundation
import Network
import XCTest
@testable import ARDCore

final class HybridTransportTests: XCTestCase {
    func testLargeKeyFrameFollowedByFourInterFramesStaysOnUDP() async throws {
        let link = VideoLoopback()
        defer { link.stop() }
        link.start(dropAcknowledgments: true)
        try await link.wait("UDP 已准备") { $0.began && $0.publisher.isActive }
        var packets = [VideoPacket]()
        for index in 0..<5 {
            let parameters: [Data] = index == 0 ? link.packet.parameterSets : []
            let payload = Data(repeating: UInt8(index), count: index == 0 ? 180_000 : 5_000)
            let packet = VideoPacket(
                codec: .hevc, isKeyFrame: index == 0, includesCursor: true, encodedWidth: 3840, encodedHeight: 2056,
                logicalWidth: 1920, logicalHeight: 1028, timestampUs: UInt64(index * 16_667),
                parameterSets: parameters, naluData: payload
            )
            packets.append(packet)
        }
        link.queue.sync {
            XCTAssertTrue(link.publisher.canAcceptFrameForEncoding)
            for packet in packets {
                // 模拟已进编码器的帧集中回调。即使编码前背压刚生效，也必须按顺序发送。
                XCTAssertTrue(link.publisher.send(packet.serialize(), tier: .highSpeed12M))
                if packet.isKeyFrame { XCTAssertFalse(link.publisher.canAcceptFrameForEncoding) }
            }
            XCTAssertFalse(link.publisher.canAcceptFrameForEncoding)
            XCTAssertEqual(link.publisher.diagnostics.queuedFrames, 5)
            XCTAssertEqual(link.publisher.diagnostics.inFlightFrames, 5)
            XCTAssertEqual(link.publisher.diagnostics.inFlightBytes, packets.reduce(0) { $0 + $1.serialize().count })
        }
        try await link.wait("发完所有帧后编码前背压解除") {
            $0.ack == 5 && $0.sawFeedback && $0.publisher.canAcceptFrameForEncoding
        }
        link.queue.sync {
            XCTAssertEqual(link.received, packets)
            XCTAssertEqual(link.publisher.inFlightFrames, 5)
            link.acknowledge(through: link.ack)
            XCTAssertTrue(link.publisher.isActive)
            XCTAssertFalse(link.publisherFallback || link.receiverFallback)
        }
        try await link.wait("累计确认释放所有帧") { $0.publisher.inFlightFrames == 0 }
        link.queue.sync {
            let metrics = link.publisher.diagnostics
            XCTAssertEqual(metrics.queuedFrames, 0)
            XCTAssertEqual(metrics.inFlightBytes, 0)
            XCTAssertGreaterThan(metrics.queueMs ?? 0, 0)
            XCTAssertGreaterThanOrEqual(metrics.ackMs ?? 0, metrics.queueMs ?? 0)
        }
    }

    func testFrameAboveFiveMbpsBudgetReportsLocalCauseOnce() async throws {
        let link = VideoLoopback()
        defer { link.stop() }
        link.start()
        try await link.wait("UDP 已准备") { $0.began && $0.publisher.isActive }
        link.queue.sync {
            XCTAssertFalse(link.publisher.send(Data(repeating: 0, count: 269_153), tier: .ultra5M))
            XCTAssertFalse(link.publisher.isActive)
            XCTAssertFalse(link.publisher.send(Data([1]), tier: .ultra5M))
        }
        try await link.wait("双方完成回退") { $0.publisherFallback && $0.receiverFallback }
        link.queue.sync {
            XCTAssertEqual(link.publisher.diagnostics.fallbackCount, 1)
            XCTAssertEqual(link.publisher.diagnostics.lastFallbackReason, UDPVideoFallbackReason.frameOverBudget.rawValue)
            XCTAssertEqual(link.publisher.diagnostics.queueRejections, 0)
            XCTAssertEqual(link.receiver.diagnostics.fallbackCount, 1)
            XCTAssertEqual(link.receiver.diagnostics.lastFallbackReason, UDPVideoFallbackReason.peerRequested.rawValue)
        }
    }

    func testEarlyAckDoesNotFreeUnfinishedLocalSend() async throws {
        let link = VideoLoopback()
        defer { link.stop() }
        link.start()
        try await link.wait("UDP 已准备") { $0.began && $0.publisher.isActive }
        link.queue.sync {
            XCTAssertTrue(link.publisher.send(link.packet.serialize(), tier: .lanReference))
            // 在串行控制队列处理发送完成回调前模拟到达的累计 ACK。
            link.acknowledge(through: 1)
            XCTAssertEqual(link.publisher.inFlightFrames, 1)
        }
        try await link.wait("已收到视频并释放等待完成的帧") {
            $0.received.count == 1 && $0.publisher.inFlightFrames == 0
        }
        link.queue.sync { XCTAssertFalse(link.publisherFallback || link.receiverFallback) }
    }

    func testFullWindowMayArriveBeforeTCPBoundary() async throws {
        let link = VideoLoopback()
        defer { link.stop() }
        link.start(holdBoundary: true)
        try await link.wait("UDP 已准备") { $0.publisher.isActive }
        let count = StreamQualityTier.lanReference.maxInFlightFramesWatermark
        for number in 1...count {
            XCTAssertEqual(link.sendFrame(), number)
            try await link.wait("UDP 发包队列排空") { $0.sentThroughBeforeBoundary == UInt64(number) }
        }
        try await Task.sleep(nanoseconds: 40_000_000)
        link.queue.sync {
            XCTAssertTrue(link.received.isEmpty)
            XCTAssertFalse(link.publisher.canAcceptFrameForEncoding)
            XCTAssertFalse(link.publisher.send(link.packet.serialize(), tier: .lanReference))
            XCTAssertTrue(link.publisher.isActive)
            XCTAssertEqual(link.publisher.diagnostics.queueRejections, 1)
            XCTAssertEqual(link.publisher.diagnostics.fallbackCount, 0)
            link.releaseBoundary()
        }
        try await link.wait("完整窗口按序确认") { $0.ack == UInt64(count) && $0.publisher.inFlightFrames == 0 }
        link.queue.sync {
            XCTAssertEqual(link.received, Array(repeating: link.packet, count: count))
            XCTAssertTrue(link.publisher.canAcceptFrameForEncoding)
            XCTAssertFalse(link.publisherFallback || link.receiverFallback)
        }
    }

    func testEarlyVideoWaitsForTheTCPBoundary() async throws {
        let link = VideoLoopback()
        defer { link.stop() }
        link.start(holdBoundary: true)
        try await link.wait("UDP 已准备") { $0.publisher.isActive }
        XCTAssertEqual(link.sendFrame(), 1)
        try await link.wait("已发送 UDP 视频") { $0.sentThroughBeforeBoundary == 1 }
        try await Task.sleep(nanoseconds: 40_000_000)
        link.queue.sync {
            XCTAssertTrue(link.received.isEmpty)
            XCTAssertEqual(link.ack, 0)
            link.releaseBoundary()
        }
        try await link.wait("释放早到帧") { $0.ack == 1 }
        link.queue.sync {
            XCTAssertEqual(link.received, [link.packet])
            XCTAssertTrue(link.publisher.isActive)
        }
    }

    func testUDPVideoAndReliableAcknowledgment() async throws {
        let link = VideoLoopback()
        defer { link.stop() }
        link.start()
        try await link.wait("开始 UDP 传输") { $0.began && $0.publisher.isActive }
        let pending = link.sendFrame()
        XCTAssertEqual(pending, 1)
        try await link.wait("完整帧和确认") { $0.ack == 1 && $0.publisher.inFlightFrames == 0 }
        link.queue.sync {
            XCTAssertEqual(link.received, [link.packet])
            XCTAssertEqual(link.receivedBytes, link.packet.serialize().count)
            XCTAssertTrue(link.publisher.isActive)
            XCTAssertTrue(link.sawFeedback)
            XCTAssertEqual(link.publisher.inFlightBytes, 0)
            let metrics = link.receiver.diagnostics
            XCTAssertTrue(metrics.isActive)
            XCTAssertEqual(metrics.expectedFragments, 4)
            XCTAssertEqual(metrics.receivedFragments, 4)
            XCTAssertNotNil(metrics.udpRTTMs)
            link.receiver.updateRTT(0.350)
            XCTAssertEqual(link.receiver.diagnostics.udpRTTMs, metrics.udpRTTMs)
            XCTAssertFalse(link.publisherFallback || link.receiverFallback)
        }
    }

    func testMissingSessionFallsBackWithoutSwitchingToUDP() async throws {
        let link = VideoLoopback()
        defer { link.stop() }
        link.start(allowLookup: false)
        try await link.wait("探测失败后恢复 TCP") { $0.receiverFallback }
        link.queue.sync {
            XCTAssertTrue(link.sawLookup)
            XCTAssertFalse(link.began || link.publisher.isActive)
            XCTAssertTrue(link.received.isEmpty)
            XCTAssertFalse(link.receiver.diagnostics.isActive)
            XCTAssertEqual(link.receiver.diagnostics.fallbackCount, 1)
            XCTAssertNotNil(link.receiver.diagnostics.lastFallbackReason)
        }
    }

    func testUnacknowledgedFrameReleasesBackpressureOnFallback() async throws {
        let link = VideoLoopback()
        defer { link.stop() }
        link.start(dropAcknowledgments: true)
        try await link.wait("开始 UDP 传输") { $0.began && $0.publisher.isActive }
        let pending = link.sendFrame()
        XCTAssertEqual(pending, 1)
        try await link.wait("视频确认超时后双方恢复 TCP") { $0.publisherFallback && $0.receiverFallback }
        link.queue.sync {
            XCTAssertEqual(link.received, [link.packet])
            XCTAssertEqual(link.ack, 1)
            XCTAssertFalse(link.publisher.isActive)
            XCTAssertEqual(link.publisher.inFlightFrames, 0)
            XCTAssertEqual(link.publisher.inFlightBytes, 0)
            XCTAssertEqual(link.publisher.diagnostics.lastFallbackReason, UDPVideoFallbackReason.ackTimeout.rawValue)
            XCTAssertEqual(link.publisher.diagnostics.fallbackCount, 1)
        }
    }

    func testDelayedTCPBeganDoesNotTriggerFalseProbeFallback() async throws {
        let link = VideoLoopback()
        defer { link.stop() }
        link.start(holdBoundary: true)
        try await link.wait("UDP 已准备") { $0.publisher.isActive }
        // 模拟跨网高延迟下 .began 在 >350ms 后才到达接收端，跨越原 0.3s 探测重试周期
        try await Task.sleep(nanoseconds: 380_000_000)
        link.queue.sync { link.releaseBoundary() }
        try await link.wait("边界释放激活") { $0.began }
        XCTAssertEqual(link.sendFrame(), 1)
        try await link.wait("高延迟激活后正常收帧") { $0.ack == 1 }
        link.queue.sync {
            XCTAssertFalse(link.publisherFallback || link.receiverFallback)
            XCTAssertEqual(link.received, [link.packet])
        }
    }
}

/// 媒体走实际 IPv4 回环，TCP 控制消息在同一串行队列异步转发。
private final class VideoLoopback: @unchecked Sendable {
    let queue = DispatchQueue(label: "com.macard.tests.video-loopback")
    private let id = UUID()
    let packet = VideoPacket(
        codec: .hevc, isKeyFrame: true, encodedWidth: 3840, encodedHeight: 2056,
        logicalWidth: 1920, logicalHeight: 1028, timestampUs: 123_456,
        parameterSets: [Data([0x40, 1]), Data([0x42, 1]), Data([0x44, 1])],
        naluData: Data((0..<4099).map { UInt8(truncatingIfNeeded: $0) })
    )
    private var codec: VideoDatagramCodec {
        VideoDatagramCodec(sessionID: id, passcode: "test", challenge: "loopback", clientID: "client")
    }

    private(set) var began = false
    private(set) var sawLookup = false
    private(set) var sawFeedback = false
    private(set) var receiverFallback = false
    private(set) var publisherFallback = false
    private(set) var ack: UInt64 = 0
    private(set) var received: [VideoPacket] = []
    private(set) var receivedBytes = 0
    private var allowLookup = true
    private var dropAcknowledgments = false
    private var holdBoundary = false
    private(set) var sentThroughBeforeBoundary: UInt64 = 0
    private var heldMessages: [VideoTransportMessage] = []
    private var stopped = false

    private(set) lazy var publisher: UDPVideoPublisher = UDPVideoPublisher(
        id: id, codec: codec, queue: queue,
        sendControl: { [weak self] message in self?.forward(message, toReceiver: true) },
        onFeedback: { [weak self] in self?.sawFeedback = true },
        onFallback: { [weak self] _ in self?.publisherFallback = true }
    )
    private(set) lazy var receiver: UDPVideoReceiver = UDPVideoReceiver(
        id: id, codec: codec, queue: queue,
        sendControl: { [weak self] message in self?.forward(message, toReceiver: false) },
        onVideo: { [weak self] packet, count in
            self?.received.append(packet)
            self?.receivedBytes += count
        },
        onFallback: { [weak self] in self?.receiverFallback = true }
    )
    private lazy var listener = UDPVideoListener(queue: queue) { [weak self] id in
        guard let self, !self.stopped, id == self.id else { return nil }
        self.sawLookup = true
        return self.allowLookup ? self.publisher : nil
    }

    private func forward(_ message: VideoTransportMessage, toReceiver: Bool) {
        queue.async { [weak self] in
            guard let self, !self.stopped,
                  let frame = try? ControlEnvelope.videoTransport(message).encodeFrame(),
                  case let .videoTransport(decoded)? = try? ControlEnvelope.decode(from: frame.payload) else { return }
            if toReceiver {
                if self.holdBoundary {
                    self.heldMessages.append(decoded)
                    if case let .sent(_, through, _) = decoded { self.sentThroughBeforeBoundary = through }
                    return
                }
                self.receiver.handle(decoded)
                if case .began(let id) = decoded, id == self.id { self.began = true }
            } else {
                if case let .ack(id, through) = decoded, id == self.id {
                    self.ack = through
                    if self.dropAcknowledgments { return }
                }
                self.publisher.handle(decoded)
            }
        }
    }

    func acknowledge(through: UInt64) {
        publisher.handle(.ack(id: id, through: through))
    }

    func releaseBoundary() {
        holdBoundary = false
        for message in heldMessages {
            receiver.handle(message)
            if case .began(let id) = message, id == self.id { began = true }
        }
        heldMessages.removeAll()
    }

    func start(allowLookup: Bool = true, dropAcknowledgments: Bool = false, holdBoundary: Bool = false) {
        queue.sync {
            self.allowLookup = allowLookup
            self.dropAcknowledgments = dropAcknowledgments
            self.holdBoundary = holdBoundary
            listener.start(port: 0) { [weak self] rawPort in
                guard let self, !self.stopped, rawPort > 0, let port = NWEndpoint.Port(rawValue: rawPort) else { return }
                self.receiver.start(to: .hostPort(host: .ipv4(.loopback), port: port))
            }
        }
    }

    func sendFrame() -> Int {
        queue.sync {
            guard publisher.send(packet.serialize(), tier: .lanReference) else { return -1 }
            return publisher.inFlightFrames
        }
    }

    func wait(_ stage: String, until condition: (VideoLoopback) -> Bool) async throws {
        let deadline = DispatchTime.now() + 5
        while !queue.sync(execute: { condition(self) }) {
            guard DispatchTime.now() < deadline else {
                throw NSError(domain: "VideoLoopback", code: 1, userInfo: [NSLocalizedDescriptionKey: "\(stage)超时"])
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    func stop() {
        queue.sync {
            stopped = true
            receiver.stop()
            publisher.stop()
            listener.stop()
        }
    }
}
