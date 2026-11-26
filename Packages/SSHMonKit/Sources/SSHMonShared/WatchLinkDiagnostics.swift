import Foundation

/// Unified WatchConnectivity state machine shared by iOS and watchOS `WatchLink` singletons.
public enum WatchLinkState: String, Codable, Equatable, Sendable {
    case inactive
    case notPaired
    case appNotInstalled
    case backgroundOnly
    case reachable

    public var iosSummary: String {
        switch self {
        case .inactive: return "等待连接"
        case .notPaired: return "未配对手表"
        case .appNotInstalled: return "未安装手表应用"
        case .backgroundOnly: return "后台上下文同步"
        case .reachable: return "蓝牙直连可达"
        }
    }

    public var watchSummary: String {
        switch self {
        case .inactive: return "等待连接"
        case .notPaired: return "未配对 iPhone"
        case .appNotInstalled: return "等待安装手机端 SSH Mon"
        case .backgroundOnly: return "待机"
        case .reachable: return "iPhone 蓝牙可达"
        }
    }
}

/// Cross-platform WatchConnectivity diagnostics snapshot shared by iOS and watchOS settings pages.
public struct WatchLinkDiagnostics: Equatable, Sendable {
    public enum Platform: String, Codable, Equatable, Sendable {
        case ios
        case watch
    }

    public enum ActivationState: String, Codable, Equatable, Sendable {
        case notSupported
        case notActivated
        case inactive
        case activated

        public var label: String {
            switch self {
            case .notSupported: return "不支持 (notSupported)"
            case .notActivated: return "未激活 (notActivated)"
            case .inactive: return "非活跃 (inactive)"
            case .activated: return "已激活 (activated)"
            }
        }

        public var shortLabel: String {
            switch self {
            case .notSupported: return "不支持"
            case .notActivated: return "未激活"
            case .inactive: return "非活跃"
            case .activated: return "已激活"
            }
        }
    }

    public struct RecordedError: Equatable, Sendable {
        public var domain: String
        public var code: Int
        public var message: String
        public var recordedAt: Date

        public init(domain: String, code: Int, message: String, recordedAt: Date = Date()) {
            self.domain = domain
            self.code = code
            self.message = message
            self.recordedAt = recordedAt
        }

        public init(error: any Error, recordedAt: Date = Date()) {
            let nsError = error as NSError
            self.domain = nsError.domain
            self.code = nsError.code
            self.message = nsError.localizedDescription
            self.recordedAt = recordedAt
        }

        public var summary: String {
            "\(domain) (\(code)): \(message)"
        }
    }

    public var platform: Platform
    public var activationState: ActivationState
    public var isPaired: Bool?
    public var isWatchAppInstalled: Bool?
    public var isCompanionAppInstalled: Bool?
    public var isReachable: Bool
    public var isComplicationEnabled: Bool?
    public var bundleID: String
    public var companionBundleID: String?
    public var outstandingUserInfoTransfers: Int
    public var lastContextSentAt: Date?
    public var lastContextReceivedAt: Date?
    public var lastUserInfoSentAt: Date?
    public var lastUserInfoReceivedAt: Date?
    public var lastComplicationSentAt: Date?
    public var lastMessageSentAt: Date?
    public var lastMessageReceivedAt: Date?
    public var lastError: RecordedError?

    public init(
        platform: Platform,
        activationState: ActivationState = .notActivated,
        isPaired: Bool? = nil,
        isWatchAppInstalled: Bool? = nil,
        isCompanionAppInstalled: Bool? = nil,
        isReachable: Bool = false,
        isComplicationEnabled: Bool? = nil,
        bundleID: String = "",
        companionBundleID: String? = nil,
        outstandingUserInfoTransfers: Int = 0,
        lastContextSentAt: Date? = nil,
        lastContextReceivedAt: Date? = nil,
        lastUserInfoSentAt: Date? = nil,
        lastUserInfoReceivedAt: Date? = nil,
        lastComplicationSentAt: Date? = nil,
        lastMessageSentAt: Date? = nil,
        lastMessageReceivedAt: Date? = nil,
        lastError: RecordedError? = nil
    ) {
        self.platform = platform
        self.activationState = activationState
        self.isPaired = isPaired
        self.isWatchAppInstalled = isWatchAppInstalled
        self.isCompanionAppInstalled = isCompanionAppInstalled
        self.isReachable = isReachable
        self.isComplicationEnabled = isComplicationEnabled
        self.bundleID = bundleID
        self.companionBundleID = companionBundleID
        self.outstandingUserInfoTransfers = outstandingUserInfoTransfers
        self.lastContextSentAt = lastContextSentAt
        self.lastContextReceivedAt = lastContextReceivedAt
        self.lastUserInfoSentAt = lastUserInfoSentAt
        self.lastUserInfoReceivedAt = lastUserInfoReceivedAt
        self.lastComplicationSentAt = lastComplicationSentAt
        self.lastMessageSentAt = lastMessageSentAt
        self.lastMessageReceivedAt = lastMessageReceivedAt
        self.lastError = lastError
    }

