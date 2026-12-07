import Foundation

/// Friendly API error taxonomy shared between iOS REST client and cross-platform tests.
public enum MobileAPIError: Error, LocalizedError, Equatable, Sendable {
    case invalidServerURL
    case invalidResponse
    case unauthorized
    case insecureTransport
    case timeout
    case offline
    case endpointMissing
    case httpStatus(Int)
    case serverMessage(String)

    public var errorDescription: String? {
        switch self {
        case .invalidServerURL:
            return "服务器地址格式无效。"
        case .invalidResponse:
            return "服务器返回了无法识别的响应。"
        case .unauthorized:
            return "登录凭证已过期，请重新登录。"
        case .insecureTransport:
            return "服务器地址必须使用 HTTPS（局域网地址除外）。请改用 https:// 域名重新登录。"
        case .timeout:
            return "连接服务器超时，请检查网络或服务器状态。"
        case .offline:
            return "当前无网络连接。"
        case .endpointMissing:
            return "服务端版本过旧，请升级 sshmon-server。"
        case .httpStatus(let code):
            return "服务器请求失败（HTTP \(code)）。"
        case .serverMessage(let msg):
            return msg
        }
    }

    /// Maps URLSession / CFNetwork transport errors to user-facing `MobileAPIError` cases.
    public static func fromTransportError(_ error: any Error) -> MobileAPIError? {
        if let apiError = error as? MobileAPIError {
            return apiError
        }
        if let urlError = error as? URLError {
            return fromURLErrorCode(urlError.code)
        }
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain {
            return fromURLErrorCode(URLError.Code(rawValue: nsError.code))
        }
        return nil
    }

    public static func fromURLErrorCode(_ code: URLError.Code) -> MobileAPIError? {
        switch code {
        case .appTransportSecurityRequiresSecureConnection:
            return .insecureTransport
        case .timedOut:
            return .timeout
        case .notConnectedToInternet,
             .networkConnectionLost,
             .dataNotAllowed,
             .internationalRoamingOff:
            return .offline
        default:
            return nil
        }
    }

    public static func fromHTTPResponse(statusCode: Int, serverErrorMessage: String? = nil) -> MobileAPIError? {
        if (200..<300).contains(statusCode) {
            return nil
        }
        if statusCode == 401 {
            return .unauthorized
        }
        if statusCode == 404 {
            return .endpointMissing
        }
        if let msg = serverErrorMessage?.trimmingCharacters(in: .whitespacesAndNewlines), !msg.isEmpty {
            return .serverMessage(msg)
        }
        return .httpStatus(statusCode)
    }

    /// Returns a friendly Chinese error message without leaking raw system English descriptions.
    public static func friendlyMessage(for error: any Error, fallback: String) -> String {
        if let mapped = fromTransportError(error), let desc = mapped.errorDescription, !desc.isEmpty {
            return desc
        }
        if let localized = (error as? any LocalizedError)?.errorDescription, !localized.isEmpty {
            return localized
        }
        return fallback
    }
}

/// Real-time server URL validation result for iOS login / re-login forms.
public enum ServerAddressValidationResult: Equatable, Sendable {
    case empty
    case valid(normalizedURL: String, autoPrependedHTTPS: Bool)
    case invalid(reason: String)

    public var isValid: Bool {
        if case .valid = self { return true }
        return false
    }

    public var normalizedURL: String? {
        if case .valid(let url, _) = self { return url }
        return nil
    }

    public var errorReason: String? {
        if case .invalid(let reason) = self { return reason }
        return nil
    }
}

public extension HostSnapshotEndpoint {
    /// Validates user-entered server addresses using the same security rules as `normalizedBaseURL`:
    /// - Bare domains/hosts without scheme automatically prepend `https://`
    /// - Public endpoints require `https://`
    /// - Loopback, `.local`, private LAN, and Tailscale (`100.64.0.0/10`) allow `http://`
    static func validateServerAddress(_ rawInput: String) -> ServerAddressValidationResult {
        let trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return .empty
        }
        if trimmed.contains(where: { $0.isWhitespace }) {
            return .invalid(reason: "服务器地址不能包含空格。")
        }

        let hasScheme = trimmed.contains("://")
        let candidate = hasScheme ? trimmed : "https://\(trimmed)"

        if let normalized = try? normalizedBaseURL(from: candidate) {
            return .valid(normalizedURL: normalized, autoPrependedHTTPS: !hasScheme)
        }

        if let parts = URLComponents(string: candidate), let scheme = parts.scheme?.lowercased() {
            if scheme == "http" {
                if let host = parts.host, !host.isEmpty {
                    return .invalid(reason: "公网服务器地址必须使用 HTTPS（局域网 / .local / Tailscale 除外），请改用 https:// 域名。")
                }
                return .invalid(reason: "请输入完整的服务器地址，例如 https://api.sshmon.com。")
            }
            if scheme != "https" {
                return .invalid(reason: "仅支持 https://（或局域网 http://）服务器地址。")
            }
        }
        return .invalid(reason: "服务器地址格式无效，请输入如 https://api.sshmon.com。")
    }

    /// True when an existing saved server address uses plaintext HTTP on a public host/IP.
    static func isInsecurePublicHTTP(_ address: String) -> Bool {
        let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let parts = URLComponents(string: trimmed),
              parts.scheme?.lowercased() == "http",
              let host = parts.host, !host.isEmpty else {
            return false
        }
        return (try? normalizedBaseURL(from: trimmed)) == nil
    }

    /// True when the server address uses HTTPS transport.
    static func isEncrypted(_ address: String) -> Bool {
        let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parts = URLComponents(string: trimmed) else { return false }
        return parts.scheme?.lowercased() == "https"
    }
}

