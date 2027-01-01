import Foundation

/// 发送端等待累计 ACK 的窗口、TCP 切换标记之前的缓存和接收端乱序窗口必须匹配。
enum UDPVideoLimits {
    static let windowFrames = 12
    static let windowBytes = 2 * VideoDatagramCodec.maxFrameBytes
    static let batchTimeoutMs = 250
    static let maxRepairFragments = 32
    // 大帧有数百个分片，逐批等待单个延迟回调会累积明显的发送延迟。
    static let largeFrameBytes = 1024 * 1024
    static let maxPendingDatagrams = 16
}

/// 只统计尚未交给网络栈的帧。控制队列和发包队列使用相同的硬上限。
struct UDPVideoQueueBudget {
    private(set) var frames = 0
    private(set) var bytes = 0
    private(set) var seconds: TimeInterval = 0

    mutating func include(bytes: Int, seconds: TimeInterval) {
        frames += 1
        self.bytes += bytes
        self.seconds += seconds
    }

    // 先暂停采样，给已进硬编的帧和跨队列回调留出余量。不能丢弃已编码的参考帧。
    var allowsEncoding: Bool {
        frames < 4 && seconds < 0.075 && bytes < VideoDatagramCodec.maxFrameBytes / 2
    }

    func canAppend(bytes: Int, seconds: TimeInterval, limit: TimeInterval) -> Bool {
        frames < 8 && self.bytes + bytes <= VideoDatagramCodec.maxFrameBytes && self.seconds + seconds <= limit
    }
}
