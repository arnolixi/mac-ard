import AppKit
import ARDCore
import SwiftUI

public final class AppLifecycleCoordinator: NSObject, NSApplicationDelegate {
    public static let shared = AppLifecycleCoordinator()

    private var consoleVisible = false
    private var activeRemoteWindowCount = 0
    private var recoveryObserver: NSObjectProtocol?
    private var wakeObservers: [NSObjectProtocol] = []

    public func applicationDidFinishLaunching(_ notification: Notification) {
        AppShutdown.shared.installTerminationSignals()
        _ = DisplayHiDPIManager.shared
        VirtualDisplayAndPowerManager.shared.restoreDisconnectedPhysicalDisplaysIfNeeded()
        VirtualDisplayAndPowerManager.shared.observeDisplayChanges()
        DisplayHiDPIManager.shared.restoreInitialModesIfNeeded()
        CurtainOverlayController.shared.restoreCrashedBrightnessIfNeeded()
        let refreshDisplays: @Sendable (Notification) -> Void = { _ in
            // 热插拔和唤醒时先关远控门，再检查屏幕；原本无头的机器可能完全没有恢复记录。
            VirtualDisplayAndPowerManager.shared.displayConfigurationChanged()
            CurtainOverlayController.shared.refreshPrivacyProtection()
            guard !DisplayRecoveryJournal.shared.restored else { return }
            VirtualDisplayAndPowerManager.shared.retryRecoveryAfterDisplayChange()
            CurtainOverlayController.shared.restoreCrashedBrightnessIfNeeded()
        }
        recoveryObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main, using: refreshDisplays
        )
        wakeObservers = [NSWorkspace.screensDidWakeNotification, NSWorkspace.didWakeNotification].map { name in
            NSWorkspace.shared.notificationCenter.addObserver(forName: name, object: nil, queue: .main, using: refreshDisplays)
        }
        PermissionsManager.shared.migrateStaleTCCIfNeeded()
        PermissionsManager.shared.refresh()
        AgentHostServer.shared.syncWithSettings()
        activateRegularDockMode()

        // 启动 4 秒后后台静默检查一次 GitHub Release 更新，零打扰
        DispatchQueue.main.asyncAfter(deadline: .now() + 4.0) {
            AppUpdater.shared.checkForUpdates(silent: true)
        }
    }

    public func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        return false
    }

    public func applicationWillTerminate(_ notification: Notification) {
        if let recoveryObserver { NotificationCenter.default.removeObserver(recoveryObserver) }
        for observer in wakeObservers { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
        VirtualDisplayAndPowerManager.shared.stopObservingDisplayChanges()
        AppShutdown.shared.prepareForExit()
    }

    public func activateRegularDockMode() {
        if NSApp.activationPolicy() != .regular {
            NSApp.setActivationPolicy(.regular)
        }
    }

    public func consoleWindowDidAppear() {
        consoleVisible = true
        activateRegularDockMode()
        FleetStore.shared.startDiscovery()
    }

    public func consoleWindowDidDisappear() {
        consoleVisible = false
        enterBackgroundAgentModeIfIdle()
    }

    public func remoteWindowDidAppear() {
        activeRemoteWindowCount += 1
        activateRegularDockMode()
    }

    public func remoteWindowDidDisappear() {
        activeRemoteWindowCount = max(0, activeRemoteWindowCount - 1)
        enterBackgroundAgentModeIfIdle()
    }

    private func enterBackgroundAgentModeIfIdle() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            guard let self, !self.consoleVisible, self.activeRemoteWindowCount == 0 else { return }
            FleetStore.shared.stopDiscovery()
            FleetStore.shared.disconnectAllPeers()
            NSApp.setActivationPolicy(.accessory)
        }
    }
}

@main
struct MacARDApp: App {
    @NSApplicationDelegateAdaptor(AppLifecycleCoordinator.self) private var appDelegate

