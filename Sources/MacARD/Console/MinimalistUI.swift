import AppKit
import ARDCore
import SwiftUI

// MARK: - Modern Minimalist Design Tokens & Micro-Components

public enum MinimalTheme {
    public static let cardFill = Color.primary.opacity(0.032)
    public static let cardHoverFill = Color.primary.opacity(0.055)
    public static let hairline = Color.primary.opacity(0.085)
    public static let subtleText = Color.secondary
    public static let onlineGreen = Color(red: 0.18, green: 0.78, blue: 0.45)
    public static let warningAmber = Color(red: 0.95, green: 0.62, blue: 0.18)
    public static let accentBlue = Color.accentColor
    public static let canvasDark = Color(nsColor: NSColor(calibratedRed: 0.05, green: 0.052, blue: 0.06, alpha: 1.0))
    public static let terminalDark = Color(nsColor: NSColor(calibratedRed: 0.07, green: 0.075, blue: 0.088, alpha: 1.0))
}

/// 极简状态小圆点
public struct MinimalStatusDot: View {
    public let color: Color
    public var size: CGFloat = 6.5

    public init(color: Color, size: CGFloat = 6.5) {
        self.color = color
        self.size = size
    }

    public var body: some View {
        Circle()
            .fill(color)
            .frame(width: size, height: size)
    }
}

/// 极简 1px 描边胶囊微标签
public struct MinimalPillBadge: View {
    public let text: String
    public var dotColor: Color? = nil
    public var monospaced: Bool = true

    public init(_ text: String, dotColor: Color? = nil, monospaced: Bool = true) {
        self.text = text
        self.dotColor = dotColor
        self.monospaced = monospaced
    }

    public var body: some View {
        HStack(spacing: 5) {
            if let dotColor {
                MinimalStatusDot(color: dotColor, size: 5.5)
            }
            Text(text)
                .font(monospaced
                      ? .system(size: 11, weight: .medium, design: .monospaced)
                      : .system(size: 11, weight: .medium))
                .foregroundStyle(.primary.opacity(0.82))
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3.5)
        .background(MinimalTheme.cardFill, in: Capsule())
        .overlay(Capsule().stroke(MinimalTheme.hairline, lineWidth: 0.8))
    }
}

/// 现代化工具极简风分段胶囊导航器
public struct MinimalSegmentedTabs<Tab: Identifiable & Equatable>: View {
    public let tabs: [Tab]
    @Binding public var selection: Tab
    public let title: (Tab) -> String
    public let icon: (Tab) -> String

    public init(
        tabs: [Tab],
        selection: Binding<Tab>,
        title: @escaping (Tab) -> String,
        icon: @escaping (Tab) -> String
    ) {
        self.tabs = tabs
        self._selection = selection
        self.title = title
        self.icon = icon
    }

    public var body: some View {
        HStack(spacing: 2) {
            ForEach(tabs) { tab in
                let isSelected = (selection == tab)
                Button {
                    withAnimation(.easeOut(duration: 0.14)) {
                        selection = tab
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: icon(tab))
                            .font(.system(size: 11, weight: .medium))
                        Text(title(tab))
                            .font(.system(size: 12, weight: isSelected ? .semibold : .regular))
                    }
                    .foregroundStyle(isSelected ? Color.primary : Color.secondary)
                    .padding(.horizontal, 11)
                    .padding(.vertical, 5)
                    .background(
                        Group {
                            if isSelected {
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(Color(nsColor: .controlBackgroundColor))
                                    .shadow(color: .black.opacity(0.06), radius: 1.5, y: 0.5)
                            }
                        }
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(3)
        .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(MinimalTheme.hairline, lineWidth: 0.6)
        )
    }
}

// MARK: - Modern Minimalist GitHub Self-Update Sheet

/// 现代化工具极简风自更新与发包详情页
public struct MinimalUpdateSheetView: View {
    @ObservedObject private var updater = AppUpdater.shared
    @Environment(\.dismiss) private var dismiss

    public init() {}

    public var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            headerSection

            Divider()
                .opacity(0.5)

            contentSection

            Divider()
                .opacity(0.5)

            footerSection
        }
        .padding(22)
        .frame(width: 440)
        .background(Color(nsColor: .windowBackgroundColor))
        .onAppear {
            if case .idle = updater.phase {
                updater.checkForUpdates(silent: false)
            }
        }
    }

