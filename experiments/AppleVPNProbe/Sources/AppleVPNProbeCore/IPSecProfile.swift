import Foundation
import NetworkExtension
import Darwin

public enum ProbeFailure: Error, LocalizedError, Sendable, Equatable {
    case message(String)
    public var errorDescription: String? { if case .message(let text) = self { return text }; return nil }
}

/// Contains public connection metadata only, never passwords or keychain references.
public struct IPSecProfile: Sendable, Equatable {
    public let name: String
    public let gateway: String
    public let username: String
    public let group: String?
    public let remoteIdentifier: String?

    public init(name: String, gateway: String, username: String, group: String? = nil, remoteIdentifier: String? = nil) {
        self.name = name; self.gateway = gateway; self.username = username
        self.group = group; self.remoteIdentifier = remoteIdentifier
    }

    public static func readMacService(named name: String) throws -> Self {
        let url = URL(fileURLWithPath: "/Library/Preferences/SystemConfiguration/preferences.plist")
        return try parse(PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil), named: name)
    }

    public static func parse(_ value: Any, named name: String) throws -> Self {
        guard let root = value as? [String: Any], let services = root["NetworkServices"] as? [String: [String: Any]],
              let service = services.values.first(where: { $0["UserDefinedName"] as? String == name }) else {
            throw ProbeFailure.message("找不到指定的 macOS VPN 配置。")
        }
        guard let interface = service["Interface"] as? [String: Any], interface["Type"] as? String == "IPSec",
              let ipsec = service["IPSec"] as? [String: Any],
              ipsec["AuthenticationMethod"] as? String == "SharedSecret",
              (ipsec["XAuthEnabled"] as? NSNumber)?.boolValue == true else {
            throw ProbeFailure.message("此原型仅验证共享密钥 + XAuth 的 Cisco IPSec，其他协议不在本次测试范围。")
        }
        guard let gateway = ipsec["RemoteAddress"] as? String, !gateway.trimmingCharacters(in: .whitespaces).isEmpty,
              let username = ipsec["XAuthName"] as? String, !username.isEmpty else {
            throw ProbeFailure.message("现有配置缺少网关或 XAuth 账号。")
        }
        return Self(name: name, gateway: gateway, username: username,
                    group: ipsec["LocalIdentifier"] as? String,
                    remoteIdentifier: ipsec["RemoteIdentifier"] as? String)
    }

    public func makeProtocol(passwordReference: Data, sharedSecretReference: Data) throws -> NEVPNProtocolIPSec {
        guard !gateway.isEmpty, !username.isEmpty, !passwordReference.isEmpty, !sharedSecretReference.isEmpty else {
            throw ProbeFailure.message("IPsec 配置或钥匙串引用不完整。")
        }
        let value = NEVPNProtocolIPSec()
        value.serverAddress = gateway; value.username = username
        value.authenticationMethod = .sharedSecret
        value.useExtendedAuthentication = true
        value.localIdentifier = group?.isEmpty == false ? group : nil
        value.remoteIdentifier = remoteIdentifier
        value.passwordReference = passwordReference; value.sharedSecretReference = sharedSecretReference
        value.disconnectOnSleep = false
        value.includeAllNetworks = false
        value.enforceRoutes = false
        // Do not exclude RFC1918 destinations: those may be the intended servers.
        value.excludeLocalNetworks = false
        value.proxySettings = nil
        return value
    }

    public func applyingUsername(_ username: String) throws -> Self {
        guard !username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !username.contains("\0"), !username.contains("\n") else {
            throw ProbeFailure.message("请输入有效的 VPN 账号。")
        }
        return Self(name: name, gateway: gateway, username: username, group: group, remoteIdentifier: remoteIdentifier)
    }

    public static func validatedGatewayIPv4(_ text: String) throws -> String {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        var bytes = in_addr()
        guard value.withCString({ inet_pton(AF_INET, $0, &bytes) }) == 1 else {
            throw ProbeFailure.message("真实网关地址必须是 IPv4。")
        }
        let address = UInt32(bigEndian: bytes.s_addr)
        guard address & 0xfffe0000 != 0xc6120000 else {
            throw ProbeFailure.message("198.18.0.0/15 是测试保留网段，不能作为此次真实公网网关。")
        }
        return value
    }

    public func applyingGatewayIPv4(_ override: String) throws -> Self {
        guard !override.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return self }
        return try Self(name: name, gateway: Self.validatedGatewayIPv4(override), username: username, group: group, remoteIdentifier: remoteIdentifier)
    }
}

public struct ProbeTarget: Sendable, Equatable {
    public static func parseList(_ text: String, port: String) throws -> [Self] {
        let values = text.split(separator: ",", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard values.count <= 2, !values.contains("") else { throw ProbeFailure.message("请填写最多两个 IPv4，用英文逗号分隔。") }
        return try values.map { try Self(address: $0, port: port) }
    }
    public let address: String
    public let port: UInt16
    public init(address: String, port: String) throws {
        var bytes = in_addr()
        guard address.withCString({ inet_pton(AF_INET, $0, &bytes) }) == 1,
              let value = UInt16(port), value > 0 else {
            throw ProbeFailure.message("请输入服务器的 IPv4 地址和有效端口。")
        }
        self.address = address; self.port = value
    }
}
