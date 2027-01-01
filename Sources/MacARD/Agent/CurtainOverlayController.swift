import AppKit
import ApplicationServices
import ARDCore
import CoreGraphics
import Darwin
import SwiftUI

/// 虚拟屏远控下的物理显示器硬件黑屏休眠与外部物理键鼠禁控控制器：
/// 1. 对仍在线的显示器先加遮罩，仅对能记录并恢复原值的屏幕调暗背光。
/// 2. 物理外设全面禁控：通过顶层 CGEventTap 拦截被控机本地物理鼠标、触控板、滚轮与物理键盘事件（丢弃一切非 MacARD 注入事件，仅放行远程控制端事件与本机主人紧急解锁热键 ⌃⌥⌘U）
/// 3. 覆盖 CGShieldingWindowLevel 纯黑防窥层（win.sharingType = .none 对 ScreenCaptureKit 隐身）
public final class CurtainOverlayController {
    public static let shared = CurtainOverlayController()

    public enum Style: Equatable {
        /// 虚拟显示屏隐私休眠态：物理屏硬件背光归零 + 隐藏光标 + 锁定外部物理键鼠
        case stealthPureBlack
        /// 传统提示窗帘遮罩（同样锁定外部物理键鼠）
        case curtainBanner(String)
    }

    public var onExcludedWindowsChanged: ((Set<CGWindowID>) -> Void)?
    /// 当物理机主人在本地键盘按下 ⌃⌥⌘U 紧急解锁时回调
    public var onLocalEmergencyUnlock: (() -> Void)?

