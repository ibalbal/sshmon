import Foundation
import SSHMonCore
import SSHMonSSHMac

/// Typed, user-presentable error mapping for M5 local daemon IPC and governance HTTP endpoints.
enum EcosystemError: Error, LocalizedError, Equatable, Sendable {
    case daemonUnavailable
    case masSandboxRestricted(String)
    case notAuthenticated(String)
    case teamLicenseRequired(String)
    case forbidden(String)
    case notFound(String)
    case conflict(String)
    case invalidPathSegment(String)
    case invalidServerURL
    case httpError(statusCode: Int, message: String)

    var isLicenseRequired: Bool {
        if case .teamLicenseRequired = self { return true }
        return false
    }

    var errorDescription: String? {
        switch self {
        case .daemonUnavailable:
            return "本地 airtty-netd 守护进程未连接，暂时无法读取实时状态。"
        case let .masSandboxRestricted(reason):
            return reason
        case let .notAuthenticated(message):
            return message.isEmpty ? "请先登录 AirTTY 组网账号后再访问团队治理功能（401）。" : message
        case let .teamLicenseRequired(message):
            return message.isEmpty ? "该团队功能需要有效的 Team 或 Enterprise 授权（402）。" : message
        case let .forbidden(message):
            return message.isEmpty ? "当前团队角色权限不足，操作已被拒绝（403）。" : message
        case let .notFound(message):
            return message.isEmpty ? "目标资源不存在或当前服务端尚未启用该接口（404）。" : message
        case let .conflict(message):
            return message.isEmpty ? "资源状态发生冲突，请刷新后重试（409）。" : message
        case let .invalidPathSegment(field):
            return "路径标识 \(field) 为空或包含非法字符 / 遍历片段。"
        case .invalidServerURL:
            return "组网服务端 URL 无效或未使用安全的 HTTPS / 回环地址。"
        case let .httpError(statusCode, message):
            return message.isEmpty ? "服务端返回异常状态（HTTP \(statusCode)）。" : "HTTP \(statusCode)：\(message)"
        }
    }

    static func mapHTTPStatus(_ code: Int, rawMessage: String) -> EcosystemError {
        let safe = StructuredTranscriptSanitizer.sanitize(rawMessage, preserveNewlines: false, maxBytes: 256)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        switch code {
        case 401: return .notAuthenticated(safe.isEmpty ? "登录凭证已过期或未登录（401）。" : safe)
        case 402: return .teamLicenseRequired(safe.isEmpty ? "需要 Team / Enterprise 许可证以启用多席位团队治理（402）。" : safe)
        case 403: return .forbidden(safe)
        case 404: return .notFound(safe)
        case 409: return .conflict(safe)
        default: return .httpError(statusCode: code, message: safe)
        }
    }
}

/// Strict RFC 3986 path encoder for M5 governance REST endpoints (`/api/v1/teams/...`, `/api/v1/shares/...`).
enum EcosystemGovernancePath {
    static let maxAuditLimit = 200

    static func encodeSegment(_ raw: String, field: String) throws -> String {
        do {
            return try EcosystemControlPath.encodeSessionIDPathSegment(raw)
        } catch {
            throw EcosystemError.invalidPathSegment(field)
        }
    }

    static func makeURL(baseURL: String, path: String, queryItems: [URLQueryItem] = []) throws -> URL {
        guard let validated = MeshShareLinkParser.validateServerURL(baseURL),
              var components = URLComponents(string: validated),
              components.query == nil,
              components.fragment == nil else {
            throw EcosystemError.invalidServerURL
        }
        let basePath = components.percentEncodedPath.hasSuffix("/")
            ? String(components.percentEncodedPath.dropLast())
            : components.percentEncodedPath
        let fullPath = path.hasPrefix("/") ? path : "/\(path)"
        components.percentEncodedPath = basePath + fullPath
        if !queryItems.isEmpty { components.queryItems = queryItems }
        guard let url = components.url else { throw EcosystemError.invalidServerURL }
        return url
    }

