import Foundation
import XCTest
@testable import MacARD

/// 只用临时目录、虚构显示器和可注入的亮度接口。不要调用系统显示器、TCC 或真实服务。
final class DisplayRecoveryTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    private var file: URL { root.appending(path: "state.json") }
    private let screen = SavedDisplay(id: 7, hardware: .init(vendor: 1, model: 2, serial: 3, builtIn: false))

    deinit { try? FileManager.default.removeItem(at: root) }

    func testBrightnessSnapshotPrecedesDimmingAndSurvivesProcessLoss() {
        var level: Float = 0.05
        let controller = DisplayBrightnessRecovery(journal: DisplayRecoveryJournal(url: file), read: { _ in level }) { _, next in
            XCTAssertEqual(DisplayRecoveryJournal(url: self.file).state.brightness.first?.original, 0.05)
            level = next
            return true
        }
        controller.dim(screen)
        XCTAssertEqual(level, 0)
        // 锁屏期间屏幕曾自行点亮。原始亮度不能被覆盖。
        level = 0.45
        controller.dim(screen)
        let afterRestart = DisplayRecoveryJournal(url: file)
        let restore = DisplayBrightnessRecovery(journal: afterRestart, read: { _ in level }) { _, next in
            level = next
            return true
        }
        restore.restore(online: [])
        XCTAssertFalse(afterRestart.restored)
        restore.restore(online: [screen])
        XCTAssertEqual(level, 0.05)
        XCTAssertTrue(DisplayRecoveryJournal(url: file).restored)
    }

    func testReadOrJournalFailureDoesNotDim() throws {
        for value: Float? in [nil, .nan, -.infinity, 0, -1, 1.1] {
            let recovery = DisplayBrightnessRecovery(journal: DisplayRecoveryJournal(url: file), read: { _ in value }) { _, _ in
                XCTFail("调暗前没有可靠的原值")
                return true
            }
            recovery.dim(screen)
        }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data([1, 2]).write(to: file)
        for url in [file, file.appending(path: "not-a-directory")] {
            let recovery = DisplayBrightnessRecovery(journal: DisplayRecoveryJournal(url: url), read: { _ in 0.42 }) { _, _ in
                XCTFail("恢复记录不可写")
                return true
            }
            recovery.dim(screen)
            XCTAssertFalse(recovery.journal.rememberMode(1, on: screen))
        }
        XCTAssertEqual(try Data(contentsOf: file), Data([1, 2]))
    }

    func testBrightnessRecoveryRequiresReadbackAndRetainsUnverifiedRecords() {
        let journal = DisplayRecoveryJournal(url: file)
        let second = SavedDisplay(id: 8, hardware: .init(vendor: 1, model: 2, serial: 4, builtIn: false))
        var levels: [UInt32: Float] = [7: 0.3, 8: 0.9]
        var working = false
        let control = DisplayBrightnessRecovery(journal: journal, read: { levels[$0] }) { id, next in
            if working || id == 7 || next == 0 { levels[id] = next }
            return true
        }
        control.dim(screen)
        control.dim(second)
        control.restore(online: [screen, second])
        XCTAssertEqual(DisplayRecoveryJournal(url: file).state.brightness.map(\.display), [second])
        working = true
        control.restore(online: [screen, second])
        XCTAssertEqual(levels, [7: 0.3, 8: 0.9])
        XCTAssertTrue(journal.restored)
    }

    func testDifferentDeviceReusingIDIsNeverRestored() {
        let other = SavedDisplay(id: 7, hardware: .init(vendor: 1, model: 2, serial: 80, builtIn: false))
        let reattached = SavedDisplay(id: 12, hardware: screen.hardware)
        XCTAssertNil(screen.match(in: [other]))
        XCTAssertNil(screen.idForEnabling(in: [other]))
        XCTAssertEqual(screen.idForEnabling(in: []), screen.id)
        XCTAssertEqual(screen.match(in: [other, reattached]), 12)
        XCTAssertNil(screen.match(in: [reattached, SavedDisplay(id: 13, hardware: screen.hardware)]))
        let unidentifiable = SavedDisplay(id: 1, hardware: .init(vendor: 1, model: 2, serial: 0, builtIn: false))
        XCTAssertNil(unidentifiable.match(in: [SavedDisplay(id: 2, hardware: unidentifiable.hardware)]))
    }

    func testLayoutAndModeRestoreAcrossPartialReconnect() throws {
        let journal = DisplayRecoveryJournal(url: file)
        let secondary = SavedDisplay(id: 8, hardware: .init(vendor: 1, model: 2, serial: 4, builtIn: false))
        let mirrored = SavedDisplay(id: 9, hardware: .init(vendor: 1, model: 2, serial: 5, builtIn: false))
        XCTAssertTrue(journal.rememberLayout([
            .init(display: screen, origin: .zero, mirrorSource: nil),
            .init(display: secondary, origin: CGPoint(x: -1920, y: 50), mirrorSource: nil),
            .init(display: mirrored, origin: .zero, mirrorSource: screen)
        ]))
        XCTAssertTrue(journal.rememberMode(21, on: screen))
        XCTAssertTrue(journal.rememberMode(33, on: screen))
        let afterRestart = DisplayRecoveryJournal(url: file)
        let layout = afterRestart.state.layout
        XCTAssertNil(DisplayLayoutPlan(layout, online: [secondary, mirrored]))
        let primary = SavedDisplay(id: 11, hardware: screen.hardware)
        let plan = try XCTUnwrap(DisplayLayoutPlan(layout, online: [secondary, mirrored, primary]))
        XCTAssertEqual(plan.positions.first?.id, 11)
        XCTAssertEqual(plan.positions[1].origin, CGPoint(x: -1920, y: 50))
        XCTAssertEqual(plan.positions.last?.mirror, 11)
        XCTAssertEqual(afterRestart.state.modes.map(\.original), [21])
        afterRestart.update { $0.layout.removeAll() }
        XCTAssertFalse(DisplayRecoveryJournal(url: file).restored)
    }

    func testLegacyRecordsMigrateOnceAndSurviveRestart() throws {
        let domain = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        defaults.set([7, 8, 7, -1], forKey: "macard.disabledPhysicalDisplayIDs")
        defaults.set(["7": Float(0.1)], forKey: "macard.savedPhysicalDisplayBrightness")
        let initial = DisplayRecoveryJournal(url: file, legacy: defaults)
        XCTAssertEqual(initial.state.layout.map(\.display.id), [7, 8])
        XCTAssertEqual(initial.state.brightness.first?.original, 0.1)
        XCTAssertNil(defaults.object(forKey: "macard.disabledPhysicalDisplayIDs"))
        XCTAssertNil(defaults.object(forKey: "macard.savedPhysicalDisplayBrightness"))
        XCTAssertEqual(DisplayRecoveryJournal(url: file, legacy: defaults).state, initial.state)
    }

    func testOriginallyHeadlessCanExitButLossOfAllPreviousScreensBlocksUpdate() {
        let journal = DisplayRecoveryJournal(url: file)
        XCTAssertTrue(journal.safeToExit(topologyRestored: true, online: [],
                                         hasDrawablePhysicalDisplay: false, layoutMatches: { _ in true }))
        XCTAssertTrue(journal.rememberLayout([.init(display: screen, origin: .zero, mirrorSource: nil)]))
        XCTAssertFalse(journal.safeToExit(topologyRestored: false, online: [],
                                          hasDrawablePhysicalDisplay: false, layoutMatches: { _ in true }))
        XCTAssertFalse(journal.safeToExit(topologyRestored: false, online: [screen],
                                          hasDrawablePhysicalDisplay: false, layoutMatches: { _ in true }))
    }

    func testUnpluggedPrimaryCanDeferWithVerifiedVisibleDisplay() {
        let secondary = SavedDisplay(id: 8, hardware: .init(vendor: 1, model: 2, serial: 4, builtIn: false))
        let journal = DisplayRecoveryJournal(url: file)
        XCTAssertTrue(journal.rememberLayout([
            .init(display: screen, origin: .zero, mirrorSource: nil),
            .init(display: secondary, origin: CGPoint(x: -1920, y: 15), mirrorSource: nil)
        ]))
        XCTAssertTrue(journal.rememberMode(35, on: screen))
        XCTAssertTrue(journal.safeToExit(topologyRestored: false, online: [secondary], hasDrawablePhysicalDisplay: true) {
            $0.id == 8 && $0.origin == .zero
        })
        XCTAssertFalse(journal.safeToExit(topologyRestored: false, online: [secondary],
                                          hasDrawablePhysicalDisplay: true, layoutMatches: { _ in false }))
        XCTAssertEqual(DisplayRecoveryJournal(url: file).state.layout.count, 2)
        XCTAssertTrue(journal.rememberMode(41, on: secondary))
        XCTAssertFalse(journal.safeToExit(topologyRestored: false, online: [secondary],
                                          hasDrawablePhysicalDisplay: true, layoutMatches: { _ in true }))
    }

    func testPendingBrightnessOfActiveScreenAndCorruptRecoveryBlockUpdate() throws {
        let journal = DisplayRecoveryJournal(url: file)
        let replacement = SavedDisplay(id: 12, hardware: .init(vendor: 5, model: 2, serial: 4, builtIn: false))
        journal.update { $0.brightness.append(.init(display: screen, original: 0.1)) }
        XCTAssertFalse(journal.safeToExit(topologyRestored: true, online: [screen],
                                          hasDrawablePhysicalDisplay: true, layoutMatches: { _ in true }))
        XCTAssertTrue(journal.safeToExit(topologyRestored: true, online: [replacement],
                                         hasDrawablePhysicalDisplay: true, layoutMatches: { _ in true }))
        XCTAssertFalse(DisplayRecoveryJournal(url: file).restored)
        try Data([0]).write(to: file)
        XCTAssertFalse(DisplayRecoveryJournal(url: file).safeToExit(topologyRestored: true, online: [replacement],
                                                                    hasDrawablePhysicalDisplay: true, layoutMatches: { _ in true }))
        var corrupt = DisplayRecoveryJournal.State()
        corrupt.brightness.append(.init(display: screen, original: 2))
        try JSONEncoder().encode(corrupt).write(to: file)
        XCTAssertFalse(DisplayRecoveryJournal(url: file).safeToExit(topologyRestored: true, online: [replacement],
                                                                    hasDrawablePhysicalDisplay: true, layoutMatches: { _ in true }))
    }

    func testEmergencyPauseSurvivesRelaunchUntilExplicitLocalResume() throws {
        let domain = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let first = EmergencyPauseStore(url: file, defaults: defaults)
        first.pause()
        let second = EmergencyPauseStore(url: file, defaults: defaults)
        XCTAssertTrue(second.isPaused)
        defaults.removePersistentDomain(forName: domain)
        XCTAssertTrue(second.isPaused)
        XCTAssertTrue(second.resume())
        XCTAssertFalse(EmergencyPauseStore(url: file, defaults: defaults).isPaused)
    }

    @MainActor
    func testShutdownIsIdempotentAndCancelledUpdatePermitsRetry() {
        var events: [String] = []
        var ready = false
        let shutdown = AppShutdown(prepare: {
            events.append("prepare")
            return ready
        }, resume: { events.append("resume") })
        XCTAssertFalse(shutdown.prepareForExit())
        XCTAssertFalse(shutdown.prepareForExit())
        shutdown.cancelExit()
        shutdown.cancelExit()
        ready = true
        XCTAssertTrue(shutdown.prepareForExit())
        XCTAssertTrue(shutdown.prepareForExit())
        XCTAssertEqual(events, ["prepare", "resume", "prepare"])
    }

    @MainActor
    func testTerminationCallbacksFinishCleanupBeforeExitWithoutSendingSignals() {
        for signal in [SIGTERM, SIGINT] {
            var events: [String] = []
            var callbacks: [Int32: () -> Void] = [:]
            let shutdown = AppShutdown(prepare: { events.append("prepare"); return true }, resume: {})
            shutdown.installTerminationSignals(observe: { number, callback in
                callbacks[number] = callback
                return nil
            }, terminate: { events.append("terminate") })
            XCTAssertEqual(Set(callbacks.keys), Set([SIGTERM, SIGINT]))
            callbacks[signal]?()
            shutdown.prepareForExit()
            XCTAssertEqual(events, ["prepare", "terminate"])
        }
    }
}
