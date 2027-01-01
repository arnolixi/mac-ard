import Foundation

/// 跨会话队列、文件任务和主线程传递的一次性取消信号。
public final class TransferCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    public init() {}
    public var isCancelled: Bool { lock.withLock { cancelled } }
    public func cancel() { lock.withLock { cancelled = true } }
}

/// TCP 上每个方向最多四个未确认块，避免大图片占满控制队列。
public struct ClipboardChunk: Codable, Equatable, Sendable {
    public static let limit = 12 * 1024
    public let id: UUID
    public let kind: ClipboardPayloadKind
    public let total: Int
    public let offset: Int
    public let data: Data
}

/// 每条连接独立持有，所有操作运行在该连接的串行队列。最后一块在写入剪贴板后才确认。
public final class ClipboardTransfer {
    public typealias Apply = (ClipboardSyncMessage, TransferCancellation, @escaping (Bool) -> Void) -> Void
    private let queue: DispatchQueue
    private let transmit: (ControlEnvelope) -> Void
    private let timeout: Double
    private struct Outgoing {
        let id = UUID()
        let kind: ClipboardPayloadKind
        let data: Data
        var completion: ((Bool) -> Void)?
        var next = 0
        var unacknowledged: [Int] = []
    }
    private struct Incoming {
        let id: UUID
        let kind: ClipboardPayloadKind
        let total: Int
        var data = Data()
        let lifetime = TransferCancellation()
    }
    private var outgoing: Outgoing?
    private var incoming: Incoming?
    private var pending: Outgoing?

    public init(queue: DispatchQueue, timeout: Double = 8, transmit: @escaping (ControlEnvelope) -> Void) {
        self.queue = queue
        self.timeout = timeout
        self.transmit = transmit
    }

    public func reset() {
        incoming?.lifetime.cancel()
        incoming = nil
        let callbacks = [outgoing?.completion, pending?.completion]
        outgoing = nil
        pending = nil
        callbacks.forEach { $0?(false) }
    }

    public func send(_ message: ClipboardSyncMessage, completion: ((Bool) -> Void)? = nil) {
        let data = message.kind == .plainText ? message.textValue.map { Data($0.utf8) } : message.imagePNGData
        guard let data, !data.isEmpty, data.count <= ARDConstants.maxAutoClipboardBytes else {
            completion?(false)
            return
        }
        let item = Outgoing(kind: message.kind, data: data, completion: completion)
        if let current = outgoing {
            if current.kind == item.kind && current.data == item.data && pending == nil {
                // 轮询已开始发送相同内容时，粘贴直接等待同一次写入。
                if completion == nil { return }
                if current.completion == nil { outgoing?.completion = completion; return }
            }
            // 自动同步只保留最新的内容，不能替换已在等待的粘贴。
            guard pending?.completion == nil else { completion?(false); return }
            pending = item
            return
        }
        outgoing = item
        sendNext()
    }

    private func sendNext() {
        while let item = outgoing, item.unacknowledged.count < 4, item.next < item.data.count {
            let end = min(item.next + ClipboardChunk.limit, item.data.count)
            outgoing?.next = end
            outgoing?.unacknowledged.append(end)
            transmit(.clipboardChunk(ClipboardChunk(id: item.id, kind: item.kind, total: item.data.count,
                                                   offset: item.next, data: item.data.subdata(in: item.next..<end))))
        }
        guard let id = outgoing?.id, let end = outgoing?.unacknowledged.first else { return }
        queue.asyncAfter(deadline: .now() + timeout) { [weak self] in
            guard self?.outgoing?.id == id, self?.outgoing?.unacknowledged.first == end else { return }
            self?.finish(false)
        }
    }

    public func acknowledge(id: UUID, nextOffset: Int, accepted: Bool) {
        guard let item = outgoing, item.id == id else { return }
        guard accepted, item.unacknowledged.first == nextOffset else { finish(false); return }
        outgoing?.unacknowledged.removeFirst()
        if nextOffset == item.data.count { finish(true) } else { sendNext() }
    }

    private func finish(_ success: Bool) {
        let callback = outgoing?.completion
        outgoing = pending
        pending = nil
        callback?(success)
        if outgoing != nil { sendNext() }
    }

    public func receive(_ chunk: ClipboardChunk, apply: Apply) {
        let id = chunk.id
        if chunk.offset == 0 {
            incoming?.lifetime.cancel()
            incoming = Incoming(id: id, kind: chunk.kind, total: chunk.total)
        }
        guard incoming?.id == id, incoming?.kind == chunk.kind, incoming?.total == chunk.total,
              chunk.total <= ARDConstants.maxAutoClipboardBytes,
              incoming?.data.count == chunk.offset, chunk.total > chunk.offset,
              !chunk.data.isEmpty, chunk.data.count <= min(ClipboardChunk.limit, chunk.total - chunk.offset) else {
            if incoming?.id == id { incoming?.lifetime.cancel(); incoming = nil }
            transmit(.clipboardAck(id: id, nextOffset: 0, accepted: false))
            return
        }
        incoming?.data.append(chunk.data)
        let next = chunk.offset + chunk.data.count
        queue.asyncAfter(deadline: .now() + timeout) { [weak self] in
            guard let self, self.incoming?.id == id, self.incoming?.data.count == next else { return }
            self.incoming?.lifetime.cancel()
            self.incoming = nil
        }
        guard next == chunk.total else {
            transmit(.clipboardAck(id: id, nextOffset: next, accepted: true))
            return
        }
        guard let data = incoming?.data, let lifetime = incoming?.lifetime else { return }
        let text = chunk.kind == .plainText ? String(data: data, encoding: .utf8) : nil
        guard chunk.kind != .plainText || text != nil else {
            incoming = nil
            transmit(.clipboardAck(id: id, nextOffset: next, accepted: false))
            return
        }
        let message = ClipboardSyncMessage(kind: chunk.kind, contentHash: AuthCrypto.shortHash(data),
                                           textValue: text, imagePNGData: chunk.kind == .pngImage ? data : nil)
        apply(message, lifetime) { [weak self] ok in
            self?.queue.async { [weak self] in
                guard let self, self.incoming?.lifetime === lifetime, !lifetime.isCancelled else { return }
                self.incoming = nil
                self.transmit(.clipboardAck(id: id, nextOffset: next, accepted: ok))
            }
        }
    }
}
