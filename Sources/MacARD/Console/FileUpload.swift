import ARDCore
import Foundation
import Network

/// 每项上传绑定创建它的 TCP 连接，状态转换、超时和回执都由该连接的 ioQueue 串行处理。
final class FileUpload {
    private enum Phase { case waiting, reading, sending, finishing, done }
    private var phase = Phase.waiting
    private let queue: DispatchQueue
    private let connection: NWConnection
    private let offer: FileTransferOffer
    private let handle: FileHandle
    private let supportsReady: Bool
    private let timer: DispatchSourceTimer
    private let progress: (Double) -> Void
    private let completion: (FileTransferStatus) -> Void

    init(queue: DispatchQueue, connection: NWConnection, offer: FileTransferOffer, handle: FileHandle,
         supportsReady: Bool, progress: @escaping (Double) -> Void,
         completion: @escaping (FileTransferStatus) -> Void) {
        self.queue = queue
        self.connection = connection
        self.offer = offer
        self.handle = handle
        self.supportsReady = supportsReady
        self.progress = progress
        self.completion = completion
        timer = DispatchSource.makeTimerSource(queue: queue)
    }

    func start() {
        timer.setEventHandler { [weak self] in self?.cancel("文件传输超时") }
        timer.resume()
        send(.fileOffer(offer)) { [weak self] in
            // 旧版没有就绪回执，也必须等到 offer 已经发送才能发送空文件的 finish。
            guard let self, !self.supportsReady, self.phase == .waiting else { return }
            self.readNext(sent: 0)
        }
    }

    func receive(_ status: FileTransferStatus) {
        guard phase != .done, status.transferId == offer.transferId else { return }
        if status.finished || status.errorMessage != nil {
            if status.errorMessage == nil && phase != .finishing {
                cancel("接收端提前结束了传输")
            } else {
                end(status)
            }
        } else if phase == .waiting {
            readNext(sent: 0)
        }
    }

    func cancel(_ message: String, notify: Bool = true) {
        guard phase != .done else { return }
        if notify {
            let event: ControlEnvelope = supportsReady ? .fileCancel(transferId: offer.transferId)
                : .fileFinish(transferId: offer.transferId)
            if let frame = try? event.encodeFrame() {
                connection.send(content: frame.encode(), completion: .contentProcessed { _ in })
            }
        }
        end(FileTransferStatus(transferId: offer.transferId, finished: true, errorMessage: message))
    }

    private func end(_ status: FileTransferStatus) {
        phase = .done
        timer.cancel()
        completion(status)
    }

    private func send(_ event: ControlEnvelope, then: @escaping () -> Void = {}) {
        guard let frame = try? event.encodeFrame() else { cancel("文件控制消息编码失败"); return }
        send(frame.encode(), then: then)
    }

    private func send(_ bytes: Data, then: @escaping () -> Void) {
        timer.schedule(deadline: .now() + 15)
        connection.send(content: bytes, completion: .contentProcessed { [weak self] error in
            guard let self, self.phase != .done else { return }
            guard error == nil else { self.cancel("文件传输连接已断开", notify: false); return }
            then()
        })
    }

    private func readNext(sent: Int64) {
        phase = .reading
        timer.schedule(deadline: .now() + 15)
        // 慢速外置磁盘不能占用接收视频和心跳的串行队列。
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self else { return }
            let result = Result { try self.handle.read(upToCount: 32 * 1024) ?? Data() }
            self.queue.async {
                guard self.phase == .reading else { return }
                do { self.handleChunk(try result.get(), sent: sent) }
                catch { self.cancel("读取文件失败，" + error.localizedDescription) }
            }
        }
    }

    private func handleChunk(_ data: Data, sent: Int64) {
        if data.isEmpty {
            guard sent == offer.totalBytes else { cancel("文件大小已改变"); return }
            phase = .finishing
            send(.fileFinish(transferId: offer.transferId))
            return
        }
        let next = sent + Int64(data.count)
        guard next <= offer.totalBytes else { cancel("文件大小已改变"); return }
        phase = .sending
        let chunk = FileChunkPacket(transferId: offer.transferId, data: data)
        send(WireFrame(channel: .fileChunk, payload: chunk.serialize()).encode()) { [weak self] in
            guard let self, self.phase == .sending else { return }
            self.progress(min(0.99, Double(next) / Double(self.offer.totalBytes)))
            // 保留原有 5M 限速，最后一块不额外停顿。
            self.queue.asyncAfter(deadline: .now() + (next < self.offer.totalBytes ? 0.13 : 0)) { [weak self] in
                guard let self, self.phase == .sending else { return }
                self.readNext(sent: next)
            }
        }
    }
}
