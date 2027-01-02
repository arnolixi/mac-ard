import AppKit
import Network
import XCTest
@testable import MacARD

/// 使用真实的 Cocoa 关闭按钮，模拟系统的全屏通知，不显示窗口或改变测试机的空间。
@MainActor
private final class TestRemoteWindow: NSWindow {
    var simulatedFullScreen = false
    private(set) var exitRequests = 0
    private(set) var closes = 0

    override var styleMask: NSWindow.StyleMask {
        get { simulatedFullScreen ? super.styleMask.union(.fullScreen) : super.styleMask }
        set { super.styleMask = newValue.subtracting(.fullScreen) }
    }

    override func toggleFullScreen(_ sender: Any?) {
        exitRequests += 1
        post(NSWindow.willExitFullScreenNotification)
    }

    override func close() {
        closes += 1
        simulatedFullScreen = false
        super.close()
    }

    func enter() {
        post(NSWindow.willEnterFullScreenNotification)
        simulatedFullScreen = true
        post(NSWindow.didEnterFullScreenNotification)
    }

    func finishExit() {
        simulatedFullScreen = false
        post(NSWindow.didExitFullScreenNotification)
    }

    private func post(_ name: Notification.Name) {
        NotificationCenter.default.post(name: name, object: self)
    }
}

final class RemoteWindowLifecycleTests: XCTestCase {
    @MainActor
    private func window() -> TestRemoteWindow {
        _ = NSApplication.shared
        let window = TestRemoteWindow(contentRect: CGRect(x: 0, y: 0, width: 480, height: 320),
                                      styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        return window
    }

    @MainActor
    private func peer() -> RemotePeerSession {
        // 随机 ID 无配对码，进入失败界面，不发起任何真实连接。
        RemotePeerSession(id: UUID().uuidString, displayName: "test", subtitle: "",
                          endpoint: .hostPort(host: .ipv4(.loopback), port: 1234), isBonjourDiscovered: false)
    }

    @MainActor
    func testFullScreenCloseDisconnectsOnceAndDefersReopen() async throws {
        let host = window(), session = peer()
        var changes: [Bool] = []
        let lifecycle = RemoteWindowLifecycle { changes.append($0) }
        session.setWallPreviewSubscribed(true)
        lifecycle.attach(to: host, session: session)
        lifecycle.attach(to: host, session: session)
        host.enter()
        let close = try XCTUnwrap(host.standardWindowButton(.closeButton))
        close.performClick(nil)
        XCTAssertEqual(session.state, .disconnected)
        XCTAssertFalse(session.remoteWindowSubscribed)
        XCTAssertTrue(lifecycle.isClosing)
        close.performClick(nil)
        XCTAssertEqual(host.exitRequests, 1)
        XCTAssertEqual(host.closes, 0)
        var opens = 0
        for _ in 0..<2 { RemoteWindowLifecycle.open(session) { opens += 1 } }
        XCTAssertEqual(opens, 0)
        host.finishExit()
        for _ in 0..<100 where opens == 0 { try await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertEqual(host.closes, 1)
        XCTAssertEqual(changes, [true, false])
        XCTAssertEqual(opens, 1)
        XCTAssertNil(lifecycle.window)
        XCTAssertFalse(host.isVisible)
    }

    @MainActor
    func testExitFullScreenIsNotAClose() async throws {
        let host = window(), session = peer()
        let lifecycle = RemoteWindowLifecycle { _ in }
        lifecycle.attach(to: host, session: session)
        let button = try XCTUnwrap(host.standardWindowButton(.closeButton))
        let action = button.action, target = button.target
        host.enter()
        host.toggleFullScreen(nil)
        host.finishExit()
        XCTAssertTrue(session.remoteWindowSubscribed)
        XCTAssertFalse(lifecycle.isClosing)
        XCTAssertFalse(lifecycle.isFullScreen)
        XCTAssertEqual(button.action, action)
        XCTAssertTrue(button.target === target)
        host.close()
        XCTAssertEqual(session.state, .disconnected)
        XCTAssertFalse(session.remoteWindowSubscribed)
    }

    @MainActor
    func testLateCloseDoesNotDisconnectReplacementOrOtherWindow() async {
        let session = peer(), a = UUID(), b = UUID(), c = UUID()
        session.openRemoteWindow(a)
        session.openRemoteWindow(b)
        session.closeRemoteWindow(a)
        XCTAssertTrue(session.remoteWindowSubscribed)
        session.closeRemoteWindow(b)
        XCTAssertEqual(session.state, .disconnected)
        session.openRemoteWindow(c)
        session.closeRemoteWindow(b)
        XCTAssertTrue(session.remoteWindowSubscribed)
        XCTAssertNotEqual(session.state, .disconnected)
        session.closeRemoteWindow(c)
        XCTAssertFalse(session.remoteWindowSubscribed)
    }
}
