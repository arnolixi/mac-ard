import Foundation

/// 物理屏恢复属于刚结束的会话。恢复结果不应覆盖正在建立的视频订阅或真实的启动失败。
enum SessionDisplayRecovery: Equatable {
    case idle
    case restoring(UUID)
    case pending(UUID)

    mutating func begin() -> UUID? {
        if case .restoring = self { return nil }
        let id = UUID()
        self = .restoring(id)
        return id
    }

    mutating func finish(_ id: UUID, restored: Bool) -> Bool {
        guard self == .restoring(id) else { return false }
        self = restored ? .idle : .pending(id)
        return true
    }

    mutating func confirm(_ id: UUID) -> Bool {
        guard self == .pending(id) else { return false }
        self = .idle
        return true
    }

    /// 普通预览或物理屏必须等恢复得到确认。新的隐私会话可重新挂载，但仍要通过完整的隔离检查。
    func shouldWait(interactive: Bool, privacyRequested: Bool) -> Bool {
        switch self {
        case .idle: return false
        case .restoring: return true
        case .pending: return !interactive || !privacyRequested
        }
    }
}