    private static func formatTimestamp(_ date: Date?) -> String {
        guard let date else { return "—" }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }

    private static func formatBool(_ value: Bool?) -> String {
        guard let value else { return "—" }
        return value ? "是 (true)" : "否 (false)"
    }

    public func formattedReport() -> String {
        var lines: [String] = [
            "SSH Mon WatchLink Diagnostics (\(platform.rawValue))",
            "activationState: \(activationState.label)",
        ]
        if platform == .ios {
            lines.append("isPaired: \(Self.formatBool(isPaired))")
            lines.append("isWatchAppInstalled: \(Self.formatBool(isWatchAppInstalled))")
            lines.append("isComplicationEnabled: \(Self.formatBool(isComplicationEnabled))")
        } else {
            lines.append("isCompanionAppInstalled: \(Self.formatBool(isCompanionAppInstalled))")
        }
        lines.append("isReachable: \(Self.formatBool(isReachable))")
        lines.append("bundleID: \(bundleID.isEmpty ? "—" : bundleID)")
        if platform == .watch {
            let companion = (companionBundleID?.isEmpty == false) ? companionBundleID! : "—"
            lines.append("companionBundleID: \(companion)")
        }
        lines.append("outstandingUserInfoTransfers: \(outstandingUserInfoTransfers)")
        lines.append("lastContextSentAt: \(Self.formatTimestamp(lastContextSentAt))")
        lines.append("lastContextReceivedAt: \(Self.formatTimestamp(lastContextReceivedAt))")
        lines.append("lastUserInfoSentAt: \(Self.formatTimestamp(lastUserInfoSentAt))")
        lines.append("lastUserInfoReceivedAt: \(Self.formatTimestamp(lastUserInfoReceivedAt))")
        if platform == .ios {
            lines.append("lastComplicationSentAt: \(Self.formatTimestamp(lastComplicationSentAt))")
        }
        lines.append("lastMessageSentAt: \(Self.formatTimestamp(lastMessageSentAt))")
        lines.append("lastMessageReceivedAt: \(Self.formatTimestamp(lastMessageReceivedAt))")
        if let lastError {
            lines.append("lastWCError: \(lastError.summary) @ \(Self.formatTimestamp(lastError.recordedAt))")
        } else {
            lines.append("lastWCError: 无")
        }
        return lines.joined(separator: "\n")
    }
}

/// Bounded, single-request HTTP protocol for the opt-in LAN bridge.
public enum WatchBridgeRequest {
    public static let maximumHeaderBytes = 8_192
    public static func status(header: Data, token: String) -> Int {
        guard header.count <= maximumHeaderBytes, let text = String(data: header, encoding: .utf8),
              text.hasSuffix("\r\n\r\n") else { return 400 }
        let lines = text.components(separatedBy: "\r\n")
        guard let first = lines.first else { return 400 }
        let request = first.split(separator: " ")
        guard request.count == 3, request[2] == "HTTP/1.1" || request[2] == "HTTP/1.0" else { return 400 }
        guard request[0] == "GET" else { return 405 }
        guard request[1] == Substring(WatchCatalog.path) else { return 404 }
        let authorizations = lines.dropFirst().compactMap { line -> String? in
            guard let colon = line.firstIndex(of: ":"), line[..<colon].lowercased() == "authorization" else { return nil }
            return line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        guard authorizations.count == 1, token.count >= 32 else { return 401 }
        let expected = Array("Bearer \(token)".utf8), actual = Array(authorizations[0].utf8)
        guard expected.count == actual.count else { return 401 }
        var difference: UInt8 = 0
        for (a, b) in zip(expected, actual) { difference |= a ^ b }
        return difference == 0 ? 200 : 401
    }
}
