import Foundation
import SSHMonShared

private final class NoRedirects: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

enum WatchFetcher {
    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 10
        configuration.timeoutIntervalForResource = 15
        configuration.urlCache = nil
        return URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
    }()

    static func fetch(address: String, token: String) async throws -> WatchCatalog {
        var request = URLRequest(url: try WatchEndpoint.url(from: address))
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse else { throw WatchTransportError.invalidData }
        guard http.statusCode != 401 else { throw WatchTransportError.unauthorized }
        guard http.statusCode == 200 else { throw WatchTransportError.serverUnavailable }
        guard response.expectedContentLength <= WatchCatalog.maximumBytes else { throw WatchTransportError.invalidData }
        var data = Data()
        for try await byte in bytes {
            try Task.checkCancellation()
            guard data.count < WatchCatalog.maximumBytes else { throw WatchTransportError.invalidData }
            data.append(byte)
        }
        return try WatchCatalog.decode(data)
    }
}
