import ARDCore
import Foundation
import XCTest
@testable import MacARD

final class CommandRunnerTests: XCTestCase {
    func testOutputAndExitCode() async {
        let result = await CommandRunner.execute(.init(command: "printf ok; printf error >&2; exit 9", timeoutSeconds: 3))
        XCTAssertEqual(result.exitCode, 9)
        XCTAssertEqual(result.stdout, "ok")
        XCTAssertEqual(result.stderr, "error")
    }

    func testPipeHeldOpenAfterDirectProcessExited() async {
        let result = await CommandRunner.execute(.init(command: "/bin/sleep 4 & true", timeoutSeconds: 1))
        XCTAssertEqual(result.exitCode, 124)
        XCTAssertLessThan(result.durationMs, 3000)
        XCTAssertTrue(result.stderr.contains("超时"))
    }

    func testCancellationAndLargeOutput() async throws {
        let task = Task { await CommandRunner.execute(.init(command: "/bin/sleep 6", timeoutSeconds: 5)) }
        try await Task.sleep(nanoseconds: 50_000_000)
        task.cancel()
        let result = await task.value
        XCTAssertTrue(result.stderr.contains("取消"))
        XCTAssertLessThan(result.durationMs, 2500)
        let stream = await CommandRunner.execute(.init(command: "/usr/bin/head -c 600000 /dev/zero", timeoutSeconds: 5))
        XCTAssertEqual(stream.exitCode, 0)
        XCTAssertEqual(stream.stdout.utf8.count, 512 * 1024)
    }
}
