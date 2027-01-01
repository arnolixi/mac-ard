import Foundation

/// 只有当前采集周期实际发出的完整关键帧可以解除输入门控。
public struct InputTarget {
    public private(set) var ready = false
    public private(set) var conflict = false
    private var lastDisplayID: UInt32?
    private var waiting: [UInt64] = []

    public init() {}

    public mutating func observeKeyFrame(timestampUs: UInt64, displayID: UInt32, requested: UInt32?, needsReceipt: Bool) {
        if lastDisplayID != displayID {
            ready = false
            waiting.removeAll()
            lastDisplayID = displayID
        }
        conflict = requested != nil && requested != displayID
        if conflict {
            ready = false
            waiting.removeAll()
        } else if !needsReceipt {
            ready = true
        } else if !ready {
            waiting.append(timestampUs)
            if waiting.count > 16 { waiting.removeFirst() }
        }
    }

    public mutating func confirm(_ timestampUs: UInt64) -> Bool {
        guard !conflict, waiting.contains(timestampUs) else { return false }
        waiting.removeAll()
        ready = true
        return true
    }
}

/// 被控端只有一个系统输入源。交接只允许由新的明确操作发起，其他窗口的悬停不能打断拖拽。
public struct RemoteInputOwner {
    private var id: UUID?
    private var state = ForwardedInputState()

    public init() {}

    public mutating func release(_ client: UUID? = nil, reset: () -> Void) {
        guard let id, client == nil || client == id else { return }
        self.id = nil
        state = ForwardedInputState()
        reset()
    }

    public mutating func accept(_ packet: InputPacket, from client: UUID, reset: () -> Void) -> Bool {
        if client != id {
            switch packet.kind {
            case .keyUp, .leftMouseUp, .rightMouseUp, .otherMouseUp, .leftMouseDrag, .rightMouseDrag: return false
            case .flagsChanged where packet.modifiers == 0: return false
            case .mouseMove where id != nil:
                guard !state.hasHeldInput else { return false }
            default: break
            }
            release(reset: reset)
            id = client
        }
        return state.accept(packet)
    }
}
