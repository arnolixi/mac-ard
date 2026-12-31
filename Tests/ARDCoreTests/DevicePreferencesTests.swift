import XCTest
@testable import ARDCore

final class DevicePreferencesTests: XCTestCase {
    func testGlobalDefaultsAndIndependentDeviceOverrides() throws {
        let first = DevicePreferences()
        var second = first
        second.qualityTier = .lanReference
        second.preferHEVC = false
        second.adaptiveResolution = true
        second.scalingMode = .aspectFit
        second.clipboardSync = false
        let data = try JSONEncoder().encode(second)
        XCTAssertEqual(try JSONDecoder().decode(DevicePreferences.self, from: data), second)
        let global = first.videoSettings(defaultTier: .ultra5M, preferHEVC: true, adaptiveResolution: true)
        let resolved = second.videoSettings(defaultTier: .ultra5M, preferHEVC: true, adaptiveResolution: true)
        XCTAssertEqual(global.tier, .ultra5M)
        XCTAssertTrue(global.preferHEVC)
        XCTAssertTrue(global.adaptiveResolution)
        XCTAssertEqual(resolved.tier, .lanReference)
        XCTAssertFalse(resolved.preferHEVC)
        XCTAssertFalse(resolved.adaptiveResolution)
        second.qualityTier = nil
        XCTAssertTrue(second.videoSettings(defaultTier: .balanced5M, preferHEVC: true, adaptiveResolution: false).adaptiveResolution)
    }

    func testInvalidRemoteTierNeverSubscribesToPreviewOrIdle() throws {
        var prefs = try JSONDecoder().decode(DevicePreferences.self, from: Data("{}".utf8))
        prefs.qualityTier = .wallPreview
        XCTAssertEqual(prefs.videoSettings(defaultTier: .highSpeed12M, preferHEVC: true, adaptiveResolution: false).tier, .highSpeed12M)
        XCTAssertEqual(prefs.videoSettings(defaultTier: .idle, preferHEVC: true, adaptiveResolution: false).tier, .balanced5M)
    }

    func testClipboardRequiresBothSwitches() {
        var prefs = DevicePreferences()
        XCTAssertTrue(prefs.allowsClipboard(globalEnabled: true))
        prefs.clipboardSync = false
        XCTAssertFalse(prefs.allowsClipboard(globalEnabled: true))
        prefs.clipboardSync = true
        XCTAssertFalse(prefs.allowsClipboard(globalEnabled: false))
    }
}
