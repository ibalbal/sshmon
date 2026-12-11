import Darwin
import Foundation
import SSHMonCore
import SSHMonShared
import UIKit

public final class MobileBridgeClient: Sendable {
    public static let shared = MobileBridgeClient()
    public static let deviceMachineIDFilename = "device_machine_id"

    public init() {}

    public static func defaultStateDirectoryURL() -> URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent(BrandConstants.iosMobileMeshDirName, isDirectory: true)
    }

    /// Persists the Keychain-backed stable device ID into `<stateDir>/device_machine_id` (mode `0600`)
    /// before initializing the Go Mesh engine so clean reinstalls reuse the same hashed `machineId` and `nodeId`.
    @discardableResult
    public func prepareDeviceMachineID(
        vendorIdentifier: String? = nil,
        stateDirectory: URL? = nil,
        keychain: MobileKeychainStore = .shared
    ) throws -> String {
        let stateURL = stateDirectory ?? Self.defaultStateDirectoryURL()
        let fm = FileManager.default
        try fm.createDirectory(
            at: stateURL,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: stateURL.path)

        let machineID = keychain.readOrCreateDeviceMachineID(seedProvider: { vendorIdentifier })
        let idFileURL = stateURL.appendingPathComponent(Self.deviceMachineIDFilename, isDirectory: false)
        var st = stat()
        if Darwin.lstat(idFileURL.path, &st) == 0, (st.st_mode & S_IFMT) != S_IFREG {
            _ = Darwin.unlink(idFileURL.path)
        }
        let expected = Data((machineID + "\n").utf8)
        let current = try? Data(contentsOf: idFileURL)
        if current != expected {
            try expected.write(
                to: idFileURL,
                options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
            )
        }
        _ = Darwin.chmod(idFileURL.path, mode_t(0o600))
        return machineID
    }

    static func connectionClient() throws -> ConnectionClient {
        try shared.runtime().connectionClient
    }

    private func runtime() throws -> AirTTYInProcessRuntime {
        let directory = Self.defaultStateDirectoryURL()
        return try AirTTYInProcessRuntime.start(stateDirectory: directory) {
            let vendorID = Thread.isMainThread
                ? MainActor.assumeIsolated { UIDevice.current.identifierForVendor?.uuidString }
                : nil
            try prepareDeviceMachineID(vendorIdentifier: vendorID, stateDirectory: directory)
        }
    }

    func invokeEncodedMeshCallRaw<Req: Encodable>(_ request: Req) async throws -> Data {
        try await invokeMeshCall(MeshJSON.makeEncoder().encode(request))
    }

    private func meshRPC(_ payload: [String: Any]) async throws -> Data {
        let data = try await invokeMeshCall(JSONSerialization.data(withJSONObject: payload))
        try checkOK(String(decoding: data, as: UTF8.self))
        return data
    }

    private func invokeMeshCall(_ request: Data) async throws -> Data {
        let runtime = try runtime()
        let json = String(decoding: request, as: UTF8.self)
        return try await Task.detached(priority: .userInitiated) {
            try Data(runtime.meshCall(json).utf8)
        }.value
    }

    func checkOK(_ rawJSON: String) throws {
        struct BaseEnvelope: Decodable {
            var ok: Bool?
            var error: String?
            var totpRequired: Bool?
        }
        let data = Data(rawJSON.utf8)
        if let env = try? JSONDecoder().decode(BaseEnvelope.self, from: data), env.ok == false {
            let trimmed = env.error?.trimmingCharacters(in: .whitespacesAndNewlines)
            let message = (trimmed?.isEmpty == false) ? trimmed : nil
            let lower = (message ?? "").lowercased()
            let matchesTOTPFallback = lower.contains("两步验证") || lower.contains("2fa") || lower.contains("totp")
            if env.totpRequired == true || matchesTOTPFallback {
                throw MobileBridgeError.totpRequired(message ?? "请输入两步验证码")
            }
            throw MobileBridgeError.message(message ?? "操作失败")
        }
    }

    public static func sanitizePassword(_ password: String) -> String {
        String(password.unicodeScalars.filter { $0 != "\r" && $0 != "\n" })
    }

    // MARK: - Mesh Accounts and Peers

    public func login(
        serverURL: String,
        username: String,
        password: String,
        totpCode: String? = nil,
        deviceName: String
    ) async throws -> MobileAuthBundle {
        var payload: [String: Any] = [
            "action": "login",
            "serverUrl": serverURL,
            "username": username.trimmingCharacters(in: .whitespacesAndNewlines),
            "password": Self.sanitizePassword(password),
            "deviceName": deviceName,
        ]
        if let cleanCode = totpCode?.trimmingCharacters(in: .whitespacesAndNewlines), !cleanCode.isEmpty {
            payload["totpCode"] = cleanCode
        }
        let data = try await meshRPC(payload)
        struct Resp: Decodable { var bundle: MobileAuthBundle }
        return try MeshJSON.makeDecoder().decode(Resp.self, from: data).bundle
    }

    public func register(serverURL: String, username: String, password: String, deviceName: String) async throws -> MobileAuthBundle {
        let data = try await meshRPC([
            "action": "register",
            "serverUrl": serverURL,
            "username": username.trimmingCharacters(in: .whitespacesAndNewlines),
            "password": Self.sanitizePassword(password),
            "deviceName": deviceName,
        ])
        struct Resp: Decodable { var bundle: MobileAuthBundle }
        return try MeshJSON.makeDecoder().decode(Resp.self, from: data).bundle
    }

    public func restoreSession(_ bundle: MobileAuthBundle) async throws -> MobileAuthBundle {
        struct Req: Encodable {
            var action = "restoreSession"
            var bundle: MobileAuthBundle
        }
        let data = try await invokeEncodedMeshCallRaw(Req(bundle: bundle))
        try checkOK(String(decoding: data, as: UTF8.self))
        struct Resp: Decodable { var bundle: MobileAuthBundle }
        return try MeshJSON.makeDecoder().decode(Resp.self, from: data).bundle
    }

    public func refreshToken() async throws -> MobileAuthBundle {
        let data = try await meshRPC(["action": "refreshToken"])
        struct Resp: Decodable { var bundle: MobileAuthBundle }
        return try MeshJSON.makeDecoder().decode(Resp.self, from: data).bundle
    }

    public func logout() async throws -> MeshDaemonStatus {
        let data = try await meshRPC(["action": "logout"])
        struct Resp: Decodable { var status: MeshDaemonStatus }
        return try MeshJSON.makeDecoder().decode(Resp.self, from: data).status
    }

    public func status() async throws -> MeshDaemonStatus {
        let data = try await meshRPC(["action": "status"])
        struct Resp: Decodable { var status: MeshDaemonStatus }
        return try MeshJSON.makeDecoder().decode(Resp.self, from: data).status
    }

    public func refreshPeers() async throws -> MeshDaemonStatus {
        let data = try await meshRPC(["action": "refreshPeers"])
        struct Resp: Decodable { var status: MeshDaemonStatus }
        return try MeshJSON.makeDecoder().decode(Resp.self, from: data).status
    }

    public func pingPeer(peerID: String) async throws -> MeshPeerRuntimeStatus {
        let data = try await meshRPC(["action": "pingPeer", "peerId": peerID])
        struct Resp: Decodable { var peerStatus: MeshPeerRuntimeStatus }
        return try MeshJSON.makeDecoder().decode(Resp.self, from: data).peerStatus
    }

    public func redeemShare(serverURL: String, code: String) async throws -> MeshShareGrantInfo {
        let data = try await meshRPC(["action": "redeemShare", "serverUrl": serverURL, "code": code])
        struct Resp: Decodable { var grant: MeshShareGrantInfo }
        return try MeshJSON.makeDecoder().decode(Resp.self, from: data).grant
    }

    private struct MeshControlRequest<Body: Encodable>: Encodable {
        var action = "meshControl"
        var method: String
        var path: String
        var body: Body
        var timeoutSeconds: Int
    }

    private struct MeshControlEnvelope<Payload: Decodable>: Decodable {
        var ok: Bool?
        var statusCode: Int?
        var body: Payload?
        var error: String?
    }

    public func meshControl<Body: Encodable, Response: Decodable & Sendable>(
        method: String,
        path: String,
        body: Body,
        timeoutSeconds: Int = 15
    ) async throws -> Response {
        let req = MeshControlRequest(method: method, path: path, body: body, timeoutSeconds: timeoutSeconds)
        let data = try await invokeEncodedMeshCallRaw(req)
        let rawString = String(decoding: data, as: UTF8.self)
        try checkOK(rawString)
        let envelope = try MeshJSON.makeDecoder().decode(MeshControlEnvelope<Response>.self, from: data)
        guard let payload = envelope.body else {
            throw MobileBridgeError.message(envelope.error?.isEmpty == false ? envelope.error! : "组网控制响应缺少正文数据")
        }
        return payload
    }

    public func approvePeerNode(nodeID: String, approved: Bool = true) async throws -> MeshDaemonStatus {
        try await meshControl(
            method: "POST",
            path: "/v1/nodes/approve",
            body: MeshApproveNodeRequest(nodeId: nodeID, approved: approved)
        )
    }

    public func deletePeerNode(nodeID: String) async throws -> MeshDaemonStatus {
        try await meshControl(
            method: "POST",
            path: "/v1/nodes/delete",
            body: MeshDeleteNodeRequest(nodeId: nodeID)
        )
    }
}
