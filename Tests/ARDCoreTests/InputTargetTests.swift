import CoreGraphics
import Foundation
import XCTest
@testable import ARDCore

final class InputTargetTests: XCTestCase {
    func testDifferentRequestedDisplayCannotControlSharedCapture() {
        let a = StreamConfigRequest(tier: .lanReference, displayID: 10)
        let b = StreamConfigRequest(tier: .balanced5M, displayID: 20)
        let display = StreamConfigRequest.merged([b, a], forceKeyFrame: true)?.displayID
        XCTAssertEqual(display, 10)
        for needsReceipt in [true, false] {
            var target = InputTarget()
            target.observeKeyFrame(timestampUs: 101, displayID: 10, requested: b.displayID, needsReceipt: needsReceipt)
            XCTAssertTrue(target.conflict)
            XCTAssertFalse(target.confirm(101))
            XCTAssertFalse(target.ready)
        }
    }

    func testConflictClearsPendingReceiptsBeforeReturningToRequestedScreen() {
        var target = InputTarget()
        target.observeKeyFrame(timestampUs: 101, displayID: 1, requested: 1, needsReceipt: true)
        target.observeKeyFrame(timestampUs: 102, displayID: 2, requested: 1, needsReceipt: true)
        XCTAssertTrue(target.conflict)
        target.observeKeyFrame(timestampUs: 103, displayID: 1, requested: 1, needsReceipt: true)
        XCTAssertFalse(target.conflict)
        XCTAssertFalse(target.confirm(101))
        XCTAssertFalse(target.confirm(102))
        XCTAssertFalse(target.ready)
        XCTAssertTrue(target.confirm(103))
        XCTAssertTrue(target.ready)
        XCTAssertFalse(target.confirm(103))
    }

    func testAutomaticDisplayRequiresTheActualNewDisplayReceipt() {
        var target = InputTarget()
        target.observeKeyFrame(timestampUs: 101, displayID: 1, requested: nil, needsReceipt: true)
        target.observeKeyFrame(timestampUs: 102, displayID: 2, requested: nil, needsReceipt: true)
        XCTAssertFalse(target.confirm(101))
        XCTAssertFalse(target.ready)
        XCTAssertFalse(target.conflict)
        XCTAssertTrue(target.confirm(102))
        XCTAssertTrue(target.ready)
    }

    func testPendingReceiptsAreBoundedAndOnlyOneReceiptRequired() {
        var target = InputTarget()
        for timestamp: UInt64 in 1...17 {
            target.observeKeyFrame(timestampUs: timestamp, displayID: 7, requested: 7, needsReceipt: true)
        }
        XCTAssertFalse(target.confirm(1))
        XCTAssertFalse(target.confirm(99))
        XCTAssertTrue(target.confirm(16))
        XCTAssertFalse(target.confirm(17))
        XCTAssertTrue(target.ready)
    }

    func testLegacyAutomaticDisplayAndSubscriptionReset() {
        var target = InputTarget()
        target.observeKeyFrame(timestampUs: 101, displayID: 7, requested: nil, needsReceipt: false)
        XCTAssertTrue(target.ready)
        XCTAssertFalse(target.conflict)
        target = InputTarget()
        XCTAssertFalse(target.ready)
        target.observeKeyFrame(timestampUs: 102, displayID: 7, requested: nil, needsReceipt: true)
        XCTAssertFalse(target.confirm(101))
        XCTAssertTrue(target.confirm(102))
    }
}

final class RemoteInputOwnerTests: XCTestCase {
    private let a = UUID()
    private let b = UUID()
    private var owner = RemoteInputOwner()
    private var resets = 0

    private func accept(_ kind: InputEventKind, _ id: UUID, code: UInt16 = 0, flags: CGEventFlags = []) -> Bool {
        owner.accept(InputPacket(kind: kind, keyCode: code, modifiers: flags.rawValue), from: id) {
            resets += 1
        }
    }

    func testOtherHoverAndLateReleasesCannotInterruptDrag() {
        XCTAssertTrue(accept(.leftMouseDown, a))
        XCTAssertFalse(accept(.mouseMove, b))
        XCTAssertFalse(accept(.rightMouseDrag, b))
        XCTAssertFalse(accept(.leftMouseUp, b))
        XCTAssertFalse(accept(.keyUp, b, code: 2))
        XCTAssertFalse(accept(.flagsChanged, b, code: 55))
        XCTAssertTrue(accept(.leftMouseDrag, a))
        XCTAssertEqual(resets, 0)
        XCTAssertTrue(accept(.leftMouseUp, a))
        XCTAssertTrue(accept(.mouseMove, b))
    }

    func testDisconnectReleasesOwnerExactlyOnceAndRejectsLateDrag() {
        XCTAssertTrue(accept(.rightMouseDown, a))
        XCTAssertTrue(accept(.rightMouseDrag, a))
        owner.release(b) { resets += 1 }
        XCTAssertEqual(resets, 0)
        owner.release(a) { resets += 1 }
        owner.release(a) { resets += 1 }
        XCTAssertEqual(resets, 1)
        XCTAssertTrue(accept(.otherMouseDown, b))
        XCTAssertFalse(accept(.rightMouseDrag, a))
        XCTAssertFalse(accept(.mouseMove, a))
        XCTAssertTrue(accept(.otherMouseUp, b))
        XCTAssertEqual(resets, 1)
    }

    func testExplicitHandoffWaitsForPreviousKeyboardRelease() {
        XCTAssertTrue(accept(.flagsChanged, a, code: 63, flags: .maskSecondaryFn))
        XCTAssertFalse(accept(.mouseMove, b))
        XCTAssertTrue(accept(.keyDown, a, code: 2, flags: .maskSecondaryFn))
        XCTAssertFalse(accept(.leftMouseDown, b))
        XCTAssertFalse(accept(.scrollWheel, b))
        XCTAssertTrue(accept(.keyUp, a, code: 2))
        XCTAssertFalse(accept(.leftMouseDown, b))
        XCTAssertTrue(accept(.flagsChanged, a, code: 63))
        XCTAssertTrue(accept(.leftMouseDown, b))
        XCTAssertEqual(resets, 1)
        XCTAssertFalse(accept(.keyUp, a, code: 2))
        XCTAssertFalse(accept(.flagsChanged, a, code: 63))
        XCTAssertTrue(accept(.leftMouseDrag, b))
        owner.release { resets += 1 }
        XCTAssertEqual(resets, 2)
        XCTAssertFalse(accept(.leftMouseUp, b))
    }

    func testKeyDownAloneProtectsOwnerUntilKeyUpOrDisconnect() {
        XCTAssertTrue(accept(.keyDown, a, code: 2))
        XCTAssertFalse(accept(.mouseMove, b))
        XCTAssertTrue(accept(.keyUp, a, code: 2))
        XCTAssertTrue(accept(.mouseMove, b))
        XCTAssertTrue(accept(.keyDown, b, code: 3))
        let beforeDisconnect = resets
        owner.release(b) { resets += 1 }
        XCTAssertEqual(resets, beforeDisconnect + 1)
        XCTAssertFalse(accept(.keyUp, b, code: 3))
    }
}
