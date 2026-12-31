import AppKit
import ARDCore
import SwiftUI

/// 右上角菜单栏极简被控与更新入口
public struct AgentMenuBarView: View {
    @ObservedObject private var settings = AppSettings.shared
    @ObservedObject private var agentServer = AgentHostServer.shared
    @ObservedObject private var permissions = PermissionsManager.shared
    @ObservedObject private var updater = AppUpdater.shared
    @Environment(\.openWindow) private var openWindow

    public init() {}

    public var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button("打开 MacARD 主控台") {
                AppLifecycleCoordinator.shared.activateRegularDockMode()
                openWindow(id: "main-console")
                NSApp.activate(ignoringOtherApps: true)
            }
            .keyboardShortcut("o", modifiers: [.command])

            Divider()

            Text(agentServer.isListening
                 ? "被控就绪 · :\(agentServer.activePort)"
                 : "被控服务已暂停")

            Text("配对码: \(settings.accessPasscode)")

            Button("复制配对码") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(settings.accessPasscode, forType: .string)
            }

            Toggle("允许被控连接", isOn: Binding(
                get: { settings.agentEnabled },
                set: { enabled in
                    settings.agentEnabled = enabled
                    agentServer.syncWithSettings()
                }
            ))

            if !agentServer.connectedClientNames.isEmpty {
                Divider()
                Text("连接中: \(agentServer.connectedClientNames.joined(separator: ", "))")
                Button("断开全部远程连接") {
                    agentServer.disconnectAllClients()
                }
            }

            if CurtainOverlayController.shared.isActive {
                Button("解除窗帘遮罩") {
                    CurtainOverlayController.shared.setActive(false)
                }
            }

            if !permissions.hasScreenRecording || !permissions.hasAccessibility {
                Divider()
                if !permissions.hasScreenRecording {
                    Button("开启屏幕录制权限…") { permissions.promptScreenRecording() }
                }
                if !permissions.hasAccessibility {
                    Button("开启辅助功能权限…") { permissions.promptAccessibility() }
                }
            }

            Divider()

            Button(updater.hasUpdateAvailable
                   ? "↑ 更新至新版本 v\(updater.latestAvailableRelease?.cleanVersionString ?? "")…"
                   : "检查更新 (v\(ARDVersion.current))…") {
                AppLifecycleCoordinator.shared.activateRegularDockMode()
                openWindow(id: "main-console")
                NSApp.activate(ignoringOtherApps: true)
                updater.isShowingUpdateSheet = true
                updater.checkForUpdates(silent: false)
            }

            Button("退出 MacARD") {
                AgentHostServer.shared.stop()
                FleetStore.shared.disconnectAllPeers()
                NSApplication.shared.terminate(nil)
            }
            .keyboardShortcut("q", modifiers: [.command])
        }
    }
}

public struct MenuBarStatusLabel: View {
    @ObservedObject private var agentServer = AgentHostServer.shared

    public init() {}

    public var body: some View {
        HStack(spacing: 3) {
            Image(systemName: agentServer.connectedClientNames.isEmpty
                  ? "desktopcomputer"
                  : "desktopcomputer.and.arrow.down")
            if !agentServer.connectedClientNames.isEmpty {
                Text("\(agentServer.connectedClientNames.count)")
                    .font(.caption2.monospacedDigit())
            }
        }
    }
}
