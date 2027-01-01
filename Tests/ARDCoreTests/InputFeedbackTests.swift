import Foundation
import XCTest
@testable import ARDCore

final class InputFeedbackTests: XCTestCase {
    let t = DispatchTime(uptimeNanoseconds: 5_000_000_000)
    func testOnlyNewCapturedPixelsCanConfirmInput() {
        var fence = InputFeedbackFence()
        fence.posted(1, at: t)
        fence.posted(2, at: t + .milliseconds(20))
        XCTAssertTrue(fence.match(displayTime: nil, now: t + 1).isEmpty)
        XCTAssertTrue(fence.match(displayTime: t - .milliseconds(5), now: t + 1).isEmpty)
        XCTAssertTrue(fence.match(displayTime: t + 2, now: t + 1).isEmpty)
        XCTAssertEqual(fence.match(displayTime: t + .milliseconds(15), now: t + 1), [1])
        XCTAssertEqual(fence.match(displayTime: t + .milliseconds(34), now: t + 1), [2])
        XCTAssertTrue(fence.match(displayTime: t + 1, now: t + 1).isEmpty)
        fence.posted(3, at: t + 2)
        XCTAssertTrue(fence.match(displayTime: t + 6, now: t + 6).isEmpty)
    }

    func testFeedbackCanArriveBeforeOrAfterVideoWithoutInflatingLatency() throws {
        var tracker = InputFeedbackTracker()
        let first = try XCTUnwrap(tracker.begin(at: t))
        XCTAssertNil(tracker.begin(at: t + .milliseconds(100)))
        tracker.submitted(timestampUs: 7, at: t + .milliseconds(40))
        tracker.acknowledge(id: first, timestampUs: 7, at: t + .milliseconds(88))
        tracker.acknowledge(id: first, timestampUs: 7, at: t + .milliseconds(99))
        let second = try XCTUnwrap(tracker.begin(at: t + 1))
        tracker.acknowledge(id: second, timestampUs: 9, at: t + 1)
        tracker.submitted(timestampUs: 8, at: t + 1)
        tracker.submitted(timestampUs: 9, at: t + .milliseconds(1080))
        let summary = try XCTUnwrap(tracker.summary(at: t + 2))
        XCTAssertEqual(summary.count, 2)
        XCTAssertEqual(summary.medianMs, 60, accuracy: 0.001)
        XCTAssertEqual(summary.p95Ms, 80, accuracy: 0.001)
        XCTAssertNil(tracker.summary(at: t + 32))
    }

    func testStaleSamplesAndPriorSubscriptionAreDiscarded() throws {
        var tracker = InputFeedbackTracker()
        let stale = try XCTUnwrap(tracker.begin(at: t))
        tracker.reset()
        let fresh = try XCTUnwrap(tracker.begin(at: t + 1))
        XCTAssertNotEqual(stale, fresh)
        tracker.acknowledge(id: stale, timestampUs: 55, at: t + 1)
        tracker.submitted(timestampUs: 55, at: t + 2)
        tracker.acknowledge(id: fresh, timestampUs: 55, at: t + 5)
        XCTAssertNil(tracker.summary(at: t + 5))
    }

    func testSamplingWindowStaysBounded() throws {
        var tracker = InputFeedbackTracker()
        for index in 0..<85 {
            let start = t + .milliseconds(index * 310)
            let id = try XCTUnwrap(tracker.begin(at: start))
            tracker.acknowledge(id: id, timestampUs: id, at: start)
            tracker.submitted(timestampUs: id, at: start + .milliseconds(index))
        }
        let summary = try XCTUnwrap(tracker.summary(at: t + 27))
        XCTAssertEqual(summary.count, 60)
        XCTAssertEqual(summary.p95Ms, 81, accuracy: 0.001)
    }
}
