import Foundation

/// Reusable, credential-free SSH identity metadata persisted in UserDefaults / configuration archives.
/// Actual secrets (passwords, private key PEMs, key passphrases) live exclusively in Keychain or Secure Enclave.
public struct SSHIdentityProfile: Identifiable, Codable, Equatable, Hashable, Sendable {
    public var id: UUID
    public var name: String
    public var username: String
    public var authentication: AuthenticationMethod
    public var privateKeyPath: String
    public var privateKeyBookmarkBase64: String?
    public var certificatePath: String?
    public var certificateBookmarkBase64: String?
    public var identityAgent: String?
    public var publicKey: String?
    public var fingerprint: String?
    /// Local Keychain field → immutable storage revision. Empty values are explicit deletions.
    public var credentialFields: [String: String]?
    public var hasSavedPassword: Bool
    public var hasSavedPassphrase: Bool
    public var createdAt: Date
    public var updatedAt: Date

    public init(
        id: UUID = UUID(), name: String = "", username: String = "",
        authentication: AuthenticationMethod = .privateKey, privateKeyPath: String = "",
        privateKeyBookmarkBase64: String? = nil,
        certificatePath: String? = nil,
        certificateBookmarkBase64: String? = nil,
        identityAgent: String? = nil,
        publicKey: String? = nil, fingerprint: String? = nil,
        hasSavedPassword: Bool = false, hasSavedPassphrase: Bool = false,
        createdAt: Date = Date(), updatedAt: Date = Date()
    ) {
        self.id = id; self.name = name; self.username = username
        self.authentication = authentication; self.privateKeyPath = privateKeyPath
        self.privateKeyBookmarkBase64 = (privateKeyBookmarkBase64?.isEmpty == false) ? privateKeyBookmarkBase64 : nil
        self.certificatePath = Self.nonEmptyTrimmed(certificatePath)
        self.certificateBookmarkBase64 = (certificateBookmarkBase64?.isEmpty == false) ? certificateBookmarkBase64 : nil
        self.identityAgent = Self.nonEmptyTrimmed(identityAgent)
        self.publicKey = Self.nonEmptyTrimmed(publicKey)
        self.fingerprint = Self.nonEmptyTrimmed(fingerprint)
        self.hasSavedPassword = hasSavedPassword
        self.hasSavedPassphrase = hasSavedPassphrase
        self.createdAt = createdAt; self.updatedAt = updatedAt
    }

    enum CodingKeys: String, CodingKey {
        case id, name, username, authentication, privateKeyPath, privateKeyBookmarkBase64
        case certificatePath, certificateBookmarkBase64, identityAgent
        case publicKey, fingerprint, hasSavedPassword, hasSavedPassphrase, createdAt, updatedAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        username = try c.decodeIfPresent(String.self, forKey: .username) ?? ""
        authentication = try c.decodeIfPresent(AuthenticationMethod.self, forKey: .authentication) ?? .privateKey
        privateKeyPath = try c.decodeIfPresent(String.self, forKey: .privateKeyPath) ?? ""
        let bookmark = try c.decodeIfPresent(String.self, forKey: .privateKeyBookmarkBase64)
        privateKeyBookmarkBase64 = (bookmark?.isEmpty == false) ? bookmark : nil
        certificatePath = Self.nonEmptyTrimmed(try c.decodeIfPresent(String.self, forKey: .certificatePath))
        let certBookmark = try c.decodeIfPresent(String.self, forKey: .certificateBookmarkBase64)
        certificateBookmarkBase64 = (certBookmark?.isEmpty == false) ? certBookmark : nil
        identityAgent = Self.nonEmptyTrimmed(try c.decodeIfPresent(String.self, forKey: .identityAgent))
        publicKey = Self.nonEmptyTrimmed(try c.decodeIfPresent(String.self, forKey: .publicKey))
        fingerprint = Self.nonEmptyTrimmed(try c.decodeIfPresent(String.self, forKey: .fingerprint))
        hasSavedPassword = try c.decodeIfPresent(Bool.self, forKey: .hasSavedPassword) ?? false
        hasSavedPassphrase = try c.decodeIfPresent(Bool.self, forKey: .hasSavedPassphrase) ?? false
        let decodedCreated = try c.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date(timeIntervalSince1970: 0)
        createdAt = decodedCreated
        updatedAt = try c.decodeIfPresent(Date.self, forKey: .updatedAt) ?? decodedCreated
    }

