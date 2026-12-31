import Dispatch
import Foundation
import XCTest
@testable import ARDCore

final class VideoReceptionStatsTests: XCTestCase {
    private func packet(width: UInt16, height: UInt16, codec: VideoCodecKind = .hevc) -> VideoPacket {
        VideoPacket(
            codec: codec, isKeyFrame: true, encodedWidth: width, encodedHeight: height,
            logicalWidth: 1920, logicalHeight: 1028, timestampUs: 1, parameterSets: [],
            naluData: Data([1])
        )
    }

    func testFormatReportsEncodedPixelsIndependentlyOfLogicalSize() throws {
        var stats = VideoReceptionStats()
        let preview = packet(width: 800, height: 428)
        let initial = try XCTUnwrap(stats.record(preview, payloadBytes: 20))
        XCTAssertEqual(initial.encodedWidth, 800)
        XCTAssertEqual(initial.logicalWidth, 1920)
        XCTAssertTrue(initial.looksLikeWallPreview)
        XCTAssertNil(stats.record(preview, payloadBytes: 20))

        let upgraded = packet(width: 3840, height: 2056)
        let full = try XCTUnwrap(stats.record(upgraded, payloadBytes: 20))
        XCTAssertFalse(full.looksLikeWallPreview)
        XCTAssertEqual(full.encodedHeight, 2056)
        XCTAssertEqual(full.logicalHeight, 1028)
        let fallback = packet(width: 3840, height: 2056, codec: .h264)
        XCTAssertEqual(stats.record(fallback, payloadBytes: 20)?.codec, .h264)
    }

    func testRatesUseActualElapsedTimeAndClearAfterSampling() throws {
        let start = DispatchTime(uptimeNanoseconds: 1_000_000_000)
        var stats = VideoReceptionStats(start: start)
        let frame = packet(width: 3840, height: 2056)
        for _ in 0..<90 {
            _ = stats.record(frame, payloadBytes: 25_000)
        }
        XCTAssertNil(stats.sample(at: start))
        let rates = try XCTUnwrap(stats.sample(at: start + .milliseconds(1500)))
        XCTAssertEqual(rates.mbps, 12, accuracy: 0.001)
        XCTAssertEqual(rates.fps, 60, accuracy: 0.001)
        XCTAssertEqual(stats.sample(at: start + .seconds(3)), .zero)
        XCTAssertNil(stats.record(frame, payloadBytes: 25_000))
    }

    func testPreviewDetectionExcludesSmallNativeDesktopsAndUsesLongEdge() {
        let native = VideoReceptionStats.Format(
            codec: .hevc, encodedWidth: 800, encodedHeight: 600, logicalWidth: 800, logicalHeight: 600
        )
        XCTAssertFalse(native.looksLikeWallPreview)
        let portrait = VideoReceptionStats.Format(
            codec: .hevc, encodedWidth: 428, encodedHeight: 800, logicalWidth: 1028, logicalHeight: 1920
        )
        XCTAssertTrue(portrait.looksLikeWallPreview)
        XCTAssertTrue(packet(width: 800, height: 428).looksLikeWallPreview)
        XCTAssertFalse(packet(width: 2880, height: 1542).looksLikeWallPreview)
    }
}
