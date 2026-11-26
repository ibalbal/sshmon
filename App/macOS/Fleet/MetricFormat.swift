import Foundation

func cleanLabel(_ text: String) -> String {
    String(text.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }.prefix(200))
}

// Explicit units keep memory and capacity readings independent of host locale.
enum MetricFormat {
    static func percent(_ value: Double?) -> String {
        guard let value, value.isFinite else { return "—" }
        return String(format: "%.1f%%", locale: Locale(identifier: "en_US_POSIX"), value)
    }
    static func bytes(_ value: UInt64?) -> String {
        guard let value else { return "—" }
        return size(Double(value), binary: true)
    }
    static func rate(_ value: Double?) -> String {
        guard let value, value.isFinite, value >= 0 else { return "—" }
        return size(value, binary: false) + "/s"
    }
    private static func size(_ value: Double, binary: Bool) -> String {
        let base = binary ? 1024.0 : 1000.0
        let units = binary ? ["B", "KiB", "MiB", "GiB", "TiB", "PiB"] : ["B", "KB", "MB", "GB", "TB", "PB"]
        var amount = value; var index = 0
        while amount >= base && index < units.count - 1 { amount /= base; index += 1 }
        let format = index == 0 || amount >= 100 ? "%.0f %@" : "%.1f %@"
        return String(format: format, locale: Locale(identifier: "en_US_POSIX"), amount, units[index])
    }
}