    public static func keychainPrivateKeyPath(for identityID: UUID) -> String {
        "keychain://identity/\(identityID.uuidString.lowercased())"
    }

    public static func secureEnclavePrivateKeyPath(for identityID: UUID) -> String {
        "se://identity/\(identityID.uuidString.lowercased())"
    }

    public var usesKeychainPrivateKey: Bool { privateKeyPath.lowercased().hasPrefix("keychain://") }

    public var usesSecureEnclavePrivateKey: Bool { privateKeyPath.lowercased().hasPrefix("se://") }

    public var sshAuthenticationMethod: SSHAuthenticationMethod {
        switch authentication {
        case .password: return .password
        case .privateKey: return .privateKey
        case .agent: return .automatic
        }
    }

    public var displayName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    public var sanitized: SSHIdentityProfile {
        var copy = self
        copy.name = copy.name.trimmingCharacters(in: .whitespacesAndNewlines)
        copy.username = copy.username.trimmingCharacters(in: .whitespacesAndNewlines)
        copy.privateKeyPath = copy.privateKeyPath.trimmingCharacters(in: .whitespacesAndNewlines)
        copy.certificatePath = Self.nonEmptyTrimmed(copy.certificatePath)
        copy.identityAgent = Self.nonEmptyTrimmed(copy.identityAgent)
        copy.publicKey = Self.nonEmptyTrimmed(copy.publicKey)
        copy.fingerprint = Self.nonEmptyTrimmed(copy.fingerprint)
        if copy.privateKeyBookmarkBase64?.isEmpty == true { copy.privateKeyBookmarkBase64 = nil }
        if copy.certificateBookmarkBase64?.isEmpty == true { copy.certificateBookmarkBase64 = nil }
        return copy
    }

    public var validationMessage: String? {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else { return "请输入身份凭证名称。" }
        guard trimmedName.utf8.count <= 128,
              trimmedName.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) else {
            return "身份凭证名称格式无效或过长（最多 128 字节）。"
        }
        let trimmedUser = username.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedUser.isEmpty {
            let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-\\")
            guard !trimmedUser.hasPrefix("-"), trimmedUser.utf8.count <= 128,
                  trimmedUser.unicodeScalars.allSatisfy({ allowed.contains($0) }) else {
                return "默认登录用户名格式无效。"
            }
        }
        if authentication == .privateKey {
            let trimmedKey = privateKeyPath.trimmingCharacters(in: .whitespacesAndNewlines)
            let hasBookmark = !(privateKeyBookmarkBase64?.isEmpty ?? true)
            let hasCustomAgent = !(identityAgent?.isEmpty ?? true) && identityAgent?.lowercased() != "none"
            guard !trimmedKey.isEmpty || hasBookmark || hasCustomAgent else { return "请选择或生成 SSH 私钥。" }
            if trimmedKey.contains("\0") || trimmedKey.contains("\n") || trimmedKey.contains("\r") {
                return "私钥路径无效。"
            }
            if usesSecureEnclavePrivateKey && (publicKey?.isEmpty ?? true) {
                return "安全隔区（Secure Enclave）密钥缺少公钥元数据，请重新生成。"
            }
        }
        if let cert = certificatePath, cert.contains("\0") || cert.contains("\n") || cert.contains("\r") {
            return "SSH 证书路径无效。"
        }
        if let agent = identityAgent, agent.contains("\0") || agent.contains("\n") || agent.contains("\r") {
            return "SSH Agent 套接字路径无效。"
        }
        return nil
    }

    private static func nonEmptyTrimmed(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return trimmed
    }
}

/// Process-wide thread-safe lookup cache of active `SSHIdentityProfile` metadata.
public final class SSHIdentityRegistry: @unchecked Sendable {
    public static let shared = SSHIdentityRegistry()
    public static let userDefaultsKey = "ssh.identities.v1"

