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

    func testCaptureChangesInvalidatePreviousStreamEvents() {
        let current = StreamConfigRequest(tier: .balanced5M)
        let changes = [
            StreamConfigRequest(tier: .lanReference),
            StreamConfigRequest(tier: .balanced5M, displayID: 9),
            StreamConfigRequest(tier: .balanced5M, preferHEVC: false),
            StreamConfigRequest(tier: .balanced5M, wantsEmbeddedCursor: true)
        ]
        for next in changes { XCTAssertFalse(current.hasSameCaptureParameters(as: next)) }

        let viewport = StreamConfigRequest(tier: .balanced5M, viewportPixelWidth: 1280, viewportPixelHeight: 720)
        for size in [(1920, 720), (1280, 1080)] {
            let resized = StreamConfigRequest(tier: .balanced5M, viewportPixelWidth: size.0, viewportPixelHeight: size.1)
            XCTAssertFalse(viewport.hasSameCaptureParameters(as: resized))
        }
    }

    func testRefreshAndControlPreferencesKeepCaptureIdentity() {
        let current = StreamConfigRequest(tier: .lanReference)
        var refresh = StreamConfigRequest(tier: .lanReference, forceKeyFrame: true,
                                          wantsEmbeddedCursor: false, extendedInput: true)
        refresh.clipboardSyncEnabled = true
        XCTAssertTrue(current.hasSameCaptureParameters(as: refresh))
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

    func testPassiveWallCannotChangeInteractive444RequestToH264() {
        let wall = StreamConfigRequest(tier: .wallPreview, preferHEVC: false)
        for tier in [StreamQualityTier.highSpeed12M, .lanReference] {
            let interactive = StreamConfigRequest(tier: tier, preferHEVC: true)
            let legacy = StreamConfigRequest(tier: .balanced5M, preferHEVC: false)
            for pair in [[wall, interactive], [interactive, wall]] {
                XCTAssertEqual(StreamConfigRequest.merged(pair, forceKeyFrame: false)?.preferHEVC, true)
                XCTAssertEqual(StreamConfigRequest.merged(pair + [legacy], forceKeyFrame: false)?.preferHEVC, false)
            }
            XCTAssertEqual(StreamConfigRequest.merged([wall], forceKeyFrame: false)?.preferHEVC, false)
        }
    }
}
