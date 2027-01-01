import Dispatch
import XCTest
@testable import ARDCore

final class UDPVideoRetryTests: XCTestCase {
    func testOversizeWaitsForMatchingTCPKeyFrameAndBacksOff() {
        let start = DispatchTime.now()
        var retry = UDPVideoRetry()
        for (index, delay) in [1.0, 4, 15, nil].enumerated() {
            retry.didFallBack(.frameTooLarge, at: start + Double(index * 20))
            XCTAssertNil(retry.confirm(10))
            retry.sentTCPSyncFrame(10)
            retry.sentTCPSyncFrame(12)
            XCTAssertNil(retry.confirm(9))
            XCTAssertEqual(retry.confirm(10), delay)
            XCTAssertNil(retry.confirm(10))
        }
        retry.didFallBack(.frameOverBudget, at: start + 200)
        retry.sentTCPSyncFrame(20)
        XCTAssertEqual(retry.confirm(20), 1)
    }

    func testDisconnectOrRealFailureDoesNotProbeEarly() {
        for reason in [UDPVideoFallbackReason.ackTimeout, .sendDeadline, .batchTimeout,
                       .connectionFailure, .peerRequested, .unsubscribed] {
            var retry = UDPVideoRetry()
            retry.didFallBack(reason, at: .now())
            retry.sentTCPSyncFrame(42)
            XCTAssertNil(retry.confirm(42))
        }
        var retry = UDPVideoRetry()
        retry.didFallBack(.frameTooLarge, at: .now())
        retry.sentTCPSyncFrame(42)
        retry.resetBoundary()
        XCTAssertNil(retry.confirm(42))
    }
}