    private let lock = NSLock()
    private var profilesByID: [UUID: SSHIdentityProfile] = [:]
    private var hasExplicitSnapshot = false

    public init() {}

    #if DEBUG
    func makeRestorer() -> @Sendable () -> Void {
        let (profiles, explicit) = lock.withLock { (profilesByID, hasExplicitSnapshot) }
        return { [self] in
            lock.withLock {
                profilesByID = profiles
                hasExplicitSnapshot = explicit
            }
        }
    }
    #endif

    public func replaceAll(_ profiles: [SSHIdentityProfile]) {
        let map = Dictionary(uniqueKeysWithValues: profiles.map { ($0.id, $0) })
        lock.lock(); profilesByID = map; hasExplicitSnapshot = true; lock.unlock()
    }

    public func upsert(_ profile: SSHIdentityProfile) {
        lock.lock(); profilesByID[profile.id] = profile; hasExplicitSnapshot = true; lock.unlock()
    }

    public func remove(id: UUID) {
        lock.lock(); profilesByID.removeValue(forKey: id); lock.unlock()
    }

    public func reset() {
        lock.lock(); profilesByID.removeAll(); hasExplicitSnapshot = false; lock.unlock()
    }

    public func profile(for id: UUID) -> SSHIdentityProfile? {
        lock.lock()
        if let found = profilesByID[id] { lock.unlock(); return found }
        let explicit = hasExplicitSnapshot
        lock.unlock()
        guard !explicit,
              let data = UserDefaults.standard.data(forKey: Self.userDefaultsKey),
              let saved = try? JSONDecoder().decode([SSHIdentityProfile].self, from: data) else {
            return nil
        }
        lock.lock()
        if !hasExplicitSnapshot {
            for item in saved { profilesByID[item.id] = item }
        }
        let resolved = profilesByID[id]
        lock.unlock()
        return resolved
    }
}

/// Parsed result of a pasted SSH endpoint string such as `ops@bastion.example.com:2222`.
public struct SSHParsedEndpoint: Equatable, Sendable {
    public var host: String
    public var port: Int?
    public var username: String?
    public var identityFile: String?

    public init(host: String, port: Int? = nil, username: String? = nil, identityFile: String? = nil) {
        self.host = host; self.port = port; self.username = username; self.identityFile = identityFile
    }
}

