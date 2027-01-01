import ARDCore
import Foundation

/// 网络队列只做准入和流控。一个连接的创建、写入、同步和清理在独立串行队列中保序。
final class IncomingFileReceiver {
    private final class Job {
        let offer: FileTransferOffer
        let timer: DispatchSourceTimer
        let cancellation = TransferCancellation()
        var finishing = false
        var acceptedBytes: Int64 = 0
        // 以下字段只允许文件队列访问
        var url: URL?
        var handle: FileHandle?

        init(_ offer: FileTransferOffer, timer: DispatchSourceTimer) {
            self.offer = offer
            self.timer = timer
        }

        func discard() {
            try? handle?.close()
            handle = nil
            if let url { try? FileManager.default.removeItem(at: url) }
            url = nil
        }
    }

    private let queue: DispatchQueue
    private let disk: DispatchQueue
    private let directory: () -> URL?
    private let timeout: TimeInterval
    private let report: (FileTransferStatus) -> Void
    private var jobs: [UUID: Job] = [:]
    private(set) var queuedBytes = 0
    private var queuedWrites = 0

    init(queue: DispatchQueue,
         disk: DispatchQueue = DispatchQueue(label: "com.macard.files.receive", qos: .utility),
         directory: @escaping () -> URL? = { FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first },
         timeout: TimeInterval = 30, report: @escaping (FileTransferStatus) -> Void) {
        self.queue = queue
        self.disk = disk
        self.directory = directory
        self.timeout = timeout
        self.report = report
    }

    func begin(_ offer: FileTransferOffer) {
        let id = offer.transferId
        guard jobs[id] == nil else { cancel(id, error: "文件请求重复"); return }
        guard jobs.count < 8, (0...Int64(16 * 1024 * 1024 * 1024)).contains(offer.totalBytes) else {
            report(FileTransferStatus(transferId: id, finished: true, errorMessage: "文件过大或接收任务过多"))
            return
        }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        let job = Job(offer, timer: timer)
        jobs[id] = job
        timer.setEventHandler { [weak self, weak job] in
            guard let job, self?.jobs[id] === job else { return }
            self?.cancel(id, error: "接收文件超时")
        }
        timer.schedule(deadline: .now() + timeout)
        timer.resume()

        disk.async { [self] in
            guard !job.cancellation.isCancelled else { return }
            do {
                guard let dir = directory() else { throw CocoaError(.fileNoSuchFile) }
                let raw = (offer.fileName as NSString).lastPathComponent
                let name = ["", "/", "..", "."].contains(raw) ? "RemoteFile_\(id)" : raw
                let file = dir.appendingPathComponent(name)
                let stem = file.deletingPathExtension().lastPathComponent
                let ext = file.pathExtension.isEmpty ? "" : "." + file.pathExtension
                for index in 0...9999 {
                    guard !job.cancellation.isCancelled else { return }
                    let url = index == 0 ? file : dir.appendingPathComponent("\(stem) (\(index))\(ext)")
                    do {
                        try Data().write(to: url, options: .withoutOverwriting)
                        job.url = url
                        break
                    } catch CocoaError.fileWriteFileExists { continue }
                }
                guard let url = job.url else { throw CocoaError(.fileWriteFileExists) }
                job.handle = try FileHandle(forWritingTo: url)
                queue.async { [self] in
                    guard jobs[id] === job else { return }
                    report(FileTransferStatus(transferId: id, finished: false))
                }
            } catch {
                job.cancellation.cancel()
                queue.async { [self] in
                    if jobs[id] === job { cancel(id, error: "创建接收文件失败，" + error.localizedDescription) }
                }
            }
        }
    }

    func write(_ chunk: FileChunkPacket) {
        let id = chunk.transferId
        guard let job = jobs[id], !job.finishing, !job.cancellation.isCancelled else { return }
        let size = chunk.data.count
        guard size > 0, job.acceptedBytes + Int64(size) <= job.offer.totalBytes else {
            cancel(id, error: "接收字节数与文件声明大小不符")
            return
        }
        guard queuedWrites < 128, size <= 2 * 1024 * 1024 - queuedBytes else {
            cancel(id, error: "接收端磁盘写入积压，请稍后再试")
            return
        }
        queuedBytes += size
        queuedWrites += 1
        job.acceptedBytes += Int64(size)
        job.timer.schedule(deadline: .now() + timeout)
        disk.async { [self] in
            defer {
                queue.async { [self] in
                    queuedBytes -= size
                    queuedWrites -= 1
                }
            }
            guard !job.cancellation.isCancelled else { return }
            do {
                guard let handle = job.handle else { throw CocoaError(.fileNoSuchFile) }
                try handle.write(contentsOf: chunk.data)
            } catch {
                job.cancellation.cancel()
                queue.async { [self] in
                    if jobs[id] === job { cancel(id, error: "写入磁盘失败，" + error.localizedDescription) }
                }
            }
        }
    }

    func finish(_ id: UUID) {
        guard let job = jobs[id] else {
            report(FileTransferStatus(transferId: id, finished: true, errorMessage: "未找到传输任务"))
            return
        }
        guard !job.finishing else { return }
        guard job.acceptedBytes == job.offer.totalBytes else {
            cancel(id, error: "文件不完整（\(job.acceptedBytes)/\(job.offer.totalBytes) 字节）")
            return
        }
        job.finishing = true
        job.timer.schedule(deadline: .now() + timeout)
        disk.async { [self] in
            guard !job.cancellation.isCancelled else { return }
            do {
                guard let handle = job.handle, let path = job.url?.path else { throw CocoaError(.fileNoSuchFile) }
                try handle.synchronize()
                try handle.close()
                job.handle = nil
                queue.async { [self] in
                    guard jobs[id] === job else { return }
                    jobs[id] = nil
                    job.timer.cancel()
                    report(FileTransferStatus(transferId: id, finished: true, savedPath: path))
                }
            } catch {
                queue.async { [self] in
                    if jobs[id] === job { cancel(id, error: error.localizedDescription) }
                }
            }
        }
    }

    func cancel(_ id: UUID, error: String? = nil) {
        guard let job = jobs.removeValue(forKey: id) else { return }
        job.timer.cancel()
        job.cancellation.cancel()
        disk.async { job.discard() }
        if let error { report(FileTransferStatus(transferId: id, finished: true, errorMessage: error)) }
    }

    func cancelAll(error: String? = nil) {
        for id in Array(jobs.keys) { cancel(id, error: error) }
    }
}