    var body: some Scene {
        Window("MacARD", id: "main-console") {
            MainConsoleWorkspaceView()
        }
        .windowToolbarStyle(.unifiedCompact(showsTitle: false))
        .defaultSize(width: 1060, height: 680)
        .commands {
            CommandGroup(replacing: .newItem) {}
            RemoteDesktopMenuCommands()
        }

        WindowGroup("远程桌面", id: "remote-session", for: String.self) { $peerId in
            if let id = peerId, let session = FleetStore.shared.peer(for: id) {
                RemoteSessionWindowView(session: session)
            } else {
                VStack(spacing: 10) {
                    Text("节点未就绪")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.secondary)
                }
                .frame(minWidth: 520, minHeight: 340)
            }
        }
        .windowToolbarStyle(.unifiedCompact(showsTitle: false))
        .defaultSize(width: 1280, height: 800)

        MenuBarExtra {
            AgentMenuBarView()
        } label: {
            MenuBarStatusLabel()
        }
    }
}

// MARK: - Focused Remote Session Menu Bar Commands (全屏下拉菜单栏与窗口通用「远程桌面」菜单)

private struct ActiveRemoteSessionFocusedKey: FocusedValueKey {
    typealias Value = RemotePeerSession
}

extension FocusedValues {
    var activeRemoteSession: RemotePeerSession? {
        get { self[ActiveRemoteSessionFocusedKey.self] }
        set { self[ActiveRemoteSessionFocusedKey.self] = newValue }
    }
}

private struct RemoteDesktopMenuCommands: Commands {
    @FocusedValue(\.activeRemoteSession) private var session: RemotePeerSession?

    var body: some Commands {
        CommandMenu("远程桌面") {
            if let session, session.state.isConnected {
                RemoteMenuLiveTelemetrySection(session: session, liveMetrics: session.liveMetrics)

                Divider()

                Button("调度中心") {
                    session.triggerMissionControl()
                }
                Button("App") {
                    session.triggerAppLauncher()
                }
                Button("桌面（显示桌面）") {
                    session.triggerShowDesktop()
                }
                Button("应用程序窗口") {
                    session.triggerApplicationWindows()
                }

                Divider()

                Button("向左切换远程桌面") {
                    session.triggerSwitchSpace(left: true)
                }
                Button("向右切换远程桌面") {
                    session.triggerSwitchSpace(left: false)
                }
                Button("切换远程应用 (⌘Tab)") {
                    session.triggerSwitchRemoteApp()
                }
                Button("同应用切换窗口 (⌘`)") {
                    session.triggerCycleSameAppWindow()
                }

                Divider()

                Menu("画质档位") {
                    ForEach(StreamQualityTier.remoteSelectableTiers) { tier in
                        Button {
                            session.devicePreferences.qualityTier = tier
                        } label: {
                            if session.videoSettings.tier == tier {
                                Text("✓ \(tier.displayName)")
                            } else {
                                Text(tier.displayName)
                            }
                        }
                    }
                }

                let virtualLocked = session.telemetry?.virtualDisplayActive == true || session.telemetry?.curtainModeActive == true
                Button(virtualLocked ? "恢复并点亮远程物理显示器" : "启用虚拟屏（远程物理屏休眠禁控）") {
                    session.sendAdminAction(virtualLocked ? .wakeDisplay : .sleepDisplay)
                }

                Button("刷新远程画面") {
                    session.refreshVideoStream()
                }
            } else {
                Text("请先聚焦已连接的远程桌面窗口")
            }
        }
    }
}

private struct RemoteMenuLiveTelemetrySection: View {
    @ObservedObject var session: RemotePeerSession
    @ObservedObject var liveMetrics: VideoLiveMetrics

    var body: some View {
        let rtt = liveMetrics.pingRTTMs > 0 ? "\(liveMetrics.pingRTTMs) ms" : "— ms"
        Text("节点: \(session.displayName)")
        if let fmt = liveMetrics.videoFormat {
            let transport = liveMetrics.videoUsesUDP ? "UDP" : "TCP"
            let codec = fmt.codec == .hevc ? "HEVC" : "H.264"
            Text(String(format: "传输: %@ · %@ · %.2f Mbps · %.0f fps · %@",
                        transport, codec, liveMetrics.videoRates.mbps, liveMetrics.videoRates.fps, rtt))
            Text("分辨率: 编码 \(fmt.encodedWidth)×\(fmt.encodedHeight) · 桌面 \(fmt.logicalWidth)×\(fmt.logicalHeight)")
        } else {
            Text("未收到视频 · 控制延迟 \(rtt)")
        }
        if session.telemetry?.virtualDisplayActive == true {
            Text("远程虚拟显示屏已创建")
        }
    }
}
