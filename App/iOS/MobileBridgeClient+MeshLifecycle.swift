import Foundation
import SSHMonCore

extension MobileBridgeClient {
    public func hibernateMesh() async throws -> MeshDaemonStatus {
        try await meshLifecycle(action: "hibernate")
    }

    public func wakeMeshOnDemand() async throws -> MeshDaemonStatus {
        try await meshLifecycle(action: "wake")
    }

    private func meshLifecycle(action: String) async throws -> MeshDaemonStatus {
        struct Request: Encodable { let action: String }
        struct Response: Decodable { let status: MeshDaemonStatus }
        let data = try await invokeEncodedMeshCallRaw(Request(action: action))
        try checkOK(String(decoding: data, as: UTF8.self))
        return try MeshJSON.makeDecoder().decode(Response.self, from: data).status
    }
}
