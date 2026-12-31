import AppKit
import CoreGraphics
import SwiftUI

/// 复刻 ARD 招牌「窗帘模式 (Curtain Mode)」：
/// 在被控端所有物理显示器上覆盖最高优先级的隐私遮罩窗口，同时把遮罩窗口的 CGWindowID 提供给 ScreenCaptureKit 剔除，
/// 实现「本地物理屏幕黑屏锁定保密、远程管理员依然能看清并流畅操作桌面」的效果。
public final class CurtainOverlayController {
    public static let shared = CurtainOverlayController()

    public var onExcludedWindowsChanged: ((Set<CGWindowID>) -> Void)?

    private var windows: [NSWindow] = []
    private var keyMonitor: Any?
    public private(set) var isActive: Bool = false

    private init() {}

    public func setActive(_ enabled: Bool, message: String? = nil) {
        DispatchQueue.main.async {
            if enabled {
                self.showOverlays(message: message ?? "管理员正在远程维护此 Mac")
            } else {
                self.hideOverlays()
            }
        }
    }

    private func showOverlays(message: String) {
        hideOverlays(notify: false)
        isActive = true

        var ids: Set<CGWindowID> = []
        for screen in NSScreen.screens {
            let win = NSWindow(
                contentRect: screen.frame,
                styleMask: [.borderless],
                backing: .buffered,
                defer: false,
                screen: screen
            )
            win.level = .screenSaver
            win.backgroundColor = .black
            win.isOpaque = true
            win.hasShadow = false
            win.ignoresMouseEvents = false
            win.isReleasedWhenClosed = false
            win.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
            win.contentView = NSHostingView(rootView: CurtainBackdropView(message: message) { [weak self] in
                self?.hideOverlays()
            })
            win.orderFrontRegardless()
            windows.append(win)
            if win.windowNumber > 0 {
                ids.insert(CGWindowID(win.windowNumber))
            }
        }

        // 本机紧急解锁快捷键：Ctrl + Option + Cmd + U (keyCode 32 = U)，防止网络意外中断后本地无法解锁
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            if flags.contains([.control, .option, .command]) && event.keyCode == 32 {
                self?.hideOverlays()
                return nil
            }
            return event
        }

        onExcludedWindowsChanged?(ids)
    }

    private func hideOverlays(notify: Bool = true) {
        isActive = false
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
        for win in windows {
            win.orderOut(nil)
            win.close()
        }
        windows.removeAll()
        if notify {
            onExcludedWindowsChanged?([])
        }
    }
}

private struct CurtainBackdropView: View {
    let message: String
    let onLocalUnlock: () -> Void

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            VStack(spacing: 18) {
                Image(systemName: "lock.desktopcomputer")
                    .font(.system(size: 64, weight: .light))
                    .foregroundStyle(.white.opacity(0.85))
                Text(message)
                    .font(.system(size: 24, weight: .medium))
                    .foregroundStyle(.white)
                Text("屏幕已被远程管理员临时遮蔽保护隐私")
                    .font(.system(size: 14))
                    .foregroundStyle(.white.opacity(0.55))
            }

            VStack {
                Spacer()
                HStack {
                    Spacer()
                    Button("本机紧急解除遮罩 (⌃⌥⌘U)") {
                        onLocalUnlock()
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.28))
                    .padding(16)
                }
            }
        }
    }
}