/// Visibility state driving `FleetStore` foreground snapshot polling cadence (S1 / O4).
public enum FleetVisibility: Equatable, Sendable {
    case fleetOrDetailVisible
    case otherTabVisible
    case background
}

/// Pure polling cadence policy shared between `FleetStore` and unit tests.
public enum FleetPollingPolicy {
    public static let activeFleetInterval: TimeInterval = 3.0
    public static let otherTabInterval: TimeInterval = 15.0

    public static func pollingInterval(for visibility: FleetVisibility) -> TimeInterval? {
        switch visibility {
        case .fleetOrDetailVisible:
            return activeFleetInterval
        case .otherTabVisible:
            return otherTabInterval
        case .background:
            return nil
        }
    }

    public static func resolveVisibility(
        isSceneActive: Bool,
        isFleetTabSelected: Bool,
        isHostDetailVisible: Bool,
        isTerminalFullScreen: Bool = false
    ) -> FleetVisibility {
        guard isSceneActive else { return .background }
        if isTerminalFullScreen { return .otherTabVisible }
        if isFleetTabSelected || isHostDetailVisible { return .fleetOrDetailVisible }
        return .otherTabVisible
    }
}

/// Platform-independent Reduce Motion fallback policy shared by `MobileMotion` and unit tests (T2).
public enum MotionKind: Equatable, Sendable {
    case select
    case content
    case value
    case press
    case drawIn
}

public enum ResolvedMotionStyle: Equatable, Sendable {
    case standard(MotionKind)
    case reducedFade(duration: Double)
    case disabled
}

public enum MotionPolicy {
    public static let reducedFadeDuration: Double = 0.2

    public static func resolve(
        _ kind: MotionKind,
        reduceMotion: Bool,
        fallbackToFade: Bool = true
    ) -> ResolvedMotionStyle {
        if !reduceMotion {
            return .standard(kind)
        }
        return fallbackToFade ? .reducedFade(duration: reducedFadeDuration) : .disabled
    }
}

/// Shared alert inbox timestamp formatter (T9):
/// - Same day -> `HH:mm`
/// - Yesterday -> `昨天`
/// - Within 7 days -> Chinese weekday (`周日`..`周六`)
/// - Older -> `M月d日`
public enum AlertTimeFormat {
    private static let chineseWeekdays = ["周日", "周一", "周二", "周三", "周四", "周五", "周六"]

    public static func isToday(
        _ date: Date,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> Bool {
        calendar.isDate(date, inSameDayAs: now)
    }

    public static func label(
        for date: Date,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> String {
        let startOfNow = calendar.startOfDay(for: now)
        let startOfDate = calendar.startOfDay(for: date)
        let dayDiff = calendar.dateComponents([.day], from: startOfDate, to: startOfNow).day ?? 0

        if dayDiff == 0 {
            let comps = calendar.dateComponents([.hour, .minute], from: date)
            return String(format: "%02d:%02d", comps.hour ?? 0, comps.minute ?? 0)
        }
        if dayDiff == 1 {
            return "昨天"
        }
        if dayDiff >= 2 && dayDiff < 7 {
            let weekday = calendar.component(.weekday, from: date)
            if weekday >= 1 && weekday <= 7 {
                return chineseWeekdays[weekday - 1]
            }
        }
        let comps = calendar.dateComponents([.month, .day], from: date)
        return "\(comps.month ?? 1)月\(comps.day ?? 1)日"
    }
}

/// Purpose for resolving a Mesh peer connection on iOS.
public enum MobilePeerConnectionPurpose: Equatable, Sendable {
    case terminal
    case metrics
}

/// Resolved transport class for a Mesh peer node on iOS.
public enum MobilePeerRouteDecision: Equatable, Sendable {
    case meshPeer
    case meshHostSSH
    case unavailable
}

/// Pure peer transport routing policy shared by iOS `FleetStore` / `MobileBridgeClient` and unit tests.
/// Ensures monitoring a `HOST_SSH` peer always collects via Mesh `PEER_METRICS` (`mesh_peer`) instead
/// of executing Linux `/proc/stat` scripts over SSH against macOS, while interactive terminal & SFTP
/// stay on `mesh_host_ssh`, and Direct Developer ID peers (`allowHostPTY == true`) use zero-SSHD `mesh_peer`.
public enum MobilePeerRoutePolicy {
    public static func resolveSavedHostSSHPeer(
        purpose: MobilePeerConnectionPurpose,
        liveAllowHostPTY: Bool?,
        liveAllowHostMetrics: Bool?
    ) -> MobilePeerRouteDecision {
        switch purpose {
        case .metrics:
            if liveAllowHostMetrics == false && liveAllowHostPTY != true {
                return .unavailable
            }
            return .meshPeer
        case .terminal:
            if liveAllowHostPTY == true {
                return .meshPeer
            }
            return .meshHostSSH
        }
    }

    public static func resolveLivePeer(
        purpose: MobilePeerConnectionPurpose,
        allowHostPTY: Bool,
        allowHostMetrics: Bool,
        canUseHostSSH: Bool
    ) -> MobilePeerRouteDecision {
        switch purpose {
        case .terminal:
            if allowHostPTY { return .meshPeer }
            return canUseHostSSH ? .meshHostSSH : .unavailable
        case .metrics:
            return (allowHostMetrics || allowHostPTY) ? .meshPeer : .unavailable
        }
    }

    public static func shouldUsePeerMetricsCollector(
        transportRawValue: String,
        peerNodeID: String?
    ) -> Bool {
        guard let peerNodeID, !peerNodeID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return false
        }
        return transportRawValue == "mesh_peer" || transportRawValue == "mesh_host_ssh"
    }
}