    static func teams(baseURL: String) throws -> URL {
        try makeURL(baseURL: baseURL, path: "/api/v1/teams")
    }

    static func teamMembers(baseURL: String, teamId: String) throws -> URL {
        try makeURL(baseURL: baseURL, path: "/api/v1/teams/\(try encodeSegment(teamId, field: "teamId"))/members")
    }

    static func teamMember(baseURL: String, teamId: String, memberId: String) throws -> URL {
        let tid = try encodeSegment(teamId, field: "teamId")
        let mid = try encodeSegment(memberId, field: "memberId")
        return try makeURL(baseURL: baseURL, path: "/api/v1/teams/\(tid)/members/\(mid)")
    }

    static func teamAudit(
        baseURL: String,
        teamId: String,
        action: String? = nil,
        actor: String? = nil,
        beforeSeq: Int64 = 0,
        limit: Int = 100
    ) throws -> URL {
        let tid = try encodeSegment(teamId, field: "teamId")
        var items: [URLQueryItem] = []
        if let cleanAction = action?.trimmingCharacters(in: .whitespacesAndNewlines), !cleanAction.isEmpty {
            items.append(URLQueryItem(name: "action", value: cleanAction))
        }
        if let cleanActor = actor?.trimmingCharacters(in: .whitespacesAndNewlines), !cleanActor.isEmpty {
            items.append(URLQueryItem(name: "actor", value: cleanActor))
        }
        if beforeSeq > 0 { items.append(URLQueryItem(name: "beforeSeq", value: String(beforeSeq))) }
        items.append(URLQueryItem(name: "limit", value: String(min(max(1, limit), maxAuditLimit))))
        return try makeURL(baseURL: baseURL, path: "/api/v1/teams/\(tid)/audit", queryItems: items)
    }

    static func teamAuditVerify(baseURL: String, teamId: String) throws -> URL {
        try makeURL(baseURL: baseURL, path: "/api/v1/teams/\(try encodeSegment(teamId, field: "teamId"))/audit/verify")
    }

    static func teamConnectors(baseURL: String, teamId: String) throws -> URL {
        try makeURL(baseURL: baseURL, path: "/api/v1/teams/\(try encodeSegment(teamId, field: "teamId"))/connectors")
    }

    static func shareCollab(baseURL: String, shareId: String) throws -> URL {
        try makeURL(baseURL: baseURL, path: "/api/v1/shares/\(try encodeSegment(shareId, field: "shareId"))/collab")
    }

    static func recommendedRelays(baseURL: String) throws -> URL {
        try makeURL(baseURL: baseURL, path: "/api/v1/relays/recommended")
    }
}

private final class EcosystemNoRedirectDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        // Fail closed on redirects so Authorization bearer tokens never cross origins.
        completionHandler(nil)
    }
}

