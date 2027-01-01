import AppKit
import ARDCore
import SwiftUI

public final class AppLifecycleCoordinator: NSObject, NSApplicationDelegate {
    public static let shared = AppLifecycleCoordinator()

    private var consoleVisible = false
    private var activeRemoteWindowCount = 0

    public func applicationDidFinishLaunching(_ notification: Notification) {
        _ = DisplayHiDPIManager.shared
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
        DisplayHiDPIManager.shared.restoreInitialModesIfNeeded()
        AgentHostServer.shared.stopSynchronously()
        FleetStore.shared.stopDiscovery()
        FleetStore.shared.disconnectAllPeers()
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
