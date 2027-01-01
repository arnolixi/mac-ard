import Dispatch
import Foundation
import CoreGraphics
import Darwin
import XCTest
@testable import MacARD

final class CaptureSchedulingTests: XCTestCase {
    private let start = DispatchTime(uptimeNanoseconds: 10_000_000_000)

    func testSixtyFreshSamplesPostponePolishUntilLastChange() {
        var schedule = CaptureDeliverySchedule()
        for i in 0..<60 {
            let now = start + .microseconds(i * 16_667)
            XCTAssertFalse(schedule.sample(at: now, submitted: true, polish: true))
            XCTAssertNil(schedule.take(at: now + .milliseconds(16), canSubmit: true, capacityRestored: true))
        }
        let last = start + .microseconds(59 * 16_667)
        XCTAssertEqual(schedule.sampledAt, last)
        XCTAssertEqual(schedule.deadline, last + .milliseconds(140))
        XCTAssertEqual(schedule.take(at: last + .milliseconds(140), canSubmit: true, capacityRestored: false), .firstPolish)
        XCTAssertNil(schedule.take(at: last + .milliseconds(419), canSubmit: true, capacityRestored: true))
        XCTAssertEqual(schedule.take(at: last + .milliseconds(420), canSubmit: true, capacityRestored: false), .deepPolish)
        XCTAssertNil(schedule.pending)
        XCTAssertNil(schedule.deadline)
    }

    func testSmallScreenCaptureDamageUsesPixelRectsAndRejectsAmbiguousMetadata() {
        func minor(_ raw: Any?) -> Bool {
            CaptureFrameMetadata.hasMinorDamage(raw, width: 5120, height: 2880)
        }
        let cursor = CGRect(x: 3, y: 4, width: 64, height: 64)
        let moved = CGRect(x: 4500, y: 2500, width: 96, height: 96)
        XCTAssertTrue(minor([NSValue(rect: cursor), NSValue(rect: moved)] as NSArray))
        XCTAssertTrue(minor([cursor]))
        XCTAssertTrue(minor([] as [CGRect]))
        XCTAssertFalse(minor(nil))
        XCTAssertFalse(minor([NSValue(point: .zero)]))
        XCTAssertFalse(minor([CGRect.zero]))
        XCTAssertFalse(minor([CGRect(x: -1, y: 0, width: 32, height: 32)]))
        XCTAssertFalse(minor([CGRect(x: 5100, y: 0, width: 32, height: 32)]))
        XCTAssertFalse(minor([CGRect(x: 1, y: 1, width: 512, height: 2)]))
        XCTAssertFalse(minor([CGRect(x: 1, y: 1, width: 192, height: 192)]))
        XCTAssertFalse(minor(Array(repeating: cursor, count: 5)))
        XCTAssertFalse(CaptureFrameMetadata.hasMinorDamage([cursor], width: 640, height: 360))
    }

    func testDisplayTimeUsesMachTimebaseAndIgnoresMissingOrInvalidValues() throws {
        let before = DispatchTime.now()
        let ticks = mach_absolute_time()
        let after = DispatchTime.now()
        let displayed = try XCTUnwrap(CaptureFrameMetadata.displayTime(NSNumber(value: ticks), now: after))
        // 在时基转换时最多有一次亚微秒的向下舍入。
        XCTAssertGreaterThanOrEqual(displayed + .microseconds(1), before)
        XCTAssertLessThanOrEqual(displayed, after)
        XCTAssertNil(CaptureFrameMetadata.displayTime(nil))
        XCTAssertNil(CaptureFrameMetadata.displayTime("bad"))
        XCTAssertNil(CaptureFrameMetadata.displayTime(UInt64(0)))
        XCTAssertNil(CaptureFrameMetadata.displayTime(UInt64.max))
        XCTAssertNil(CaptureFrameMetadata.displayTime(ticks, now: .init(uptimeNanoseconds: 1)))
    }

    func testContinuousMinorDamageCompletesOnePolishPairWithoutRestartingIt() {
        var schedule = CaptureDeliverySchedule()
        var phases = [CaptureDeliverySchedule.Step]()
        for frame in 0..<180 {
            let now = start + .microseconds(frame * 16_667)
            XCTAssertFalse(schedule.sample(at: now, submitted: true, polish: true, minorDamage: frame > 0))
            if let step = schedule.take(at: now, canSubmit: true, capacityRestored: false) {
                phases.append(step)
                XCTAssertEqual(frame, step == .firstPolish ? 9 : 26)
            }
        }
        XCTAssertEqual(phases, [.firstPolish, .deepPolish])
        XCTAssertEqual(schedule.sampledAt, start)
        XCTAssertNil(schedule.pending)
        XCTAssertNil(schedule.deadline)
        let changed = start + .seconds(4)
        _ = schedule.sample(at: changed, submitted: true, polish: true)
        XCTAssertEqual(schedule.deadline, changed + .milliseconds(140))
    }

