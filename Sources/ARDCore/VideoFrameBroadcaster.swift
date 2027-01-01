import Foundation

/// 每个新监听者从独立可解码的帧开始。收过增量帧后，旧 IDR 无法代表当前参考链。
public final class VideoFrameBroadcaster {
    public var onNeedsKeyFrame: (() -> Void)?

    private final class Listener {
        let handler: (VideoPacket) -> Void
        var waitingForKeyFrame = true
        // 注册与网络接收可并发。注册回放或初始化完成前暂存新包，回调始终在锁外执行。
        var delivering = true
        var pending: [VideoPacket] = []

        init(_ handler: @escaping (VideoPacket) -> Void) { self.handler = handler }
    }

    private let lock = NSLock()
    private var listeners: [UUID: Listener] = [:]
    private var cachedKeyFrame: VideoPacket?

    public init() {}

    @discardableResult
    public func addListener(
        replayCachedKeyFrame: Bool = true,
        skipWallPreviewCache: Bool = false,
        onSkippedOrMissingCache: (() -> Void)? = nil,
        _ handler: @escaping (VideoPacket) -> Void
    ) -> UUID {
        let id = UUID()
        let listener = Listener(handler)
        let needsInitialFrame = lock.withLock {
            listeners[id] = listener
            if replayCachedKeyFrame, let packet = cachedKeyFrame,
               !(skipWallPreviewCache && packet.looksLikeWallPreview) {
                listener.pending.append(packet)
                listener.waitingForKeyFrame = false
            }
            return listener.waitingForKeyFrame
        }
        if needsInitialFrame {
            if let onSkippedOrMissingCache {
                onSkippedOrMissingCache()
            } else if replayCachedKeyFrame {
                onNeedsKeyFrame?()
            }
        }
        drain(listener)
        return id
    }

    public func removeListener(_ id: UUID) {
        lock.withLock { listeners.removeValue(forKey: id)?.pending.removeAll() }
    }

    public var hasListeners: Bool { lock.withLock { !listeners.isEmpty } }

    public func clearCache() {
        lock.withLock {
            cachedKeyFrame = nil
            for listener in listeners.values {
                listener.waitingForKeyFrame = true
                listener.pending.removeAll()
            }
        }
    }

    public func broadcast(_ packet: VideoPacket) {
        let key = packet.hasKeyFrameData
        var requestKeyFrame = false
        let targets = lock.withLock { () -> [Listener] in
            cachedKeyFrame = key ? packet : nil
            var targets: [Listener] = []
            for listener in listeners.values {
                if listener.waitingForKeyFrame && !key { continue }
                if key {
                    listener.pending.removeAll(keepingCapacity: true)
                } else if listener.pending.count >= 8 {
                    // 极慢的初始化或回调不能无限积压帧。只重置落后的监听者。
                    listener.pending.removeAll()
                    listener.waitingForKeyFrame = true
                    requestKeyFrame = true
                    continue
                }
                listener.waitingForKeyFrame = false
                listener.pending.append(packet)
                if !listener.delivering {
                    listener.delivering = true
                    targets.append(listener)
                }
            }
            return targets
        }
        for listener in targets { drain(listener) }
        if requestKeyFrame { onNeedsKeyFrame?() }
    }

    private func drain(_ listener: Listener) {
        while let packet = lock.withLock({ () -> VideoPacket? in
            if listener.pending.isEmpty {
                listener.delivering = false
                return nil
            }
            return listener.pending.removeFirst()
        }) {
            listener.handler(packet)
        }
    }
}
