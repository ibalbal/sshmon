import Foundation
import SSHMonShared

enum WatchFormat {
    static func percent(_ value: Double?) -> String {
        guard let value, value.isFinite else { return "—" }
        return String(format: "%.0f%%", value)
    }
    static func rate(_ value: Double?, compact: Bool = false) -> String {
        guard var value, value.isFinite, value >= 0 else { return "—" }
        let units = compact ? ["B/s", "K/s", "M/s", "G/s", "T/s"] : ["B/s", "KB/s", "MB/s", "GB/s", "TB/s"]
        var index = 0
        while value >= 1000, index < units.count - 1 { value /= 1000; index += 1 }
        return String(format: value >= 100 || index == 0 ? "%.0f%@" : "%.1f%@", value, units[index])
    }
    static func time(_ date: Date?) -> String {
        date?.formatted(.dateTime.hour(.twoDigits(amPM: .omitted)).minute(.twoDigits)) ?? "未采样"
    }
}
