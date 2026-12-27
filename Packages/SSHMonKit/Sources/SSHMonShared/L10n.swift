import Foundation

/// User-selectable display language across SSH Mon targets.
public enum AppLanguage: String, Codable, CaseIterable, Hashable, Sendable {
    case system = "system"
    case zhHans = "zh-Hans"
    case en = "en"

    public static let defaultsKey = "app.language.v1"

    public init?(storageValue: String) {
        let normalized = storageValue.trimmingCharacters(in: .whitespacesAndNewlines)
        switch normalized.lowercased() {
        case "system", "auto", "":
            self = .system
        case "zh-hans", "zhhans", "zh_cn", "zh-cn", "zh":
            self = .zhHans
        case "en", "en-us", "en_us", "en-gb", "en_gb":
            self = .en
        default:
            if normalized.lowercased().hasPrefix("zh") {
                self = .zhHans
            } else if normalized.lowercased().hasPrefix("en") {
                self = .en
            } else {
                return nil
            }
        }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = (try? container.decode(String.self)) ?? "system"
        self = Self(storageValue: raw) ?? .system
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    /// Resolves the OS-level preferred language (`zh-Hans` or `en`), reading `NSGlobalDomain`
    /// first so app-domain `AppleLanguages` overrides never mask the real system language.
    public static func resolveSystemLanguageCode(preferredLanguages: [String]? = nil) -> String {
        let candidates: [String]
        if let preferredLanguages, !preferredLanguages.isEmpty {
            candidates = preferredLanguages
        } else if let globalLangs = AirTTYDataRoot.systemPreference("AppleLanguages") as? [String],
            !globalLangs.isEmpty {
            candidates = globalLangs
        } else {
            candidates = Locale.preferredLanguages
        }

        for candidate in candidates {
            let lower = candidate.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if lower.hasPrefix("zh") {
                return "zh-Hans"
            }
            if lower.hasPrefix("en") {
                return "en"
            }
        }
        return "en"
    }

    public func resolvedLanguageCode(systemPreferredLanguages: [String]? = nil) -> String {
        switch self {
        case .system:
            return Self.resolveSystemLanguageCode(preferredLanguages: systemPreferredLanguages)
        case .zhHans:
            return "zh-Hans"
        case .en:
            return "en"
        }
    }

    public func resolvedLocale(systemPreferredLanguages: [String]? = nil) -> Locale {
        Locale(identifier: resolvedLanguageCode(systemPreferredLanguages: systemPreferredLanguages))
    }
}

/// Thread-safe cross-module localization lookup supporting instant runtime switching
/// across both `.lproj` bundles and Xcode 16 compiled `.loctable` catalogs.
public enum L10n {
    private static let missingSentinel = "__SSHMON_MISSING_KEY_7F9E2A1B__"

    private final class Storage: @unchecked Sendable {
        let lock = NSLock()
        var language: AppLanguage
        var languageCacheGeneration: UInt64 = 0
        var cachedResolvedLanguageCode: String?
        var lprojBundles: [String: Bundle?] = [:]
        var loctables: [String: [String: [String: String]]] = [:]
        var localeObserver: (any NSObjectProtocol)?

        init() {
            if AirTTYProcessKind.isXCTestHost {
                language = .zhHans
            } else if let raw = AirTTYDataRoot.process.defaults.string(forKey: AppLanguage.defaultsKey),
                      let saved = AppLanguage(storageValue: raw) {
                language = saved
            } else {
                language = .system
            }
            localeObserver = NotificationCenter.default.addObserver(
                forName: NSLocale.currentLocaleDidChangeNotification,
                object: nil,
                queue: nil
            ) { _ in
                L10n.invalidateSystemLanguageCache()
            }
        }
    }

    private static let storage = Storage()

    public static var currentLanguage: AppLanguage {
        get {
            storage.lock.lock()
            defer { storage.lock.unlock() }
            return storage.language
        }
        set {
            storage.lock.lock()
            if storage.language != newValue {
                storage.language = newValue
                storage.languageCacheGeneration &+= 1
                storage.cachedResolvedLanguageCode = nil
            }
            storage.lock.unlock()
        }
    }

