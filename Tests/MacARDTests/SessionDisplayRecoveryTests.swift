import Foundation
import XCTest
@testable import MacARD

final class SessionDisplayRecoveryTests: XCTestCase {
    func testRapidReopenWaitsForFirstResultAndThenAllowsOnlyPrivacyNegotiation() throws {
        var gate = SessionDisplayRecovery.idle
        let id = try XCTUnwrap(gate.begin())
        XCTAssertNil(gate.begin())
        XCTAssertTrue(gate.shouldWait(interactive: true, privacyRequested: true))
        XCTAssertTrue(gate.finish(id, restored: false))
        XCTAssertFalse(gate.shouldWait(interactive: true, privacyRequested: true))
        XCTAssertTrue(gate.shouldWait(interactive: true, privacyRequested: false))
        XCTAssertTrue(gate.shouldWait(interactive: false, privacyRequested: true))
        XCTAssertTrue(gate.shouldWait(interactive: false, privacyRequested: false))
    }

    func testPhysicalSessionAndWallResumeAfterSingleConfirmation() throws {
        var gate = SessionDisplayRecovery.idle
        let id = try XCTUnwrap(gate.begin())
        XCTAssertTrue(gate.finish(id, restored: false))
        XCTAssertTrue(gate.confirm(id))
        XCTAssertFalse(gate.confirm(id))
        XCTAssertFalse(gate.shouldWait(interactive: true, privacyRequested: false))
        XCTAssertFalse(gate.shouldWait(interactive: false, privacyRequested: false))
    }

    func testNewRestoreIgnoresBothOldResults() throws {
        var gate = SessionDisplayRecovery.idle
        let old = try XCTUnwrap(gate.begin())
        XCTAssertTrue(gate.finish(old, restored: false))
        let current = try XCTUnwrap(gate.begin())
        XCTAssertFalse(gate.confirm(old))
        XCTAssertFalse(gate.finish(old, restored: true))
        XCTAssertEqual(gate, .restoring(current))
        XCTAssertTrue(gate.finish(current, restored: false))
        XCTAssertFalse(gate.confirm(old))
        XCTAssertEqual(gate, .pending(current))
    }

    func testStoppingServerOrStartingNewPrivacySessionInvalidatesDelayedResume() throws {
        var gate = SessionDisplayRecovery.idle
        let old = try XCTUnwrap(gate.begin())
        gate = .idle
        XCTAssertFalse(gate.finish(old, restored: false))
        let next = try XCTUnwrap(gate.begin())
        XCTAssertTrue(gate.finish(next, restored: false))
        gate = .idle
        XCTAssertFalse(gate.confirm(next))
        XCTAssertEqual(gate, .idle)
    }

    func testSuccessfulRestorationNeverReopensOnDuplicateCompletion() throws {
        var gate = SessionDisplayRecovery.idle
        let id = try XCTUnwrap(gate.begin())
        XCTAssertTrue(gate.finish(id, restored: true))
        XCTAssertFalse(gate.finish(id, restored: false))
        XCTAssertFalse(gate.confirm(id))
        XCTAssertEqual(gate, .idle)
    }
}
