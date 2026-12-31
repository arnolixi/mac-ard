import CryptoKit
import Foundation

public enum VideoDatagram: Equatable, Sendable {
    case probe(UInt64)
    case probeAck(UInt64)
    case fragment(sequence: UInt64, index: Int, totalBytes: Int, payload: Data)
}

/// 每个数据报独立认证。接收方按会话维护探测序号和视频帧序号，处理重放与乱序。
public struct VideoDatagramCodec: Sendable {
    public static let fragmentBytes = 1120
    public static let maxFrameBytes = 4 * 1024 * 1024
    public static let maxDatagramBytes = 1200

    public enum Sender: Sendable {
        case controller, agent
    }

    private enum Kind: UInt8 {
        case probe = 1, probeAck = 2, fragment = 3
    }

    // 路由头 37 字节（魔数、版本、UUID），GCM 随机 nonce 和认证标签共 28 字节。
    // 加密分片头 15 字节（类型、帧序号、片号、整帧字节数，均为大端）。
    private static let prefix = Data("MacARD/VideoDatagram".utf8) + Data([1])
    private static let overhead = prefix.count + 16 + 12 + 16
    private static let minDatagramBytes = overhead + 15 + 1
    private static let maxBodyBytes = 15 + fragmentBytes
    private let header: Data
    private let key: SymmetricKey

    public init(sessionID: UUID, passcode: String, challenge: String, clientID: String) {
        var header = Self.prefix
        withUnsafeBytes(of: sessionID.uuid) { header.append(contentsOf: $0) }
        self.header = header
        self.key = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: Data(passcode.utf8)),
            salt: Data(challenge.utf8),
            info: header + Data(clientID.utf8),
            outputByteCount: 32
        )
    }

    /// 仅用于查找候选会话。必须通过 open 验证后才能处理报文或更新对端地址。
    public static func sessionID(in data: Data) -> UUID? {
        guard (minDatagramBytes...maxDatagramBytes).contains(data.count), data.starts(with: prefix) else {
            return nil
        }
        return data.withUnsafeBytes { bytes in
            UUID(uuid: bytes.loadUnaligned(fromByteOffset: prefix.count, as: uuid_t.self))
        }
    }

    public func seal(_ datagram: VideoDatagram) -> Data? {
        var body = Data(capacity: Self.maxBodyBytes)
        switch datagram {
        case .probe(let serial), .probeAck(let serial):
            guard serial > 0 else { return nil }
            if case .probe = datagram {
                body.append(Kind.probe.rawValue)
            } else {
                body.append(Kind.probeAck.rawValue)
            }
            body.appendUInt64BE(serial)
            // 请求和应答均填满一个最大视频数据报，双向验证路径且不放大流量。
            body.append(Data(repeating: 0, count: Self.maxBodyBytes - body.count))
        case let .fragment(sequence, index, totalBytes, payload):
            guard sequence > 0, Self.validFragment(index, totalBytes, payload.count) else { return nil }
            body.append(Kind.fragment.rawValue)
            body.appendUInt64BE(sequence)
            body.appendUInt16BE(UInt16(index))
            body.appendUInt32BE(UInt32(totalBytes))
            body.append(payload)
        }
        guard let box = try? AES.GCM.seal(body, using: key, authenticating: header),
              let combined = box.combined else { return nil }
        return header + combined
    }

    public func open(_ data: Data, from sender: Sender) -> VideoDatagram? {
        guard let message = open(data) else { return nil }
        switch (sender, message) {
        case (.controller, .probe), (.agent, .probeAck), (.agent, .fragment): return message
        default: return nil
        }
    }

    public func open(_ data: Data) -> VideoDatagram? {
        guard (Self.minDatagramBytes...Self.maxDatagramBytes).contains(data.count),
              data.starts(with: header),
              let box = try? AES.GCM.SealedBox(combined: data.dropFirst(header.count)),
              let body = try? AES.GCM.open(box, using: key, authenticating: header) else { return nil }
        var reader = BinaryReader(data: body)
        guard let type = reader.readUInt8(), let kind = Kind(rawValue: type),
              let serial = reader.readUInt64BE(), serial > 0 else { return nil }
        switch kind {
        case .probe, .probeAck:
            guard body.count == Self.maxBodyBytes, body[reader.offset...].allSatisfy({ $0 == 0 }) else {
                return nil
            }
            return kind == .probe ? .probe(serial) : .probeAck(serial)
        case .fragment:
            guard let index = reader.readUInt16BE(), let total = reader.readUInt32BE(),
                  Self.validFragment(Int(index), Int(total), body.endIndex - reader.offset) else { return nil }
            return .fragment(sequence: serial, index: Int(index), totalBytes: Int(total), payload: reader.remainingData())
        }
    }

    static func validFragment(_ index: Int, _ total: Int, _ length: Int) -> Bool {
        guard (1...maxFrameBytes).contains(total), index >= 0, index <= (total - 1) / fragmentBytes else {
            return false
        }
        return length == min(fragmentBytes, total - index * fragmentBytes)
    }
}
