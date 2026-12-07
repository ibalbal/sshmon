import Foundation
import SSHMonCore

/// Wire transport for `GET /api/v1/snippets?sinceUnixMs=` and `PUT /api/v1/snippets/sync`.
protocol SnippetSyncTransport: Sendable {
    func fetchSnippets(sinceUnixMs: Int64?) async throws -> SnippetSyncResponse
    func pushSnippets(_ request: SnippetSyncRequest) async throws -> SnippetSyncResponse
}

enum SnippetSyncTransportError: Error, LocalizedError, Equatable, Sendable {
    case insecureBaseURL
    case httpStatus(Int)
    case invalidResponse

    var errorDescription: String? {
        switch self {
        case .insecureBaseURL: return "Snippet sync requires an https:// (or loopback) base URL."
        case .httpStatus(let code): return "Snippet sync failed with HTTP \(code)."
        case .invalidResponse: return "Snippet sync returned an invalid response."
        }
    }
}

/// `URLSession` transport (injectable session + immutable session credential). Never logs payloads.
struct URLSessionSnippetSyncTransport: SnippetSyncTransport {
    let baseURL: URL
    let session: URLSession
    let bearerToken: String?

    init(baseURL: URL, session: URLSession = .shared, bearerToken: String? = nil) {
        self.baseURL = baseURL
        self.session = session
        self.bearerToken = bearerToken
    }

    static func isAllowedBaseURL(_ url: URL) -> Bool {
        let scheme = url.scheme?.lowercased()
        if scheme == "https" { return url.host?.isEmpty == false }
        let host = url.host?.lowercased() ?? ""
        return scheme == "http" && (host == "127.0.0.1" || host == "localhost" || host == "::1")
    }

    func fetchSnippets(sinceUnixMs: Int64?) async throws -> SnippetSyncResponse {
        var components = URLComponents(url: endpoint("api/v1/snippets"), resolvingAgainstBaseURL: false)
        if let sinceUnixMs { components?.queryItems = [URLQueryItem(name: "sinceUnixMs", value: String(sinceUnixMs))] }
        guard let url = components?.url else { throw SnippetSyncTransportError.invalidResponse }
        return try await send(URLRequest(url: url), method: "GET", body: nil)
    }

    func pushSnippets(_ request: SnippetSyncRequest) async throws -> SnippetSyncResponse {
        let body = try JSONEncoder().encode(request)
        return try await send(URLRequest(url: endpoint("api/v1/snippets/sync")), method: "PUT", body: body)
    }

    private func endpoint(_ path: String) -> URL { baseURL.appendingPathComponent(path) }

    private func send(_ base: URLRequest, method: String, body: Data?) async throws -> SnippetSyncResponse {
        guard Self.isAllowedBaseURL(baseURL) else { throw SnippetSyncTransportError.insecureBaseURL }
        var request = base
        request.httpMethod = method
        request.timeoutInterval = 20
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let body {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        if let token = bearerToken, !token.isEmpty {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw SnippetSyncTransportError.invalidResponse }
        guard (200..<300).contains(http.statusCode) else { throw SnippetSyncTransportError.httpStatus(http.statusCode) }
        return try JSONDecoder().decode(SnippetSyncResponse.self, from: data)
    }
}

