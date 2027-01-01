import CoreGraphics
import Foundation

/// 显示器编号可能在热插拔后改变。跨编号只认唯一的硬件序列号或内置屏。
struct SavedDisplay: Codable, Equatable {
    struct Hardware: Codable, Equatable {
        let vendor, model, serial: UInt32
        let builtIn: Bool
    }

    let id: UInt32
    let hardware: Hardware?

    static func current(_ id: UInt32) -> Self {
        Self(id: id, hardware: Hardware(vendor: CGDisplayVendorNumber(id), model: CGDisplayModelNumber(id),
                                        serial: CGDisplaySerialNumber(id), builtIn: CGDisplayIsBuiltin(id) != 0))
    }

    func match(in online: [SavedDisplay]) -> UInt32? {
        guard let hardware else { return online.first { $0.id == id }?.id } // 兼容旧版仅记录 ID 的快照
        let matches = online.filter { $0.hardware == hardware }
        if matches.contains(where: { $0.id == id }) { return id }
        guard matches.count == 1, hardware.serial != 0 || hardware.builtIn else { return nil }
        return matches.first?.id
    }

    /// 只有原编号没有被其他设备占用时，才允许向离线设备发送重新上线请求。
    func idForEnabling(in online: [SavedDisplay]) -> UInt32? {
        if let matched = match(in: online) { return matched }
        return online.contains(where: { $0.id == id }) ? nil : id
    }
}

/// 变更前原子写入，核实恢复后才删除相应记录。读不到已有记录时禁止覆盖和继续改屏。
final class DisplayRecoveryJournal {
    struct Layout: Codable, Equatable {
        let display: SavedDisplay
        let origin: CGPoint?
        let mirrorSource: SavedDisplay?
    }

    struct Value<T: Codable & Equatable>: Codable, Equatable {
        let display: SavedDisplay
        let original: T
    }

    struct State: Codable, Equatable {
        var layout: [Layout] = []
        var modes: [Value<Int32>] = []
        var brightness: [Value<Float>] = []

        var valid: Bool {
            guard brightness.allSatisfy({ $0.display.id != 0 && (0...1).contains($0.original) }),
                  modes.allSatisfy({ $0.display.id != 0 }) else { return false }
            return layout.allSatisfy { entry in
                guard entry.display.id != 0 else { return false }
                if let source = entry.mirrorSource, source.id == 0 || source.id == entry.display.id { return false }
                guard let origin = entry.origin else { return entry.display.hardware == nil }
                return Int32(exactly: origin.x) != nil && Int32(exactly: origin.y) != nil
            }
        }
    }

    static let directory = URL.applicationSupportDirectory.appending(path: "MacARD", directoryHint: .isDirectory)
    static let shared = DisplayRecoveryJournal(url: directory.appending(path: "display-recovery-v1.json"), legacy: .standard)
    private let url: URL
    private let lock = NSLock()
    private var contents = State()
    private var readable = true

    var state: State { lock.withLock { contents } }
    var restored: Bool { lock.withLock { readable && contents == State() } }

    /// 原本无头且没有待还原的屏幕时可正常退出。缺屏时保留完整排列，下次接回继续恢复。
    func safeToExit(topologyRestored: Bool, online: [SavedDisplay], hasDrawablePhysicalDisplay: Bool,
                    layoutMatches: (DisplayLayoutPlan.Position) -> Bool) -> Bool {
        guard let snapshot = lock.withLock({ readable ? contents : nil }) else { return false }
        if snapshot == State() { return topologyRestored }
        guard hasDrawablePhysicalDisplay, !online.isEmpty else { return false }
        func absent(_ screen: SavedDisplay) -> Bool {
            if screen.match(in: online) != nil { return false }
            // 有同型号但无法唯一识别的屏幕时不能断定目标已经拔掉。
            return screen.hardware == nil || !online.contains { $0.hardware == screen.hardware }
        }
        guard snapshot.brightness.allSatisfy({ absent($0.display) }),
              snapshot.modes.allSatisfy({ absent($0.display) }) else { return false }
        if snapshot.layout.isEmpty { return topologyRestored }
        let missing = snapshot.layout.filter { $0.display.match(in: online) == nil }
        guard !missing.isEmpty, missing.allSatisfy({ absent($0.display) }),
              let plan = DisplayLayoutPlan(snapshot.layout, online: online, allowMissing: true) else { return false }
        return plan.positions.allSatisfy(layoutMatches)
    }

