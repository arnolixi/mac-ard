import AppKit
import Darwin
import Foundation

/// 紧急暂停独立于某次连接。先写暂停标记，再通知网络队列，只有本机菜单可解除。
final class EmergencyPauseStore {
    static let shared = EmergencyPauseStore(url: DisplayRecoveryJournal.directory.appending(path: "local-pause"), defaults: .standard)
    private let url: URL
    private let defaults: UserDefaults
    private let key = "macard.emergencyPause"

    init(url: URL, defaults: UserDefaults) {
        self.url = url
        self.defaults = defaults
    }

    var isPaused: Bool { defaults.bool(forKey: key) || FileManager.default.fileExists(atPath: url.path) }

    func pause() {
        defaults.set(true, forKey: key)
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data([1]).write(to: url, options: .atomic)
        } catch {
            // 数据目录不可写时仍保留偏好中的暂停状态。
            defaults.synchronize()
        }
    }

    func resume() -> Bool {
        do {
            try FileManager.default.removeItem(at: url)
        } catch CocoaError.fileNoSuchFile {
        } catch {
            return false
        }
        defaults.removeObject(forKey: key)
        return !isPaused
    }
}

/// 退出、更新和授权重启共用同一清理流程。只在主线程使用，不从异步信号处理器调用 AppKit。
final class AppShutdown {
    static let shared = AppShutdown(prepare: {
        let curtain = CurtainOverlayController.shared
        curtain.beginShutdown()
        let topologyReady = AgentHostServer.shared.stopSynchronously()
        curtain.restoreCrashedBrightnessIfNeeded()
        FleetStore.shared.stopDiscovery()
        FleetStore.shared.disconnectAllPeers()
        return VirtualDisplayAndPowerManager.shared.safeToExit(topologyRestored: topologyReady)
    }, resume: {
        CurtainOverlayController.shared.cancelShutdown()
        AgentHostServer.shared.syncWithSettings()
        FleetStore.shared.startDiscovery()
    })

    private let prepare: () -> Bool
    private let resume: () -> Void
    private var prepared: Bool?
    private var signalSources: [DispatchSourceSignal]?

    init(prepare: @escaping () -> Bool, resume: @escaping () -> Void) {
        self.prepare = prepare
        self.resume = resume
    }

    @discardableResult
    func prepareForExit() -> Bool {
        precondition(Thread.isMainThread)
        if let prepared { return prepared }
        prepared = false
        let ready = prepare()
        prepared = ready
        return ready
    }

    func cancelExit() {
        precondition(Thread.isMainThread)
        guard prepared != nil else { return }
        prepared = nil
        resume()
    }

    func installTerminationSignals(
        observe: (Int32, @escaping () -> Void) -> DispatchSourceSignal? = AppShutdown.observeSignal,
        terminate: @escaping () -> Void = { NSApp.terminate(nil) }
    ) {
        guard signalSources == nil else { return }
        signalSources = [SIGTERM, SIGINT].compactMap { number in
            observe(number) { [weak self] in
                guard let self else { return }
                self.prepareForExit()
                terminate()
            }
        }
    }

    private static func observeSignal(_ number: Int32, handler: @escaping () -> Void) -> DispatchSourceSignal {
        // 空处理器避免直接退出，也避免子进程 exec 后继承忽略 TERM/INT 的行为。
        Darwin.signal(number, { _ in })
        let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
        source.setEventHandler(handler: handler)
        source.activate()
        return source
    }
}
