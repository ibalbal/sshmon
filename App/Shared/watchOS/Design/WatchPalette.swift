import SwiftUI
import SSHMonShared

enum WatchPalette {
    static let surface = Color(red: 0.082, green: 0.090, blue: 0.106)
    static let card = Color(red: 0.082, green: 0.090, blue: 0.106)
    static let attentionCard = Color(red: 0.082, green: 0.090, blue: 0.106)
    static let chip = Color(red: 0.11, green: 0.122, blue: 0.14)
    static let text = Color(red: 0.957, green: 0.961, blue: 0.969)
    static let secondary = Color(red: 0.545, green: 0.573, blue: 0.620)
    static let accent = Color(red: 0.79, green: 0.93, blue: 0.42)
    static let opsBlue = Color(red: 0.145, green: 0.388, blue: 0.922)
    static let opsBlueText = Color(red: 0.376, green: 0.647, blue: 0.980)
    static let opsGreen = Color(red: 0.204, green: 0.827, blue: 0.600)
    static let accentInk = Color(red: 0.055, green: 0.078, blue: 0.0)
    static let flow = Color(red: 0.53, green: 0.80, blue: 0.82)
    static let memory = Color(red: 0.76, green: 0.83, blue: 0.88)
    static let memoryBlue = Color(red: 0.376, green: 0.647, blue: 0.980)
    static let warning = Color(red: 0.961, green: 0.620, blue: 0.043)
    static let critical = Color(red: 0.973, green: 0.443, blue: 0.443)
    static let track = Color.white.opacity(0.10)
    static let line = Color.white.opacity(0.14)

    static func resource(_ value: Double?, primary: Bool = false, stale: Bool = false) -> Color {
        if stale { return secondary }
        if (value ?? 0) >= 90 { return warning }
        return primary ? accent : text
    }

    static func ringColor(_ value: Double?, stale: Bool = false) -> Color {
        if stale { return secondary }
        guard let value, value.isFinite else { return secondary }
        return value >= 90 ? warning : accent
    }

    static func vitalsBarColor(_ value: Double?, primaryTint: Color = opsBlueText, stale: Bool = false) -> Color {
        if stale { return secondary }
        guard let value, value.isFinite else { return secondary }
        return value >= 90 ? warning : primaryTint
    }
}
