#if os(iOS) || SSHMON_MAS
import Foundation
import os
import SSHMonCore
import SSHMonMobileCore

final class AirTTYInProcessRuntime: Sendable {
    private struct Bootstrap: Sendable {
        let directory: URL
        let result: Result<AirTTYInProcessRuntime, any Error>
    }

    private struct BridgeError: LocalizedError {
        let errorDescription: String?
    }

    private struct InitResponse: Decodable {
        let ok: Bool
        let error: String?
    }

    private static let bootstrap = OSAllocatedUnfairLock<Bootstrap?>(initialState: nil)

    let connectionClient: ConnectionClient

    private init() {
        connectionClient = ConnectionClient(
            transport: CBridgeTransport { SMConn_Connect() },
            allowsInteractiveAuthentication: false
        )
    }

    static func start(
        stateDirectory: URL,
        prepare: () throws -> Void = {}
    ) throws -> AirTTYInProcessRuntime {
        let directory = stateDirectory.standardizedFileURL
        return try bootstrap.withLockUnchecked { bootstrap in
            if let bootstrap {
                guard bootstrap.directory == directory else {
                    throw BridgeError(errorDescription: "The connection service already uses \(bootstrap.directory.path).")
                }
                return try bootstrap.result.get()
            }

            let result = Result {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
                try prepare()
                let raw = try directory.path.withCString { try consume(SMMobile_Init($0), operation: "Initialization") }
                let response: InitResponse
                do {
                    response = try JSONDecoder().decode(InitResponse.self, from: Data(raw.utf8))
                } catch {
                    throw BridgeError(errorDescription: "Could not read the connection service startup response. \(error.localizedDescription)")
                }
                guard response.ok else {
                    throw BridgeError(errorDescription: response.error ?? "The connection service failed to start.")
                }
                return AirTTYInProcessRuntime()
            }
            bootstrap = Bootstrap(directory: directory, result: result)
            return try result.get()
        }
    }

    func meshCall(_ requestJSON: String) throws -> String {
        try requestJSON.withCString { try Self.consume(SMMobile_MeshCall($0), operation: "Mesh request") }
    }

    private static func consume(_ pointer: UnsafeMutablePointer<CChar>?, operation: String) throws -> String {
        guard let pointer else {
            throw BridgeError(errorDescription: "\(operation) returned no response.")
        }
        defer { SMMobile_FreeString(pointer) }
        guard let response = String(validatingCString: pointer) else {
            throw BridgeError(errorDescription: "\(operation) returned invalid UTF-8.")
        }
        return response
    }
}
#endif
