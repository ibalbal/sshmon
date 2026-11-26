import Foundation

enum WidgetMetricFormatter {
    static func percent(_ value: Double?) -> String {
        guard let value, value.isFinite else { return "—" }
        return String(format: "%.0f%%", value)
    }

    static func rate(_ value: Double?, compact: Bool = false) -> String {
        guard var current = value, current.isFinite, current >= 0 else { return "—" }
        let units = compact ? ["B/s", "K/s", "M/s", "G/s"] : ["B/s", "KB/s", "MB/s", "GB/s"]
        var unitIndex = 0
        while current >= 1_000 && unitIndex < units.count - 1 {
            current /= 1_000
            unitIndex += 1
        }
        if unitIndex == 0 || current >= 100 {
            return String(format: compact ? "%.0f%@" : "%.0f %@", current, units[unitIndex])
        }
        return String(format: compact ? "%.1f%@" : "%.1f %@", current, units[unitIndex])
    }

    static func temperatureText(_ celsius: Double?) -> String? {
        guard let celsius, celsius.isFinite else { return nil }
        return String(format: "%.0f °C", celsius)
    }
}
