import ARDCore
import Foundation
import XCTest
@testable import MacARD

final class IncomingFileReceiverTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let queue = DispatchQueue(label: "test.network.events")
    private let disk = DispatchQueue(label: "test.slow.volume")

    private final class Reports {
        var events: [FileTransferStatus] = []
    }

    private func makeReceiver(_ reports: Reports, timeout: TimeInterval = 2) throws -> IncomingFileReceiver {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let dir = root
        return IncomingFileReceiver(queue: queue, disk: disk, directory: { dir }, timeout: timeout) {
            reports.events.append($0)
        }
    }

    private func flush() {
        disk.sync {}
        queue.sync {}
        disk.sync {}
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    func testEmptyFilesAndConflictingNamesAreNeverOverwritten() throws {
        let reports = Reports()
        let receiver = try makeReceiver(reports)
        let name = "same.txt"
        let existing = root.appendingPathComponent(name)
        try Data([3, 2, 1]).write(to: existing)
        for n in 0..<10 {
            let offer = FileTransferOffer(fileName: "../" + name, totalBytes: 0)
            queue.sync {
                receiver.begin(offer)
                receiver.finish(offer.transferId)
            }
            flush()
            XCTAssertEqual(reports.events.count, (n + 1) * 2)
            XCTAssertEqual(reports.events.suffix(2).map(\.finished), [false, true])
            let path = try XCTUnwrap(reports.events.last?.savedPath)
            XCTAssertEqual(URL(fileURLWithPath: path).lastPathComponent, "same (\(n + 1)).txt")
            XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: path)), Data())
        }
        XCTAssertEqual(try Data(contentsOf: existing), Data([3, 2, 1]))
    }

    func testBlockedDiskDoesNotBlockNetworkAndBytesAreOrdered() throws {
        let reports = Reports()
        let receiver = try makeReceiver(reports)
        let offer = FileTransferOffer(fileName: "payload", totalBytes: 4096)
        let gate = DispatchSemaphore(value: 0)
        disk.async { _ = gate.wait(timeout: .now() + 3) }
        let start = ProcessInfo.processInfo.systemUptime
        queue.sync {
            receiver.begin(offer)
            for index in 0..<16 {
                receiver.write(.init(transferId: offer.transferId, data: Data(repeating: UInt8(index), count: 256)))
            }
            receiver.finish(offer.transferId)
        }
        queue.sync {
            XCTAssertEqual(receiver.queuedBytes, 4096)
            XCTAssertTrue(reports.events.isEmpty)
        }
        gate.signal()
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - start, 1.0)
        flush()
        XCTAssertEqual(reports.events.map(\.finished), [false, true])
        XCTAssertEqual(receiver.queuedBytes, 0)
        let bytes = try Data(contentsOf: root.appendingPathComponent("payload"))
        XCTAssertEqual(bytes, Data((0..<4096).map { UInt8($0 / 256) }))
    }

    func testRejectionDisconnectAndOverflowRemovePartials() throws {
        let reports = Reports()
        let receiver = try makeReceiver(reports)
        for expected: Int64 in [0, 4, 2_500_000, 12] {
            let offer = FileTransferOffer(fileName: "partial", totalBytes: expected)
            queue.sync { receiver.begin(offer) }
            flush()
            queue.sync {
                receiver.write(.init(transferId: offer.transferId, data: Data(repeating: 1, count: expected > 100 ? 2_100_000 : 2)))
                if expected == 4 { receiver.finish(offer.transferId) }
                if expected == 12 { receiver.cancelAll() }
            }
            flush()
            XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
        }
        XCTAssertEqual(reports.events.filter { $0.errorMessage != nil }.count, 3)
        XCTAssertTrue(reports.events.allSatisfy { $0.savedPath == nil })
    }

    func testAbandonedOfferTimesOutAndCleansUp() async throws {
        let reports = Reports()
        let receiver = try makeReceiver(reports, timeout: 0.1)
        queue.sync { receiver.begin(FileTransferOffer(fileName: "empty", totalBytes: 1)) }
        try await Task.sleep(nanoseconds: 280_000_000)
        flush()
        XCTAssertTrue(reports.events.last?.errorMessage?.contains("超时") == true)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    }
}
