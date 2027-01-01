import Foundation
import CoreGraphics
import XCTest
@testable import MacARD

/// 模拟 CoreGraphics 快照和通知。测试不注册系统回调，也不修改本机显示器。
final class DisplayIsolationTests: XCTestCase {
    typealias Check = DisplayIsolationCheck
    private let virtual: UInt32 = 42

    private func verified(_ check: inout Check) throws -> Check.Ticket {
        let ticket = try XCTUnwrap(check.begin(virtual))
        XCTAssertTrue(check.state.blocksRemoteAccess)
        XCTAssertEqual(check.observe(.exclusive, for: ticket, revision: 0), .checkAgain)
        XCTAssertTrue(check.state.blocksRemoteAccess)
        XCTAssertEqual(check.observe(.exclusive, for: ticket, revision: 0), .completed)
        XCTAssertEqual(check.state, .isolated)
        XCTAssertFalse(check.state.blocksRemoteAccess)
        return ticket
    }

    func testOnlyTheIntendedUnmirroredVirtualDisplayConfirmsIsolation() {
        func read(_ ids: Set<UInt32>?, drawable: Bool = true, mirrored: Bool = false) -> DisplayIsolationReading {
            DisplayIsolationReading(virtualID: virtual, online: ids, drawable: drawable, mirrored: mirrored)
        }
        XCTAssertEqual(read([42]), .exclusive)
        XCTAssertEqual(read([42], mirrored: true), .mirrored)
        XCTAssertEqual(read([7, 42], mirrored: true), .mirrored)
        XCTAssertEqual(read([7, 42, 9]), .additional([7, 9]))
        XCTAssertEqual(read([42], drawable: false), .unknown)
        XCTAssertEqual(read([7]), .unknown)
        XCTAssertEqual(read([0, 42]), .unknown)
        XCTAssertEqual(read(nil), .unknown)
    }

    func testInitialPassiveAndRepeatedHealthySubscriptionsDoNotStartExtraChecks() throws {
        var check = Check()
        XCTAssertNil(check.changed())
        XCTAssertNil(check.begin(0))
        XCTAssertEqual(check.state, .inactive)
        let key = try verified(&check)
        for _ in 0..<100 { XCTAssertNil(check.begin(virtual)) }
        XCTAssertEqual(check.ticket, key)
        XCTAssertEqual(check.state, .isolated)
    }

    func testWakeBurstStopsImmediatelyAndRequiresTwoNewReadings() throws {
        var check = Check()
        let before = try verified(&check)
        let key = try XCTUnwrap(check.changed())
        XCTAssertTrue(check.state.blocksRemoteAccess)
        XCTAssertEqual(check.observe(.exclusive, for: before, revision: 0), .ignored)
        XCTAssertEqual(check.observe(.exclusive, for: key, revision: 0), .checkAgain)
        for _ in 0..<100 { XCTAssertNil(check.changed()) }
        XCTAssertEqual(check.observe(.exclusive, for: key, revision: 0), .checkAgain)
        XCTAssertTrue(check.state.blocksRemoteAccess)
        let latest = check.revision
        XCTAssertEqual(check.observe(.exclusive, for: key, revision: latest), .checkAgain)
        XCTAssertEqual(check.observe(.exclusive, for: key, revision: latest), .completed)
        XCTAssertEqual(check.state, .isolated)
    }

    func testDoNotResumeDuringBeginConfigurationCallbacks() throws {
        var check = Check()
        _ = try verified(&check)
        let key = try XCTUnwrap(check.changed(configurationBegan: true))
        for _ in 0..<3 {
            XCTAssertEqual(check.observe(.exclusive, for: key, revision: 0), .checkAgain)
        }
        XCTAssertTrue(check.state.blocksRemoteAccess)
        XCTAssertNil(check.changed(configurationBegan: false))
        let current = check.revision
        XCTAssertEqual(check.observe(.exclusive, for: key, revision: current), .checkAgain)
        XCTAssertEqual(check.observe(.exclusive, for: key, revision: current), .completed)
        XCTAssertEqual(check.state, .isolated)
    }

