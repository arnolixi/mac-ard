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

    func testChromaNoticeDoesNotConfuseRequestedAndReceivedSampling() {
        XCTAssertNil(Diagnostics.chromaNotice(requested444: true, preferHEVC: true, received: "4:4:4",
                                              sent: "4:4:4", reason: "已恢复"))
        XCTAssertNil(Diagnostics.chromaNotice(requested444: false, preferHEVC: true, received: "4:2:0",
                                              sent: nil, reason: nil))
        XCTAssertEqual(Diagnostics.chromaNotice(requested444: true, preferHEVC: true, received: "4:2:0",
                                                sent: "4:2:0", reason: "编码器未提供所需格式"),
                       "未采用 4:4:4。编码器未提供所需格式")
        XCTAssertTrue(Diagnostics.chromaNotice(requested444: true, preferHEVC: true, received: "4:2:0",
                                               sent: nil, reason: nil)?.contains("未提供原因") == true)
        XCTAssertTrue(Diagnostics.chromaNotice(requested444: true, preferHEVC: false, received: "4:2:0",
                                               sent: nil, reason: nil)?.contains("H.264") == true)
    }

    func testChromaNoticeKeepsUnknownAndTransientMismatchDistinct() {
        let unknown = Diagnostics.chromaNotice(requested444: true, preferHEVC: true, received: nil,
                                               sent: "4:4:4", reason: nil)
        XCTAssertTrue(unknown?.contains("未能确认") == true)
        let mismatch = Diagnostics.chromaNotice(requested444: true, preferHEVC: true, received: "4:4:4",
                                                sent: "4:2:0", reason: "过期原因")
        XCTAssertTrue(mismatch?.contains("不一致") == true)
        XCTAssertFalse(mismatch?.contains("过期原因") == true)
    }

    func testVersion14TelemetryDoesNotClaimAMeasuredChromaOrDynamicLatency() throws {
        let legacy = Data(#"{"skippedSamples":2,"tier":"lanReference","encodeMs":4.5,"hardwareAccelerated":true}"#.utf8)
        let encoding = try JSONDecoder().decode(VideoEncodingDiagnostics.self, from: legacy)
        XCTAssertEqual(encoding.encodeMs, 4.5)
        XCTAssertNil(encoding.verifiedChroma)
        XCTAssertNil(encoding.chromaRetryCount)
        XCTAssertNil(encoding.motionEncodeMs)
        XCTAssertNil(encoding.queueMs)
        XCTAssertNil(encoding.coalescedSamples)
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
