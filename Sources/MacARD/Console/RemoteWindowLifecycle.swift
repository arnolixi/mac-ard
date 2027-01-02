import AppKit
import SwiftUI

/// 远控会话跟随真正的 NSWindow。切换空间、最小化和 SwiftUI 临时卸载都不表示关窗。
@MainActor
final class RemoteWindowLifecycle: NSObject, ObservableObject {
    private(set) weak var window: NSWindow?
    @Published private(set) var isFullScreen = false
    @Published private(set) var isClosing = false

    private let id = UUID()
    private let visibilityChanged: @MainActor (Bool) -> Void
    private var session: RemotePeerSession?
    private var exitingFullScreen = false
    private var titlebarWasTransparent = false
    private var originalTitleVisibility: NSWindow.TitleVisibility = .visible
    private weak var closeButton: NSButton?
    private weak var originalTarget: AnyObject?
    private var originalAction: Selector?

    // 同一 peer.id 的 openWindow 会选中仍在退全屏的旧场景。等它关闭后再打开一次。
    private static var closing: [String: RemoteWindowLifecycle] = [:]
    private var reopen: (() -> Void)?

    init(visibilityChanged: @escaping @MainActor (Bool) -> Void = { visible in
        if visible {
            AppLifecycleCoordinator.shared.remoteWindowDidAppear()
        } else {
            AppLifecycleCoordinator.shared.remoteWindowDidDisappear()
        }
    }) {
        self.visibilityChanged = visibilityChanged
    }

    static func open(_ peer: RemotePeerSession, show: @escaping () -> Void) {
        if let previous = closing[peer.id] {
            previous.reopen = show
            return
        }
        if peer.remoteWindowSubscribed, !peer.state.isConnected { peer.connect() }
        show()
    }

    func attach(to window: NSWindow, session: RemotePeerSession) {
        guard !isClosing else { return }
        if self.window === window {
            if isFullScreen { installCloseAction() }
            return
        }
        stopObserving()
        self.window = window
        window.tabbingMode = .disallowed
        window.collectionBehavior.insert(.fullScreenPrimary)
        let nc = NotificationCenter.default
        nc.addObserver(self, selector: #selector(entered), name: NSWindow.willEnterFullScreenNotification, object: window)
        nc.addObserver(self, selector: #selector(entered), name: NSWindow.didEnterFullScreenNotification, object: window)
        nc.addObserver(self, selector: #selector(willExit), name: NSWindow.willExitFullScreenNotification, object: window)
        nc.addObserver(self, selector: #selector(didExit), name: NSWindow.didExitFullScreenNotification, object: window)
        nc.addObserver(self, selector: #selector(willClose), name: NSWindow.willCloseNotification, object: window)
        if window.styleMask.contains(.fullScreen) { enterFullScreen() }
        if self.session == nil {
            self.session = session
            visibilityChanged(true)
            session.openRemoteWindow(id)
        }
    }

    @objc private func entered(_ notification: Notification) { enterFullScreen() }

    private func enterFullScreen() {
        guard !isClosing else { return }
        if !isFullScreen, let window {
            titlebarWasTransparent = window.titlebarAppearsTransparent
            originalTitleVisibility = window.titleVisibility
            isFullScreen = true
        }
        window?.toolbar?.isVisible = false
        window?.titleVisibility = .hidden
        window?.titlebarAppearsTransparent = true
        installCloseAction()
    }

    @objc private func willExit(_ notification: Notification) {
        // 过渡中不要重建工具栏或调整窗口尺寸。
        exitingFullScreen = true
    }

    @objc private func didExit(_ notification: Notification) {
        exitingFullScreen = false
        if isClosing {
            // 等 AppKit 完成本轮全屏通知后再关闭原窗口。
            DispatchQueue.main.async { [weak self] in self?.window?.close() }
            return
        }
        restoreCloseAction()
        window?.toolbar?.isVisible = true
        window?.titleVisibility = originalTitleVisibility
        window?.titlebarAppearsTransparent = titlebarWasTransparent
        isFullScreen = false
    }

    private func installCloseAction() {
        guard let button = window?.standardWindowButton(.closeButton), button.target !== self else { return }
        restoreCloseAction()
        closeButton = button
        originalTarget = button.target
        originalAction = button.action
        button.target = self
        button.action = #selector(closeFromFullScreen)
    }

    private func restoreCloseAction() {
        if let button = closeButton, button.target === self {
            button.target = originalTarget
            button.action = originalAction
        }
        closeButton = nil
        originalTarget = nil
        originalAction = nil
    }

    @objc private func closeFromFullScreen() {
        guard let window, !isClosing else { return }
        beginClose()
        if !exitingFullScreen && window.styleMask.contains(.fullScreen) {
            window.toggleFullScreen(nil)
        } else if !exitingFullScreen {
            window.close()
        }
        // 系统可能在进入全屏或切换空间时拒绝 toggle，不让关闭意图随动画丢失。
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            self?.window?.close()
        }
    }

    private func beginClose() {
        guard !isClosing, let session else { return }
        isClosing = true
        Self.closing[session.id] = self
        session.closeRemoteWindow(id)
    }

    @objc private func willClose(_ notification: Notification) {
        guard let session else { return }
        beginClose()
        stopObserving()
        self.session = nil
        visibilityChanged(false)
        DispatchQueue.main.async { [self] in
            guard Self.closing[session.id] === self else { return }
            Self.closing.removeValue(forKey: session.id)
            let show = reopen
            reopen = nil
            show?()
        }
    }

    private func stopObserving() {
        NotificationCenter.default.removeObserver(self)
        restoreCloseAction()
        window = nil
    }
}

/// 只在视图实际移入窗口后绑定，不在每次遥测刷新时排队重新注册。
struct RemoteWindowReader: NSViewRepresentable {
    let lifecycle: RemoteWindowLifecycle
    let session: RemotePeerSession

    func makeNSView(context: Context) -> Reader {
        let view = Reader()
        view.onWindow = { [weak lifecycle, weak session] window in
            if let session { lifecycle?.attach(to: window, session: session) }
        }
        return view
    }

    func updateNSView(_ view: Reader, context: Context) {}

    static func dismantleNSView(_ view: Reader, coordinator: ()) {
        view.onWindow = nil
    }

    final class Reader: NSView {
        var onWindow: ((NSWindow) -> Void)?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            DispatchQueue.main.async { [weak self, weak window] in
                guard let self, let window, self.window === window else { return }
                self.onWindow?(window)
            }
        }
    }
}
