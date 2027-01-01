import Dispatch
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
