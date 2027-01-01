import AppKit
import CoreGraphics
import SwiftUI

/// 远程隐私物理屏遮蔽控制器（支持「零发光纯黑息屏防窥」与「ARD 窗帘提示遮罩」双模式）：
/// - 采用 CGShieldingWindowLevel() 最高屏幕遮蔽层级，完整遮盖物理屏幕上的窗口、菜单栏、Dock 与系统通知弹窗
/// - 设置 win.sharingType = .none 由 WindowServer 硬件级对 ScreenCaptureKit 隐身（零闪烁、无需重启采集流）
/// - 设置 win.ignoresMouseEvents = true 使远程注入的鼠标点击/拖拽/滚轮 100% 穿透至底层应用窗口
/// - 自动监听显示器分辨率/虚拟屏镜像拓扑变更并即时铺满全屏，物理机本地可按 ⌃⌥⌘U 紧急解除
public final class CurtainOverlayController {
    public static let shared = CurtainOverlayController()

    public enum Style: Equatable {
        /// 纯黑零发光息屏态（#000000 无任何图标或发光文字，外观与显示器断电关屏完全一致，保护远程隐私）
        case stealthPureBlack
        /// 传统 ARD 管理员提示窗帘
        case curtainBanner(String)
    }

    public var onExcludedWindowsChanged: ((Set<CGWindowID>) -> Void)?

    private var windows: [NSWindow] = []
    private var localKeyMonitor: Any?
    private var globalKeyMonitor: Any?
    private var screenChangeObserver: NSObjectProtocol?
    private var activeStyle: Style = .stealthPureBlack
    private var lastReportedWindowIDs: Set<CGWindowID> = []
    public private(set) var isActive: Bool = false

    private init() {}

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
                if !(self.isActive && self.activeStyle == targetStyle && !self.windows.isEmpty) {
                    self.activeStyle = targetStyle
                    self.showOverlays(style: targetStyle)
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
        installMonitorsIfNeeded()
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

        var ids: Set<CGWindowID> = []
        for screen in NSScreen.screens {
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
            // 关键：硬件级对录屏流隐身 + 鼠标事件完全穿透到底层真实桌面应用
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

    private func installMonitorsIfNeeded() {
        if screenChangeObserver == nil {
            screenChangeObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.didChangeScreenParametersNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                guard let self, self.isActive else { return }
                self.rebuildWindows(style: self.activeStyle)
            }
        }

        // 本机物理键盘紧急解锁快捷键：Ctrl + Option + Cmd + U (keyCode 32 = U)
        // 同时挂载 Global 与 Local 监听器，确保无论当前焦点在哪个应用窗口都能在物理机本地一键解锁
        if localKeyMonitor == nil {
            localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
                if flags.contains([.control, .option, .command]) && event.keyCode == 32 {
                    self?.hideOverlays()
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
                        self?.hideOverlays()
                    }
                }
            }
        }
    }

    private func hideOverlays(notify: Bool = true) {
        isActive = false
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
                    Text("物理屏幕已做隐私保护遮蔽 · 本机按 ⌃⌥⌘U 可解除")
                        .font(.system(size: 12.5))
                        .foregroundStyle(.white.opacity(0.38))
                }
            }
        }
    }
}
