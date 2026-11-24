import Foundation
import Observation
import SSHMonCore

enum ObservationMigrationSwitch {
    static let defaultsKey = "debug.observable.v1"

    static var isFineGrainedEnabled: Bool {
        if let value = UserDefaults.standard.object(forKey: defaultsKey) as? Bool {
            return value
        }
        return true
    }
}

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

/// High-frequency 1 Hz metric snapshot and rolling sparkline series.
/// Only detail panels, mini cards, and active telemetry strips subscribe to these fields.
@MainActor
@Observable
final class HostTelemetry {
    var snapshot: LinuxMetricsSnapshot?
    var lastChecked: Date?
    var cpuHistory: [MetricPoint] = []
    var memoryHistory: [MetricPoint] = []
    var uploadHistory: [MetricPoint] = []
    var downloadHistory: [MetricPoint] = []
    var diskReadHistory: [MetricPoint] = []
    var diskWriteHistory: [MetricPoint] = []
    var networkName: String?
    var diskID: String?
    var volumeID: String?
    var temperatureID: String?
    var demoMaximum = false
}

/// Observable tab-level activity, title, unread badge, directory, and RTT state for an `SSHTerminalSession`.
/// Isolates `TerminalTabChip` and `SSHLightningStatusIndicator` from viewport scrolling, text selection, and layout geometry.
@MainActor
@Observable
final class TerminalTabState {
    var status: SSHTerminalSession.Status = .idle
    var message = ""
    var remoteDirectory = ""
    var fullRemoteDirectory = ""
    var oscPromptDirectory = ""
    var bellActive = false
    var activeCommand = ""
    var isStreamingOutput = false
    var inAlternateScreen = false
    var hasUnreadOutput = false
    var hasCompletedUnreadTask = false
    var enteredInteractiveCLISession = false
    var foregroundMode: SSHTerminalSession.ForegroundContextMode = .shellPrompt
    var oscTitleHint: SSHTerminalSession.OSCTitleActivityHint = .none
    var oscProgressBusy = false
    var latencyMilliseconds: Int?
    var meshLinkType: MeshLinkType = .disconnected
}
