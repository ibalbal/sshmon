import Foundation

/// Reusable channel metadata. Passwords and passphrases live only in Keychain.
public struct SSHJumpChannel: Identifiable, Codable, Equatable, Sendable {
    public static let maximumChainDepth = 16

    public var id: UUID
    public var name: String
    public var host: String
    public var port: Int
    public var username: String
    public var authentication: SSHAuthenticationMethod
    public var identityFile: String
    public var identityFiles: [String]
    public var certificatePath: String?
    public var identityAgent: String?
    public var identityID: UUID?
    public var privateKeyBookmarkBase64: String?
    public var certificateBookmarkBase64: String?
    /// Optional upstream jump channel (`parent -> self`), enabling arbitrary multi-hop bastion topologies.
    public var parentJumpChannelID: UUID?
    /// Immutable credential revision referenced by this committed jump record (P2-11 B.16).
    /// Local Keychain field → immutable storage revision. Empty values are explicit deletions.
    public var credentialFields: [String: String]?
    public var credentialRevision: String?

    public init(
        id: UUID = UUID(),
        name: String = "",
        host: String = "",
        port: Int = 22,
        username: String = "",
        authentication: SSHAuthenticationMethod = .password,
        identityFile: String = "",
        identityFiles: [String] = [],
        certificatePath: String? = nil,
        identityAgent: String? = nil,
        identityID: UUID? = nil,
        privateKeyBookmarkBase64: String? = nil,
        certificateBookmarkBase64: String? = nil,
        parentJumpChannelID: UUID? = nil,
        credentialRevision: String? = nil
    ) {
        self.id = id
        self.name = name
        self.host = host
        self.port = port
        self.username = username
        self.authentication = authentication
        self.identityFile = identityFile
        self.identityFiles = identityFiles
        self.certificatePath = (certificatePath?.isEmpty == false) ? certificatePath : nil
        self.identityAgent = (identityAgent?.isEmpty == false) ? identityAgent : nil
        self.identityID = identityID
        self.privateKeyBookmarkBase64 = (privateKeyBookmarkBase64?.isEmpty == false) ? privateKeyBookmarkBase64 : nil
        self.certificateBookmarkBase64 = (certificateBookmarkBase64?.isEmpty == false) ? certificateBookmarkBase64 : nil
        self.parentJumpChannelID = parentJumpChannelID
        self.credentialRevision = credentialRevision
    }

    enum CodingKeys: String, CodingKey {
        case id, name, host, port, username, authentication, identityFile, identityFiles
        case certificatePath, identityAgent, identityID
        case privateKeyBookmarkBase64, certificateBookmarkBase64, parentJumpChannelID, credentialRevision, credentialFields
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        host = try c.decode(String.self, forKey: .host)
        port = try c.decodeIfPresent(Int.self, forKey: .port) ?? 22
        username = try c.decodeIfPresent(String.self, forKey: .username) ?? ""
        authentication = try c.decodeIfPresent(SSHAuthenticationMethod.self, forKey: .authentication) ?? .password
        identityFile = try c.decodeIfPresent(String.self, forKey: .identityFile) ?? ""
        identityFiles = try c.decodeIfPresent([String].self, forKey: .identityFiles) ?? []
        let decodedCert = try c.decodeIfPresent(String.self, forKey: .certificatePath)
        certificatePath = (decodedCert?.isEmpty == false) ? decodedCert : nil
        let decodedAgent = try c.decodeIfPresent(String.self, forKey: .identityAgent)
        identityAgent = (decodedAgent?.isEmpty == false) ? decodedAgent : nil
        identityID = try c.decodeIfPresent(UUID.self, forKey: .identityID)
        let decodedBookmark = try c.decodeIfPresent(String.self, forKey: .privateKeyBookmarkBase64)
        privateKeyBookmarkBase64 = (decodedBookmark?.isEmpty == false) ? decodedBookmark : nil
        let decodedCertBookmark = try c.decodeIfPresent(String.self, forKey: .certificateBookmarkBase64)
        certificateBookmarkBase64 = (decodedCertBookmark?.isEmpty == false) ? decodedCertBookmark : nil
        parentJumpChannelID = try c.decodeIfPresent(UUID.self, forKey: .parentJumpChannelID)
        credentialFields = try c.decodeIfPresent([String: String].self, forKey: .credentialFields)
        credentialRevision = try c.decodeIfPresent(String.self, forKey: .credentialRevision)
    }

    public static func keychainPrivateKeyPath(for channelID: UUID) -> String {
        "keychain://jump/\(channelID.uuidString.lowercased())"
    }

    public static func secureEnclavePrivateKeyPath(for channelID: UUID) -> String {
        "se://jump/\(channelID.uuidString.lowercased())"
    }

    public var usesKeychainPrivateKey: Bool {
        identityFile.lowercased().hasPrefix("keychain://")
    }

    public var usesSecureEnclavePrivateKey: Bool {
        identityFile.lowercased().hasPrefix("se://")
    }

    public var displayName: String {
        name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? host : name
    }

