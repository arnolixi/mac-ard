import CoreGraphics
import XCTest
@testable import MacARD

final class RemoteCursorRegionTests: XCTestCase {
    private let bounds = CGRect(x: 0, y: 0, width: 1000, height: 800)

    func testOnlyAReadyRemotePointerInAnActiveControlSessionReplacesTheLocalCursor() {
        for embedded in [false, true] {
            for ready in [false, true] {
                for controlling in [false, true] {
                    for tools in [false, true] {
                        let area = RemoteCursorRegion.rect(includesCursor: embedded, displayReady: ready,
                            controlling: controlling, localInteraction: tools,
                            video: bounds, visible: bounds, content: bounds)
                        XCTAssertEqual(area, embedded && ready && controlling && !tools ? bounds : nil)
                    }
                }
            }
        }
    }

    func testLetterboxingClippingAndWindowToolbarPreserveLocalPointer() throws {
        let content = CGRect(x: 0, y: 0, width: 1000, height: 760)
        let visible = CGRect(x: 0, y: 20, width: 970, height: 780)
        let area = try XCTUnwrap(RemoteCursorRegion.rect(includesCursor: true, displayReady: true,
            controlling: true, localInteraction: false, video: bounds.insetBy(dx: 80, dy: 0),
            visible: visible, content: content))
        XCTAssertEqual(area, CGRect(x: 80, y: 20, width: 840, height: 740))
        XCTAssertFalse(area.contains(CGPoint(x: 5, y: 500)))
        XCTAssertFalse(area.contains(CGPoint(x: 500, y: 799)))
        XCTAssertTrue(area.contains(CGPoint(x: 81, y: 21)))
        XCTAssertTrue(area.contains(CGPoint(x: 919, y: 759)))
    }

    func testHiddenOrEmptyCanvasDoesNotHidePointer() {
        for visible in [CGRect.zero, .null, bounds.offsetBy(dx: 1010, dy: 0)] {
            XCTAssertNil(RemoteCursorRegion.rect(includesCursor: true, displayReady: true, controlling: true,
                                                localInteraction: false, video: bounds, visible: visible, content: bounds))
        }
    }
}
