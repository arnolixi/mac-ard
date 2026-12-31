import AppKit
import ARDCore
import SwiftUI
import UniformTypeIdentifiers

/// 现代化工具极简风批量 UNIX 命令与分发工作台
public struct BatchCommandAndDeployView: View {
    @ObservedObject public var fleet: FleetStore

    public struct HostExecutionRecord: Identifiable {
        public let id: UUID = UUID()
        public let peerId: String
        public let hostName: String
        public var isRunning: Bool
        public var response: ShellCommandResponse?
    }

    private struct CommandTemplate: Identifiable {
        var id: String { title }
        let title: String
        let script: String
    }

    private let templates: [CommandTemplate] = [
        CommandTemplate(title: "系统版本与运行时间", script: "sw_vers && uptime"),
        CommandTemplate(title: "磁盘空间使用率", script: "df -h /"),
        CommandTemplate(title: "CPU/内存 Top 10 进程", script: "ps -Ao user,pid,%cpu,%mem,comm -r | head -n 11"),
        CommandTemplate(title: "局域网 IP 与网卡", script: "ifconfig | grep -E '^[a-z0-9]+:|inet '"),
        CommandTemplate(title: "登录会话记录", script: "who && last -5"),
        CommandTemplate(title: "刷新 DNS 缓存", script: "dscacheutil -flushcache && echo 'OK'")
    ]

    @State private var targetPeerIDs: Set<String> = []
    @State private var commandText: String = "sw_vers && uptime && df -h /"
    @State private var timeoutSeconds: Double = 30
    @State private var isExecutingBatch = false
    @State private var results: [HostExecutionRecord] = []
    @State private var showingBatchFilePicker = false
    @State private var showingBroadcastMessageAlert = false
    @State private var broadcastMessageText = ""
    @State private var batchNotice: String?

    public init(fleet: FleetStore) {
        self.fleet = fleet
    }

    public var body: some View {
        HSplitView {
            targetHostSelectorPane
                .frame(minWidth: 210, idealWidth: 235, maxWidth: 290)

            VStack(spacing: 0) {
                commandComposerPane
                Divider()
                    .opacity(0.45)
                executionResultsPane
            }
        }
        .onAppear {
            syncDefaultTargets()
        }
        .fileImporter(
            isPresented: $showingBatchFilePicker,
            allowedContentTypes: [.item],
            allowsMultipleSelection: true
        ) { res in
            if case let .success(urls) = res {
                distributeFilesToSelectedHosts(urls)
            }
        }
        .alert("群发管理员通知", isPresented: $showingBroadcastMessageAlert) {
            TextField("通知内容", text: $broadcastMessageText)
            Button("发送") {
                runBatchAdminAction(.showMessage, message: broadcastMessageText, label: "已群发消息")
                broadcastMessageText = ""
            }
            Button("取消", role: .cancel) {}
        }
    }

