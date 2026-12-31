# MacARD

`macOS 14.0+` · `Apple Silicon (arm64)` · `Native Swift` · `v0.0.1`

对标 **Apple Remote Desktop (ARD)** 的现代化工具极简风远程桌面与多机管理软件。采用**控制端与被控端二合一架构**，基于 `ScreenCaptureKit`、`VideoToolbox` 与 `Network.framework` 构建，专为**极低系统资源占用**与 **≤ 5 Mbps 窄带宽高清传输**深度调优。

---

## 核心特性

- **现代工具极简界面**：融合式紧凑无干扰顶栏、单像素微描边表面与实时等宽遥测胶囊。
- **极致省资源**：无画面观察者时 `0%` 抓屏 CPU；远程画面静止时自动跳过编码（`0.00 Mbps`）；关闭主控窗口后退居右上角菜单栏轻量守护。
- **5M 窄带宽高清 HEVC**：默认启用 Apple Media Engine **HEVC (H.265)** 零 B 帧实时硬编，内置 `1.3M / 2.6M / 3.8M` 三档硬峰值限流与 TCP 在途帧背压保护。
- **4K 显示器 2K HiDPI 与默认分辨率绑定**：支持一键切换远程 `2560×1440 (2K HiDPI)` 等缩放档位，并可配置**单机专属或全局连接默认分辨率**；支持本地窗口比例自适应与视口像素动态推流。
- **控制端 / 被控端二合一**：支持局域网 Bonjour 自动发现与跨网段 `IP:Port` 直连、防回环双向剪贴板同步（文本与轻量图片）。
- **ARD 车队管控**：多机低码率实时屏幕墙、`ScreenCaptureKit` 窗口剔除式 **窗帘隐私模式（Curtain Mode）**、多机并发 UNIX 命令台与限速拖拽文件投递。
- **GitHub 原生自更新**：内置 SHA-256 校验与原子替换重启自更新器，直连 GitHub Releases 一键升级。

---

## 本地构建与运行

```bash
# 运行完整单元测试
swift test

# 构建并签名 dist/MacARD.app (附加 --zip 可同时产出发行压缩包与 SHA-256)
chmod +x scripts/build-app.sh scripts/release.sh .githooks/pre-push
./scripts/build-app.sh

# 启动应用
open dist/MacARD.app
```

---

## 发版与自动化流水线

项目采用 **「发版前本地强制运行完整测试 + 云端 GitHub Actions 仅极速构建发版」** 流水线：

```bash
# 本地自动执行完整 swift test -> 更新版本号 -> 推送 Tag 触发 GitHub Actions 极速发包
./scripts/release.sh 0.0.2
```

- **安全热键**：远控窗口内按 `⌃⌥⌘Esc` 释放键鼠捕获切回仅观察；被控端物理键盘按 `⌃⌥⌘U` 紧急解除本地窗帘遮罩。
