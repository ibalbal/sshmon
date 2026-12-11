import Foundation
import SSHMonCore
import SSHMonShared

struct AirTTYConnectionPromptText {
    let locale: Locale

    private var languageCode: String {
        AppLanguage.resolveSystemLanguageCode(preferredLanguages: [locale.identifier])
    }

    func callAsFunction(_ key: String, _ arguments: CVarArg...) -> String {
        AirTTYConnectionText.string(key, arguments: arguments, languageCode: languageCode)
    }

    func denialMessage(_ reason: AirTTYDenyReason, detail: AirTTYDenyDetail?, timeZone: TimeZone) -> String {
        AirTTYConnectionText.denialMessage(
            reason, detail: detail, languageCode: languageCode, locale: locale, timeZone: timeZone
        )
    }
}