    func testFreshLargeChangeSupersedesMinorMovementAndQueuedDeepPolish() {
        var schedule = CaptureDeliverySchedule()
        _ = schedule.sample(at: start, submitted: true, polish: true)
        _ = schedule.sample(at: start + .milliseconds(130), submitted: true, polish: true, minorDamage: true)
        XCTAssertEqual(schedule.take(at: start + .milliseconds(140), canSubmit: true, capacityRestored: false),
                       .firstPolish)
        _ = schedule.sample(at: start + .milliseconds(330), submitted: true, polish: true, minorDamage: true)
        XCTAssertEqual(schedule.deadline, start + .milliseconds(420))
        _ = schedule.sample(at: start + .milliseconds(410), submitted: true, polish: true)
        XCTAssertNil(schedule.take(at: start + .milliseconds(420), canSubmit: true, capacityRestored: true))
        XCTAssertEqual(schedule.pending, .firstPolish)
        XCTAssertEqual(schedule.deadline, start + .milliseconds(550))
    }

    func testBlockedMinorDamageDeliversLatestMotionBeforeContinuingPolish() {
        var schedule = CaptureDeliverySchedule()
        _ = schedule.sample(at: start, submitted: true, polish: true)
        XCTAssertFalse(schedule.sample(at: start + .milliseconds(120), submitted: false, polish: true, minorDamage: true))
        XCTAssertNil(schedule.take(at: start + .milliseconds(140), canSubmit: false, capacityRestored: false))
        XCTAssertTrue(schedule.sample(at: start + .milliseconds(150), submitted: false, polish: true, minorDamage: true))
        let available = start + .milliseconds(151)
        XCTAssertEqual(schedule.take(at: available, canSubmit: true, capacityRestored: true), .motion)
        XCTAssertEqual(schedule.take(at: available, canSubmit: true, capacityRestored: false), .firstPolish)
        XCTAssertEqual(schedule.deadline, start + .milliseconds(420))
        _ = schedule.sample(at: start + .milliseconds(300), submitted: true, polish: false, minorDamage: true)
        XCTAssertNil(schedule.pending)
        XCTAssertNil(schedule.deadline)
    }

    func testPolishTicketTransfersOnlyWhileUnclaimedAndCanBeConsumedOnce() throws {
        let first = CapturePolishTicket(.deepPolish)
        let replacement = try XCTUnwrap(first.replacingSample())
        XCTAssertEqual(replacement.step, .deepPolish)
        XCTAssertFalse(first.claim())
        let winners = DispatchSemaphore(value: 0)
        DispatchQueue.concurrentPerform(iterations: 100) { _ in
            if replacement.claim() { winners.signal() }
        }
        XCTAssertEqual(winners.wait(timeout: .now()), .success)
        XCTAssertEqual(winners.wait(timeout: .now()), .timedOut)
        XCTAssertNil(replacement.replacingSample())
        let cancelled = CapturePolishTicket(.firstPolish)
        cancelled.cancel()
        XCTAssertNil(cancelled.replacingSample())
    }

    func testCongestedMotionKeepsOnlyLatestAndSendsImmediatelyOnCapacity() {
        var schedule = CaptureDeliverySchedule()
        XCTAssertFalse(schedule.sample(at: start, submitted: false, polish: true))
        let firstDeadline = schedule.deadline
        for i in 1...5 {
            XCTAssertTrue(schedule.sample(at: start + .milliseconds(i), submitted: false, polish: true))
            XCTAssertEqual(schedule.deadline, firstDeadline)
        }
        XCTAssertEqual(schedule.sampledAt, start + .milliseconds(5))
        let available = start + .milliseconds(6)
        XCTAssertEqual(schedule.take(at: available, canSubmit: true, capacityRestored: true), .motion)
        XCTAssertNil(schedule.take(at: available, canSubmit: true, capacityRestored: true))
        XCTAssertEqual(schedule.deadline, available + .milliseconds(140))
    }

