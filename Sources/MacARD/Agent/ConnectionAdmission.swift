import Foundation
import Network

/// 只由 serverQueue 访问。端口变化不应重置同一个来源的失败计数。
struct ConnectionAdmission {
    static let authenticationTimeout: TimeInterval = 10
    static let handshakeBytes = 16 * 1024

    private struct Failure {
        var count: Int
        var last: TimeInterval
        var retry: TimeInterval
    }

    private var failures: [String: Failure] = [:]
    private var recentFailures: [TimeInterval] = []

    static func source(of endpoint: NWEndpoint) -> String {
        guard case .hostPort(let host, _) = endpoint else { return "other" }
        return String(describing: host)
    }

    mutating func isAvailable(_ source: String, at now: TimeInterval) -> Bool {
        recentFailures.removeAll { now - $0 >= 10 }
        if let entry = failures[source] {
            if now - entry.last >= 120 {
                failures[source] = nil
            } else if now < entry.retry {
                return false
            }
        }
        return recentFailures.count < 30
    }

    mutating func mayConnect(_ source: String, total: Int, pending: Int, fromSource: Int, at now: TimeInterval) -> Bool {
        total < 64 && pending < 16 && fromSource < 4 && isAvailable(source, at: now)
    }

    mutating func rejected(_ source: String, at now: TimeInterval) {
        if failures.count >= 256, failures[source] == nil {
            failures = failures.filter { now - $0.value.last < 120 }
            if failures.count >= 256, let oldest = failures.min(by: { $0.value.last < $1.value.last }) {
                failures[oldest.key] = nil
            }
        }
        let count = min(9, (failures[source]?.count ?? 0) + 1)
        let delay = count < 3 ? 0 : min(60, 1 << (count - 3))
        failures[source] = Failure(count: count, last: now, retry: now + Double(delay))
        recentFailures.append(now)
    }

    mutating func authenticated(_ source: String) {
        failures[source] = nil
    }
}