    /// Invalidates the cached OS-level language resolution (also triggered automatically on
    /// `NSLocale.currentLocaleDidChangeNotification`).
    public static func invalidateSystemLanguageCache() {
        storage.lock.lock()
        storage.languageCacheGeneration &+= 1
        storage.cachedResolvedLanguageCode = nil
        storage.lock.unlock()
    }

    public static var resolvedLanguageCode: String {
        storage.lock.lock()
        if let cached = storage.cachedResolvedLanguageCode {
            storage.lock.unlock()
            return cached
        }
        let language = storage.language
        let generation = storage.languageCacheGeneration
        storage.lock.unlock()

        let resolved = language.resolvedLanguageCode()

        storage.lock.lock()
        if storage.languageCacheGeneration == generation {
            storage.cachedResolvedLanguageCode = resolved
        }
        storage.lock.unlock()
        return resolved
    }

    public static var resolvedLocale: Locale {
        Locale(identifier: resolvedLanguageCode)
    }

    public static func localizedBundle(for languageCode: String, in baseBundle: Bundle = .main) -> Bundle? {
        let cacheKey = "\(baseBundle.bundlePath)::\(languageCode)"
        storage.lock.lock()
        if let cached = storage.lprojBundles[cacheKey] {
            storage.lock.unlock()
            return cached
        }
        storage.lock.unlock()

        let candidates: [String] = switch languageCode {
        case "zh-Hans":
            ["zh-Hans", "zh_CN", "zh"]
        case "en":
            ["en", "Base"]
        default:
            [languageCode]
        }

        var resolved: Bundle?
        for tag in candidates {
            if let path = baseBundle.path(forResource: tag, ofType: "lproj"),
               let subBundle = Bundle(path: path) {
                resolved = subBundle
                break
            }
        }

        storage.lock.lock()
        storage.lprojBundles[cacheKey] = resolved
        storage.lock.unlock()
        return resolved
    }

    public static func tr(
        _ key: String,
        table: String? = nil,
        bundle: Bundle = .main,
        languageCode: String? = nil
    ) -> String {
        guard !key.isEmpty else { return key }
        let code = languageCode ?? resolvedLanguageCode

        if let subBundle = localizedBundle(for: code, in: bundle) {
            let localized = subBundle.localizedString(forKey: key, value: missingSentinel, table: table)
            if localized != missingSentinel {
                return localized
            }
        }

        let tableMap = cachedLoctable(named: table ?? "Localizable", in: bundle)
        if let dict = tableMap[code] ?? (code == "zh-Hans" ? tableMap["zh_CN"] : nil),
           let value = dict[key] {
            return value
        }

        return key
    }

    public static func format(
        _ key: String,
        _ arguments: CVarArg...,
        table: String? = nil,
        bundle: Bundle = .main,
        languageCode: String? = nil
    ) -> String {
        formatArguments(key, arguments: arguments, table: table, bundle: bundle, languageCode: languageCode)
    }

    public static func formatArguments(
        _ key: String,
        arguments: [CVarArg],
        table: String? = nil,
        bundle: Bundle = .main,
        languageCode: String? = nil
    ) -> String {
        let code = languageCode ?? resolvedLanguageCode
        let template = tr(key, table: table, bundle: bundle, languageCode: code)
        guard !arguments.isEmpty else { return template }
        return String(format: template, locale: Locale(identifier: code), arguments: arguments)
    }

    private static func cachedLoctable(named tableName: String, in bundle: Bundle) -> [String: [String: String]] {
        let cacheKey = "\(bundle.bundlePath)::\(tableName)"
        storage.lock.lock()
        if let cached = storage.loctables[cacheKey] {
            storage.lock.unlock()
            return cached
        }
        storage.lock.unlock()

        var parsed: [String: [String: String]] = [:]
        if let url = bundle.url(forResource: tableName, withExtension: "loctable"),
           let raw = NSDictionary(contentsOf: url) as? [String: Any] {
            for (lang, entry) in raw {
                guard let dict = entry as? [String: Any] else { continue }
                var stringMap: [String: String] = [:]
                for (k, v) in dict {
                    if let str = v as? String {
                        stringMap[k] = str
                    }
                }
                if !stringMap.isEmpty {
                    parsed[lang] = stringMap
                }
            }
        }

        storage.lock.lock()
        storage.loctables[cacheKey] = parsed
        storage.lock.unlock()
        return parsed
    }
}
