import XCTest
@testable import ARDCore

final class ManualHostTests: XCTestCase {
    func testLegacySettingsSurviveAddressEditAndReload() throws {
        let data = Data(#"{"host":"mini.local","port":32890,"alias":"mini.local","savedPasscode":"legacy"}"#.utf8)
        let legacy = try JSONDecoder().decode(SavedManualHost.self, from: data)
        XCTAssertEqual(legacy.id, "manual:mini.local:32890")
        XCTAssertEqual(legacy.connectionAlias, "")
        XCTAssertEqual(legacy.passcodeForMigration(current: nil), "legacy")
        XCTAssertNil(legacy.passcodeForMigration(current: "new"))
        XCTAssertNil(legacy.passcodeForMigration(current: ""))

        let updated = SavedManualHost(id: legacy.id, alias: "办公室", host: "office.local", port: 32900)
        let saved = try JSONEncoder().encode(updated)
        XCTAssertFalse(String(decoding: saved, as: UTF8.self).contains("savedPasscode"))
        let reloaded = try JSONDecoder().decode(SavedManualHost.self, from: saved)
        XCTAssertEqual(reloaded.id, legacy.id)
        XCTAssertEqual(reloaded.connectionAlias, "办公室")
        XCTAssertEqual(reloaded.host, "office.local")
        XCTAssertEqual(reloaded.port, 32900)
        XCTAssertNil(reloaded.passcodeForMigration(current: nil))
        // 再添加原地址或复用已移除的地址时，不继承其他节点的配对码或偏好。
        XCTAssertNotEqual(SavedManualHost(alias: "", host: legacy.host, port: legacy.port).id, legacy.id)
        XCTAssertNotEqual(SavedManualHost(alias: "", host: updated.host, port: updated.port).id, updated.id)
    }

    func testEndpointComparisonUsesNormalizedHostAndPort() throws {
        let address = try ManualHostAddress(host: "  Mini.Local. ", port: 32890)
        XCTAssertEqual(address.host, "mini.local")
        XCTAssertEqual(address.endpoint, try ManualHostAddress(host: "mini.local", port: 32890).endpoint)
        XCTAssertNotEqual(address.endpoint, try ManualHostAddress(host: "mini.local", port: 32891).endpoint)
        let ipv6 = try ManualHostAddress(host: "[2001:db8::5]", port: 32890)
        XCTAssertEqual(ipv6.subtitle, "[2001:db8::5]:32890")
        XCTAssertEqual(ipv6.endpoint, try ManualHostAddress(host: "2001:db8:0:0:0:0:0:5", port: 32890).endpoint)
    }

    func testInvalidAddressDoesNotSilentlySelectAnotherEndpoint() {
        for host in ["", "   ", "localhost.", "127.0.0.1", "[::1]", "::", "0.0.0.0", "not a host",
                     "https://mini.local", "mini.local:123", "mini.local/path", "not..valid", "300.0.0.1"] {
            XCTAssertThrowsError(try ManualHostAddress(host: host, port: 32890), host)
        }
        XCTAssertThrowsError(try ManualHostAddress(host: "mini.local", port: 0)) { error in
            XCTAssertEqual(error.localizedDescription, ConnectionEditError.invalidPort.errorDescription)
        }
    }
}