    /// Resolves the ordered outermost-to-innermost jump chain ending at `leafID`,
    /// rejecting missing upstream channels, self-loops, cycles, and excessive chain depth.
    public static func resolveChain(leafID: UUID, channels: [SSHJumpChannel]) throws -> [SSHJumpChannel] {
        let byID = Dictionary(uniqueKeysWithValues: channels.map { ($0.id, $0) })
        var reversedChain: [SSHJumpChannel] = []
        var visited: Set<UUID> = []
        var cursor: UUID? = leafID

        while let currentID = cursor {
            guard visited.insert(currentID).inserted else {
                throw SSHError.invalidConfiguration("跳板通道存在循环引用，请检查上级跳板链路配置。")
            }
            guard reversedChain.count < maximumChainDepth else {
                throw SSHError.invalidConfiguration("多级跳板链路超过最大跳数上限（\(maximumChainDepth) 跳）。")
            }
            guard let channel = byID[currentID] else {
                throw SSHError.invalidConfiguration("跳板通道不存在，请重新选择通道。")
            }
            reversedChain.append(channel)
            cursor = channel.parentJumpChannelID
        }
        return reversedChain.reversed()
    }

    /// Returns candidate upstream jump channels that will NOT form a cycle with `channelID`.
    public static func validParentCandidates(for channelID: UUID, among channels: [SSHJumpChannel]) -> [SSHJumpChannel] {
        channels.filter { candidate in
            guard candidate.id != channelID else { return false }
            var testChannels = channels
            if let idx = testChannels.firstIndex(where: { $0.id == channelID }) {
                testChannels[idx].parentJumpChannelID = candidate.id
            } else {
                testChannels.append(SSHJumpChannel(id: channelID, host: "placeholder", username: "ops", parentJumpChannelID: candidate.id))
            }
            return (try? resolveChain(leafID: channelID, channels: testChannels)) != nil
        }
    }

    public func hasSameAuthenticationTarget(as other: Self) -> Bool {
        id == other.id && host == other.host && port == other.port && username == other.username
            && authentication == other.authentication && identityID == other.identityID
            && parentJumpChannelID == other.parentJumpChannelID
    }

    public func configuration(
        useSavedCredentials: Bool = true,
        allowsInteraction: Bool = true,
        timeout: Int = 30,
        identity: SSHIdentityProfile? = nil,
        upstreamChain: [SSHJumpChannel] = []
    ) -> SSHConnectionConfiguration {
        let resolvedIdentity = identity ?? identityID.flatMap { SSHIdentityRegistry.shared.profile(for: $0) }
        let effectiveAuth = resolvedIdentity?.sshAuthenticationMethod ?? authentication
        let trimmedUser = username.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveUser: String
        if !trimmedUser.isEmpty {
            effectiveUser = trimmedUser
        } else {
            effectiveUser = resolvedIdentity?.username.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        }
        let rawKeyPath = resolvedIdentity.map(\.privateKeyPath) ?? identityFile
        let effectiveKeyFile = ((effectiveAuth == .privateKey || !rawKeyPath.isEmpty) && !rawKeyPath.isEmpty) ? rawKeyPath : nil
        let effectiveBookmark = resolvedIdentity?.privateKeyBookmarkBase64 ?? privateKeyBookmarkBase64
        let effectiveCertPath = resolvedIdentity?.certificatePath ?? certificatePath
        let effectiveCertBookmark = resolvedIdentity?.certificateBookmarkBase64 ?? certificateBookmarkBase64
        let effectiveAgent = resolvedIdentity?.identityAgent ?? identityAgent

        var cfg = SSHConnectionConfiguration(
            identifier: "jump:\(id.uuidString)",
            host: host,
            username: effectiveUser.isEmpty ? nil : effectiveUser,
            port: port,
            authentication: effectiveAuth,
            identityFile: effectiveKeyFile,
            identityFiles: identityFiles,
            certificatePath: effectiveCertPath,
            identityAgent: effectiveAgent,
            usesSSHConfig: false,
            useSavedCredentials: useSavedCredentials,
            allowsAuthenticationInteraction: allowsInteraction,
            connectionTimeoutSeconds: timeout,
            privateKeyBookmarkBase64: effectiveBookmark,
            certificateBookmarkBase64: effectiveCertBookmark,
            identityID: identityID,
            identityProfile: resolvedIdentity,
            jumpChain: upstreamChain
        )
        cfg.credentialFields = credentialFields
        cfg.credentialRef = .jump(id)
        return cfg
    }

    public var validationMessage: String? {
        if parentJumpChannelID == id {
            return "跳板通道的上级跳板不能指向自身。"
        }
        let resolvedIdentity = identityID.flatMap { SSHIdentityRegistry.shared.profile(for: $0) }
        let effectiveUser = username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? (resolvedIdentity?.username.trimmingCharacters(in: .whitespacesAndNewlines) ?? "")
            : username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !effectiveUser.isEmpty else { return "请输入跳板用户名。" }
        do {
            try SSHConfigurationValidator.validate(configuration(identity: resolvedIdentity))
            return nil
        } catch {
            return error.localizedDescription
        }
    }
}

/// Thread-safe in-memory registry of configured `SSHJumpChannel`s so multi-hop `parentJumpChannelID`
/// chains resolve transparently across `ServerDefinition.sshConfiguration(...)` callers.
public final class SSHJumpChannelRegistry: @unchecked Sendable {
    public static let shared = SSHJumpChannelRegistry()

    private let lock = NSLock()
    private var channelsByID: [UUID: SSHJumpChannel] = [:]
    private var orderedChannels: [SSHJumpChannel] = []

    private init() {}

    public func replaceAll(_ channels: [SSHJumpChannel]) {
        lock.lock()
        orderedChannels = channels
        channelsByID = Dictionary(channels.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
        lock.unlock()
    }

    public func allChannels() -> [SSHJumpChannel] {
        lock.lock()
        defer { lock.unlock() }
        return orderedChannels
    }

    public func channel(for id: UUID) -> SSHJumpChannel? {
        lock.lock()
        defer { lock.unlock() }
        return channelsByID[id]
    }
}
