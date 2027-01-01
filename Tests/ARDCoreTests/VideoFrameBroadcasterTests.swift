import XCTest
@testable import ARDCore

final class VideoFrameBroadcasterTests: XCTestCase {
    private func packet(_ n: UInt64, key: Bool = false, width: UInt16 = 1920) -> VideoPacket {
        let part = Data([1])
        return VideoPacket(codec: .hevc, isKeyFrame: key, encodedWidth: width, encodedHeight: width / 2,
                           logicalWidth: 1920, logicalHeight: 960, timestampUs: n,
                           parameterSets: key ? [part, part, part] : [], naluData: part)
    }

    func testJoiningAfterDeltaWaitsForNewReferenceWithoutInterruptingExistingViewer() {
        let feed = VideoFrameBroadcaster()
        var first: [UInt64] = [], second: [UInt64] = [], requests = 0
        feed.addListener { first.append($0.timestampUs) }
        feed.broadcast(packet(1, key: true))
        feed.broadcast(packet(2))
        feed.onNeedsKeyFrame = { requests += 1 }
        feed.addListener { second.append($0.timestampUs) }
        feed.broadcast(packet(3))
        feed.broadcast(packet(4, key: true))
        feed.broadcast(packet(5))
        XCTAssertEqual(requests, 1)
        XCTAssertEqual(first, [1, 2, 3, 4, 5])
        XCTAssertEqual(second, [4, 5])
    }

    func testCurrentStaticKeyFrameCanBeReplayedAndClearInvalidatesReferences() {
        let feed = VideoFrameBroadcaster()
        var frames: [UInt64] = []
        feed.onNeedsKeyFrame = { XCTFail("current frame should be replayed") }
        feed.broadcast(packet(1, key: true))
        let id = feed.addListener { frames.append($0.timestampUs) }
        feed.clearCache()
        feed.broadcast(packet(2))
        feed.broadcast(packet(3, key: true))
        feed.removeListener(id)
        feed.broadcast(packet(4))
        XCTAssertEqual(frames, [1, 3])
        XCTAssertFalse(feed.hasListeners)
    }

    func testDeliveryCannotOvertakeListenerInitializationOrReplay() {
        let feed = VideoFrameBroadcaster()
        var events: [UInt64] = []
        feed.broadcast(packet(1, key: true, width: 800))
        feed.addListener(skipWallPreviewCache: true, onSkippedOrMissingCache: {
            feed.broadcast(self.packet(2, width: 800))
            feed.broadcast(self.packet(3, key: true))
            events.append(0)
        }) { packet in
            if packet.timestampUs == 3 { feed.broadcast(self.packet(4)) }
            events.append(packet.timestampUs)
        }
        XCTAssertEqual(events, [0, 3, 4])
    }

    func testBlockedInitializationDropsBrokenChainAndRequestsOnce() {
        let feed = VideoFrameBroadcaster()
        var requests = 0
        var frames: [UInt64] = []
        feed.onNeedsKeyFrame = { requests += 1 }
        feed.addListener(onSkippedOrMissingCache: {
            feed.broadcast(self.packet(1, key: true))
            for n in 2...100 { feed.broadcast(self.packet(UInt64(n))) }
        }) { frames.append($0.timestampUs) }
        XCTAssertEqual(requests, 1)
        XCTAssertEqual(frames, [])
        feed.broadcast(packet(101, key: true))
        feed.broadcast(packet(102))
        XCTAssertEqual(frames, [101, 102])
    }
}
