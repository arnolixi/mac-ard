import AppKit
import ARDCore
import Foundation

/// 极低开销的双向剪贴板同步引擎（按需启动、基于 NSPasteboard.changeCount 整数对比 + SHA256 防回环风暴）
public final class ClipboardSyncEngine {
    public static let shared = ClipboardSyncEngine()

    private let lock = NSLock()
    private var subscribers: [UUID: (ClipboardSyncMessage) -> Void] = [:]
    private var timer: DispatchSourceTimer?
    private var lastObservedChangeCount: Int = NSPasteboard.general.changeCount
    private var lastAppliedContentHash: String = ""

    private init() {}

    /// 注册双向剪贴板接收通道（当存在至少 1 个订阅者时才激活轻量 changeCount 监测）
    @discardableResult
    public func subscribe(_ handler: @escaping (ClipboardSyncMessage) -> Void) -> UUID {
        let id = UUID()
        lock.lock()
        let wasEmpty = subscribers.isEmpty
        subscribers[id] = handler
        lock.unlock()

        if wasEmpty {
            startMonitoring()
        }
        return id
    }

    public func unsubscribe(_ id: UUID) {
        lock.lock()
        subscribers.removeValue(forKey: id)
        let nowEmpty = subscribers.isEmpty
        lock.unlock()

        if nowEmpty {
            stopMonitoring()
        }
    }

    /// 快捷键（如 Cmd+C）触发后的毫秒级主动检测
    public func triggerImmediateCheck() {
        DispatchQueue.main.async { [weak self] in
            self?.checkLocalPasteboardIfNeeded()
        }
    }

    /// 手动发送时只向指定会话返回本次内容，不广播给其他订阅者。
    public func currentMessage() -> ClipboardSyncMessage? {
        guard AppSettings.shared.clipboardSyncEnabled else { return nil }
        return extractClipboardMessage(from: .general)
    }

    /// 将远端发来的剪贴板消息安全写入本地 NSPasteboard（自动登记哈希阻止反弹死循环）
    public func applyRemoteClipboard(_ msg: ClipboardSyncMessage) {
        guard AppSettings.shared.clipboardSyncEnabled else { return }

        DispatchQueue.main.async { [weak self] in
            guard let self else { return }

            self.lock.lock()
            let sameHash = (msg.contentHash == self.lastAppliedContentHash)
            self.lock.unlock()
            if sameHash { return }

            let pb = NSPasteboard.general
            switch msg.kind {
            case .plainText:
                guard let text = msg.textValue else { return }
                pb.clearContents()
                pb.setString(text, forType: .string)

            case .pngImage:
                guard let png = msg.imagePNGData, NSImage(data: png) != nil else { return }
                pb.clearContents()
                pb.setData(png, forType: .png)
            }

            let newCount = pb.changeCount
            self.lock.lock()
            self.lastObservedChangeCount = newCount
            self.lastAppliedContentHash = msg.contentHash
            self.lock.unlock()
        }
    }

    // MARK: - Private Monitoring

    private func startMonitoring() {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.timer == nil else { return }
            self.lastObservedChangeCount = NSPasteboard.general.changeCount

            let t = DispatchSource.makeTimerSource(queue: .main)
            t.schedule(deadline: .now() + 0.5, repeating: 0.5, leeway: .milliseconds(120))
            t.setEventHandler { [weak self] in
                self?.checkLocalPasteboardIfNeeded()
            }
            t.resume()
            self.timer = t
        }
    }

    private func stopMonitoring() {
        DispatchQueue.main.async { [weak self] in
            self?.timer?.cancel()
            self?.timer = nil
        }
    }

    private func checkLocalPasteboardIfNeeded() {
        guard AppSettings.shared.clipboardSyncEnabled else { return }
        let pb = NSPasteboard.general
        let currentCount = pb.changeCount

        lock.lock()
        let unchanged = (currentCount == lastObservedChangeCount)
        if !unchanged {
            lastObservedChangeCount = currentCount
        }
        let callbacks = Array(subscribers.values)
        lock.unlock()

        guard !unchanged, !callbacks.isEmpty else { return }
        guard let message = extractClipboardMessage(from: pb) else { return }

        lock.lock()
        if message.contentHash == lastAppliedContentHash {
            lock.unlock()
            return
        }
        lastAppliedContentHash = message.contentHash
        lock.unlock()

        for cb in callbacks {
            cb(message)
        }
    }

    private func extractClipboardMessage(from pb: NSPasteboard) -> ClipboardSyncMessage? {
        // 1. 优先检查纯文本（最常见且带宽占用极小）
        if let text = pb.string(forType: .string), !text.isEmpty {
            let utf8 = Data(text.utf8)
            guard utf8.count <= ARDConstants.maxAutoClipboardBytes else { return nil }
            let hash = AuthCrypto.shortHash(utf8)
            return ClipboardSyncMessage(kind: .plainText, contentHash: hash, textValue: text)
        }

        // 2. 支持轻量截图/图片双向复制粘贴（压缩为 PNG 且限制 <= 1.5MB 保护 5M 带宽）
        if let png = pb.data(forType: .png), png.count <= ARDConstants.maxAutoClipboardBytes {
            let hash = AuthCrypto.shortHash(png)
            return ClipboardSyncMessage(kind: .pngImage, contentHash: hash, imagePNGData: png)
        }

        if let tiff = pb.data(forType: .tiff),
           let rep = NSBitmapImageRep(data: tiff),
           let png = rep.representation(using: .png, properties: [:]),
           png.count <= ARDConstants.maxAutoClipboardBytes {
            let hash = AuthCrypto.shortHash(png)
            return ClipboardSyncMessage(kind: .pngImage, contentHash: hash, imagePNGData: png)
        }

        return nil
    }
}
