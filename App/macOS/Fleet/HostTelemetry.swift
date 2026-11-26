import Foundation
import Observation
import SSHMonCore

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
