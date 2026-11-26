import Foundation
import SSHMonShared

enum WatchHostHealth: Equatable, Sendable {
    case normal
    case attention
    case offline

    static let attentionThreshold: Double = 90.0

    static func evaluate(_ host: HostSnapshot, at now: Date = Date(), failed: Bool = false) -> WatchHostHealth {
        if host.status == .disconnected || host.status == .error {
            return .offline
        }
        if failed || host.isStale(at: now) {
            return .offline
        }
        let values = [host.cpuPercent, host.memoryPercent, host.diskPercent]
        if values.contains(where: { ($0 ?? -1) >= attentionThreshold }) {
            return .attention
        }
        return .normal
    }

    static func hotMetricSummary(_ host: HostSnapshot) -> (label: String, value: Double)? {
        let candidates: [(String, Double?)] = [
            ("CPU", host.cpuPercent),
            ("内存", host.memoryPercent),
            ("磁盘", host.diskPercent),
        ]
        let valid = candidates.compactMap { label, val -> (String, Double)? in
            guard let val, val.isFinite else { return nil }
            return (label, val)
        }
        return valid.max(by: { $0.1 < $1.1 })
    }
}
