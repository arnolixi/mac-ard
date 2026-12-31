import Foundation
import Network
import XCTest
@testable import ARDCore

final class HybridTransportTests: XCTestCase {
    func testEarlyVideoWaitsForTheTCPBoundary() async throws {
        let link = VideoLoopback()
        defer { link.stop() }
        link.start(holdBoundary: true)
        try await link.wait("UDP 已准备") { $0.publisher.isActive }
        XCTAssertEqual(link.sendFrame(), 1)
        try await link.wait("已发送 UDP 视频") { $0.sentBeforeBoundary }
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
    private(set) var sentBeforeBoundary = false
    private var heldMessages: [VideoTransportMessage] = []
    private var stopped = false

    private(set) lazy var publisher: UDPVideoPublisher = UDPVideoPublisher(
        id: id, codec: codec, queue: queue,
        sendControl: { [weak self] message in self?.forward(message, toReceiver: true) },
        onFeedback: { [weak self] in self?.sawFeedback = true },
        onFallback: { [weak self] _ in self?.publisherFallback = true }
    )
    private lazy var receiver: UDPVideoReceiver = UDPVideoReceiver(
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
                    if case .sent = decoded { self.sentBeforeBoundary = true }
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
