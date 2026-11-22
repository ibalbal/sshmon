import Foundation
import SSHMonShared

// MARK: - Server Alert & Watch Token Wire Models (Exact match with server-alerts #7)

public struct MobileAlertRuleItem: Codable, Equatable, Sendable, Identifiable {
    public var id: String { metric }
    public var metric: String
    public var enabled: Bool
    public var threshold: Double
    public var recoveryThreshold: Double
    public var consecutiveSamples: Int
    public var cooldownSeconds: Int

    public init(
        metric: String,
        enabled: Bool = true,
        threshold: Double = 90,
        recoveryThreshold: Double = 85,
        consecutiveSamples: Int = 3,
        cooldownSeconds: Int = 300
    ) {
        self.metric = metric
        self.enabled = enabled
        self.threshold = threshold
        self.recoveryThreshold = recoveryThreshold
        self.consecutiveSamples = consecutiveSamples
        self.cooldownSeconds = cooldownSeconds
    }
}

public struct MobileAlertRulesConfig: Codable, Equatable, Sendable {
    public var enabled: Bool
    public var cpuThreshold: Double
    public var memoryThreshold: Double
    public var diskThreshold: Double
    public var recoveryDelta: Double
    public var consecutiveSamples: Int
    public var cooldownSeconds: Int
    public var offlineEnabled: Bool
    public var offlineSeconds: Int
    public var offlineRecoverySeconds: Int
    public var rules: [MobileAlertRuleItem]?

    public init(
        enabled: Bool = true,
        cpuThreshold: Double = 90,
        memoryThreshold: Double = 90,
        diskThreshold: Double = 90,
        recoveryDelta: Double = 5,
        consecutiveSamples: Int = 3,
        cooldownSeconds: Int = 300,
        offlineEnabled: Bool = true,
        offlineSeconds: Int = 30,
        offlineRecoverySeconds: Int = 15,
        rules: [MobileAlertRuleItem]? = nil
    ) {
        self.enabled = enabled
        self.cpuThreshold = cpuThreshold
        self.memoryThreshold = memoryThreshold
        self.diskThreshold = diskThreshold
        self.recoveryDelta = recoveryDelta
        self.consecutiveSamples = consecutiveSamples
        self.cooldownSeconds = cooldownSeconds
        self.offlineEnabled = offlineEnabled
        self.offlineSeconds = offlineSeconds
        self.offlineRecoverySeconds = offlineRecoverySeconds
        self.rules = rules
    }

    enum CodingKeys: String, CodingKey {
        case enabled, cpuThreshold, memoryThreshold, diskThreshold, recoveryDelta
        case consecutiveSamples, cooldownSeconds, offlineEnabled, offlineSeconds, offlineRecoverySeconds, rules
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let decodedRules = try c.decodeIfPresent([MobileAlertRuleItem].self, forKey: .rules)
        func ruleThreshold(_ name: String, fallback: Double) -> Double {
            decodedRules?.first(where: { $0.metric == name })?.threshold ?? fallback
        }
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        cpuThreshold = try c.decodeIfPresent(Double.self, forKey: .cpuThreshold) ?? ruleThreshold("cpu", fallback: 90)
        memoryThreshold = try c.decodeIfPresent(Double.self, forKey: .memoryThreshold) ?? ruleThreshold("memory", fallback: 90)
        diskThreshold = try c.decodeIfPresent(Double.self, forKey: .diskThreshold) ?? ruleThreshold("disk", fallback: 90)
        recoveryDelta = try c.decodeIfPresent(Double.self, forKey: .recoveryDelta) ?? 5
        consecutiveSamples = try c.decodeIfPresent(Int.self, forKey: .consecutiveSamples) ?? 3
        cooldownSeconds = try c.decodeIfPresent(Int.self, forKey: .cooldownSeconds) ?? 300
        offlineEnabled = try c.decodeIfPresent(Bool.self, forKey: .offlineEnabled) ?? true
        offlineSeconds = try c.decodeIfPresent(Int.self, forKey: .offlineSeconds) ?? 30
        offlineRecoverySeconds = try c.decodeIfPresent(Int.self, forKey: .offlineRecoverySeconds) ?? 15
        rules = decodedRules
    }

