import ARDCore
import Foundation
import XCTest
@testable import MacARD

final class VideoEncodingPolicyTests: XCTestCase {
    private let start = DispatchTime(uptimeNanoseconds: 100)

    private func plan(_ tier: StreamQualityTier = .lanReference, hevc: Bool = true) -> CapturePlan {
        CapturePlan(request: .init(tier: tier, preferHEVC: hevc), displayID: 1,
                    logicalWidth: 2560, logicalHeight: 1440, sourcePixelWidth: 5120, sourcePixelHeight: 2880)
    }

    func testTemporaryChromaDowngradeNeverBecomesReference() {
        for tier in [StreamQualityTier.lanReference, .highSpeed12M] {
            var policy = VideoEncodingPolicy(plan: plan(tier), fallbackLevel: 0)
            XCTAssertEqual(policy.profile, .main444)
            XCTAssertTrue(policy.acceptKeyFrame(.yuv444, at: start))
            XCTAssertFalse(policy.acceptKeyFrame(.yuv420, at: start))
            XCTAssertFalse(policy.acceptKeyFrame(nil, at: start))
            XCTAssertFalse(policy.acceptKeyFrame(.yuv422, at: start))
            XCTAssertTrue(policy.failed("首次色度不符"))
            XCTAssertEqual(policy.profile, .explicit444)
            XCTAssertEqual(policy.retries, 1)
            XCTAssertTrue(policy.acceptKeyFrame(.yuv444, at: start))
            XCTAssertNil(policy.reason)
            XCTAssertNil(policy.nextProbe)
        }
    }

    func testCompatibilityKeepsResolutionAndRestoresFullChroma() {
        let original = plan()
        var policy = VideoEncodingPolicy(plan: original, fallbackLevel: 0)
        XCTAssertTrue(policy.failed("配置失败"))
        XCTAssertTrue(policy.failed("重试失败"))
        XCTAssertEqual(policy.profile, .main)
        XCTAssertTrue(policy.acceptKeyFrame(.yuv420, at: start))
        XCTAssertEqual(policy.reason, "重试失败")
        XCTAssertFalse(policy.beginProbeIfDue(at: start + 19))
        XCTAssertTrue(policy.beginProbeIfDue(at: start + 20))
        XCTAssertEqual(policy.profile, .main444)
        XCTAssertTrue(policy.acceptKeyFrame(.yuv444, at: start + 20))
        XCTAssertNil(policy.reason)
        XCTAssertFalse(policy.beginProbeIfDue(at: start + 300))
        XCTAssertEqual(original.width, 5120)
        XCTAssertEqual(original.height, 2880)
    }

    func testUnsupportedHardwareHasBoundedRetries() {
        var policy = VideoEncodingPolicy(plan: plan(), fallbackLevel: 1)
        XCTAssertEqual(policy.profile, .main)
        XCTAssertTrue(policy.acceptKeyFrame(.yuv420, at: start))
        for second in [20, 110] {
            let deadline = start + Double(second)
            XCTAssertFalse(policy.beginProbeIfDue(at: start + Double(second - 1)))
            XCTAssertTrue(policy.beginProbeIfDue(at: deadline))
            XCTAssertTrue(policy.failed("不可用"))
            XCTAssertTrue(policy.failed("不可用"))
            XCTAssertTrue(policy.failed("不可用"))
            XCTAssertEqual(policy.profile, .h264)
            XCTAssertTrue(policy.acceptKeyFrame(.yuv420, at: deadline))
        }
        XCTAssertFalse(policy.beginProbeIfDue(at: start + 1000))
        XCTAssertNil(policy.nextProbe)
        XCTAssertFalse(policy.failed("失败"))
    }

    func testExplicitH264AndBudgetModesNeverForce444() {
        for config in [plan(hevc: false), plan(.ultra5M), plan(.wallPreview)] {
            var policy = VideoEncodingPolicy(plan: config, fallbackLevel: 0)
            XCTAssertEqual(policy.profile, config.preferHEVC ? .main : .h264)
            XCTAssertTrue(policy.acceptKeyFrame(.yuv420, at: start))
            XCTAssertNil(policy.nextProbe)
        }
    }

    func testStaleSampleAndRetryCannotCrossSubscriptionBoundary() {
        let buffer = LatestVideoSample<Int>()
        let first = buffer.reset()
        XCTAssertTrue(buffer.offer(1, polish: false).wake)
        buffer.requestKeyFrame()
        let next = buffer.reset()
        XCTAssertTrue(buffer.offer(2, polish: false).wake)
        buffer.retry(3, epoch: first)
        XCTAssertNil(buffer.take(epoch: first, allowPolish: true))
        let result = buffer.take(epoch: next, allowPolish: true)
        XCTAssertEqual(result?.sample, 2)
        XCTAssertEqual(result?.force, false)
    }

    func testCoalescingAndFinalFrameDoNotLoseKeyFrameRequest() {
        let buffer = LatestVideoSample<Int>()
        let epoch = buffer.reset()
        _ = buffer.offer(1, polish: false)
        for i in 2...100 {
            let response = buffer.offer(i, polish: false)
            XCTAssertTrue(response.coalesced)
            XCTAssertFalse(response.wake)
        }
        XCTAssertTrue(buffer.waitForNewer(epoch: epoch))
        XCTAssertTrue(buffer.offer(101, polish: false).wake)
        buffer.requestKeyFrame()
        XCTAssertFalse(buffer.waitForNewer(epoch: epoch))
        buffer.retry(1, epoch: epoch)
        let latest = buffer.take(epoch: epoch, allowPolish: false)
        XCTAssertEqual(latest?.sample, 101)
        XCTAssertEqual(latest?.force, true)
        XCTAssertNil(buffer.take(epoch: epoch, allowPolish: true))
        _ = buffer.offer(102, polish: false)
        XCTAssertTrue(buffer.waitForNewer(epoch: epoch))
        XCTAssertEqual(buffer.take(epoch: epoch, allowPolish: true)?.sample, 102)
    }

    func testNewMotionPreemptsPendingPolish() {
        let buffer = LatestVideoSample<Int>()
        let epoch = buffer.reset()
        _ = buffer.offer(1, polish: true)
        XCTAssertNil(buffer.take(epoch: epoch, allowPolish: false))
        let replacement = buffer.offer(2, polish: false)
        XCTAssertTrue(replacement.coalesced)
        XCTAssertTrue(replacement.wake)
        XCTAssertTrue(buffer.offer(3, polish: true).coalesced)
        XCTAssertEqual(buffer.take(epoch: epoch, allowPolish: true)?.sample, 2)
        buffer.retry(4, epoch: epoch)
        XCTAssertEqual(buffer.take(epoch: epoch, allowPolish: false)?.sample, 4)
    }
}
