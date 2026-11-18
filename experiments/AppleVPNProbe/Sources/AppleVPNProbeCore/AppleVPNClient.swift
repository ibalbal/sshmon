import Foundation
import Security
import NetworkExtension

public enum VPNOperationStage: String, Sendable {
    case credentials = "准备钥匙串凭据"
    case configuration = "准备 IPsec 配置"
    case save = "保存系统 VPN 配置"
    case reload = "重新读取 VPN 配置"
    case connect = "启动 IPsec 连接"
    case endpoint = "更新测试网关地址"
}

public struct VPNOperationFailure: Error, LocalizedError, Sendable {
    public let stage: VPNOperationStage
    public let reason: String
    public var errorDescription: String? { "\(stage.rawValue)：\(reason)" }
    public init(stage: VPNOperationStage, error: Error) {
        self.stage = stage
        let value = error as NSError
        reason = (error as? ProbeFailure)?.localizedDescription ?? "\(value.domain) / \(value.code)"
    }
}

public struct SigningReport: Sendable, Codable {
    public let hasPersonalVPNEntitlement: Bool
    public let teamIdentifier: String?
    public let hasEmbeddedProfile: Bool
    public let inspectionStatus: Int32

    public static func current() -> Self {
        var code: SecCode?
        let status = SecCodeCopySelf([], &code)
        var staticCode: SecStaticCode?
        let staticStatus = code.map { SecCodeCopyStaticCode($0, [], &staticCode) } ?? status
        var info: CFDictionary?
        let result = staticCode.map { SecCodeCopySigningInformation($0, SecCSFlags(rawValue: kSecCSSigningInformation), &info) } ?? staticStatus
        let dictionary = info as? [String: Any] ?? [:]
        let entitlements = dictionary[kSecCodeInfoEntitlementsDict as String] as? [String: Any] ?? [:]
        return Self(hasPersonalVPNEntitlement: (entitlements["com.apple.developer.networking.vpn.api"] as? [String])?.contains("allow-vpn") == true,
                    teamIdentifier: dictionary[kSecCodeInfoTeamIdentifier as String] as? String,
                    hasEmbeddedProfile: Bundle.main.url(forResource: "embedded", withExtension: "provisionprofile") != nil,
                    inspectionStatus: result)
    }

    public var readyForConnection: Bool { inspectionStatus == errSecSuccess && hasPersonalVPNEntitlement && teamIdentifier != nil }
}

/// Owns only test items under a dedicated service, with no access to Pi's secrets.
@MainActor
final class ProbeSecretStore {
    private let service = (Bundle.main.bundleIdentifier ?? "com.sshmon.AppleVPNProbe") + ".test-credentials"
    private let account = UUID().uuidString

    func store(_ secret: String, kind: String) throws -> Data {
        guard !secret.isEmpty else { throw ProbeFailure.message("请输入两项认证凭据。") }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service, kSecAttrAccount as String: account + "." + kind,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            kSecAttrSynchronizable as String: false,
            kSecValueData as String: Data(secret.utf8), kSecReturnPersistentRef as String: true
        ]
        var result: CFTypeRef?
        let status = SecItemAdd(query as CFDictionary, &result)
        guard status == errSecSuccess, let reference = result as? Data else {
            throw ProbeFailure.message("无法创建测试钥匙串引用，OSStatus=\(status)。")
        }
        return reference
    }

    func removeCurrentItems() {
        for kind in ["password", "psk"] {
            SecItemDelete([kSecClass as String: kSecClassGenericPassword,
                           kSecAttrService as String: service,
                           kSecAttrAccount as String: account + "." + kind] as CFDictionary)
        }
    }

    func removeAllProbeItems() {
        SecItemDelete([kSecClass as String: kSecClassGenericPassword,
                       kSecAttrService as String: service] as CFDictionary)
    }
}

@MainActor
public final class AppleVPNClient {
    public nonisolated static let configurationName = "SSHMon · Apple IPsec 验证"
    private let manager = NEVPNManager.shared()
    private let secrets = ProbeSecretStore()
    private var authorization: AuthorizationRef?
    public private(set) var didLoad = false

    public init() {}
    public var status: NEVPNStatus { manager.connection.status }
    public var connectionIdentifier: ObjectIdentifier { ObjectIdentifier(manager.connection) }
    public var ownsConfiguration: Bool { manager.localizedDescription == Self.configurationName }
    public var hasConfiguration: Bool { manager.protocolConfiguration != nil }
    public var canReuseConfiguration: Bool {
        guard ownsConfiguration, let value = manager.protocolConfiguration as? NEVPNProtocolIPSec else { return false }
        return value.passwordReference?.isEmpty == false && value.sharedSecretReference?.isEmpty == false
    }

    public func load() async throws {
        if authorization == nil {
            var value: AuthorizationRef?
            let result = AuthorizationCreate(nil, nil, [], &value)
            guard result == errAuthorizationSuccess, let value else {
                throw ProbeFailure.message("无法创建 macOS 配置授权对象，OSStatus=\(result)。")
            }
            authorization = value; manager.setAuthorization(value)
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            manager.loadFromPreferences { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            }
        }
        didLoad = true
    }

