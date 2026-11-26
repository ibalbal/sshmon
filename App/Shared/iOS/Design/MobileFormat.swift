import Foundation

public enum MobileFormat {
    public static func percent(_ value: Double?, decimals: Int = 0) -> String {
        guard let value, value.isFinite else { return "—" }
        return String(format: "%.\(decimals)f%%", value)
    }

    public static func numberPart(_ value: Double?, decimals: Int = 1) -> String {
        guard let value, value.isFinite else { return "—" }
        return String(format: "%.\(decimals)f", value)
    }

    public static func rate(_ bytesPerSecond: Double?, compact: Bool = false) -> String {
        guard var v = bytesPerSecond, v.isFinite, v >= 0 else { return "—" }
        let units = compact ? ["B/s", "K/s", "M/s", "G/s"] : ["B/s", "KB/s", "MB/s", "GB/s"]
        var idx = 0
        while v >= 1000 && idx < units.count - 1 {
            v /= 1000
            idx += 1
        }
        if idx == 0 || v >= 100 {
            return String(format: "%.0f %@", v, units[idx])
        }
        return String(format: "%.1f %@", v, units[idx])
    }

    public static func bytes(_ count: UInt64?, compact: Bool = false) -> String {
        guard let count else { return "—" }
        var v = Double(count)
        let units = compact ? ["B", "K", "M", "G", "T"] : ["B", "KiB", "MiB", "GiB", "TiB"]
        var idx = 0
        while v >= 1024 && idx < units.count - 1 {
            v /= 1024
            idx += 1
        }
        if idx == 0 { return String(format: "%.0f %@", v, units[idx]) }
        return String(format: v >= 100 ? "%.0f %@" : "%.1f %@", v, units[idx])
    }

    public static func temperature(_ celsius: Double?) -> String {
        guard let celsius, celsius.isFinite else { return "—" }
        return String(format: "%.0f°C", celsius)
    }

    public static func uptime(_ seconds: Double?) -> String {
        // `isFinite` guard: `Int(.infinity)` would trap.
        guard let seconds, seconds.isFinite, seconds > 0 else { return "—" }
        let total = Int(seconds)
        let days = total / 86_400
        let hours = (total % 86_400) / 3_600
        let mins = (total % 3_600) / 60
        if days > 0 { return "Up \(days)d \(hours)h" }
        if hours > 0 { return "Up \(hours)h \(mins)m" }
        return "Up \(max(1, mins))m"
    }

    public static func clockTime(_ date: Date?) -> String {
        guard let date else { return "未采样" }
        return date.formatted(.dateTime.hour(.twoDigits(amPM: .omitted)).minute(.twoDigits).second(.twoDigits))
    }

    public static func shortTime(_ date: Date?) -> String {
        guard let date else { return "—" }
        return date.formatted(.dateTime.hour(.twoDigits(amPM: .omitted)).minute(.twoDigits))
    }

    public static func relativeAge(_ date: Date?, now: Date = Date()) -> String {
        guard let date else { return "未采样" }
        let delta = max(0, Int(now.timeIntervalSince(date)))
        if delta < 5 { return "刚刚" }
        if delta < 60 { return "\(delta)s 前" }
        if delta < 3600 { return "\(delta / 60)m 前" }
        return shortTime(date)
    }
}
