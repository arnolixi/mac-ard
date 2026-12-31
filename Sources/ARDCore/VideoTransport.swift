import Foundation
import Network

/// 所有协商、切换边界和接收反馈都由原有 TCP 控制通道按序传输。
public enum VideoTransportMessage: Codable, Equatable, Sendable {
    public static let version = 1
    case request(version: Int)
    case offer(id: UUID, version: Int)
    case ready(id: UUID, probe: UInt64)
    case began(id: UUID)
    case sent(id: UUID, through: UInt64, bytes: Int)
    case ack(id: UUID, through: UInt64)
    case repair(id: UUID, sequence: UInt64, indices: [Int])
    case fallback(id: UUID)
}

func videoUDPParameters() -> NWParameters {
    let parameters = NWParameters.udp
    parameters.includePeerToPeer = true
    parameters.serviceClass = .interactiveVideo
    return parameters
}

/// 与 TCP 监听器用相同端口号。先验证首个探测包，才把 UDP 对端交给已认证的会话。
public final class UDPVideoListener {
    private let queue: DispatchQueue
    private let lookup: (UUID) -> UDPVideoPublisher?
    private var listener: NWListener?
    private var pending: [ObjectIdentifier: NWConnection] = [:]
    public private(set) var isReady = false

    public init(queue: DispatchQueue, lookup: @escaping (UUID) -> UDPVideoPublisher?) {
        self.queue = queue
        self.lookup = lookup
    }

    public func start(port: UInt16, onReady: @escaping (UInt16) -> Void) {
        stop()
        guard let port = NWEndpoint.Port(rawValue: port),
              let listener = try? NWListener(using: videoUDPParameters(), on: port) else { return }
        self.listener = listener
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            guard let self, let listener, self.listener === listener else { return }
            switch state {
            case .ready:
                if let bound = listener.port {
                    self.isReady = true
                    onReady(bound.rawValue)
                }
            case .failed, .cancelled: self.stop()
            default: break
            }
        }
        listener.newConnectionHandler = { [weak self, weak listener] connection in
            guard let self, let listener, self.listener === listener, self.pending.count < 32 else {
                connection.cancel()
                return
            }
            self.validate(connection)
        }
        listener.start(queue: queue)
    }

    private func validate(_ connection: NWConnection) {
        let key = ObjectIdentifier(connection)
        pending[key] = connection
        // 大帧的加密、分批发送和内核回调不能等待显示器切换或遥测采样。
        let mediaQueue = DispatchQueue(label: "com.macard.video.udp.sender", qos: .userInteractive)
        connection.start(queue: mediaQueue)
        queue.asyncAfter(deadline: .now() + 1) { [weak self, weak connection] in
            guard let self, let connection, self.pending[key] === connection else { return }
            self.pending.removeValue(forKey: key)?.cancel()
        }
        connection.receiveMessage { [weak self, weak connection] data, _, _, error in
            self?.queue.async { [weak self, weak connection] in
                guard let self, let connection, self.pending.removeValue(forKey: key) === connection else { return }
                guard error == nil, let data, let id = VideoDatagramCodec.sessionID(in: data),
                      let publisher = self.lookup(id), publisher.accept(connection, first: data, mediaQueue: mediaQueue) else {
                    connection.cancel()
                    return
                }
            }
        }
    }

    public func stop() {
        isReady = false
        listener?.cancel()
        listener = nil
        for candidate in pending.values { candidate.cancel() }
        pending.removeAll()
    }
}