    public func configureAndStart(profile: IPSecProfile, password: String, sharedSecret: String) async throws {
        guard SigningReport.current().readyForConnection else {
            throw ProbeFailure.message("需要有效开发者签名和 Personal VPN 权限，临时签名不能完成此项验证。")
        }
        try await load()
        guard !hasConfiguration || ownsConfiguration else {
            throw ProbeFailure.message("此 App 已有其他 VPN 配置，验证器拒绝覆盖。")
        }
        guard status == .invalid || status == .disconnected else {
            throw ProbeFailure.message("验证通道尚未断开，不能覆盖正在使用的配置。")
        }
        guard !password.isEmpty, !sharedSecret.isEmpty else { throw ProbeFailure.message("请输入两项认证凭据。") }
        var attemptedSave = false
        var stage = VPNOperationStage.credentials
        do {
            let passwordRef = try secrets.store(password, kind: "password")
            let pskRef = try secrets.store(sharedSecret, kind: "psk")
            stage = .configuration
            manager.protocolConfiguration = try profile.makeProtocol(passwordReference: passwordRef, sharedSecretReference: pskRef)
            manager.localizedDescription = Self.configurationName
            manager.isOnDemandEnabled = false; manager.onDemandRules = nil; manager.isEnabled = true
            attemptedSave = true
            stage = .save
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                manager.saveToPreferences { error in
                    if let error { continuation.resume(throwing: error) } else { continuation.resume() }
                }
            }
            stage = .reload
            try await load()
            stage = .connect
            try manager.connection.startVPNTunnel()
        } catch {
            if !attemptedSave { secrets.removeCurrentItems() }
            // Persistent configuration might already reference the new items.
            // Cleanup must remove that configuration before deleting its secrets.
            throw VPNOperationFailure(stage: stage, error: error)
        }
    }

    public func stop() {
        guard didLoad, ownsConfiguration else { return }
        manager.connection.stopVPNTunnel()
    }

    /// Retry the explicitly saved test profile without reading keychain data,
    /// changing routes/flags, or re-enabling a profile disabled by another VPN.
    public func startSavedConfiguration(expectedGateway: String, gatewayIPv4Override: String = "") async throws {
        guard SigningReport.current().readyForConnection else { throw ProbeFailure.message("验证 App 签名权限不完整。") }
        try await load()
        let endpoint = gatewayIPv4Override.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : try IPSecProfile.validatedGatewayIPv4(gatewayIPv4Override)
        guard ownsConfiguration, canReuseConfiguration, let saved = manager.protocolConfiguration as? NEVPNProtocolIPSec,
              saved.serverAddress == expectedGateway || (endpoint != nil && saved.serverAddress == endpoint) else {
            throw ProbeFailure.message("没有匹配 Pi 网关的完整测试配置，请重新输入本次凭据。")
        }
        guard manager.isEnabled else {
            throw ProbeFailure.message("测试配置已被系统禁用；为避免影响其他 VPN，不自动重新启用。")
        }
        guard status == .disconnected else { throw ProbeFailure.message("测试连接尚未完全断开。") }
        if let endpoint, saved.serverAddress != endpoint {
            // Only the app-owned test profile is changed. Keep both persistent
            // credential references, identities and enabled flags as loaded.
            let updated = saved.copy() as! NEVPNProtocolIPSec
            updated.serverAddress = endpoint
            manager.protocolConfiguration = updated
            do {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    manager.saveToPreferences { error in
                        if let error { continuation.resume(throwing: error) } else { continuation.resume() }
                    }
                }
                try await load()
            } catch { throw VPNOperationFailure(stage: .endpoint, error: error) }
        }
        do { try manager.connection.startVPNTunnel() }
        catch { throw VPNOperationFailure(stage: .connect, error: error) }
    }

    public func lastDisconnectDiagnostic() async -> String? {
        guard didLoad, ownsConfiguration else { return nil }
        return await withCheckedContinuation { continuation in
            manager.connection.fetchLastDisconnectError { error in
                continuation.resume(returning: error.map(Self.disconnectDiagnostic))
            }
        }
    }

    public nonisolated static func disconnectDiagnostic(_ error: Error) -> String {
        let value = error as NSError
        guard value.domain == NEVPNConnectionErrorDomain else { return "\(value.domain) / \(value.code)" }
        // Public NEVPNConnectionError numeric values from Apple's SDK. Do not
        // dump provider error userInfo or credential-bearing configuration.
        let descriptions: [Int: String] = [
            1: "长时间休眠导致断开", 2: "没有可用网络", 3: "网络发生不可恢复的变化",
            4: "VPN 配置无效", 5: "VPN 网关地址解析失败", 6: "VPN 网关未响应",
            7: "VPN 网关失去响应", 8: "VPN 认证被拒绝", 9: "客户端证书无效",
            10: "客户端证书尚未生效", 11: "客户端证书已过期", 12: "系统 VPN 插件异常",
            13: "找不到 VPN 配置", 14: "VPN 插件被禁用", 15: "IPsec 协议协商失败",
            16: "VPN 网关主动断开", 17: "服务端证书无效", 18: "服务端证书尚未生效",
            19: "服务端证书已过期"
        ]
        return "\(descriptions[value.code] ?? "系统 VPN 连接错误")（\(value.domain) / \(value.code)）"
    }

    public func removeTestConfiguration() async throws {
        try await load()
        guard ownsConfiguration else {
            if !hasConfiguration { secrets.removeAllProbeItems() }
            return
        }
        guard status == .invalid || status == .disconnected else {
            throw ProbeFailure.message("请先断开验证通道，待系统确认断开后再清理。")
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            manager.removeFromPreferences { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            }
        }
        secrets.removeAllProbeItems()
        try await load()
    }

    public static func diagnostic(_ error: Error) -> String {
        // Do not serialize NSError.userInfo or protocol configuration/secret refs.
        let value = error as NSError
        if let failure = error as? ProbeFailure { return failure.localizedDescription }
        if let failure = error as? VPNOperationFailure { return failure.localizedDescription }
        return "\(value.domain) / \(value.code)"
    }
}