public enum SSHConnectionStringParser {
    public static func parseIfComposite(_ raw: String) -> SSHParsedEndpoint? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.lowercased().hasPrefix("ssh ") || trimmed.contains("@") || trimmed.contains(":") {
            guard let parsed = parse(trimmed) else { return nil }
            let changed = parsed.host != trimmed || parsed.port != nil || parsed.username != nil || parsed.identityFile != nil
            return changed ? parsed : nil
        }
        return nil
    }

    public static func parse(_ raw: String) -> SSHParsedEndpoint? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains(where: { $0 == "\n" || $0 == "\r" || $0 == "\0" }) else { return nil }
        var extractedPort: Int?
        var extractedUser: String?
        var extractedIdentityFile: String?
        var targetToken: String?

        if trimmed.lowercased().hasPrefix("ssh ") {
            let tokens = tokenizeSSHCommand(trimmed)
            var index = 1
            while index < tokens.count {
                let token = tokens[index]
                if token == "-p", index + 1 < tokens.count {
                    if let p = Int(tokens[index + 1]), (1...65535).contains(p) { extractedPort = p }
                    index += 2
                } else if token.hasPrefix("-p"), token.count > 2 {
                    if let p = Int(token.dropFirst(2)), (1...65535).contains(p) { extractedPort = p }
                    index += 1
                } else if token == "-l", index + 1 < tokens.count {
                    extractedUser = tokens[index + 1]; index += 2
                } else if token == "-i", index + 1 < tokens.count {
                    extractedIdentityFile = tokens[index + 1]; index += 2
                } else if ["-J", "-o", "-F", "-L", "-R", "-D"].contains(token) {
                    index += 2
                } else if token.hasPrefix("-") {
                    index += 1
                } else if targetToken == nil {
                    targetToken = token; index += 1
                } else {
                    break
                }
            }
        } else {
            guard !trimmed.contains(where: \.isWhitespace) else { return nil }
            targetToken = trimmed
        }

        guard var remainder = targetToken, !remainder.isEmpty else { return nil }
        if remainder.lowercased().hasPrefix("ssh://") {
            remainder = String(remainder.dropFirst("ssh://".count))
            if let slash = remainder.firstIndex(of: "/") { remainder = String(remainder[..<slash]) }
        }
        if let atIndex = remainder.lastIndex(of: "@") {
            let userPart = String(remainder[..<atIndex]).trimmingCharacters(in: .whitespacesAndNewlines)
            let hostPart = String(remainder[remainder.index(after: atIndex)...]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !hostPart.isEmpty else { return nil }
            if !userPart.isEmpty { extractedUser = userPart }
            remainder = hostPart
        }

        var host = remainder
        if remainder.hasPrefix("[") {
            guard let closeIdx = remainder.firstIndex(of: "]") else { return nil }
            let inside = String(remainder[remainder.index(after: remainder.startIndex)..<closeIdx])
            guard !inside.isEmpty else { return nil }
            host = inside
            let suffix = remainder[remainder.index(after: closeIdx)...]
            if suffix.hasPrefix(":") {
                guard let p = Int(suffix.dropFirst()), (1...65535).contains(p) else { return nil }
                extractedPort = p
            } else if !suffix.isEmpty { return nil }
        } else if remainder.filter({ $0 == ":" }).count == 1, let colonIdx = remainder.firstIndex(of: ":") {
            let hostPart = String(remainder[..<colonIdx])
            let portPart = String(remainder[remainder.index(after: colonIdx)...])
            guard !hostPart.isEmpty, let p = Int(portPart), (1...65535).contains(p) else { return nil }
            host = hostPart; extractedPort = p
        }

        guard !host.isEmpty, !host.hasPrefix("-") else { return nil }
        if let user = extractedUser, (user.isEmpty || user.hasPrefix("-")) { return nil }
        return SSHParsedEndpoint(host: host, port: extractedPort, username: extractedUser, identityFile: extractedIdentityFile)
    }

    private static func tokenizeSSHCommand(_ input: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        var quote: Character?
        for ch in input {
            if let activeQuote = quote {
                if ch == activeQuote { quote = nil } else { current.append(ch) }
            } else if ch == "'" || ch == "\"" {
                quote = ch
            } else if ch.isWhitespace {
                if !current.isEmpty { tokens.append(current); current.removeAll(keepingCapacity: true) }
            } else {
                current.append(ch)
            }
        }
        if !current.isEmpty { tokens.append(current) }
        return tokens
    }
}