    private var headerSection: some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color.primary.opacity(0.05))
                    .frame(width: 40, height: 40)
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .stroke(MinimalTheme.hairline, lineWidth: 0.8)
                    )
                Image(systemName: "sparkles.tv")
                    .font(.system(size: 17, weight: .medium))
                    .foregroundStyle(.primary)
            }

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text("MacARD")
                        .font(.system(size: 15, weight: .semibold))
                    versionTransitionBadge
                }
                Text("github.com/\(ARDVersion.githubOwner)/\(ARDVersion.githubRepo)")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
            }

            Spacer()
        }
    }

    @ViewBuilder
    private var versionTransitionBadge: some View {
        if let latest = updater.latestAvailableRelease {
            HStack(spacing: 5) {
                Text("v\(ARDVersion.current)")
                    .foregroundStyle(.secondary)
                Image(systemName: "arrow.right")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.secondary)
                Text("v\(latest.cleanVersionString)")
                    .foregroundStyle(MinimalTheme.accentBlue)
            }
            .font(.system(size: 11, weight: .semibold, design: .monospaced))
            .padding(.horizontal, 8)
            .padding(.vertical, 2.5)
            .background(MinimalTheme.accentBlue.opacity(0.1), in: Capsule())
        } else {
            Text("v\(ARDVersion.current)")
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(MinimalTheme.cardFill, in: Capsule())
                .overlay(Capsule().stroke(MinimalTheme.hairline, lineWidth: 0.8))
        }
    }

    @ViewBuilder
    private var contentSection: some View {
        switch updater.phase {
        case .idle, .checking:
            HStack(spacing: 10) {
                ProgressView()
                    .controlSize(.small)
                Text("正在连接 GitHub Releases 检查最新版本…")
                    .font(.system(size: 12.5))
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 14)

        case let .upToDate(latest):
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 7) {
                    MinimalStatusDot(color: MinimalTheme.onlineGreen, size: 7)
                    Text("当前已是最新版本 (v\(ARDVersion.current))")
                        .font(.system(size: 13, weight: .medium))
                }
                if let notes = latest?.body, !notes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    releaseNotesBox(notes)
                } else {
                    Text("所有远程控制、HEVC 5M 窄带宽编码与 HiDPI 模块均处于最新状态。")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, 4)

        case let .updateAvailable(manifest):
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    HStack(spacing: 6) {
                        MinimalStatusDot(color: MinimalTheme.accentBlue, size: 7)
                        Text("发现新版本 v\(manifest.cleanVersionString)")
                            .font(.system(size: 13, weight: .semibold))
                    }
                    Spacer()
                    if let asset = manifest.preferredMacZipAsset {
                        Text(String(format: "%.1f MB · arm64", Double(asset.size) / (1024.0 * 1024.0)))
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                }

                releaseNotesBox(manifest.body ?? "包含性能优化与稳定性改进。")
            }

        case let .downloading(manifest, progress, dlMB, totMB):
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("正在下载 v\(manifest.cleanVersionString)…")
                        .font(.system(size: 12.5, weight: .medium))
                    Spacer()
                    Text(String(format: "%.1f / %.1f MB (%d%%)", dlMB, totMB, Int(progress * 100)))
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                }

                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule()
                            .fill(Color.primary.opacity(0.08))
                            .frame(height: 4)
                        Capsule()
                            .fill(MinimalTheme.accentBlue)
                            .frame(width: max(6, geo.size.width * progress), height: 4)
                            .animation(.linear(duration: 0.08), value: progress)
                    }
                }
                .frame(height: 4)
            }
            .padding(.vertical, 10)

        case let .verifyingAndInstalling(manifest):
            HStack(spacing: 10) {
                ProgressView()
                    .controlSize(.small)
                Text("正在校验 v\(manifest.cleanVersionString) 签名完整性并准备重启替换…")
                    .font(.system(size: 12.5))
                    .foregroundStyle(.secondary)
            }
            .padding(.vertical, 14)

        case let .error(msg):
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    MinimalStatusDot(color: MinimalTheme.warningAmber, size: 7)
                    Text(msg)
                        .font(.system(size: 12.5))
                        .foregroundStyle(.primary)
                }
                Text("你也可以点击左下角直接前往 GitHub Releases 页面手动获取安装包。")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
            }
            .padding(.vertical, 6)
        }
    }

    private func releaseNotesBox(_ rawMarkdown: String) -> some View {
        ScrollView {
            Text(cleanReleaseMarkdown(rawMarkdown))
                .font(.system(size: 12))
                .lineSpacing(3.5)
                .foregroundStyle(.primary.opacity(0.86))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(11)
        }
        .frame(minHeight: 90, maxHeight: 190)
        .background(MinimalTheme.cardFill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(MinimalTheme.hairline, lineWidth: 0.8)
        )
    }

    private var footerSection: some View {
        HStack {
            Button {
                let targetURL = updater.latestAvailableRelease.flatMap { URL(string: $0.htmlUrl) }
                    ?? ARDVersion.releasesWebURL
                NSWorkspace.shared.open(targetURL)
            } label: {
                HStack(spacing: 4) {
                    Text("GitHub 发包页")
                    Image(systemName: "arrow.up.right")
                        .font(.system(size: 9.5, weight: .semibold))
                }
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)

            Spacer()

            switch updater.phase {
            case .downloading:
                Button("取消") {
                    updater.cancelDownload()
                }
                .controlSize(.small)

            case let .updateAvailable(manifest):
                Button("稍后") {
                    dismiss()
                }
                .controlSize(.small)

                Button("立即更新并重启") {
                    updater.downloadAndInstall(manifest)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)

            case .verifyingAndInstalling:
                EmptyView()

            default:
                Button("重新检查") {
                    updater.checkForUpdates(silent: false)
                }
                .controlSize(.small)

                Button("完成") {
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
        }
    }

    /// 净化 GitHub Release Markdown 为清爽极简纯文本排版
    private func cleanReleaseMarkdown(_ raw: String) -> String {
        raw.split(separator: "\n", omittingEmptySubsequences: false)
            .map { line -> String in
                var s = String(line)
                while s.hasPrefix("#") { s.removeFirst() }
                s = s.trimmingCharacters(in: .whitespaces)
                if s.hasPrefix("- ") || s.hasPrefix("* ") {
                    s = "· " + s.dropFirst(2)
                }
                s = s.replacingOccurrences(of: "**", with: "")
                s = s.replacingOccurrences(of: "`", with: "")
                return s
            }
            .joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
