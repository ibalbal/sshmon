import Foundation
import SSHMonShared

public enum AirTTYConnectionText {
    public static func string(_ key: String, _ arguments: CVarArg...) -> String {
        string(key, arguments: arguments, languageCode: L10n.resolvedLanguageCode)
    }

    public static func string(_ key: String, arguments: [CVarArg], languageCode: String) -> String {
        L10n.formatArguments(
            key, arguments: arguments, table: "ConnectionPrompts",
            bundle: .module, languageCode: languageCode
        )
    }

    public static func denialMessage(
        _ reason: AirTTYDenyReason,
        detail: AirTTYDenyDetail? = nil,
        languageCode: String = L10n.resolvedLanguageCode,
        locale: Locale = L10n.resolvedLocale,
        timeZone: TimeZone = .current
    ) -> String {
        let date: Date?
        switch reason {
        case .revoked: date = detail?.revokedAt
        case .expired: date = detail?.expiresAt
        default: date = nil
        }
        guard let date else {
            return string("denial.\(reason.rawValue)", arguments: [], languageCode: languageCode)
        }
        let style = Date.FormatStyle(
            date: .abbreviated, time: .shortened, locale: locale, timeZone: timeZone
        ).timeZone(.specificName(.short))
        return string("denial.\(reason.rawValue)At", arguments: [date.formatted(style)], languageCode: languageCode)
    }
}
