import Foundation

public struct AirTTYSSEMessage: Sendable {
    public let id: String
    public let event: String
    public let data: Data
}

public actor AirTTYSSEReader {
    private static let maxEventBytes = 2 * 1_024 * 1_024
    private let response: AirTTYHTTPResponse

    public init(response: AirTTYHTTPResponse) {
        self.response = response
    }

    /// Reads one complete SSE event. An interrupted event is discarded.
    public func next(keepalive: @Sendable () async -> Void = {}) async throws -> AirTTYSSEMessage? {
        var id: String?
        var event: String?
        var data = Data()
        var hasData = false
        var hasKeepalive = false
        while let line = try await response.readLine(maxBytes: Self.maxEventBytes) {
            if line.isEmpty {
                if hasData {
                    guard let id, let event else { throw AirTTYHTTPError.malformedResponse }
                    return AirTTYSSEMessage(id: id, event: event, data: data)
                }
                if hasKeepalive { await keepalive() }
                id = nil
                event = nil
                data.removeAll(keepingCapacity: true)
                hasData = false
                hasKeepalive = false
                continue
            }
            if line.elementsEqual(": keepalive".utf8) {
                hasKeepalive = true
                continue
            }
            guard let colon = line.firstIndex(of: 58), colon != line.startIndex else { continue }
            let key = String(decoding: line[..<colon], as: UTF8.self)
            var value = line.suffix(from: line.index(after: colon))
            if value.first == 32 { value = value.dropFirst() }
            switch key {
            case "id":
                id = String(decoding: value, as: UTF8.self)
            case "event":
                event = String(decoding: value, as: UTF8.self)
            case "data":
                if hasData { data.append(10) }
                guard value.count <= Self.maxEventBytes - data.count else { throw AirTTYHTTPError.responseTooLarge }
                data.append(contentsOf: value)
                hasData = true
            default:
                continue
            }
        }
        return nil
    }
}
