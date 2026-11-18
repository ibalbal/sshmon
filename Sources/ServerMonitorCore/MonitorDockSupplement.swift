import Foundation

/// The compact dock uses fresh CPU temperature when available, otherwise the
/// age/state of the basic sample. A slow sensor must not hide a broken stream.
public enum MonitorDockSupplement: Equatable, Sendable {
    case temperature(Double)
    case sampled(seconds: Int)
    case stale
    case connecting
    case disconnected
    case waiting

    public static func resolve(isMonitoring: Bool, connecting: Bool, lastSampleAt: Date?,
                               temperature: LinuxTemperature?, temperatureStatus: LinuxModuleStatus?,
                               now: Date) -> Self {
        if connecting { return .connecting }
        guard isMonitoring else { return .disconnected }
        guard let lastSampleAt else { return .waiting }
        let age = now.timeIntervalSince(lastSampleAt)
        // TimelineView's tick may precede a just-arrived sample by milliseconds.
        guard age.isFinite, age >= -2 else { return .waiting }
        guard age <= 6 else { return .stale }
        if let temperature, temperature.isCPUCandidate, temperature.celsius.isFinite,
           let status = temperatureStatus, status.availability == .available,
           let sampledAt = status.sampledAt {
            let sensorAge = now.timeIntervalSince(sampledAt)
            if sensorAge.isFinite, (-2...20).contains(sensorAge) { return .temperature(temperature.celsius) }
        }
        return .sampled(seconds: Int(max(0, age)))
    }
}
