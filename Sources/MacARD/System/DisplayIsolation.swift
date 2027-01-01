import Foundation

enum DisplayIsolationState: Equatable, Sendable {
    case inactive
    case checking
    case isolated
    case failed

    var blocksRemoteAccess: Bool { self == .checking || self == .failed }
}

/// 必须能确认只有本次会话的虚拟屏在线且没有镜像。背光与遮罩只作临时保护。
enum DisplayIsolationReading: Equatable {
    case exclusive
    case additional(Set<UInt32>)
    case mirrored
    case unknown

    init(virtualID: UInt32, online: Set<UInt32>?, drawable: Bool, mirrored: Bool) {
        guard virtualID != 0, let online, online.contains(virtualID), !online.contains(0), drawable else {
            self = .unknown
            return
        }
        if mirrored {
            self = .mirrored
        } else {
            let others = online.subtracting([virtualID])
            self = others.isEmpty ? .exclusive : .additional(others)
        }
    }
}

/// 一次拓扑变化只排一个检查任务，检查中的新通知会使旧读数失效。
/// 所有状态由管理器的独立锁保护，系统调用和外部回调都在锁外执行。
struct DisplayIsolationCheck {
    struct Ticket: Equatable, Sendable {
        let displayID: UInt32
        fileprivate let generation: UInt64
    }

    enum Action: Equatable {
        case ignored
        case checkAgain
        case detach(Set<UInt32>)
        case completed
    }

    private(set) var state: DisplayIsolationState = .inactive
    private(set) var ticket: Ticket?
    private(set) var revision: UInt64 = 0
    private var generation: UInt64 = 0
    private var attempts = 0
    private var attemptedDetach = false
    private var configurationInProgress = false
    private var previous: DisplayIsolationReading?

    mutating func begin(_ id: UInt32) -> Ticket? {
        guard state == .inactive, id != 0 else { return nil }
        return start(id)
    }

    mutating func changed(configurationBegan: Bool? = nil) -> Ticket? {
        guard let ticket else { return nil }
        if let configurationBegan { configurationInProgress = configurationBegan }
        if state == .checking {
            revision &+= 1
            previous = nil
            return nil
        }
        guard state == .isolated else { return nil }
        return start(ticket.displayID)
    }

    private mutating func start(_ id: UInt32) -> Ticket {
        generation &+= 1
        let next = Ticket(displayID: id, generation: generation)
        ticket = next
        state = .checking
        revision = 0
        attempts = 0
        attemptedDetach = false
        previous = nil
        return next
    }

    mutating func end() {
        ticket = nil
        state = .inactive
        configurationInProgress = false
        previous = nil
    }

    /// 本机解锁后立即作废已排队的离线操作，等待服务端停止远程访问并恢复物理屏。
    mutating func interrupt() {
        guard state != .inactive else { return }
        ticket = nil
        state = .checking
        previous = nil
    }

    mutating func observe(_ reading: DisplayIsolationReading, for key: Ticket, revision observed: UInt64) -> Action {
        guard state == .checking, key == ticket else { return .ignored }
        attempts += 1
        guard attempts <= 12 else { return fail(key) }
        guard !configurationInProgress, observed == revision else { return .checkAgain }
        let stable = previous == reading
        previous = reading
        guard stable else { return .checkAgain }
        switch reading {
        case .exclusive:
            state = .isolated
            return .completed
        case .additional(let physical):
            guard !attemptedDetach else { return fail(key) }
            attemptedDetach = true
            previous = nil
            return .detach(physical)
        case .mirrored:
            return fail(key)
        case .unknown:
            return attempts < 6 ? .checkAgain : fail(key)
        }
    }

    mutating func fail(_ key: Ticket) -> Action {
        guard state == .checking, key == ticket else { return .ignored }
        state = .failed
        return .completed
    }
}

struct PrivacyCurtainTarget: Equatable {
    let id: UInt32?
    let frame: CGRect

    func needsCover(virtualID: UInt32?, stealth: Bool, isolation: DisplayIsolationState) -> Bool {
        // 挂载、检查和卸载期间物理屏可能与虚拟屏共用一个 NSScreen。
        guard stealth, let virtualID, id == virtualID else { return true }
        return isolation != .isolated
    }
}
