public extension StreamConfigRequest {
    /// 服务器和采集器必须对换流边界达成一致。刷新关键帧和键鼠、剪贴板能力不改变采集参数。
    func hasSameCaptureParameters(as other: Self) -> Bool {
        tier == other.tier && displayID == other.displayID && preferHEVC == other.preferHEVC
            && viewportPixelWidth == other.viewportPixelWidth && viewportPixelHeight == other.viewportPixelHeight
            && (wantsEmbeddedCursor == true) == (other.wantsEmbeddedCursor == true)
    }

    /// 多个控制端共用一条编码流。只要有远控窗口，屏幕墙就跟随它的画面。
    static func merged(
        _ requests: [StreamConfigRequest],
        fallbackDisplayID: UInt32? = nil,
        forceKeyFrame: Bool
    ) -> StreamConfigRequest? {
        let active = requests.filter { $0.tier != .idle }
        guard let best = active.max(by: { $0.tier.targetAverageBitrate < $1.tier.targetAverageBitrate }) else {
            return nil
        }
        let viewers = best.tier == .wallPreview ? active : active.filter { $0.tier != .wallPreview }

        // 0 表示按源像素和档位上限采集。直接对所有宽高取 max 会丢失这个语义。
        // 原画档忽略旧客户端可能传来的小窗口尺寸。
        let unconstrained = best.tier == .lanReference || viewers.contains {
            $0.viewportPixelWidth <= 0 || $0.viewportPixelHeight <= 0
        }
        return StreamConfigRequest(
            tier: best.tier,
            displayID: best.displayID ?? viewers.compactMap(\.displayID).first ?? fallbackDisplayID,
            viewportPixelWidth: unconstrained ? 0 : (viewers.map(\.viewportPixelWidth).max() ?? 0),
            viewportPixelHeight: unconstrained ? 0 : (viewers.map(\.viewportPixelHeight).max() ?? 0),
            // 高色度交互流按前台主控的解码偏好协商。被动预览不能把 5K 会话改为 H.264。
            preferHEVC: (best.tier.usesChroma444 ? viewers : active).allSatisfy(\.preferHEVC),
            forceKeyFrame: forceKeyFrame,
            // 单路编码只能采用一种光标策略。屏幕墙不参与交互端能力协商。
            wantsEmbeddedCursor: best.tier != .wallPreview && viewers.allSatisfy { $0.wantsEmbeddedCursor == true }
                ? true : nil
        )
    }
}