    public mutating func syncRulesArray() {
        let delta = max(1, min(30, recoveryDelta))
        rules = [
            MobileAlertRuleItem(metric: "cpu", enabled: enabled, threshold: cpuThreshold,
                                recoveryThreshold: max(0, cpuThreshold - delta),
                                consecutiveSamples: consecutiveSamples, cooldownSeconds: cooldownSeconds),
            MobileAlertRuleItem(metric: "memory", enabled: enabled, threshold: memoryThreshold,
                                recoveryThreshold: max(0, memoryThreshold - delta),
                                consecutiveSamples: consecutiveSamples, cooldownSeconds: cooldownSeconds),
            MobileAlertRuleItem(metric: "disk", enabled: enabled, threshold: diskThreshold,
                                recoveryThreshold: max(0, diskThreshold - delta),
                                consecutiveSamples: consecutiveSamples, cooldownSeconds: cooldownSeconds),
        ]
    }
}

public struct MobileAlertEventItem: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var hostID: String
    public var hostName: String
    public var metric: String       // "cpu", "memory", "disk", "offline"
    public var kind: String         // "triggered", "recovered"
    public var value: Double?
    public var threshold: Double?
    public var message: String
    public var sampledAt: Int64?
    public var createdAt: String?

    public var parsedHostUUID: UUID? { UUID(uuidString: hostID) }

    public var eventDate: Date {
        if let ms = sampledAt, ms > 0 {
            return Date(timeIntervalSince1970: Double(ms) / 1000.0)
        }
        if let createdAt, let parsed = MeshJSON.parseRFC3339(createdAt) {
            return parsed
        }
        return Date()
    }

    public var metricTitle: String {
        switch metric {
        case "cpu": return "CPU 负载"
        case "memory": return "内存占用"
        case "disk": return "磁盘容量"
        case "offline": return "节点离线"
        case "security": return "安全防护"
        default: return metric.uppercased()
        }
    }

    public var isTriggered: Bool { kind == "triggered" }

    enum CodingKeys: String, CodingKey {
        case id, hostID, hostName, metric, kind, value, threshold, message, sampledAt, createdAt
    }

    public init(
        id: String = UUID().uuidString,
        hostID: String,
        hostName: String,
        metric: String,
        kind: String,
        value: Double? = nil,
        threshold: Double? = nil,
        message: String = "",
        sampledAt: Int64? = nil,
        createdAt: String? = nil
    ) {
        self.id = id
        self.hostID = hostID
        self.hostName = hostName
        self.metric = metric
        self.kind = kind
        self.value = value
        self.threshold = threshold
        self.message = message
        self.sampledAt = sampledAt
        self.createdAt = createdAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? UUID().uuidString
        hostID = try c.decodeIfPresent(String.self, forKey: .hostID) ?? ""
        hostName = try c.decodeIfPresent(String.self, forKey: .hostName) ?? "未知服务器"
        metric = try c.decodeIfPresent(String.self, forKey: .metric) ?? "cpu"
        kind = try c.decodeIfPresent(String.self, forKey: .kind) ?? "triggered"
        value = try c.decodeIfPresent(Double.self, forKey: .value)
        threshold = try c.decodeIfPresent(Double.self, forKey: .threshold)
        message = try c.decodeIfPresent(String.self, forKey: .message) ?? ""
        sampledAt = try c.decodeIfPresent(Int64.self, forKey: .sampledAt)
        createdAt = try c.decodeIfPresent(String.self, forKey: .createdAt)
    }
}

public struct MobileWatchTokenResponse: Codable, Equatable, Sendable {
    public var token: String
    public var createdAt: String?
}

public struct MobilePushTokenRequest: Codable, Equatable, Sendable {
    public var deviceToken: String
    public var bundleId: String
    public var platform: String
    public var environment: String
    public var deviceName: String
}

