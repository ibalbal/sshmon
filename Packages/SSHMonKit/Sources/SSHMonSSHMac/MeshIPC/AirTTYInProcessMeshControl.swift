#if os(macOS)
import Foundation
import SSHMonCore

public enum AirTTYInProcessMeshControl {
    public static func request(
        method: String,
        path: String,
        body: String?,
        send: (String) async throws -> String
    ) async throws -> InProcessMeshControlResponse {
        struct Request: Encodable {
            var action = "meshControl"
            let method: String
            let path: String
            let body: String?
        }

        let encoded = try MeshJSON.makeEncoder().encode(Request(method: method, path: path, body: body))
        let response = try await send(String(decoding: encoded, as: UTF8.self))
        return try MeshJSON.makeDecoder().decode(InProcessMeshControlResponse.self, from: Data(response.utf8))
    }
}

public struct InProcessMeshControlResponse: Codable, Equatable, Sendable {
    public var ok: Bool
    public var statusCode: Int
    public var body: String
    public var error: String
    public var totpRequired: Bool

    public init(
        ok: Bool = false,
        statusCode: Int = 0,
        body: String = "",
        error: String = "",
        totpRequired: Bool = false
    ) {
        self.ok = ok
        self.statusCode = statusCode
        self.body = body
        self.error = error
        self.totpRequired = totpRequired
    }

    enum CodingKeys: String, CodingKey {
        case ok, statusCode, body, error, totpRequired
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = try c.decodeIfPresent(Bool.self, forKey: .ok) ?? false
        statusCode = try c.decodeIfPresent(Int.self, forKey: .statusCode) ?? 0
        error = try c.decodeIfPresent(String.self, forKey: .error) ?? ""
        totpRequired = try c.decodeIfPresent(Bool.self, forKey: .totpRequired) ?? false
        if try !c.contains(.body) || c.decodeNil(forKey: .body) {
            body = ""
        } else if let str = try? c.decode(String.self, forKey: .body) {
            body = str
        } else {
            let rawValue = try c.decode(InProcessRawJSONValue.self, forKey: .body)
            let encoded = try JSONEncoder().encode(rawValue)
            body = String(decoding: encoded, as: UTF8.self)
        }
    }
}

private enum InProcessRawJSONValue: Codable {
    case null
    case bool(Bool)
    case int(Int64)
    case uint(UInt64)
    case double(Double)
    case string(String)
    case array([InProcessRawJSONValue])
    case object([String: InProcessRawJSONValue])

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let boolVal = try? container.decode(Bool.self) {
            self = .bool(boolVal)
        } else if let intVal = try? container.decode(Int64.self) {
            self = .int(intVal)
        } else if let uintVal = try? container.decode(UInt64.self) {
            self = .uint(uintVal)
        } else if let doubleVal = try? container.decode(Double.self) {
            self = .double(doubleVal)
        } else if let stringVal = try? container.decode(String.self) {
            self = .string(stringVal)
        } else if let arrayVal = try? container.decode([InProcessRawJSONValue].self) {
            self = .array(arrayVal)
        } else if let objectVal = try? container.decode([String: InProcessRawJSONValue].self) {
            self = .object(objectVal)
        } else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unsupported JSON value in meshControl body")
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let v): try container.encode(v)
        case .int(let v): try container.encode(v)
        case .uint(let v): try container.encode(v)
        case .double(let v): try container.encode(v)
        case .string(let v): try container.encode(v)
        case .array(let v): try container.encode(v)
        case .object(let v): try container.encode(v)
        }
    }
}
#endif
