import Foundation

// MARK: - RemoteTerminalOptions Strict Allowlist (`ACC-00-interface.md §2.5`)

/// Strict allowlist of terminal launch options accepted on remote PTY creation (`§2.5`).
/// Rejects unknown/duplicate keys, JSON nulls, and explicit empty/invalid locale strings.
public struct RemoteTerminalOptions: Codable, Hashable, Equatable, Sendable {
    public static let defaultTerm = "xterm-256color"
    public static let maxLocaleLength = 32

    public var term: String?
    public var colorTerm: String?
    public var lang: String?
    public var lcCType: String?
    public var lcAll: String?
    public var lcMessages: String?
    public var lcCollate: String?
    public var lcTime: String?
    public var lcNumeric: String?

    public init(
        term: String? = nil,
        colorTerm: String? = nil,
        lang: String? = nil,
        lcCType: String? = nil,
        lcAll: String? = nil,
        lcMessages: String? = nil,
        lcCollate: String? = nil,
        lcTime: String? = nil,
        lcNumeric: String? = nil
    ) {
        self.term = term
        self.colorTerm = colorTerm
        self.lang = lang
        self.lcCType = lcCType
        self.lcAll = lcAll
        self.lcMessages = lcMessages
        self.lcCollate = lcCollate
        self.lcTime = lcTime
        self.lcNumeric = lcNumeric
    }

    public var effectiveTerm: String {
        if let term, !term.isEmpty { return term }
        return Self.defaultTerm
    }

    public static func isValidTerm(_ value: String) -> Bool {
        let bytes = value.utf8
        guard (1...64).contains(bytes.count) else { return false }
        return bytes.allSatisfy { b in
            (0x41...0x5A).contains(b) || (0x61...0x7A).contains(b) || (0x30...0x39).contains(b)
                || b == 0x5F || b == 0x2E || b == 0x2B || b == 0x2D // _ . + -
        }
    }

