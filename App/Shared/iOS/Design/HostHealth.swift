import SwiftUI
import SSHMonShared

public enum HostHealth: String, Equatable, Sendable {
    case normal
    case attention
    case offline
    case noData

    public static let attentionThreshold: Double = 90.0

    public static func isMetricAttention(_ percent: Double?) -> Bool {
        guard let percent, percent.isFinite else { return false }
        return percent >= attentionThreshold
    }

    public static func evaluate(
        _ host: HostSnapshot,
        isOffline: Bool,
        isHighLoad: Bool
    ) -> HostHealth {
        let hasAnyReading = host.cpuPercent != nil || host.memoryPercent != nil || host.diskPercent != nil
        if host.sampledAt == nil && !hasAnyReading && host.status != .error {
            return .noData
        }
        if isOffline {
            return .offline
        }
        if !hasAnyReading {
            return .noData
        }
        if isHighLoad {
            return .attention
        }
        return .normal
    }

    public var color: Color {
        switch self {
        case .normal: return MobilePalette.pulse
        case .attention: return MobilePalette.amber
        case .offline: return MobilePalette.coral
        case .noData: return MobilePalette.muted
        }
    }
}
