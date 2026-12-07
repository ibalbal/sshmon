import Foundation
import SSHMonCore
import SSHMonShared

/// Cross-device snippet mesh sync routes (`#174` / `#176` wire contract, camelCase byte-for-byte):
/// - `GET /api/v1/snippets?sinceUnixMs=` → `{items, tombstones, serverTimeUnixMs}`
/// - `PUT /api/v1/snippets/sync` `{items, tombstones, sinceUnixMs?}` → `{items, tombstones, serverTimeUnixMs, acceptedCount?, conflictCount?}`
public extension MobileServerAPIClient {
    // 2,000 x 32 KiB content, worst-case six-byte JSON escaping, plus metadata/tombstones.
    static let maxSnippetResponseBytes = 512 * 1024 * 1024

    func fetchSnippets(
        serverURL: String,
        accessToken: String,
        sinceUnixMs: Int64?
    ) async throws -> SnippetSyncResponse {
        var path = "/api/v1/snippets"
        if let sinceUnixMs, sinceUnixMs > 0 {
            path += "?sinceUnixMs=\(sinceUnixMs)"
        }
        let (data, http) = try await sendRaw(baseURL: serverURL, bearer: accessToken, method: "GET", path: path)
        return try Self.decodeSnippetResponse(data: data, http: http)
    }

    func pushSnippetSync(
        serverURL: String,
        accessToken: String,
        request: SnippetSyncRequest
    ) async throws -> SnippetSyncResponse {
        let body = try Self.encodeSnippetRequest(request)
        let (data, http) = try await sendRaw(
            baseURL: serverURL,
            bearer: accessToken,
            method: "PUT",
            path: "/api/v1/snippets/sync",
            body: body
        )
        return try Self.decodeSnippetResponse(data: data, http: http)
    }

    /// Deterministic (sorted-key) request encoding; `sinceUnixMs` is omitted when `nil`.
    static func encodeSnippetRequest(_ request: SnippetSyncRequest) throws -> Data {
        guard request.items.count + request.tombstones.count <= SnippetSyncEngine.maxBatchSize else {
            throw MobileAPIError.invalidResponse
        }
        for item in request.items { try MobileSnippetSyncBatcher.validate(item) }
        guard request.tombstones.allSatisfy({ SnippetSyncEngine.isValidID($0.id) && $0.version >= 0 }) else {
            throw MobileAPIError.invalidResponse
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(request)
        guard data.count <= MobileSnippetSyncBatcher.maxRequestBytes else { throw MobileAPIError.invalidResponse }
        return data
    }

    static func decodeSnippetResponse(data: Data, http: HTTPURLResponse) throws -> SnippetSyncResponse {
        let serverErrMsg = (try? JSONDecoder().decode([String: String].self, from: data))?["error"]
        if let httpErr = MobileAPIError.fromHTTPResponse(statusCode: http.statusCode, serverErrorMessage: serverErrMsg) {
            throw httpErr
        }
        guard data.count <= maxSnippetResponseBytes else { throw MobileAPIError.invalidResponse }
        return try JSONDecoder().decode(SnippetSyncResponse.self, from: data)
    }
}

/// Network seam for `MobileSnippetSyncService` so verification checks can run fully offline.
protocol MobileSnippetSyncTransport: Sendable {
    func fetchSnippets(sinceUnixMs: Int64?) async throws -> SnippetSyncResponse
    func pushSnippets(_ request: SnippetSyncRequest) async throws -> SnippetSyncResponse
}

/// Live transport bound to the signed-in account's server URL and bearer token.
struct MobileServerSnippetSyncTransport: MobileSnippetSyncTransport {
    let apiClient: MobileServerAPIClient
    let serverURL: String
    let accessToken: String

    func fetchSnippets(sinceUnixMs: Int64?) async throws -> SnippetSyncResponse {
        try await apiClient.fetchSnippets(serverURL: serverURL, accessToken: accessToken, sinceUnixMs: sinceUnixMs)
    }

    func pushSnippets(_ request: SnippetSyncRequest) async throws -> SnippetSyncResponse {
        try await apiClient.pushSnippetSync(serverURL: serverURL, accessToken: accessToken, request: request)
    }
}
