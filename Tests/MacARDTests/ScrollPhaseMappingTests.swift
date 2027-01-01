import AppKit
import XCTest
@testable import MacARD

final class ScrollPhaseMappingTests: XCTestCase {
    func testAppKitAndQuartzUseDifferentPhaseNumbers() {
        let cases: [(NSEvent.Phase, Int64, Int64)] = [
            ([], 0, 0), (.mayBegin, 128, 0), (.began, 1, 1), (.changed, 2, 2),
            (.stationary, 2, 2), (.ended, 4, 3), (.cancelled, 8, 3)
        ]
        for (phase, scroll, momentum) in cases {
            let raw = UInt8(phase.rawValue)
            XCTAssertEqual(ScrollPhaseMapping.scroll(raw), scroll)
            XCTAssertEqual(ScrollPhaseMapping.momentum(raw), momentum)
        }
    }
}