    /// Enforces `^[A-Za-z]{2,3}(_[A-Za-z]{2})?\.(UTF-8|utf8)$` or `^(C|POSIX)\.UTF-8$` with length <= 32 (`§2.5`).
    public static func isValidUTF8Locale(_ value: String) -> Bool {
        let byteCount = value.utf8.count
        guard byteCount > 0, byteCount <= maxLocaleLength else { return false }
        if value == "C.UTF-8" || value == "POSIX.UTF-8" {
            return true
        }
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return false }
        let suffix = parts[1]
        guard suffix == "UTF-8" || suffix == "utf8" else { return false }
        let localeParts = parts[0].split(separator: "_", omittingEmptySubsequences: false)
        guard (1...2).contains(localeParts.count) else { return false }
        let langPart = localeParts[0]
        guard (2...3).contains(langPart.utf8.count), langPart.utf8.allSatisfy(isASCIILetter) else {
            return false
        }
        if localeParts.count == 2 {
            let regionPart = localeParts[1]
            guard regionPart.utf8.count == 2, regionPart.utf8.allSatisfy(isASCIILetter) else {
                return false
            }
        }
        return true
    }

    private static func isASCIILetter(_ byte: UInt8) -> Bool {
        (0x41...0x5A).contains(byte) || (0x61...0x7A).contains(byte)
    }

    public func validate() throws {
        if let term, !term.isEmpty, !Self.isValidTerm(term) {
            throw ACCContractError.invalidValue(field: "remoteTerminalOptions.term", reason: "invalid term \"\(term)\"")
        }
        if let colorTerm, !colorTerm.isEmpty {
            guard colorTerm == "truecolor" || colorTerm == "24bit" else {
                throw ACCContractError.invalidValue(field: "remoteTerminalOptions.colorterm", reason: "invalid colorterm \"\(colorTerm)\"")
            }
        }
        let locales: [(String, String?)] = [
            ("lang", lang), ("lc_ctype", lcCType), ("lc_all", lcAll),
            ("lc_messages", lcMessages), ("lc_collate", lcCollate),
            ("lc_time", lcTime), ("lc_numeric", lcNumeric),
        ]
        for (name, val) in locales {
            if let val, !val.isEmpty, !Self.isValidUTF8Locale(val) {
                throw ACCContractError.invalidValue(field: "remoteTerminalOptions.\(name)", reason: "invalid UTF-8 locale \"\(val)\"")
            }
        }
    }

    public func toEnvironmentMap() throws -> [String: String] {
        try validate()
        var env: [String: String] = ["TERM": effectiveTerm]
        if let colorTerm, !colorTerm.isEmpty { env["COLORTERM"] = colorTerm }
        if let lang, !lang.isEmpty { env["LANG"] = lang }
        if let lcCType, !lcCType.isEmpty { env["LC_CTYPE"] = lcCType }
        if let lcAll, !lcAll.isEmpty { env["LC_ALL"] = lcAll }
        if let lcMessages, !lcMessages.isEmpty { env["LC_MESSAGES"] = lcMessages }
        if let lcCollate, !lcCollate.isEmpty { env["LC_COLLATE"] = lcCollate }
        if let lcTime, !lcTime.isEmpty { env["LC_TIME"] = lcTime }
        if let lcNumeric, !lcNumeric.isEmpty { env["LC_NUMERIC"] = lcNumeric }
        return env
    }

    /// Strict raw-JSON decoder catching duplicate JSON keys, trailing tokens, nulls, and invalid/empty locales.
    public static func decodeStrict(from data: Data) throws -> RemoteTerminalOptions {
        _ = try ACCStrictJSONScanner.parseTopLevelObject(data)
        return try AirTTYConnectionJSON.makeDecoder().decode(RemoteTerminalOptions.self, from: data)
    }

    private enum CodingKeys: String, CodingKey {
        case term
        case colorTerm = "colorterm"
        case lang
        case lcCType = "lc_ctype"
        case lcAll = "lc_all"
        case lcMessages = "lc_messages"
        case lcCollate = "lc_collate"
        case lcTime = "lc_time"
        case lcNumeric = "lc_numeric"
    }

    private static let allowedKeys: Set<String> = [
        "term", "colorterm", "lang", "lc_ctype", "lc_all",
        "lc_messages", "lc_collate", "lc_time", "lc_numeric",
    ]

    public init(from decoder: Decoder) throws {
        let raw = try ACCStrictCoding.rejectUnknownKeys(in: decoder, allowed: Self.allowedKeys)
        let presentKeys = Set(raw.allKeys.map(\.stringValue))
        for key in raw.allKeys {
            if try raw.decodeNil(forKey: key) {
                throw ACCContractError.nullField(field: key.stringValue, context: "remoteTerminalOptions")
            }
        }
        let container = try decoder.container(keyedBy: CodingKeys.self)
        term = try container.decodeIfPresent(String.self, forKey: .term)
        colorTerm = try container.decodeIfPresent(String.self, forKey: .colorTerm)
        lang = try container.decodeIfPresent(String.self, forKey: .lang)
        lcCType = try container.decodeIfPresent(String.self, forKey: .lcCType)
        lcAll = try container.decodeIfPresent(String.self, forKey: .lcAll)
        lcMessages = try container.decodeIfPresent(String.self, forKey: .lcMessages)
        lcCollate = try container.decodeIfPresent(String.self, forKey: .lcCollate)
        lcTime = try container.decodeIfPresent(String.self, forKey: .lcTime)
        lcNumeric = try container.decodeIfPresent(String.self, forKey: .lcNumeric)

        let presentLocales: [(String, String?)] = [
            ("lang", lang), ("lc_ctype", lcCType), ("lc_all", lcAll),
            ("lc_messages", lcMessages), ("lc_collate", lcCollate),
            ("lc_time", lcTime), ("lc_numeric", lcNumeric),
        ]
        for (name, val) in presentLocales where presentKeys.contains(name) {
            guard let val, Self.isValidUTF8Locale(val) else {
                throw ACCContractError.invalidValue(field: "remoteTerminalOptions.\(name)", reason: "invalid UTF-8 locale \"\(val ?? "")\"")
            }
        }
        try validate()
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        if let term, !term.isEmpty { try container.encode(term, forKey: .term) }
        if let colorTerm, !colorTerm.isEmpty { try container.encode(colorTerm, forKey: .colorTerm) }
        if let lang, !lang.isEmpty { try container.encode(lang, forKey: .lang) }
        if let lcCType, !lcCType.isEmpty { try container.encode(lcCType, forKey: .lcCType) }
        if let lcAll, !lcAll.isEmpty { try container.encode(lcAll, forKey: .lcAll) }
        if let lcMessages, !lcMessages.isEmpty { try container.encode(lcMessages, forKey: .lcMessages) }
        if let lcCollate, !lcCollate.isEmpty { try container.encode(lcCollate, forKey: .lcCollate) }
        if let lcTime, !lcTime.isEmpty { try container.encode(lcTime, forKey: .lcTime) }
        if let lcNumeric, !lcNumeric.isEmpty { try container.encode(lcNumeric, forKey: .lcNumeric) }
    }
}
