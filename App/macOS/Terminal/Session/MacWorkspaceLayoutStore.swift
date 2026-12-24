import CryptoKit
import Foundation
import OSLog
import SSHMonCore

private let layoutStoreLogger = Logger(subsystem: "com.airtty.sshmon", category: "MacWorkspaceLayoutStore")

/// Account-scoped workspace window, tab, and split-tree layout manifest (`P2-00` §6.3, `P2-05C.plan.md` §3.2).
///
/// Security invariants:
/// - Stores ONLY structural metadata: window frames, tab order, leaf UUIDs, server UUIDs, split tree ratios,
///   selected tab ID, and optional non-secret local directory/command preset metadata.
/// - Stores ZERO terminal screen text, ZERO credentials, ZERO control leases, and ZERO hook tokens.
struct MacWorkspaceLayoutManifest: Codable, Equatable, Sendable {
    static let currentSchemaVersion = 2

    struct LeafRecord: Codable, Equatable, Sendable {
        let sessionID: TerminalPaneID
        let serverID: UUID
        let isLocal: Bool
        let ptySessionID: String?
        let localDirectory: String?
        let instanceNumber: Int
        let splitPaneSlot: Int

        init(
            sessionID: TerminalPaneID,
            serverID: UUID,
            isLocal: Bool,
            ptySessionID: String? = nil,
            localDirectory: String? = nil,
            instanceNumber: Int = 1,
            splitPaneSlot: Int = 0
        ) {
            self.sessionID = sessionID
            self.serverID = serverID
            self.isLocal = isLocal
            self.ptySessionID = ptySessionID
            self.localDirectory = localDirectory
            self.instanceNumber = max(1, instanceNumber)
            self.splitPaneSlot = max(0, splitPaneSlot)
        }
    }

    struct TabRecord: Codable, Equatable, Sendable {
        let tabID: TerminalTabID
        let serverID: UUID
        let isLocal: Bool
        let splitTree: TerminalSplitTree
        let leaves: [LeafRecord]

        init(
            tabID: TerminalTabID,
            serverID: UUID,
            isLocal: Bool,
            splitTree: TerminalSplitTree,
            leaves: [LeafRecord]
        ) {
            self.tabID = tabID
            self.serverID = serverID
            self.isLocal = isLocal
            self.splitTree = splitTree
            self.leaves = leaves
        }
    }

    struct WindowRecord: Codable, Equatable, Sendable {
        enum Kind: String, Codable, Sendable {
            case workbench
            case workspace
        }

        private enum CodingKeys: String, CodingKey {
            case windowID
            case kind
            case frameString
            case selectedNodeID
            case selectedTabID
            case tabs
        }

        let windowID: UUID
        let kind: Kind
        let frameString: String?
        let selectedNodeID: UUID?
        let selectedTabID: TerminalTabID?
        /// Owned tabs for `.workspace` windows only. Always `nil` (and omitted in JSON) for
        /// `.workbench` windows because all Workbench windows share `workbenchTabs`.
        let tabs: [TabRecord]?

        private init(
            windowID: UUID,
            kind: Kind,
            frameString: String?,
            selectedNodeID: UUID?,
            selectedTabID: TerminalTabID?,
            tabs: [TabRecord]?
        ) {
            self.windowID = windowID
            self.kind = kind
            self.frameString = frameString
            self.selectedNodeID = selectedNodeID
            self.selectedTabID = selectedTabID
            self.tabs = (kind == .workspace) ? (tabs ?? []) : nil
        }

        static func workbench(
            windowID: UUID = UUID(),
            frameString: String? = nil,
            selectedNodeID: UUID? = nil,
            selectedTabID: TerminalTabID? = nil
        ) -> WindowRecord {
            WindowRecord(
                windowID: windowID,
                kind: .workbench,
                frameString: frameString,
                selectedNodeID: selectedNodeID,
                selectedTabID: selectedTabID,
                tabs: nil
            )
        }

