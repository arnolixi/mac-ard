import ARDCore
import Foundation
import Network
import XCTest
@testable import MacARD

final class HostLifecycleTests: XCTestCase {
    func testAuthenticationLimitsAndRecovery() {
        var gate = ConnectionAdmission()
        let a = ConnectionAdmission.source(of: .hostPort(host: "127.0.0.1", port: 4010))
        XCTAssertEqual(a, ConnectionAdmission.source(of: .hostPort(host: "127.0.0.1", port: 4030)))
        XCTAssertFalse(gate.mayConnect(a, total: 64, pending: 0, fromSource: 0, at: 1))
        XCTAssertFalse(gate.mayConnect(a, total: 16, pending: 16, fromSource: 0, at: 1))
        XCTAssertFalse(gate.mayConnect(a, total: 4, pending: 4, fromSource: 4, at: 1))
        for _ in 0..<3 { gate.rejected(a, at: 1) }
        XCTAssertFalse(gate.isAvailable(a, at: 1.8))
        XCTAssertTrue(gate.isAvailable("other", at: 1.8))
        XCTAssertTrue(gate.isAvailable(a, at: 2))
        gate.rejected(a, at: 2)
        XCTAssertFalse(gate.isAvailable(a, at: 3.5))
        gate.authenticated(a)
        XCTAssertTrue(gate.isAvailable(a, at: 3.5))
        for n in 0..<30 { gate.rejected(String(n), at: 4) }
        XCTAssertFalse(gate.isAvailable("new", at: 5))
        XCTAssertTrue(gate.isAvailable("new", at: 15))
    }

    func testHandshakeSizeLimitDoesNotAffectAuthenticatedTraffic() throws {
        let payload = Data(repeating: 1, count: ConnectionAdmission.handshakeBytes + 1)
        let wire = WireFrame(channel: .control, payload: payload).encode()
        let parser = WireFrameDecoder()
        XCTAssertThrowsError(try parser.feed(wire.prefix(WireFrame.headerSize), payloadLimit: ConnectionAdmission.handshakeBytes))
        XCTAssertEqual(try parser.feed(wire).first?.payload, payload)
    }

    func testConfigurationPublicationIsConsistent() {
        let store = AgentConfigurationStore()
        DispatchQueue.concurrentPerform(iterations: 2000) { index in
            let value = AgentConfiguration(accessPasscode: String(index),
                                           defaultPrivacyVirtualDisplay: index.isMultiple(of: 2),
                                           clipboardSyncEnabled: !index.isMultiple(of: 2))
            store.update { $0 = value }
            let observed = store.snapshot
            XCTAssertNotEqual(observed.defaultPrivacyVirtualDisplay, observed.clipboardSyncEnabled)
            XCTAssertEqual(Int(observed.accessPasscode)?.isMultiple(of: 2), observed.defaultPrivacyVirtualDisplay)
        }
    }

    func testUnauthenticatedLoopbackClosesOnceAndAuthenticatedSessionSurvives() async throws {
        let fixture = try SessionFixture()
        defer { fixture.close() }
        fixture.start()
        try await fixture.wait { $0.connections.count == 2 && $0.closed.count == 1 }
        let queue = fixture.queue
        queue.sync {
            XCTAssertEqual(fixture.closed, [fixture.connections[0].id])
            XCTAssertEqual(fixture.connections[1].sessionPasscode, "test-only")
            fixture.connections.forEach { $0.close(); $0.close() }
            XCTAssertEqual(fixture.closed.count, 2)
            XCTAssertTrue(fixture.connections[1].sessionPasscode.isEmpty)
        }
    }
}

private final class SessionFixture: @unchecked Sendable {
    let queue = DispatchQueue(label: "test.session.lifecycle")
    let listener: NWListener
    var clients: [NWConnection] = []
    var connections: [ClientSession] = []
    var closed: [UUID] = []

    init() throws {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        listener = try NWListener(using: params)
    }

    func start() {
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { connection.cancel(); return }
            let session = ClientSession(id: UUID(), connection: connection, challengeNonce: "test", queue: self.queue)
            session.onDisconnect = { [weak self] id in self?.closed.append(id) }
            self.connections.append(session)
            session.start(authenticationTimeout: 0.08)
            if self.connections.count == 2 { session.didAuthenticate(passcode: "test-only") }
        }
        listener.stateUpdateHandler = { [weak self] state in
            guard let self, case .ready = state, let port = self.listener.port else { return }
            for _ in 0..<2 {
                let client = NWConnection(host: .ipv4(.loopback), port: port, using: .tcp)
                self.clients.append(client)
                client.start(queue: self.queue)
            }
        }
        listener.start(queue: queue)
    }

    func wait(_ ready: (SessionFixture) -> Bool) async throws {
        for _ in 0..<400 {
            if queue.sync(execute: { ready(self) }) { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        throw POSIXError(.ETIMEDOUT)
    }

    func close() {
        queue.sync {
            listener.cancel()
            connections.forEach { $0.close() }
            clients.forEach { $0.cancel() }
        }
    }
}
