import Foundation
import SSHMonCore

/// Sanitized, credential-free topology archive for backing up or migrating SSH Mon servers and channels.
public struct SSHMonConfigurationArchive: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 1
    public static let maximumBytes = 4 * 1_024 * 1_024

    public var schemaVersion: Int
    public var app: String
    public var exportedAt: Date
    public var jumpChannels: [SSHJumpChannel]
    public var servers: [ServerDefinition]
    public var defaultPanelPreferences: PanelPreferences
    public var dockPreferences: MonitorDockPreferences

    public init(schemaVersion: Int = Self.currentSchemaVersion,
                app: String = "SSH Mon",
                exportedAt: Date = Date(),
                jumpChannels: [SSHJumpChannel],
                servers: [ServerDefinition],
                defaultPanelPreferences: PanelPreferences,
                dockPreferences: MonitorDockPreferences) {
        self.schemaVersion = schemaVersion
        self.app = app
        self.exportedAt = exportedAt
        self.jumpChannels = jumpChannels
        self.servers = servers
        self.defaultPanelPreferences = defaultPanelPreferences
        self.dockPreferences = dockPreferences
    }

    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(self)
    }

    public static func decode(from data: Data) throws -> Self {
        guard data.count <= maximumBytes else {
            throw ArchiveError.fileTooLarge
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let archive = try? decoder.decode(Self.self, from: data) else {
            throw ArchiveError.invalidFormat
        }
        guard archive.schemaVersion == currentSchemaVersion else {
            throw ArchiveError.unsupportedVersion(archive.schemaVersion)
        }
        guard archive.servers.count <= 512, archive.jumpChannels.count <= 128 else {
            throw ArchiveError.fileTooLarge
        }
        for channel in archive.jumpChannels {
            if let message = channel.validationMessage {
                throw ArchiveError.invalidEntry("跳板通道「\(channel.displayName)」无效：\(message)")
            }
        }
        let validChannelIDs = Set(archive.jumpChannels.map(\.id))
        for server in archive.servers {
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
        case fileTooLarge
        case invalidFormat
        case unsupportedVersion(Int)
        case invalidEntry(String)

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
