import AppKit
import SwiftUI

/// 只控制解码器的挂接。远控窗口和屏幕墙可以共用连接，遮挡变化不能影响远控订阅。
struct WallPreviewVisibility: NSViewRepresentable {
    let onChange: (Bool) -> Void

    nonisolated static func canRender(windowVisible: Bool, hidden: Bool, visibleArea: CGRect, cover: CGRect?) -> Bool {
        windowVisible && !hidden && !visibleArea.isEmpty && cover?.contains(visibleArea) != true
    }

    func makeNSView(context: Context) -> Probe {
        let view = Probe()
        view.onChange = onChange
        return view
    }

    func updateNSView(_ view: Probe, context: Context) {
        view.onChange = onChange
        view.refresh()
    }

    static func dismantleNSView(_ view: Probe, coordinator: ()) {
        view.onChange = nil
        NotificationCenter.default.removeObserver(view)
    }

    final class Probe: NSView {
        var onChange: ((Bool) -> Void)?
        private var scheduled = false
        private var previous: Bool?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let center = NotificationCenter.default
            center.removeObserver(self)
            if let window {
                for event in [NSWindow.didChangeOcclusionStateNotification, NSWindow.didMiniaturizeNotification,
                              NSWindow.didDeminiaturizeNotification] {
                    center.addObserver(self, selector: #selector(changed), name: event, object: window)
                }
                // 前景窗口可能只挡住某一格，此时整扇墙窗口的 occlusionState 仍是 visible。
                for event in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification,
                              NSWindow.didMoveNotification, NSWindow.didResizeNotification] {
                    center.addObserver(self, selector: #selector(changed), name: event, object: nil)
                }
                if let clip = enclosingScrollView?.contentView {
                    clip.postsBoundsChangedNotifications = true
                    center.addObserver(self, selector: #selector(changed), name: NSView.boundsDidChangeNotification, object: clip)
                }
            }
            refresh()
        }

        override func layout() { super.layout(); refresh() }
        override func viewDidHide() { super.viewDidHide(); refresh() }
        override func viewDidUnhide() { super.viewDidUnhide(); refresh() }

        @objc private func changed(_ notification: Notification) { refresh() }

        func refresh() {
            guard !scheduled else { return }
            scheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.scheduled = false
                let visible = self.hasVisibleArea
                guard visible != self.previous else { return }
                self.previous = visible
                self.onChange?(visible)
            }
        }

        private var hasVisibleArea: Bool {
            guard let window else { return false }
            let front = NSApp.keyWindow
            let cover: CGRect?
            if let front, front !== window, front.isVisible, !front.isMiniaturized,
               front.level >= window.level, front.isOpaque {
                cover = front.frame
            } else {
                cover = nil
            }
            return WallPreviewVisibility.canRender(
                windowVisible: window.isVisible && !window.isMiniaturized && window.occlusionState.contains(.visible),
                hidden: isHiddenOrHasHiddenAncestor,
                visibleArea: window.convertToScreen(convert(visibleRect, to: nil)),
                cover: cover
            )
        }
    }
}
