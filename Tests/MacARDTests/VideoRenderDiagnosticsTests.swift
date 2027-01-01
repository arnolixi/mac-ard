import ARDCore
import Foundation
import XCTest
@testable import MacARD

final class VideoRenderDiagnosticsTests: XCTestCase {
    private typealias Diagnostics = VideoRenderDiagnostics

    private func snapshot(_ seconds: UInt64, frames: Int, submissionMs: UInt64 = 0,
                          total: Int? = nil, dropped: Int = 0, delay: Double = 0,
                          generation: UInt64 = 0) -> Diagnostics.Snapshot {
        let counters = total.map { Diagnostics.RendererCounters(total: $0, dropped: dropped, delay: delay) }
        return .init(timestamp: DispatchTime(uptimeNanoseconds: seconds * 1_000_000_000), generation: generation,
                     submitted: frames, submissionNs: submissionMs * 1_000_000,
                     chroma: nil, viewportPixels: .zero, renderer: counters)
    }

    func testRatesSeparateSubmissionFromEstimatedDisplay() throws {
        let a = snapshot(5, frames: 10, submissionMs: 24, total: 9, dropped: 1, delay: 0.02)
        let b = snapshot(7, frames: 130, submissionMs: 84, total: 127, dropped: 3, delay: 0.136)
        let rates = try XCTUnwrap(Diagnostics.rates(from: a, to: b))
        XCTAssertEqual(rates.submissionFPS, 60)
        XCTAssertEqual(rates.submissionMs, 0.5)
        XCTAssertEqual(rates.displayedFPS, 58)
        XCTAssertEqual(rates.dropped, 2)
        XCTAssertEqual(try XCTUnwrap(rates.delayMs), 1.0, accuracy: 0.001)
    }

    func testUnavailableOrResetSystemCountersDoNotBecomeFakeZeroFPS() throws {
        let a = snapshot(1, frames: 12, total: 10)
        for total: Int? in [nil, 0, 2, 10] {
            let rates = try XCTUnwrap(Diagnostics.rates(from: a, to: snapshot(2, frames: 42, total: total)))
            XCTAssertEqual(rates.submissionFPS, 30)
            XCTAssertNil(rates.displayedFPS)
            XCTAssertNil(rates.dropped)
            XCTAssertNil(rates.delayMs)
        }
        let idle = try XCTUnwrap(Diagnostics.rates(from: a, to: snapshot(2, frames: 12, total: 10)))
        XCTAssertEqual(idle.displayedFPS, 0)
        XCTAssertNil(idle.submissionMs)
        XCTAssertNil(Diagnostics.rates(from: nil, to: a))
        XCTAssertNil(Diagnostics.rates(from: a, to: a))
        XCTAssertNil(Diagnostics.rates(from: a, to: snapshot(2, frames: 0, generation: 1)))
    }

    func testChromaFromHEVCConfigurationAndAVCParameterSets() {
        var hvcc = Data(repeating: 0, count: 24)
        hvcc[1] = 1
        for (index, expected) in ["单色", "4:2:0", "4:2:2", "4:4:4"].enumerated() {
            hvcc[17] = UInt8(index) | 0xfc
            XCTAssertEqual(Diagnostics.hevcChroma(hvcc.dropFirst()), expected)
        }
        XCTAssertNil(Diagnostics.hevcChroma(Data([1])))
        XCTAssertNil(Diagnostics.hevcChroma(Data(repeating: 0, count: 23)))
        XCTAssertEqual(Diagnostics.h264Chroma(Data([0x67, 77, 0, 31, 0x80])), "4:2:0")
        XCTAssertEqual(Diagnostics.h264Chroma(Data([0, 0x67, 100, 0, 31, 0xa0]).dropFirst()), "4:2:0")
        XCTAssertEqual(Diagnostics.h264Chroma(Data([0x67, 122, 0, 31, 0xb0])), "4:2:2")
        XCTAssertEqual(Diagnostics.h264Chroma(Data([0x67, 244, 0, 31, 0x90])), "4:4:4")
        XCTAssertNil(Diagnostics.h264Chroma(Data([0x67, 100, 0, 31, 0])))
        XCTAssertNil(Diagnostics.h264Chroma(Data([0x68, 77, 0, 31, 0x80])))
    }

    func testScaleUsesLocalBackingPixelsAndPreservesStretch() {
        let encoded = CGSize(width: 1920, height: 1080)
        XCTAssertEqual(Diagnostics.scaleLabel(encoded: encoded, viewport: CGSize(width: 3840, height: 2160)), "2.00×")
        XCTAssertEqual(Diagnostics.scaleLabel(encoded: encoded, viewport: CGSize(width: 1920, height: 540)), "1.00× / 0.50×")
        XCTAssertEqual(Diagnostics.scaleLabel(encoded: encoded, viewport: .zero), "—")
    }

    func testFallbackPrefersSpecificReasonWithoutCombiningBothEnds() {
        let peer = UDPVideoFallbackReason.peerRequested.rawValue
        let detail = UDPVideoFallbackReason.ackTimeout.rawValue
        XCTAssertEqual(Diagnostics.fallbackReason(sender: detail, receiver: peer), detail)
        XCTAssertEqual(Diagnostics.fallbackReason(sender: peer, receiver: detail), detail)
        XCTAssertNil(Diagnostics.fallbackReason(sender: nil, receiver: nil))
    }

    func testHiddenCoveredAndScrolledOutTilesSuspendDecoding() {
        let tile = CGRect(x: 20, y: 0, width: 300, height: 180)
        XCTAssertFalse(WallPreviewVisibility.canRender(windowVisible: false, hidden: false, visibleArea: tile, cover: nil))
        XCTAssertFalse(WallPreviewVisibility.canRender(windowVisible: true, hidden: true, visibleArea: tile, cover: nil))
        XCTAssertFalse(WallPreviewVisibility.canRender(windowVisible: true, hidden: false, visibleArea: .zero, cover: nil))
        XCTAssertFalse(WallPreviewVisibility.canRender(windowVisible: true, hidden: false, visibleArea: tile, cover: tile))
        XCTAssertTrue(WallPreviewVisibility.canRender(windowVisible: true, hidden: false, visibleArea: tile,
                                                      cover: tile.offsetBy(dx: 5, dy: 0)))
        XCTAssertTrue(WallPreviewVisibility.canRender(windowVisible: true, hidden: false, visibleArea: tile, cover: nil))
    }
}
