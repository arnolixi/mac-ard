import XCTest
@testable import ARDCore

final class StreamSelectionTests: XCTestCase {
    private let preview = StreamConfigRequest(
        tier: .wallPreview, viewportPixelWidth: 800, viewportPixelHeight: 500
    )

    func testIdleAndPreviewOnly() {
        let idle = StreamConfigRequest(tier: .idle, preferHEVC: false)
        XCTAssertNil(StreamConfigRequest.merged([], forceKeyFrame: false))
        XCTAssertNil(StreamConfigRequest.merged([idle], forceKeyFrame: false))
        XCTAssertEqual(StreamConfigRequest.merged([idle, preview], forceKeyFrame: false), preview)
    }

    func testReferenceTierIgnoresSmallViewportEvenFromOlderClient() {
        let reference = StreamConfigRequest(
            tier: .lanReference, displayID: 13, viewportPixelWidth: 1024, viewportPixelHeight: 600
        )
        for requests in [[reference], [reference, preview], [preview, reference]] {
            XCTAssertEqual(
                StreamConfigRequest.merged(requests, fallbackDisplayID: 7, forceKeyFrame: true),
                StreamConfigRequest(tier: .lanReference, displayID: 13, forceKeyFrame: true)
            )
        }
    }

    func testUnconstrainedRemoteKeepsTierLimitWithOtherViewers() {
        let adaptive = StreamConfigRequest(
            tier: .balanced5M, viewportPixelWidth: 1280, viewportPixelHeight: 720
        )
        for tier in [StreamQualityTier.balanced5M, .ultra5M, .highSpeed12M] {
            let fullSize = StreamConfigRequest(tier: tier)
            XCTAssertEqual(
                StreamConfigRequest.merged([preview, adaptive, fullSize], forceKeyFrame: false),
                fullSize
            )
        }
    }

    func testAdaptiveViewportsExcludePreviewButKeepSharedCodecCompatibility() {
        let wall = StreamConfigRequest(
            tier: .wallPreview, displayID: 1, viewportPixelWidth: 800, viewportPixelHeight: 500,
            preferHEVC: false
        )
        let wide = StreamConfigRequest(
            tier: .ecoLowBW, viewportPixelWidth: 720, viewportPixelHeight: 360
        )
        let tall = StreamConfigRequest(
            tier: .balanced5M, viewportPixelWidth: 600, viewportPixelHeight: 480, forceKeyFrame: true
        )
        XCTAssertEqual(
            StreamConfigRequest.merged([wall, wide, tall], fallbackDisplayID: 42, forceKeyFrame: false),
            StreamConfigRequest(
                tier: .balanced5M, displayID: 42, viewportPixelWidth: 720, viewportPixelHeight: 480,
                preferHEVC: false
            )
        )
    }
}
