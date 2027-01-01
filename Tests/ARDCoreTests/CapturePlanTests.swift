import XCTest
@testable import ARDCore

final class CapturePlanTests: XCTestCase {
    private func plan(_ request: StreamConfigRequest, displayID: UInt32 = 1) -> CapturePlan {
        CapturePlan(request: request, displayID: displayID, logicalWidth: 1920, logicalHeight: 1028,
                    sourcePixelWidth: 3840, sourcePixelHeight: 2056)
    }

    func testWallToReferenceSwitchRequiresFreshHiDPIFrame() {
        let wall = StreamConfigRequest(tier: .wallPreview, viewportPixelWidth: 800, viewportPixelHeight: 500)
        let remote = StreamConfigRequest(tier: .lanReference, forceKeyFrame: true)
        let preview = plan(wall)
        let full = plan(remote)
        XCTAssertEqual(preview.width, 800)
        XCTAssertEqual(preview.height, 428)
        XCTAssertEqual(full.width, 3840)
        XCTAssertEqual(full.height, 2056)
        XCTAssertFalse(full.canReuseCapture(from: preview))
        XCTAssertFalse(preview.canReuseCapture(from: full))
        XCTAssertEqual(plan(StreamConfigRequest.merged([wall, remote], forceKeyFrame: true)!), full)
        XCTAssertEqual(plan(StreamConfigRequest(tier: .lanReference, viewportPixelWidth: 800, viewportPixelHeight: 500)), full)
    }

    func testCaptureReuseRequiresSameDisplayAndPixelFormat() {
        let request = StreamConfigRequest(tier: .lanReference)
        let full = plan(request)
        XCTAssertTrue(full.canReuseCapture(from: plan(StreamConfigRequest(tier: .highSpeed12M))))
        XCTAssertFalse(full.canReuseCapture(from: plan(request, displayID: 2)))
        let low = plan(StreamConfigRequest(tier: .balanced5M))
        XCTAssertEqual(low.width, 2880)
        XCTAssertFalse(low.canReuseCapture(from: full))
        let small = plan(StreamConfigRequest(tier: .balanced5M, viewportPixelWidth: 800, viewportPixelHeight: 500))
        XCTAssertEqual(small.width, 880)
        XCTAssertEqual(small.height, 470)
        XCTAssertFalse(small.canReuseCapture(from: low))
    }

    func testReferencePreservesAspectRatioAndHonorsLongEdgeLimit() {
        let big = CapturePlan(request: StreamConfigRequest(tier: .lanReference), displayID: 8,
                              logicalWidth: 3072, logicalHeight: 1728, sourcePixelWidth: 6144, sourcePixelHeight: 3456)
        XCTAssertEqual(big.sourcePixelWidth, 6144)
        XCTAssertEqual(big.sourcePixelHeight, 3456)
        XCTAssertEqual(big.width, 5120)
        XCTAssertEqual(big.height, 2880)
    }
}