/// Sanitized, credential-free topology archive for backing up or migrating SSH Mon servers, channels, and identities.
public struct SSHMonConfigurationArchive: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 1
    public static let maximumBytes = 4 * 1_024 * 1_024

    public var schemaVersion: Int
    public var app: String
    public var exportedAt: Date
    public var identities: [SSHIdentityProfile]
    public var jumpChannels: [SSHJumpChannel]
    public var servers: [ServerDefinition]
    public var defaultPanelPreferences: PanelPreferences
    public var dockPreferences: MonitorDockPreferences

    public init(
        schemaVersion: Int = Self.currentSchemaVersion, app: String = "SSH Mon", exportedAt: Date = Date(),
        identities: [SSHIdentityProfile] = [], jumpChannels: [SSHJumpChannel], servers: [ServerDefinition],
        defaultPanelPreferences: PanelPreferences, dockPreferences: MonitorDockPreferences
    ) {
        self.schemaVersion = schemaVersion; self.app = app; self.exportedAt = exportedAt
        self.identities = identities; self.jumpChannels = jumpChannels; self.servers = servers
        self.defaultPanelPreferences = defaultPanelPreferences; self.dockPreferences = dockPreferences
    }

    enum CodingKeys: String, CodingKey {
        case schemaVersion, app, exportedAt, identities, jumpChannels, servers, defaultPanelPreferences, dockPreferences
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try c.decode(Int.self, forKey: .schemaVersion)
        app = try c.decode(String.self, forKey: .app)
        exportedAt = try c.decode(Date.self, forKey: .exportedAt)
        identities = try c.decodeIfPresent([SSHIdentityProfile].self, forKey: .identities) ?? []
        jumpChannels = try c.decode([SSHJumpChannel].self, forKey: .jumpChannels)
        servers = try c.decode([ServerDefinition].self, forKey: .servers)
        defaultPanelPreferences = try c.decode(PanelPreferences.self, forKey: .defaultPanelPreferences)
        dockPreferences = try c.decode(MonitorDockPreferences.self, forKey: .dockPreferences)
    }

    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(self)
    }

    public static func decode(from data: Data) throws -> Self {
        guard data.count <= maximumBytes else { throw ArchiveError.fileTooLarge }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let archive = try? decoder.decode(Self.self, from: data) else { throw ArchiveError.invalidFormat }
        guard archive.schemaVersion == currentSchemaVersion else {
            throw ArchiveError.unsupportedVersion(archive.schemaVersion)
        }
        guard archive.servers.count <= 512, archive.jumpChannels.count <= 128, archive.identities.count <= 256 else {
            throw ArchiveError.fileTooLarge
        }
        let identityByID = Dictionary(uniqueKeysWithValues: archive.identities.map { ($0.id, $0) })
        for identity in archive.identities {
            if let message = identity.validationMessage {
                throw ArchiveError.invalidEntry("身份凭证「\(identity.displayName.isEmpty ? identity.id.uuidString : identity.displayName)」无效：\(message)")
            }
        }
        let validChannelIDs = Set(archive.jumpChannels.map(\.id))
        for channel in archive.jumpChannels {
            let linked = channel.identityID.flatMap { identityByID[$0] }
            do {
                if let parentID = channel.parentJumpChannelID, !validChannelIDs.contains(parentID) {
                    throw SSHError.invalidConfiguration("引用的上级跳板通道不在备份文件中。")
                }
                _ = try SSHJumpChannel.resolveChain(leafID: channel.id, channels: archive.jumpChannels)
                let effectiveUser = channel.username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ? (linked?.username.trimmingCharacters(in: .whitespacesAndNewlines) ?? "")
                    : channel.username.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !effectiveUser.isEmpty else { throw SSHError.invalidConfiguration("请输入跳板用户名。") }
                try SSHConfigurationValidator.validate(channel.configuration(identity: linked))
            } catch {
                throw ArchiveError.invalidEntry("跳板通道「\(channel.displayName)」无效：\(error.localizedDescription)")
            }
        }
        for var server in archive.servers {
            if let id = server.identityID, let linked = identityByID[id] {
                if server.username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { server.username = linked.username }
                server.authentication = linked.authentication
                if server.privateKeyPath.isEmpty { server.privateKeyPath = linked.privateKeyPath }
                if server.privateKeyBookmarkBase64 == nil { server.privateKeyBookmarkBase64 = linked.privateKeyBookmarkBase64 }
                if server.certificatePath == nil { server.certificatePath = linked.certificatePath }
                if server.identityAgent == nil { server.identityAgent = linked.identityAgent }
            }
            if let message = server.validationMessage {
                throw ArchiveError.invalidEntry("服务器「\(server.displayName)」无效：\(message)")
            }
            if let jumpID = server.jumpChannelID, !validChannelIDs.contains(jumpID) {
                throw ArchiveError.invalidEntry("服务器「\(server.displayName)」引用的跳板通道不在备份文件中。")
            }
        }
        return archive
    }

    public enum ArchiveError: LocalizedError, Equatable {
        case fileTooLarge, invalidFormat, unsupportedVersion(Int), invalidEntry(String)
        public var errorDescription: String? {
            switch self {
            case .fileTooLarge: return "配置文件超过允许大小上限。"
            case .invalidFormat: return "不是有效的 SSH Mon 配置文件（JSON 格式无法解析）。"
            case .unsupportedVersion(let v): return "不支持的配置文件版本（v\(v)），请升级 SSH Mon 后再试。"
            case .invalidEntry(let detail): return detail
            }
        }
    }
}