/// Ephemeral, non-caching HTTP client for AirTTY M5 team governance endpoints.
/// Reads daemon `session.json` on demand via `O_NOFOLLOW` and never caches raw bearer tokens or secrets.
struct EcosystemGovernanceHTTPClient: Sendable {
    typealias SessionProvider = @Sendable () -> (serverURL: String, bearerToken: String)?
    typealias DataLoader = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    private static let maxResponseBytes = 4 * 1024 * 1024
    private static let sessionDelegate = EcosystemNoRedirectDelegate()
    private static let ephemeralSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.urlCache = nil
        cfg.httpCookieStorage = nil
        cfg.httpShouldSetCookies = false
        cfg.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        cfg.timeoutIntervalForRequest = 15
        cfg.timeoutIntervalForResource = 30
        return URLSession(configuration: cfg, delegate: sessionDelegate, delegateQueue: nil)
    }()

    private let sessionProvider: SessionProvider
    private let dataLoader: DataLoader

    init(
        sessionProvider: @escaping SessionProvider,
        dataLoader: @escaping DataLoader = { try await EcosystemGovernanceHTTPClient.ephemeralSession.data(for: $0) }
    ) {
        self.sessionProvider = sessionProvider
        self.dataLoader = dataLoader
    }

    static func fromDaemonState(
        stateDirectory: URL?,
        fallbackServerURL: @escaping @Sendable () -> String
    ) -> EcosystemGovernanceHTTPClient {
        EcosystemGovernanceHTTPClient {
            guard let dir = stateDirectory else { return nil }
            let fileURL = dir.appendingPathComponent("session.json")
            guard let data = try? OrchestrationBackend.readRegularFileNoFollow(
                path: fileURL.path,
                maxBytes: OrchestrationBackend.maxIdentityFileBytes
            ),
            let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            (obj["loggedIn"] as? Bool) == true,
            let token = (obj["accessToken"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
            !token.isEmpty else {
                return nil
            }
            let rawServer = (obj["serverUrl"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let candidate = rawServer.isEmpty ? fallbackServerURL() : rawServer
            guard let valid = MeshShareLinkParser.validateServerURL(candidate) else { return nil }
            return (valid, token)
        }
    }

    func send<Response: Decodable>(
        method: String,
        urlBuilder: (String) throws -> URL,
        body: (any Encodable)? = nil
    ) async throws -> Response {
        guard let session = sessionProvider() else {
            throw EcosystemError.notAuthenticated("尚未检测到已登录的 AirTTY 组网会话，请先在「组网与协作」中登录。")
        }
        var request = URLRequest(url: try urlBuilder(session.serverURL))
        request.httpMethod = method
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        request.setValue("Bearer \(session.bearerToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONEncoder().encode(AnyEncodableBox(body))
        }
        let (data, response) = try await dataLoader(request)
        guard let http = response as? HTTPURLResponse else {
            throw EcosystemError.httpError(statusCode: 0, message: "无效的 HTTP 响应。")
        }
        guard data.count <= Self.maxResponseBytes else {
            throw EcosystemError.httpError(statusCode: http.statusCode, message: "服务端响应体积超出安全上限。")
        }
        guard (200...299).contains(http.statusCode) else {
            throw EcosystemError.mapHTTPStatus(http.statusCode, rawMessage: Self.extractErrorMessage(from: data))
        }
        return try JSONDecoder().decode(Response.self, from: data)
    }

    func sendNoContent(method: String, urlBuilder: (String) throws -> URL) async throws {
        guard let session = sessionProvider() else {
            throw EcosystemError.notAuthenticated("尚未检测到已登录的 AirTTY 组网会话，请先在「组网与协作」中登录。")
        }
        var request = URLRequest(url: try urlBuilder(session.serverURL))
        request.httpMethod = method
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        request.setValue("Bearer \(session.bearerToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await dataLoader(request)
        guard let http = response as? HTTPURLResponse else {
            throw EcosystemError.httpError(statusCode: 0, message: "无效的 HTTP 响应。")
        }
        guard data.count <= Self.maxResponseBytes else {
            throw EcosystemError.httpError(statusCode: http.statusCode, message: "服务端响应体积超出安全上限。")
        }
        guard (200...299).contains(http.statusCode) else {
            throw EcosystemError.mapHTTPStatus(http.statusCode, rawMessage: Self.extractErrorMessage(from: data))
        }
    }

    private static func extractErrorMessage(from data: Data) -> String {
        guard !data.isEmpty,
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return "" }
        return (obj["error"] as? String) ?? (obj["message"] as? String) ?? ""
    }
}

private struct AnyEncodableBox: Encodable {
    private let encodeClosure: (Encoder) throws -> Void
    init(_ wrapped: any Encodable) { self.encodeClosure = wrapped.encode(to:) }
    func encode(to encoder: Encoder) throws { try encodeClosure(encoder) }
}
