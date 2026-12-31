import Foundation
import Network

/// 新节点的 ID 与地址无关。旧记录沿用原来的键，以保留配对码和分辨率设置。
public struct SavedManualHost: Codable, Identifiable {
    private let peerID: String?
    public var id: String { peerID ?? "manual:\(host):\(port)" }
    public let alias: String
    // 旧版在用户未填写备注时会把地址写入 alias。
    public var connectionAlias: String { peerID == nil && alias == host ? "" : alias }
    public let host: String
    public let port: UInt16
    // 只在读取旧记录时使用。新记录的配对码由会话按 ID 单独保存。
    private let savedPasscode: String?

    public init(id: String = "manual:\(UUID().uuidString)", alias: String, host: String, port: UInt16) {
        peerID = id
        self.alias = alias
        self.host = host
        self.port = port
        savedPasscode = nil
    }

    public func passcodeForMigration(current: String?) -> String? {
        current == nil ? savedPasscode : nil
    }
}

public enum ConnectionEditError: LocalizedError {
    case invalidHost, invalidPort, localHost, duplicate, missingPeer

    public var errorDescription: String? {
        switch self {
        case .invalidHost: return "请输入有效的 IP 地址或主机名，不要包含协议、端口或路径。"
        case .invalidPort: return "端口应为 1 到 65535 之间的整数。"
        case .localHost: return "不能使用本机回环地址或未指定地址。"
        case .duplicate: return "此地址和端口已用于另一个直连节点。"
        case .missingPeer: return "节点已离线或被移除，请重新选择。"
        }
    }
}

public struct ManualHostAddress {
    public let host: String
    public let port: UInt16
    public let endpoint: NWEndpoint
    public var subtitle: String { host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)" }

    public init(host: String, port: UInt16) throws {
        guard port > 0, let nwPort = NWEndpoint.Port(rawValue: port) else {
            throw ConnectionEditError.invalidPort
        }
        var name = host.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.hasPrefix("["), name.hasSuffix("]"), name.contains(":") {
            name = String(name.dropFirst().dropLast())
        }
        if !name.contains(":") {
            name = name.lowercased()
            if name.hasSuffix(".") { name.removeLast() }
        }
        guard !name.isEmpty, !name.contains(where: \.isWhitespace) else { throw ConnectionEditError.invalidHost }
        let nwHost = NWEndpoint.Host(name)
        switch nwHost {
        case .ipv4(let ip):
            guard ip.rawValue.first != 127, ip != .any else { throw ConnectionEditError.localHost }
        case .ipv6(let ip):
            guard !ip.isLoopback, !ip.isAny, ip.asIPv4?.rawValue.first != 127, ip.asIPv4 != IPv4Address.any else {
                throw ConnectionEditError.localHost
            }
        case .name:
            guard name != "localhost" else { throw ConnectionEditError.localHost }
            let labels = name.split(separator: ".", omittingEmptySubsequences: false)
            guard name.utf8.count <= 253, !name.allSatisfy({ $0.isNumber || $0 == "." }),
                  labels.allSatisfy({ label in
                      !label.isEmpty && label.utf8.count <= 63 && label.first != "-" && label.last != "-"
                          && label.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
                  }) else { throw ConnectionEditError.invalidHost }
        @unknown default:
            throw ConnectionEditError.invalidHost
        }
        self.host = name
        self.port = port
        endpoint = .hostPort(host: nwHost, port: nwPort)
    }
}