        static func workspace(
            windowID: UUID = UUID(),
            frameString: String? = nil,
            selectedNodeID: UUID? = nil,
            selectedTabID: TerminalTabID? = nil,
            tabs: [TabRecord]
        ) -> WindowRecord {
            WindowRecord(
                windowID: windowID,
                kind: .workspace,
                frameString: frameString,
                selectedNodeID: selectedNodeID,
                selectedTabID: selectedTabID,
                tabs: tabs
            )
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            self.windowID = try container.decode(UUID.self, forKey: .windowID)
            let decodedKind = try container.decode(Kind.self, forKey: .kind)
            self.kind = decodedKind
            self.frameString = try container.decodeIfPresent(String.self, forKey: .frameString)
            self.selectedNodeID = try container.decodeIfPresent(UUID.self, forKey: .selectedNodeID)
            self.selectedTabID = try container.decodeIfPresent(TerminalTabID.self, forKey: .selectedTabID)
            self.tabs = (decodedKind == .workspace)
                ? (try container.decodeIfPresent([TabRecord].self, forKey: .tabs) ?? [])
                : nil
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(windowID, forKey: .windowID)
            try container.encode(kind, forKey: .kind)
            try container.encodeIfPresent(frameString, forKey: .frameString)
            try container.encodeIfPresent(selectedNodeID, forKey: .selectedNodeID)
            try container.encodeIfPresent(selectedTabID, forKey: .selectedTabID)
            if kind == .workspace {
                try container.encode(tabs ?? [], forKey: .tabs)
            }
        }
    }

    let schemaVersion: Int
    let savedAt: Date
    let workbenchTabs: [TabRecord]
    let windows: [WindowRecord]

    init(
        schemaVersion: Int = Self.currentSchemaVersion,
        savedAt: Date = Date(),
        workbenchTabs: [TabRecord] = [],
        windows: [WindowRecord]
    ) {
        self.schemaVersion = schemaVersion
        self.savedAt = savedAt
        self.workbenchTabs = workbenchTabs
        self.windows = windows
    }
}

/// Atomic (`0600`) account-scoped layout persistence store (`P2-05C.plan.md` §3.2).
/// Never persists anything when `accountID` is unverified or empty; deleted synchronously on logout.
final class MacWorkspaceLayoutStore: Sendable {
    let directory: URL

    init(directory: URL) {
        self.directory = directory
    }

    func fileURL(forAccountID accountID: String) -> URL {
        let digest = SHA256.hash(data: Data(accountID.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent("workspace-layout-\(hex).json", isDirectory: false)
    }

    private struct SchemaHeader: Decodable {
        let schemaVersion: Int
    }

    func load(forAccountID accountID: String) -> MacWorkspaceLayoutManifest? {
        let trimmed = accountID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let url = fileURL(forAccountID: trimmed)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        do {
            let data = try Data(contentsOf: url)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let header = try decoder.decode(SchemaHeader.self, from: data)
            guard header.schemaVersion == MacWorkspaceLayoutManifest.currentSchemaVersion else {
                layoutStoreLogger.warning("Ignoring workspace layout with unsupported schema version \(header.schemaVersion)")
                return nil
            }
            return try decoder.decode(MacWorkspaceLayoutManifest.self, from: data)
        } catch {
            layoutStoreLogger.error("Failed to load workspace layout manifest: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    func save(_ manifest: MacWorkspaceLayoutManifest, forAccountID accountID: String) throws {
        let trimmed = accountID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let fm = FileManager.default
        if !fm.fileExists(atPath: directory.path) {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(manifest)
        let targetURL = fileURL(forAccountID: trimmed)
        let tmpURL = directory.appendingPathComponent(".layout-\(UUID().uuidString).tmp", isDirectory: false)
        do {
            try data.write(to: tmpURL, options: .atomic)
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tmpURL.path)
            if fm.fileExists(atPath: targetURL.path) {
                _ = try fm.replaceItemAt(targetURL, withItemAt: tmpURL)
            } else {
                try fm.moveItem(at: tmpURL, to: targetURL)
            }
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: targetURL.path)
        } catch {
            if fm.fileExists(atPath: tmpURL.path) {
                do { try fm.removeItem(at: tmpURL) } catch {
                    layoutStoreLogger.error("Failed to clean staging layout file: \(error.localizedDescription, privacy: .public)")
                }
            }
            throw error
        }
    }

    func removeLayout(forAccountID accountID: String) {
        let trimmed = accountID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let url = fileURL(forAccountID: trimmed)
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        do {
            try FileManager.default.removeItem(at: url)
        } catch {
            layoutStoreLogger.error("Failed to remove workspace layout manifest on logout: \(error.localizedDescription, privacy: .public)")
        }
    }
}