    init(url: URL, legacy: UserDefaults? = nil) {
        self.url = url
        do {
            let saved = try JSONDecoder().decode(State.self, from: Data(contentsOf: url))
            guard saved.valid else { readable = false; return }
            contents = saved
        } catch CocoaError.fileReadNoSuchFile {
            // 首次使用。
        } catch {
            readable = false
            return
        }

        guard let legacy else { return }
        let idsKey = "macard.disabledPhysicalDisplayIDs"
        let brightnessKey = "macard.savedPhysicalDisplayBrightness"
        let ids = legacy.array(forKey: idsKey) as? [Int] ?? []
        let levels = legacy.dictionary(forKey: brightnessKey) as? [String: NSNumber] ?? [:]
        guard !ids.isEmpty || !levels.isEmpty else { return }
        if update({ next in
            for raw in ids {
                guard let id = UInt32(exactly: raw), id != 0, !next.layout.contains(where: { $0.display.id == id }) else { continue }
                next.layout.append(Layout(display: SavedDisplay(id: id, hardware: nil), origin: nil, mirrorSource: nil))
            }
            for (key, level) in levels {
                guard let id = UInt32(key), id != 0, (0...1).contains(level.floatValue),
                      !next.brightness.contains(where: { $0.display.id == id }) else { continue }
                next.brightness.append(Value(display: SavedDisplay(id: id, hardware: nil), original: level.floatValue))
            }
        }) {
            legacy.removeObject(forKey: idsKey)
            legacy.removeObject(forKey: brightnessKey)
        } else {
            readable = false
        }
    }

    @discardableResult
    func update(_ change: (inout State) -> Void) -> Bool {
        lock.withLock {
            guard readable else { return false }
            var next = contents
            change(&next)
            guard next.valid else { return false }
            guard next != contents else { return true }
            do {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try JSONEncoder().encode(next).write(to: url, options: .atomic)
                contents = next
                return true
            } catch {
                return false
            }
        }
    }

    func rememberLayout(_ entries: [Layout]) -> Bool {
        update { next in
            for entry in entries where !next.layout.contains(where: { $0.display.match(in: [entry.display]) != nil }) {
                next.layout.append(entry)
            }
        }
    }

    func rememberMode(_ original: Int32, on display: SavedDisplay) -> Bool {
        update { next in
            if !next.modes.contains(where: { $0.display.match(in: [display]) != nil }) {
                next.modes.append(Value(display: display, original: original))
            }
        }
    }
}

/// 仅在能够读回并可靠记录原值时调暗背光。不支持背光控制的显示器使用遮罩窗口。
struct DisplayBrightnessRecovery {
    let journal: DisplayRecoveryJournal
    let read: (UInt32) -> Float?
    let write: (UInt32, Float) -> Bool

    func dim(_ display: SavedDisplay) {
        guard let level = read(display.id), level.isFinite, level > 0, level <= 1 else { return }
        guard journal.update({ next in
            if !next.brightness.contains(where: { $0.display.match(in: [display]) != nil }) {
                next.brightness.append(.init(display: display, original: level))
            }
        }) else { return }
        _ = write(display.id, 0)
    }

    func restore(online: [SavedDisplay]) {
        for entry in journal.state.brightness {
            guard let id = entry.display.match(in: online), (0...1).contains(entry.original) else { continue }
            func matches() -> Bool {
                guard let value = read(id), value.isFinite else { return false }
                return (value > 0 || entry.original == 0) && abs(value - entry.original) <= 0.005
            }
            if matches() || (write(id, entry.original) && matches()) {
                journal.update { $0.brightness.removeAll { $0 == entry } }
            }
        }
    }
}

/// 所有原屏都就绪后统一恢复排列。只剩最后一块屏时仍保留原主屏和镜像关系。
struct DisplayLayoutPlan {
    struct Position: Equatable {
        let id: UInt32
        let origin: CGPoint?
        let mirror: UInt32?
    }
    let positions: [Position]

    init?(_ saved: [DisplayRecoveryJournal.Layout], online: [SavedDisplay], allowMissing: Bool = false) {
        let available = saved.filter { $0.display.match(in: online) != nil }
        if !allowMissing && available.count != saved.count { return nil }
        // 旧主屏拔掉时，将仍在场的原点最近的独立屏平移到 (0, 0)，保留其他屏幕间的相对位置。
        let anchor = available.count == saved.count ? .zero :
            available.filter { $0.mirrorSource == nil }.compactMap(\.origin).min {
                hypot($0.x, $0.y) < hypot($1.x, $1.y)
            } ?? .zero
        var positions: [Position] = []
        for entry in available {
            guard let id = entry.display.match(in: online),
                  !positions.contains(where: { $0.id == id }) else { return nil }
            var mirror: UInt32?
            if let source = entry.mirrorSource {
                guard let matched = source.match(in: online), matched != id else { return nil }
                mirror = matched
            }
            let origin = entry.origin.map { CGPoint(x: $0.x - anchor.x, y: $0.y - anchor.y) }
            if let point = origin {
                guard Int32(exactly: point.x) != nil, Int32(exactly: point.y) != nil else { return nil }
            }
            positions.append(Position(id: id, origin: origin, mirror: mirror))
        }
        self.positions = positions
    }
}
