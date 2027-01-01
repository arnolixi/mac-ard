import CoreGraphics
import XCTest
@testable import MacARD

final class RemotePointerRecoveryTests: XCTestCase {
    func testReadinessRequiresAValidStreamAndActualRenderer() {
        for valid in [false, true] {
            for rendering in [false, true] {
                for displayed: Bool? in [true, false, nil] {
                    let ready = RemoteCursorRegion.presentationReady(hasReference: valid, rendering: rendering, layerReady: displayed)
                    XCTAssertEqual(ready, valid && rendering && displayed != false)
                }
            }
        }
    }

    func testAlignmentNeverDragsOrEntersLocalChrome() {
        let rect = CGRect(x: 10, y: 20, width: 100, height: 180)
        let point = CGPoint(x: 60, y: 110)
        XCTAssertTrue(RemoteCursorRegion.canAlign(point: point, region: rect, heldInput: false, buttons: 0, editingText: false))
        XCTAssertFalse(RemoteCursorRegion.canAlign(point: point, region: nil, heldInput: false, buttons: 0, editingText: false))
        XCTAssertFalse(RemoteCursorRegion.canAlign(point: .zero, region: rect, heldInput: false, buttons: 0, editingText: false))
        XCTAssertFalse(RemoteCursorRegion.canAlign(point: point, region: rect, heldInput: true, buttons: 0, editingText: false))
        XCTAssertFalse(RemoteCursorRegion.canAlign(point: point, region: rect, heldInput: false, buttons: 4, editingText: false))
        XCTAssertFalse(RemoteCursorRegion.canAlign(point: point, region: rect, heldInput: false, buttons: 0, editingText: true))
    }

    func testStaticDesktopNeverTriggersRefresh() {
        var watch = RemoteCursorWatch()
        XCTAssertEqual(watch.check(at: 200, lastFrame: 0), .idle)
        XCTAssertEqual(watch.moved(at: 201, rttMs: 10), 0.25)
        XCTAssertEqual(watch.check(at: 201.25, lastFrame: 201.1), .idle)
        XCTAssertEqual(watch.check(at: 500, lastFrame: 201.1), .idle)
        XCTAssertFalse(watch.usesLocalCursor)
    }

    func testMovingPointerDoesNotPostponeRecoveryAndRequestsOneRefresh() {
        var watch = RemoteCursorWatch()
        XCTAssertEqual(watch.moved(at: 1, rttMs: 12), 0.25)
        XCTAssertNil(watch.moved(at: 1.20, rttMs: 12))
        XCTAssertEqual(watch.check(at: 1.25, lastFrame: 0.9), .requestRefresh)
        XCTAssertTrue(watch.usesLocalCursor)
        XCTAssertNil(watch.moved(at: 1.30, rttMs: 12))
        XCTAssertEqual(watch.check(at: 1.4, lastFrame: 0.9), .checkAfter(0.1))
        XCTAssertEqual(watch.check(at: 3, lastFrame: 0.9), .suspendUntilKeyFrame)
        XCTAssertEqual(watch.check(at: 3.1, lastFrame: 0.9), .checkAfter(0.1))
        XCTAssertEqual(watch.check(at: 3.2, lastFrame: 3.15), .idle)
        XCTAssertFalse(watch.usesLocalCursor)
    }

    func testLateFrameResumesPointerEvenWithContinuousMovement() {
        var watch = RemoteCursorWatch()
        XCTAssertEqual(watch.moved(at: 10, rttMs: 500), 0.85)
        XCTAssertEqual(watch.check(at: 10.85, lastFrame: 9), .requestRefresh)
        XCTAssertNil(watch.moved(at: 11, rttMs: 500))
        XCTAssertEqual(watch.check(at: 11.1, lastFrame: 10.9), .checkAfter(0.85))
        XCTAssertFalse(watch.usesLocalCursor)
        XCTAssertEqual(watch.check(at: 12, lastFrame: 11.15), .idle)
    }

    func testMouseButtonCompatibility() {
        XCTAssertEqual(RemoteCursorRegion.button(2, extended: false), 2)
        for button in 3...4 {
            XCTAssertNil(RemoteCursorRegion.button(button, extended: false))
            XCTAssertEqual(RemoteCursorRegion.button(button, extended: true), UInt8(button))
        }
        for button in [-1, 0, 1, 5, 257] {
            XCTAssertNil(RemoteCursorRegion.button(button, extended: true))
        }
    }
}

final class RemoteScrollAccumulatorTests: XCTestCase {
    func testFineMovementPreservesIndependentRemaindersAndZeroPhaseEnds() {
        var scroll = RemoteScrollAccumulator()
        XCTAssertEqual(scroll.consume(dx: 0.25, dy: -0.5, precise: true, phase: 1, momentum: 0, extended: true),
                       .init(x: 0, y: 0, phase: 1, momentum: 0))
        XCTAssertEqual(scroll.consume(dx: 0.25, dy: -0.5, precise: true, phase: 4, momentum: 0, extended: true),
                       .init(x: 0, y: -1, phase: 4, momentum: 0))
        XCTAssertEqual(scroll.consume(dx: 0.50, dy: 0, precise: true, phase: 4, momentum: 0, extended: true),
                       .init(x: 1, y: 0, phase: 4, momentum: 0))
        XCTAssertEqual(scroll.consume(dx: 0, dy: 0, precise: true, phase: 8, momentum: 0, extended: true),
                       .init(x: 0, y: 0, phase: 8, momentum: 0))
        XCTAssertNil(scroll.cancel())
    }

    func testCancelScrollAndMomentumExactlyOnce() {
        var scroll = RemoteScrollAccumulator()
        _ = scroll.consume(dx: 0.9, dy: 0.1, precise: true, phase: 4, momentum: 0, extended: true)
        XCTAssertEqual(scroll.cancel(), .init(x: 0, y: 0, phase: 16, momentum: 0))
        XCTAssertNil(scroll.cancel())
        XCTAssertNil(scroll.consume(dx: 0.2, dy: 0.1, precise: true, phase: 0, momentum: 4, extended: true))
        XCTAssertEqual(scroll.cancel(), .init(x: 0, y: 0, phase: 0, momentum: 8))
        XCTAssertNil(scroll.cancel())
    }

    func testLegacyReceivesOnlyNonZeroIntegerMotion() {
        var scroll = RemoteScrollAccumulator()
        XCTAssertNil(scroll.consume(dx: 0, dy: 0.25, precise: true, phase: 1, momentum: 0, extended: false))
        XCTAssertEqual(scroll.consume(dx: 0, dy: 0.5, precise: true, phase: 8, momentum: 0, extended: false),
                       .init(x: 0, y: 1, phase: 0, momentum: 0))
        XCTAssertNil(scroll.consume(dx: 0, dy: 0, precise: true, phase: 0, momentum: 8, extended: false))
        XCTAssertEqual(scroll.consume(dx: -1, dy: 2, precise: false, phase: 0, momentum: 0, extended: false),
                       .init(x: -14, y: 28, phase: 0, momentum: 0))
    }
}