/// REST client talking directly to sshmon-server using Bearer JWT.
public actor MobileServerAPIClient {
    private let session: URLSession

    public init() {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 12
        cfg.timeoutIntervalForResource = 20
        cfg.urlCache = nil
        self.session = URLSession(configuration: cfg)
    }

    private func makeURL(_ baseURL: String, path: String) throws -> URL {
        let trimmed = baseURL.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "/+$", with: "", options: .regularExpression)
        guard let url = URL(string: trimmed + path) else {
            throw MobileAPIError.invalidServerURL
        }
        return url
    }

    private func send(baseURL: String, bearer: String, method: String, path: String, body: Data? = nil) async throws -> (Data, HTTPURLResponse) {
        var req = URLRequest(url: try makeURL(baseURL, path: path))
        req.httpMethod = method
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        if !bearer.isEmpty {
            req.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization")
        }
        if let body {
            req.httpBody = body
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, resp) = try await session.data(for: req)
        guard let http = resp as? HTTPURLResponse else {
            throw MobileAPIError.invalidResponse
        }
        if http.statusCode == 401 {
            throw MobileAPIError.unauthorized
        }
        guard (200..<300).contains(http.statusCode) else {
            if let errObj = try? JSONDecoder().decode([String: String].self, from: data),
               let msg = errObj["error"], !msg.isEmpty {
                throw MobileAPIError.serverMessage(msg)
            }
            throw MobileAPIError.httpStatus(http.statusCode)
        }
        return (data, http)
    }

    public func fetchSnapshots(serverURL: String, accessToken: String) async throws -> WatchCatalog {
        let (data, _) = try await send(baseURL: serverURL, bearer: accessToken, method: "GET", path: "/v1/snapshots")
        return try WatchCatalog.decode(data)
    }

    public func createOrFetchWatchToken(serverURL: String, accessToken: String) async throws -> MobileWatchTokenResponse {
        let (data, _) = try await send(baseURL: serverURL, bearer: accessToken, method: "POST", path: "/api/v1/watch/token", body: Data("{}".utf8))
        return try JSONDecoder().decode(MobileWatchTokenResponse.self, from: data)
    }

    public func revokeWatchToken(serverURL: String, accessToken: String) async throws {
        _ = try await send(baseURL: serverURL, bearer: accessToken, method: "DELETE", path: "/api/v1/watch/token")
    }

    public func registerPushToken(serverURL: String, accessToken: String, payload: MobilePushTokenRequest) async throws {
        let body = try JSONEncoder().encode(payload)
        _ = try await send(baseURL: serverURL, bearer: accessToken, method: "POST", path: "/api/v1/devices/push-token", body: body)
    }

    public func unregisterPushToken(serverURL: String, accessToken: String, deviceToken: String) async throws {
        let body = try JSONEncoder().encode(["deviceToken": deviceToken])
        _ = try await send(baseURL: serverURL, bearer: accessToken, method: "DELETE", path: "/api/v1/devices/push-token", body: body)
    }

    public func fetchAlertRules(serverURL: String, accessToken: String) async throws -> MobileAlertRulesConfig {
        let (data, _) = try await send(baseURL: serverURL, bearer: accessToken, method: "GET", path: "/api/v1/alerts/rules")
        return try JSONDecoder().decode(MobileAlertRulesConfig.self, from: data)
    }

    public func updateAlertRules(serverURL: String, accessToken: String, rules: MobileAlertRulesConfig) async throws -> MobileAlertRulesConfig {
        var mutable = rules
        mutable.syncRulesArray()
        let body = try JSONEncoder().encode(mutable)
        let (data, _) = try await send(baseURL: serverURL, bearer: accessToken, method: "PUT", path: "/api/v1/alerts/rules", body: body)
        return (try? JSONDecoder().decode(MobileAlertRulesConfig.self, from: data)) ?? mutable
    }

    public func fetchAlertEvents(serverURL: String, accessToken: String) async throws -> [MobileAlertEventItem] {
        let (data, _) = try await send(baseURL: serverURL, bearer: accessToken, method: "GET", path: "/api/v1/alerts/events")
        struct Envelope: Decodable { var events: [MobileAlertEventItem]? }
        if let env = try? JSONDecoder().decode(Envelope.self, from: data), let events = env.events {
            return events
        }
        return (try? JSONDecoder().decode([MobileAlertEventItem].self, from: data)) ?? []
    }
}

public enum MobileAPIError: Error, LocalizedError, Sendable {
    case invalidServerURL
    case invalidResponse
    case unauthorized
    case httpStatus(Int)
    case serverMessage(String)

    public var errorDescription: String? {
        switch self {
        case .invalidServerURL: return "服务器地址格式无效。"
        case .invalidResponse: return "服务器返回了无法识别的响应。"
        case .unauthorized: return "登录凭证已过期，请重新登录。"
        case .httpStatus(let code): return "服务器请求失败（HTTP \(code)）。"
        case .serverMessage(let msg): return msg
        }
    }
}