    func testStableHotPlugDetachesOnceAndChecksResultBeforeResuming() throws {
        var check = Check()
        _ = try verified(&check)
        let key = try XCTUnwrap(check.changed())
        XCTAssertEqual(check.observe(.additional([7]), for: key, revision: 0), .checkAgain)
        XCTAssertEqual(check.observe(.additional([7]), for: key, revision: 0), .detach([7]))
        XCTAssertTrue(check.state.blocksRemoteAccess)
        // 本次离线事务也会触发一批重配置回调。
        XCTAssertNil(check.changed(configurationBegan: true))
        XCTAssertNil(check.changed(configurationBegan: false))
        let current = check.revision
        XCTAssertEqual(check.observe(.exclusive, for: key, revision: current), .checkAgain)
        XCTAssertTrue(check.state.blocksRemoteAccess)
        XCTAssertEqual(check.observe(.exclusive, for: key, revision: current), .completed)
        XCTAssertFalse(check.state.blocksRemoteAccess)
    }

    func testUnsuccessfulDetachDoesNotLoopAndFreshSessionCanRecover() throws {
        var check = Check()
        let key = try XCTUnwrap(check.begin(virtual))
        var detaches = 0
        for _ in 0..<20 {
            if check.observe(.additional([7]), for: key, revision: 0) == .detach([7]) { detaches += 1 }
        }
        XCTAssertEqual(detaches, 1)
        XCTAssertEqual(check.state, .failed)
        XCTAssertTrue(check.state.blocksRemoteAccess)
        XCTAssertNil(check.changed())
        XCTAssertNil(check.begin(virtual))
        check.end()
        XCTAssertEqual(check.state, .inactive)
        _ = try verified(&check)
        XCTAssertEqual(check.fail(key), .ignored)
        XCTAssertEqual(check.state, .isolated)
    }

    func testMirrorUnknownAndContinualReconfigurationFailClosed() throws {
        for reading in [DisplayIsolationReading.mirrored, .unknown, .exclusive] {
            var check = Check()
            _ = try verified(&check)
            let key = try XCTUnwrap(check.changed(configurationBegan: reading == .exclusive))
            for _ in 0..<15 {
                let result = check.observe(reading, for: key, revision: 0)
                if case .detach = result { XCTFail("镜像或状态未知时不能停用未识别的屏幕") }
                XCTAssertTrue(check.state.blocksRemoteAccess)
            }
            XCTAssertEqual(check.state, .failed)
        }
    }

    func testLocalUnlockSupersedesDelayedProbeAndDetachCompletion() throws {
        var check = Check()
        _ = try verified(&check)
        let key = try XCTUnwrap(check.changed())
        _ = check.observe(.additional([7]), for: key, revision: 0)
        XCTAssertEqual(check.observe(.additional([7]), for: key, revision: 0), .detach([7]))
        check.interrupt()
        XCTAssertTrue(check.state.blocksRemoteAccess)
        XCTAssertNil(check.ticket)
        XCTAssertNil(check.begin(virtual))
        XCTAssertNil(check.changed())
        XCTAssertEqual(check.observe(.exclusive, for: key, revision: 0), .ignored)
        XCTAssertEqual(check.fail(key), .ignored)
        check.end()
        XCTAssertEqual(check.state, .inactive)
    }

    func testUncertainMirrorsCoverVirtualSurfaceEvenWhenThereIsOnlyOneScreen() {
        let display = PrivacyCurtainTarget(id: 42, frame: .zero)
        let other = PrivacyCurtainTarget(id: 7, frame: .zero)
        for state in [DisplayIsolationState.inactive, .checking, .failed, .isolated] {
            XCTAssertEqual(display.needsCover(virtualID: 42, stealth: true, isolation: state), state != .isolated)
            XCTAssertTrue(other.needsCover(virtualID: 42, stealth: true, isolation: state))
            XCTAssertTrue(display.needsCover(virtualID: 42, stealth: false, isolation: state))
        }
    }

    func testFirstPhysicalDisplayAfterHeadlessSessionBecomesMainOnRestore() throws {
        let screen = SavedDisplay(id: 7, hardware: .init(vendor: 1, model: 5, serial: 6, builtIn: false))
        let layout = DisplayRecoveryJournal.Layout(display: screen, origin: CGPoint(x: 2560, y: -150), mirrorSource: nil)
        let plan = try XCTUnwrap(DisplayLayoutPlan([layout], online: [screen]))
        XCTAssertEqual(plan.positions.first?.origin, .zero)
    }
}