    // 动态解析 DisplayServices 物理背光亮度接口（支持 MacBook 内置屏、iMac、Apple Studio Display 等硬件背光彻底熄灭）
    private typealias GetBrightnessFn = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Float>) -> Int32
    private typealias SetBrightnessFn = @convention(c) (CGDirectDisplayID, Float) -> Int32

    private static let displayServicesHandle: UnsafeMutableRawPointer? = {
        dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_LAZY)
    }()
    private static let getBrightnessFn: GetBrightnessFn? = {
        guard let handle = displayServicesHandle,
              let sym = dlsym(handle, "DisplayServicesGetBrightness") else { return nil }
        return unsafeBitCast(sym, to: GetBrightnessFn.self)
    }()
    private static let setBrightnessFn: SetBrightnessFn? = {
        guard let handle = displayServicesHandle,
              let sym = dlsym(handle, "DisplayServicesSetBrightness") else { return nil }
        return unsafeBitCast(sym, to: SetBrightnessFn.self)
    }()

    private var windows: [NSWindow] = []
    private var localKeyMonitor: Any?
    private var globalKeyMonitor: Any?
    private var screenChangeObserver: NSObjectProtocol?
    private var screenWakeObserver: NSObjectProtocol?
    private var physicalLockTapPort: CFMachPort?
    private var physicalLockRunLoopSource: CFRunLoopSource?
    private var lastRemoteCursorLocation: CGPoint = NSEvent.mouseLocation
    private var lastCursorWarpTime: TimeInterval = 0
    private var lastBlackoutReapplyTime: TimeInterval = 0

    private let brightness = DisplayBrightnessRecovery(journal: .shared, read: { id in
        var value: Float = 0
        guard CurtainOverlayController.getBrightnessFn?(id, &value) == 0 else { return nil }
        return value
    }, write: { id, value in
        CurtainOverlayController.setBrightnessFn?(id, value) == 0
    })
    private var retryBrightness: DispatchWorkItem?
    private var isCursorHiddenByLock = false

    // 只在主线程访问。拦住紧急解锁之前已排队、之后才执行的黑屏任务。
    private var localUnlockActive = EmergencyPauseStore.shared.isPaused
    private var shuttingDown = false

    func allowRemoteCurtainAgain() -> Bool {
        guard !shuttingDown, EmergencyPauseStore.shared.resume() else { return false }
        localUnlockActive = false
        return true
    }

    func beginShutdown() {
        shuttingDown = true
        // 旧的黑屏请求不再生效。先由服务器断开远端，随后在主线程同步撤销幕布和输入拦截。
        retryBrightness?.cancel()
    }

    func cancelShutdown() {
        shuttingDown = false
        restoreCrashedBrightnessIfNeeded()
    }

    private var activeStyle: Style = .stealthPureBlack
    private var lastReportedWindowIDs: Set<CGWindowID> = []
    // serverQueue 读取遥测时不能同步等待正在处理退出流程的主线程。
    private let activityLock = NSLock()
    private var active = false
    public private(set) var isActive: Bool {
        get { activityLock.withLock { active } }
        set { activityLock.withLock { active = newValue } }
    }

    private init() {}

    public func restoreCrashedBrightnessIfNeeded() {
        restoreBrightness(attempt: 0)
    }

    private func restoreBrightness(attempt: Int) {
        retryBrightness?.cancel()
        retryBrightness = nil
        guard !(isActive && activeStyle == .stealthPureBlack), !brightness.journal.state.brightness.isEmpty else { return }
        brightness.restore(online: VirtualDisplayAndPowerManager.shared.allPhysicalDisplayIDs().map(SavedDisplay.current))
        let delays: [TimeInterval] = [0.3, 1, 3]
        guard !shuttingDown, attempt < delays.count, !brightness.journal.state.brightness.isEmpty else { return }
        let retry = DispatchWorkItem { [weak self] in self?.restoreBrightness(attempt: attempt + 1) }
        retryBrightness = retry
        DispatchQueue.main.asyncAfter(deadline: .now() + delays[attempt], execute: retry)
    }

    public func setActive(
        _ enabled: Bool,
        message: String? = nil,
        stealthPureBlack: Bool = false,
        completion: (() -> Void)? = nil
    ) {
        let targetStyle: Style = stealthPureBlack
            ? .stealthPureBlack
            : .curtainBanner(message ?? "管理员正在远程维护此 Mac")
        let work = {
            if enabled {
                guard !self.localUnlockActive, !self.shuttingDown else { completion?(); return }
                let styleChanged = self.activeStyle != targetStyle
                self.activeStyle = targetStyle
                if !self.isActive || styleChanged {
                    self.showOverlays(style: targetStyle)
                } else {
                    self.rebuildWindows(style: targetStyle)
                    if targetStyle == .stealthPureBlack {
                        self.applyPhysicalDisplayHardwareSleep()
                    }
                    self.installPhysicalInputLockTapIfNeeded()
                }
            } else {
                self.hideOverlays()
            }
            completion?()
        }
        if Thread.isMainThread {
            work()
        } else {
            DispatchQueue.main.async(execute: work)
        }
    }

    private func showOverlays(style: Style) {
        rebuildWindows(style: style)
        isActive = true
        lastRemoteCursorLocation = CGEvent(source: nil)?.location ?? NSEvent.mouseLocation
        installMonitorsIfNeeded()
        installPhysicalInputLockTapIfNeeded()
        if style == .stealthPureBlack {
            applyPhysicalDisplayHardwareSleep()
        } else {
            restorePhysicalDisplayHardwareWake()
        }
    }

    private func rebuildWindows(style: Style) {
        for win in windows {
            win.orderOut(nil)
            win.close()
        }
        windows.removeAll()

        let shieldLevel = NSWindow.Level(rawValue: max(
            NSWindow.Level.screenSaver.rawValue,
            Int(CGShieldingWindowLevel())
        ))

        let activeVirtualID = VirtualDisplayAndPowerManager.shared.virtualDisplayID
        var ids: Set<CGWindowID> = []
        for screen in NSScreen.screens {
            let screenID = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
            // 已被离线隐藏的物理屏不在 NSScreen.screens 中；对虚拟显示器自身无需叠加纯黑遮罩窗口（仅在仍有在线物理屏时为其加盖防窥层）
            if style == .stealthPureBlack, let activeVirtualID, screenID == activeVirtualID {
                continue
            }
            let win = NSWindow(
                contentRect: screen.frame,
                styleMask: [.borderless],
                backing: .buffered,
                defer: false,
                screen: screen
            )
            win.level = shieldLevel
            win.backgroundColor = .black
            win.isOpaque = true
            win.hasShadow = false
            // sharingType = .none 确保遮罩对 ScreenCaptureKit 完全隐身；
            // ignoresMouseEvents = true 确保远程注入鼠标直达底层应用，外部物理鼠标由下方 CGEventTap 在源头拦截丢弃
            win.sharingType = .none
            win.ignoresMouseEvents = true
            win.isReleasedWhenClosed = false
            win.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
            win.contentView = NSHostingView(rootView: CurtainBackdropView(style: style))
            win.setFrame(screen.frame, display: true)
            win.orderFrontRegardless()
            windows.append(win)
            if win.windowNumber > 0 {
                ids.insert(CGWindowID(win.windowNumber))
            }
        }

        if ids != lastReportedWindowIDs {
            lastReportedWindowIDs = ids
            onExcludedWindowsChanged?(ids)
        }
    }

    // MARK: - Physical Display Hardware Sleep

    private func applyPhysicalDisplayHardwareSleep() {
        retryBrightness?.cancel()
        retryBrightness = nil
        let physicalIDs = VirtualDisplayAndPowerManager.shared.allPhysicalDisplayIDs()
        if Self.setBrightnessFn != nil {
            for id in physicalIDs { brightness.dim(.current(id)) }
        }

        // 只在物理屏在线时隐藏硬件光标。
        if !physicalIDs.isEmpty {
            if !isCursorHiddenByLock {
                if CGDisplayHideCursor(CGMainDisplayID()) == .success {
                    isCursorHiddenByLock = true
                }
            }
        } else if isCursorHiddenByLock {
            _ = CGDisplayShowCursor(CGMainDisplayID())
            isCursorHiddenByLock = false
        }
        lastBlackoutReapplyTime = ProcessInfo.processInfo.systemUptime
    }

    private func restorePhysicalDisplayHardwareWake() {
        if isCursorHiddenByLock {
            _ = CGDisplayShowCursor(CGMainDisplayID())
            isCursorHiddenByLock = false
        }
        restoreCrashedBrightnessIfNeeded()
    }

    // MARK: - External Physical Keyboard / Mouse / Trackpad Blocker (CGEventTap)

    private func installPhysicalInputLockTapIfNeeded() {
        if let port = physicalLockTapPort {
            if !CGEvent.tapIsEnabled(tap: port) {
                CGEvent.tapEnable(tap: port, enable: true)
            }
            return
        }
        guard AXIsProcessTrusted() else { return }

        var mask: CGEventMask = 0
        let blockedTypes: [CGEventType] = [
            .keyDown, .keyUp, .flagsChanged,
            .mouseMoved,
            .leftMouseDown, .leftMouseUp, .leftMouseDragged,
            .rightMouseDown, .rightMouseUp, .rightMouseDragged,
            .otherMouseDown, .otherMouseUp, .otherMouseDragged,
            .scrollWheel
        ]
        for t in blockedTypes {
            mask |= (1 << t.rawValue)
        }

        let refcon = Unmanaged.passUnretained(self).toOpaque()
        var createdPort: CFMachPort?
        for location in [CGEventTapLocation.cghidEventTap, .cgSessionEventTap] {
            if let port = CGEvent.tapCreate(
                tap: location,
                place: .headInsertEventTap,
                options: .defaultTap,
                eventsOfInterest: mask,
                callback: Self.physicalLockTapCallback,
                userInfo: refcon
            ) {
                createdPort = port
                break
            }
        }

        guard let port = createdPort else { return }
        // 关闭 CGWarpMouseCursorPosition 默认的 250ms 本地硬件事件抑制，确保被控机主人在触碰鼠标的同时仍可随时按下 ⌃⌥⌘U 紧急解锁
        CGEventSource(stateID: .combinedSessionState)?.localEventsSuppressionInterval = 0.0
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: port, enable: true)
        physicalLockTapPort = port
        physicalLockRunLoopSource = source
    }

    private func teardownPhysicalInputLockTap() {
        if let source = physicalLockRunLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            physicalLockRunLoopSource = nil
        }
        if let port = physicalLockTapPort {
            CGEvent.tapEnable(tap: port, enable: false)
            CFMachPortInvalidate(port)
            physicalLockTapPort = nil
        }
    }

    private static let physicalLockTapCallback: CGEventTapCallBack = { _, type, event, userInfo in
        guard let userInfo else { return Unmanaged.passUnretained(event) }
        let controller = Unmanaged<CurtainOverlayController>.fromOpaque(userInfo).takeUnretainedValue()

        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if controller.isActive, let port = controller.physicalLockTapPort {
                CGEvent.tapEnable(tap: port, enable: true)
            }
            return Unmanaged.passUnretained(event)
        }

        guard controller.isActive else {
            return Unmanaged.passUnretained(event)
        }

        // 1. 放行 MacARD InputInjector 注入的所有远程控制事件，并记录最新合法远程光标坐标
        if event.getIntegerValueField(.eventSourceUserData) == ARDConstants.injectedEventUserData {
            switch type {
            case .mouseMoved, .leftMouseDown, .leftMouseUp, .leftMouseDragged,
                 .rightMouseDown, .rightMouseUp, .rightMouseDragged,
                 .otherMouseDown, .otherMouseUp, .otherMouseDragged:
                controller.lastRemoteCursorLocation = event.location
            default:
                break
            }
            return Unmanaged.passUnretained(event)
        }

        // 2. 外部物理设备输入：仅放行被控机主人的本地紧急解锁组合键 Ctrl + Option + Cmd + U (keyCode 32)
        if type == .keyDown {
            let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
            let required: CGEventFlags = [.maskControl, .maskAlternate, .maskCommand]
            if keyCode == 32 && event.flags.contains(required) {
                DispatchQueue.main.async {
                    controller.triggerEmergencyLocalUnlock()
                }
                return nil
            }
        }

        // 3. 拦截外部物理鼠标/触控板移动：限频将系统光标钉回远程控制端所在坐标，防止外部误碰挪动远程鼠标
        switch type {
        case .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            let now = ProcessInfo.processInfo.systemUptime
            if now - controller.lastCursorWarpTime >= 0.016 {
                controller.lastCursorWarpTime = now
                CGWarpMouseCursorPosition(controller.lastRemoteCursorLocation)
            }
        default:
            break
        }

        // 若外部物理按键尝试唤醒背光，限频重申 0 背光保持休眠黑屏
        if controller.activeStyle == .stealthPureBlack {
            let now = ProcessInfo.processInfo.systemUptime
            if now - controller.lastBlackoutReapplyTime > 0.5 {
                controller.lastBlackoutReapplyTime = now
                DispatchQueue.main.async {
                    guard controller.isActive, controller.activeStyle == .stealthPureBlack else { return }
                    controller.applyPhysicalDisplayHardwareSleep()
                }
            }
        }

        // 彻底丢弃外部物理键鼠/触控板/滚轮操作
        return nil
    }

    private func triggerEmergencyLocalUnlock() {
        localUnlockActive = true
        EmergencyPauseStore.shared.pause()
        hideOverlays()
        onLocalEmergencyUnlock?()
    }

    private func installMonitorsIfNeeded() {
        if screenChangeObserver == nil {
            screenChangeObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.didChangeScreenParametersNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                guard let self, self.isActive else { return }
                self.rebuildWindows(style: self.activeStyle)
                if self.activeStyle == .stealthPureBlack {
                    self.applyPhysicalDisplayHardwareSleep()
                }
            }
        }

        if screenWakeObserver == nil {
            screenWakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.screensDidWakeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                guard let self, self.isActive, self.activeStyle == .stealthPureBlack else { return }
                self.applyPhysicalDisplayHardwareSleep()
            }
        }

        // 辅助功能未开启时的兜底本地紧急解锁监听 (Ctrl + Option + Cmd + U)
        if localKeyMonitor == nil {
            localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
                if flags.contains([.control, .option, .command]) && event.keyCode == 32 {
                    self?.triggerEmergencyLocalUnlock()
                    return nil
                }
                return event
            }
        }
        if globalKeyMonitor == nil {
            globalKeyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
                let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
                if flags.contains([.control, .option, .command]) && event.keyCode == 32 {
                    DispatchQueue.main.async {
                        self?.triggerEmergencyLocalUnlock()
                    }
                }
            }
        }
    }

    private func hideOverlays(notify: Bool = true) {
        isActive = false
        teardownPhysicalInputLockTap()
        restorePhysicalDisplayHardwareWake()

        if let localKeyMonitor {
            NSEvent.removeMonitor(localKeyMonitor)
            self.localKeyMonitor = nil
        }
        if let globalKeyMonitor {
            NSEvent.removeMonitor(globalKeyMonitor)
            self.globalKeyMonitor = nil
        }
        if let screenChangeObserver {
            NotificationCenter.default.removeObserver(screenChangeObserver)
            self.screenChangeObserver = nil
        }
        if let screenWakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(screenWakeObserver)
            self.screenWakeObserver = nil
        }
        for win in windows {
            win.orderOut(nil)
            win.close()
        }
        windows.removeAll()
        if notify && !lastReportedWindowIDs.isEmpty {
            lastReportedWindowIDs.removeAll()
            onExcludedWindowsChanged?([])
        } else if !notify {
            lastReportedWindowIDs.removeAll()
        }
    }
}

private struct CurtainBackdropView: View {
    let style: CurtainOverlayController.Style

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if case let .curtainBanner(message) = style {
                VStack(spacing: 16) {
                    Image(systemName: "lock.desktopcomputer")
                        .font(.system(size: 56, weight: .ultraLight))
                        .foregroundStyle(.white.opacity(0.65))
                    Text(message)
                        .font(.system(size: 20, weight: .medium))
                        .foregroundStyle(.white.opacity(0.78))
                    Text("物理屏幕与本地键鼠已锁定 · 本机按 ⌃⌥⌘U 可解除")
                        .font(.system(size: 12.5))
                        .foregroundStyle(.white.opacity(0.38))
                }
            }
        }
    }
}
