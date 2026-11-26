import Foundation
import Observation
import SSHMonCore

/// Low-frequency connection, diagnostic, alert, preference, and history-query UI state for a host.
/// Views that only display host status or workspace layout subscribe here and remain unaffected by 1 Hz telemetry frames.
@MainActor
@Observable
final class HostConnectionState {
    var server: ServerDefinition
    var preferences = PanelPreferences() {
        didSet {
            if preferences != oldValue { onLowFrequencyChange?() }
        }
    }
    var connecting = false {
        didSet {
            if connecting != oldValue { onLowFrequencyChange?() }
        }
    }
    var connectionMessage = "尚未连接" {
        didSet {
            if connectionMessage != oldValue { onLowFrequencyChange?() }
        }
    }
    var diagnostic = "" {
        didSet {
            if diagnostic != oldValue { onLowFrequencyChange?() }
        }
    }
    var credentialMessage = "" {
        didSet {
            if credentialMessage != oldValue { onLowFrequencyChange?() }
        }
    }
    var useSavedCredentials = true {
        didSet {
            if useSavedCredentials != oldValue { onLowFrequencyChange?() }
        }
    }
    var isMonitoring = false {
        didSet {
            if isMonitoring != oldValue { onLowFrequencyChange?() }
        }
    }
    var isShuttingDown = false
    var isManagingCredentials = false {
        didSet {
            if isManagingCredentials != oldValue { onLowFrequencyChange?() }
        }
    }
    var hostKeyChanged = false {
        didSet {
            if hostKeyChanged != oldValue { onLowFrequencyChange?() }
        }
    }
    var isWaitingToRetry = false {
        didSet {
            if isWaitingToRetry != oldValue { onLowFrequencyChange?() }
        }
    }
    var alertMessage = "" {
        didSet {
            if alertMessage != oldValue { onLowFrequencyChange?() }
        }
    }
    var persistenceWarning = "" {
        didSet {
            if persistenceWarning != oldValue { onLowFrequencyChange?() }
        }
    }
    var storedHistory: [HistoryChartPoint] = []
    var historyMessage = "仅记录 Mac 连接期间的数据；断线留空。"
    var loadingHistory = false
    var historyVisible = false
    var historyPeriod: HistoryPeriod = .hour
    var historyMetric: HistoryMetric = .cpu
    var legacyBroadcastEpoch: UInt64 = 0

    @ObservationIgnored var onLowFrequencyChange: (() -> Void)?

    init(server: ServerDefinition) {
        self.server = server
        self.preferences.clickThrough = false
    }
}