    func testLatestSampleSupersedesBlockedMotionAndBothPolishStages() {
        var schedule = CaptureDeliverySchedule()
        _ = schedule.sample(at: start, submitted: false, polish: true)
        let latest = start + .milliseconds(1)
        XCTAssertTrue(schedule.sample(at: latest, submitted: true, polish: true))
        XCTAssertNil(schedule.take(at: latest + .milliseconds(10), canSubmit: true, capacityRestored: true))
        XCTAssertEqual(schedule.take(at: latest + .milliseconds(140), canSubmit: true, capacityRestored: false), .firstPolish)
        let next = latest + .milliseconds(400)
        XCTAssertFalse(schedule.sample(at: next, submitted: true, polish: true))
        XCTAssertNil(schedule.take(at: latest + .milliseconds(420), canSubmit: true, capacityRestored: false))
        XCTAssertEqual(schedule.pending, .firstPolish)
        XCTAssertEqual(schedule.deadline, next + .milliseconds(140))
    }

    func testBothPolishStagesRecoverWithoutReplayingEarlierStages() {
        var schedule = CaptureDeliverySchedule()
        _ = schedule.sample(at: start, submitted: true, polish: true)
        XCTAssertNil(schedule.take(at: start + .milliseconds(140), canSubmit: false, capacityRestored: false))
        let recovered = start + .milliseconds(900)
        XCTAssertEqual(schedule.take(at: recovered, canSubmit: true, capacityRestored: true), .firstPolish)
        XCTAssertEqual(schedule.deadline, recovered + .milliseconds(140))
        XCTAssertNil(schedule.take(at: recovered + .milliseconds(140), canSubmit: false, capacityRestored: false))
        XCTAssertEqual(schedule.take(at: recovered + .milliseconds(141), canSubmit: true, capacityRestored: true), .deepPolish)
        XCTAssertNil(schedule.deadline)
    }

    func testBlockedTimerBacksOffAndPreviewDoesNotSchedulePolish() throws {
        var schedule = CaptureDeliverySchedule()
        _ = schedule.sample(at: start, submitted: false, polish: false)
        for _ in 0..<20 {
            let due = try XCTUnwrap(schedule.deadline)
            XCTAssertNil(schedule.take(at: due, canSubmit: false, capacityRestored: false))
            XCTAssertLessThanOrEqual(try XCTUnwrap(schedule.deadline), due + .milliseconds(250))
        }
        let due = try XCTUnwrap(schedule.deadline)
        XCTAssertEqual(schedule.take(at: due, canSubmit: true, capacityRestored: false), .motion)
        XCTAssertNil(schedule.deadline)
        XCTAssertNil(schedule.pending)
    }

    func testQueuedPolishCancellationCannotInvalidateNewSample() {
        let old = CapturePolishTicket()
        let new = CapturePolishTicket()
        old.cancel()
        DispatchQueue.concurrentPerform(iterations: 100) { _ in
            XCTAssertFalse(old.isCurrent)
            XCTAssertTrue(new.isCurrent)
        }
    }

    func testMain444RetryBudgetRestartsAfterStableOperation() {
        var recovery = CaptureRetryPolicy()
        var levels = [recovery.fallbackLevel]
        for (index, delay) in [0.25, 0.5, 1.0, 2.0].enumerated() {
            XCTAssertEqual(recovery.retry(at: start + .seconds(index), firstKeyFrameAt: start,
                                          encoding: true, hadStream: true, prefers444: true), delay)
            levels.append(recovery.fallbackLevel)
            XCTAssertFalse(recovery.alternateCapture)
        }
        XCTAssertEqual(levels, [0, 0, 1, 2, 2])
        XCTAssertNil(recovery.retry(at: start + .seconds(9), firstKeyFrameAt: start,
                                    encoding: true, hadStream: true, prefers444: true))
        XCTAssertEqual(recovery.retry(at: start + .seconds(10), firstKeyFrameAt: start,
                                      encoding: true, hadStream: true, prefers444: true), 0.25)
        XCTAssertEqual(recovery.attempts, 1)
        XCTAssertEqual(recovery.fallbackLevel, 0)
    }

    func testDisplayAndEncodingFaultsHaveSeparateFallbacks() {
        var recovery = CaptureRetryPolicy()
        _ = recovery.retry(at: start, firstKeyFrameAt: nil, encoding: false, hadStream: false, prefers444: false)
        XCTAssertFalse(recovery.alternateCapture)
        _ = recovery.retry(at: start, firstKeyFrameAt: nil, encoding: false, hadStream: true, prefers444: false)
        XCTAssertTrue(recovery.alternateCapture)
        XCTAssertEqual(recovery.fallbackLevel, 0)
        _ = recovery.retry(at: start, firstKeyFrameAt: nil, encoding: true, hadStream: true, prefers444: false)
        XCTAssertTrue(recovery.alternateCapture)
        XCTAssertEqual(recovery.fallbackLevel, 1)
    }
}
