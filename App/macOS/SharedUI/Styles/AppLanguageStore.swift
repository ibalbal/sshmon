import AppKit
import Observation
import SwiftUI
import SSHMonShared

typealias AppLanguage = SSHMonShared.AppLanguage

/// Single source of truth for macOS display language (`system` / `zh-Hans` / `en`).
/// Updates SwiftUI `\.locale` across all hosted windows and notifies AppKit menus live without restart.
@MainActor
@Observable
final class AppLanguageStore {
    static let shared = AppLanguageStore(defaults: AirTTYDataRoot.process.defaults)
    static let key = AppLanguage.defaultsKey
    static let didChangeNotification = Notification.Name("SSHMonAppLanguageDidChange")

    private(set) var value: AppLanguage
    private(set) var resolvedLanguageCode: String
    private let persists: Bool
    @ObservationIgnored private let defaults: AirTTYPreferences

    init(defaults: AirTTYPreferences, persists: Bool? = nil) {
        let isTest = AirTTYProcessKind.isXCTestHost
        self.defaults = defaults
        let shouldPersist = persists ?? (!SSHMonMacApp.demoMode && !CommandLine.arguments.contains("--render-settings") && !isTest)
        self.persists = shouldPersist

        let initial: AppLanguage
        if isTest && persists == nil {
            initial = .zhHans
        } else if shouldPersist,
                  let saved = defaults.string(forKey: Self.key).flatMap(AppLanguage.init(storageValue:)) {
            initial = saved
        } else {
            initial = .system
        }

        let initialCode = initial.resolvedLanguageCode()
        self.value = initial
        self.resolvedLanguageCode = initialCode
        L10n.currentLanguage = initial
        if shouldPersist {
            Self.syncAppleLanguages(for: initial, in: defaults)
        }
    }

    var resolvedLocale: Locale {
        Locale(identifier: resolvedLanguageCode)
    }

    var isEnglish: Bool {
        resolvedLanguageCode == "en"
    }

    func set(_ next: AppLanguage) {
        let nextCode = next.resolvedLanguageCode()
        let changed = (next != value) || (nextCode != resolvedLanguageCode)
        value = next
        resolvedLanguageCode = nextCode
        L10n.currentLanguage = next
        if persists {
            defaults.set(next.rawValue, forKey: Self.key)
            Self.syncAppleLanguages(for: next, in: defaults)
        }
        if changed {
            NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
        }
    }

    func refreshSystemLanguageIfNeeded() {
        guard value == .system else { return }
        let nextCode = AppLanguage.system.resolvedLanguageCode()
        guard nextCode != resolvedLanguageCode else { return }
        resolvedLanguageCode = nextCode
        NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
    }

    func localizedBundle(in baseBundle: Bundle = .main) -> Bundle {
        let code = resolvedLanguageCode
        return L10n.localizedBundle(for: code, in: baseBundle) ?? baseBundle
    }

    func tr(_ key: String, table: String? = nil, in bundle: Bundle = .main) -> String {
        let code = resolvedLanguageCode
        return L10n.tr(key, table: table, bundle: bundle, languageCode: code)
    }

    func trFormat(_ key: String, _ arguments: CVarArg..., table: String? = nil, in bundle: Bundle = .main) -> String {
        let code = resolvedLanguageCode
        return L10n.formatArguments(key, arguments: arguments, table: table, bundle: bundle, languageCode: code)
    }

    private static func syncAppleLanguages(for language: AppLanguage, in defaults: AirTTYPreferences) {
        switch language {
        case .system:
            defaults.removeObject(forKey: "AppleLanguages")
        case .zhHans:
            defaults.set(["zh-Hans", "en"], forKey: "AppleLanguages")
        case .en:
            defaults.set(["en", "zh-Hans"], forKey: "AppleLanguages")
        }
    }
}

/// Reactive root wrapper that injects `AppLanguageStore.shared.resolvedLocale` into any hosted SwiftUI hierarchy.
struct AppLanguageHostedView<Content: View>: View {
    let content: Content
    var store: AppLanguageStore = .shared

    var body: some View {
        content.environment(\.locale, store.resolvedLocale)
    }
}

extension View {
    func withAppLanguageEnvironment() -> AppLanguageHostedView<Self> {
        AppLanguageHostedView(content: self)
    }
}