    private var targetHostSelectorPane: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("目标 · \(selectedConnectedPeers.count)")
                    .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(.secondary)
                Spacer()
                Button("全选") {
                    targetPeerIDs = Set(fleet.peers.map(\.id))
                }
                .buttonStyle(.plain)
                .font(.system(size: 11))
                .foregroundStyle(MinimalTheme.accentBlue)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)

            Divider()
                .opacity(0.45)

            List(fleet.peers) { peer in
                HStack(spacing: 8) {
                    Toggle("", isOn: Binding(
                        get: { targetPeerIDs.contains(peer.id) },
                        set: { checked in
                            if checked { targetPeerIDs.insert(peer.id) } else { targetPeerIDs.remove(peer.id) }
                        }
                    ))
                    .labelsHidden()
                    .controlSize(.small)

                    MinimalStatusDot(
                        color: peer.state.isConnected ? MinimalTheme.onlineGreen : Color.gray.opacity(0.4),
                        size: 5.5
                    )

                    Text(peer.displayName)
                        .font(.system(size: 12))
                        .lineLimit(1)

                    Spacer()

                    if !peer.state.isConnected {
                        Button("连") {
                            peer.connect()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    }
                }
            }
            .listStyle(.plain)

            Divider()
                .opacity(0.45)

            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 6) {
                    Button {
                        showingBatchFilePicker = true
                    } label: {
                        Text("分发文件")
                            .frame(maxWidth: .infinity)
                    }
                    .controlSize(.small)
                    .disabled(selectedConnectedPeers.isEmpty)

                    Button {
                        showingBroadcastMessageAlert = true
                    } label: {
                        Text("群发消息")
                            .frame(maxWidth: .infinity)
                    }
                    .controlSize(.small)
                    .disabled(selectedConnectedPeers.isEmpty)
                }

                HStack(spacing: 6) {
                    Button("窗帘锁") {
                        runBatchAdminAction(.enableCurtain, message: nil, label: "已开启窗帘")
                    }
                    .controlSize(.mini)
                    .disabled(selectedConnectedPeers.isEmpty)

                    Button("解窗帘") {
                        runBatchAdminAction(.disableCurtain, message: nil, label: "已解除窗帘")
                    }
                    .controlSize(.mini)
                    .disabled(selectedConnectedPeers.isEmpty)

                    Button("亮屏") {
                        runBatchAdminAction(.wakeDisplay, message: nil, label: "已唤醒屏幕")
                    }
                    .controlSize(.mini)
                    .disabled(selectedConnectedPeers.isEmpty)
                }

                if let notice = batchNotice {
                    Text(notice)
                        .font(.system(size: 10.5))
                        .foregroundStyle(MinimalTheme.onlineGreen)
                }
            }
            .padding(10)
        }
    }

    private var commandComposerPane: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Text("ZSH")
                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(MinimalTheme.cardFill, in: RoundedRectangle(cornerRadius: 4))

                Spacer()

                Menu("预设模板") {
                    ForEach(templates) { tpl in
                        Button(tpl.title) { commandText = tpl.script }
                    }
                }
                .controlSize(.small)
                .frame(width: 100)

                Picker("", selection: $timeoutSeconds) {
                    Text("15s").tag(15.0)
                    Text("30s").tag(30.0)
                    Text("120s").tag(120.0)
                }
                .labelsHidden()
                .controlSize(.small)
                .frame(width: 72)
            }

            TextEditor(text: $commandText)
                .font(.system(size: 12.5, design: .monospaced))
                .frame(height: 82)
                .padding(8)
                .scrollContentBackground(.hidden)
                .background(MinimalTheme.cardFill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .stroke(MinimalTheme.hairline, lineWidth: 0.8)
                )

            HStack {
                Text("\(selectedConnectedPeers.count) 台就绪")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)

                Spacer()

                if !results.isEmpty {
                    Button("复制") { copyAllResultsToClipboard() }
                        .controlSize(.small)
                    Button("清空") { results.removeAll() }
                        .controlSize(.small)
                }

                Button {
                    executeBatchCommand()
                } label: {
                    Text(isExecutingBatch ? "执行中…" : "运行 ⌘↩")
                        .font(.system(size: 12, weight: .medium))
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .keyboardShortcut(.return, modifiers: [.command])
                .disabled(isExecutingBatch || selectedConnectedPeers.isEmpty || commandText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(14)
    }

    private var executionResultsPane: some View {
        Group {
            if results.isEmpty {
                VStack(spacing: 8) {
                    Spacer()
                    Text("终端输出汇总区")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(.secondary)
                    Text("并发在所选节点执行命令后实时回显")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.tertiary)
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        ForEach(results) { rec in
                            minimalResultCard(rec)
                        }
                    }
                    .padding(14)
                }
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private func minimalResultCard(_ rec: HostExecutionRecord) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(rec.hostName)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.92))

                Spacer()

                if rec.isRunning {
                    ProgressView()
                        .controlSize(.mini)
                } else if let res = rec.response {
                    Text("\(res.durationMs)ms · exit \(res.exitCode)")
                        .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(res.exitCode == 0 ? MinimalTheme.onlineGreen : Color.red.opacity(0.9))
                }
            }

            if let res = rec.response {
                if !res.stdout.isEmpty {
                    Text(res.stdout.trimmingCharacters(in: .newlines))
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.84))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                if !res.stderr.isEmpty {
                    Text(res.stderr.trimmingCharacters(in: .newlines))
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(Color(red: 1.0, green: 0.45, blue: 0.45))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .padding(12)
        .background(MinimalTheme.terminalDark, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .stroke(.white.opacity(0.08), lineWidth: 0.8)
        )
    }

    private var selectedConnectedPeers: [RemotePeerSession] {
        fleet.peers.filter { targetPeerIDs.contains($0.id) && $0.state.isConnected }
    }

    private func syncDefaultTargets() {
        if targetPeerIDs.isEmpty {
            targetPeerIDs = !fleet.selectedPeerIDs.isEmpty ? fleet.selectedPeerIDs : Set(fleet.peers.map(\.id))
        }
    }

    private func executeBatchCommand() {
        let targets = selectedConnectedPeers
        let script = commandText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !targets.isEmpty, !script.isEmpty else { return }

        isExecutingBatch = true
        results = targets.map { HostExecutionRecord(peerId: $0.id, hostName: $0.displayName, isRunning: true, response: nil) }

        let timeout = timeoutSeconds
        Task {
            await withTaskGroup(of: (String, ShellCommandResponse).self) { group in
                for peer in targets {
                    group.addTask { (peer.id, await peer.executeShellCommand(script, timeout: timeout)) }
                }
                for await (peerId, response) in group {
                    await MainActor.run {
                        if let idx = results.firstIndex(where: { $0.peerId == peerId }) {
                            results[idx].isRunning = false
                            results[idx].response = response
                        }
                    }
                }
            }
            await MainActor.run { isExecutingBatch = false }
        }
    }

    private func runBatchAdminAction(_ kind: AdminActionKind, message: String?, label: String) {
        let targets = selectedConnectedPeers
        for peer in targets { peer.sendAdminAction(kind, message: message) }
        batchNotice = "\(label) (\(targets.count))"
    }

    private func distributeFilesToSelectedHosts(_ urls: [URL]) {
        let targets = selectedConnectedPeers
        guard !targets.isEmpty, !urls.isEmpty else { return }
        batchNotice = "正在分发 \(urls.count) 个文件…"
        Task {
            for url in urls {
                await withTaskGroup(of: Void.self) { group in
                    for peer in targets {
                        group.addTask { _ = await peer.sendFileToRemote(fileURL: url) }
                    }
                }
            }
            await MainActor.run { batchNotice = "已送达 \(targets.count) 台 Downloads" }
        }
    }

    private func copyAllResultsToClipboard() {
        let report = results.map { rec -> String in
            let code = rec.response.map { "exit \($0.exitCode) (\($0.durationMs)ms)" } ?? "running"
            return "=== \(rec.hostName) [\(code)] ===\n\(rec.response?.stdout ?? "")\(rec.response?.stderr ?? "")"
        }.joined(separator: "\n\n")
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(report, forType: .string)
    }
}
