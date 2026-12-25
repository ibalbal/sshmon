// P2-00 §6.1. The parser owns the opaque state and its matching output offset.
import Foundation

public struct TerminalCheckpoint: Sendable, Equatable {
    public static let formatVersion: UInt16 = 3

    public let sessionID: UUID
    public let ptySessionID: String?
    public let streamOffset: UInt64
    public let shellGeneration: UInt64?
    public let accountID: String
    public let hostNodeID: String
    public let serverID: String?
    public let cols: Int
    public let rows: Int
    public let state: Data
    public let title: String
    public let workingDirectory: String?
    public let savedAt: Date
    /// Lease held while this side was the confirmed controller. Nil means cold restore observes.
    public let controlLease: String?
    let resetParserOnRestore: Bool

    public init(
        sessionID: UUID,
        ptySessionID: String?,
        streamOffset: UInt64,
        shellGeneration: UInt64?,
        accountID: String,
        hostNodeID: String,
        serverID: String? = nil,
        cols: Int,
        rows: Int,
        state: Data,
        title: String,
        workingDirectory: String?,
        savedAt: Date,
        controlLease: String? = nil
    ) {
        self.init(
            sessionID: sessionID,
            ptySessionID: ptySessionID,
            streamOffset: streamOffset,
            shellGeneration: shellGeneration,
            accountID: accountID,
            hostNodeID: hostNodeID,
            serverID: serverID,
            cols: cols,
            rows: rows,
            state: state,
            title: title,
            workingDirectory: workingDirectory,
            savedAt: savedAt,
            controlLease: controlLease,
            resetParserOnRestore: false
        )
    }

    init(
        sessionID: UUID,
        ptySessionID: String?,
        streamOffset: UInt64,
        shellGeneration: UInt64?,
        accountID: String,
        hostNodeID: String,
        serverID: String? = nil,
        cols: Int,
        rows: Int,
        state: Data,
        title: String,
        workingDirectory: String?,
        savedAt: Date,
        controlLease: String? = nil,
        resetParserOnRestore: Bool
    ) {
        self.sessionID = sessionID
        self.ptySessionID = ptySessionID
        self.streamOffset = streamOffset
        self.shellGeneration = shellGeneration
        self.accountID = accountID
        self.hostNodeID = hostNodeID
        self.serverID = serverID
        self.cols = cols
        self.rows = rows
        self.state = state
        self.title = title
        self.workingDirectory = workingDirectory
        self.savedAt = savedAt
        self.controlLease = controlLease
        self.resetParserOnRestore = resetParserOnRestore
    }
}

// On disk: magic (8B) | UInt16 BE version (3) | UInt32 BE metadata length | binary plist | raw state.
// Binary plist preserves Date and full UInt64 precision (including values > Int64.max).
extension TerminalCheckpoint {
    private static let magic = Data("AirTTYCP".utf8)
    private static let versionByteEnd = 8 + MemoryLayout<UInt16>.size
    private static let lengthByteEnd = versionByteEnd + MemoryLayout<UInt32>.size
    private static let maxStateBytes = 32 * 1024 * 1024

    struct MetadataSummary: Sendable {
        let sessionID: UUID
        let accountID: String
        let hostNodeID: String
        let serverID: String?
        let ptySessionID: String?
        let stateBytes: Int
    }

    private struct Metadata: Codable {
        let sessionID: UUID
        let ptySessionID: String?
        let streamOffset: UInt64
        let shellGeneration: UInt64?
        let accountID: String
        let hostNodeID: String
        let serverID: String?
        let cols: Int
        let rows: Int
        let title: String
        let workingDirectory: String?
        let savedAt: Date
        let controlLease: String?
        let stateBytes: Int
        let resetParserOnRestore: Bool?
    }

    static func hasIncompatibleVersionHeader(_ data: Data) -> Bool {
        guard data.count >= versionByteEnd, data.starts(with: magic) else {
            return false
        }
        let base = data.startIndex
        let version = data[(base + magic.count)..<(base + versionByteEnd)]
            .reduce(UInt16(0)) { ($0 << 8) | UInt16($1) }
        return version != formatVersion
    }

    func header() throws -> Data {
        guard Self.isValidFields(
            ptySessionID: ptySessionID,
            shellGeneration: shellGeneration,
            accountID: accountID,
            hostNodeID: hostNodeID,
            cols: cols,
            rows: rows,
            stateCount: state.count,
            controlLease: controlLease
        ) else {
            throw TerminalCheckpointStoreError.invalidCheckpoint
        }

        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let metadata = try encoder.encode(Metadata(
            sessionID: sessionID,
            ptySessionID: ptySessionID,
            streamOffset: streamOffset,
            shellGeneration: shellGeneration,
            accountID: accountID,
            hostNodeID: hostNodeID,
            serverID: serverID,
            cols: cols,
            rows: rows,
            title: title,
            workingDirectory: workingDirectory,
            savedAt: savedAt,
            controlLease: controlLease,
            stateBytes: state.count,
            resetParserOnRestore: resetParserOnRestore ? true : nil
        ))
        guard let length = UInt32(exactly: metadata.count), length > 0 else {
            throw TerminalCheckpointStoreError.invalidCheckpoint
        }

        var header = Data()
        header.reserveCapacity(Self.lengthByteEnd + metadata.count)
        header.append(Self.magic)
        withUnsafeBytes(of: Self.formatVersion.bigEndian) { header.append(contentsOf: $0) }
        withUnsafeBytes(of: length.bigEndian) { header.append(contentsOf: $0) }
        header.append(metadata)
        return header
    }

    /// Lightweight metadata-only reader for directory catalog scan and ownership checks without
    /// reading or copying up to 32 MiB of opaque terminal state into memory.
    static func decodeMetadataSummary(
        fromFileAt url: URL,
        sessionID: UUID,
        fileSize: Int
    ) throws -> MetadataSummary? {
        let corrupt = CocoaError(.fileReadCorruptFile)
        guard fileSize >= versionByteEnd else { throw corrupt }
        let handle = try FileHandle(forReadingFrom: url)
        defer {
            do { try handle.close() }
            catch { TerminalCheckpointStore.report("close-metadata", error) }
        }

        guard let prefix = try handle.read(upToCount: min(fileSize, lengthByteEnd)),
              prefix.count >= versionByteEnd,
              prefix.starts(with: magic) else {
            throw corrupt
        }
        let base = prefix.startIndex
        let version = prefix[(base + magic.count)..<(base + versionByteEnd)]
            .reduce(UInt16(0)) { ($0 << 8) | UInt16($1) }
        guard version == formatVersion else { return nil }
        guard prefix.count >= lengthByteEnd else { throw corrupt }

        let rawLength = prefix[(base + versionByteEnd)..<(base + lengthByteEnd)]
            .reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        let metadataLength = Int(rawLength)
        guard metadataLength > 0, metadataLength <= fileSize - lengthByteEnd else {
            throw corrupt
        }
        let stateCount = fileSize - lengthByteEnd - metadataLength
        guard stateCount > 0, stateCount <= maxStateBytes else {
            throw corrupt
        }

        guard let metadataData = try handle.read(upToCount: metadataLength),
              metadataData.count == metadataLength else {
            throw corrupt
        }
        let metadata = try decodeValidatedMetadata(metadataData, sessionID: sessionID, stateCount: stateCount)
        return MetadataSummary(
            sessionID: sessionID,
            accountID: metadata.accountID,
            hostNodeID: metadata.hostNodeID,
            serverID: metadata.serverID,
            ptySessionID: metadata.ptySessionID,
            stateBytes: stateCount
        )
    }

    /// Returns `nil` ONLY when magic matches `"AirTTYCP"` and version != `formatVersion`.
    /// All other structural or semantic failures throw `CocoaError(.fileReadCorruptFile)`.
    static func decode(_ data: Data, sessionID: UUID) throws -> Self? {
        let corrupt = CocoaError(.fileReadCorruptFile)
        guard data.count >= versionByteEnd, data.starts(with: magic) else {
            throw corrupt
        }

        let base = data.startIndex
        let version = data[(base + magic.count)..<(base + versionByteEnd)]
            .reduce(UInt16(0)) { ($0 << 8) | UInt16($1) }
        guard version == formatVersion else {
            return nil
        }

        guard data.count >= lengthByteEnd else {
            throw corrupt
        }
        let rawLength = data[(base + versionByteEnd)..<(base + lengthByteEnd)]
            .reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        let metadataLength = Int(rawLength)
        guard metadataLength > 0, metadataLength <= data.count - lengthByteEnd else {
            throw corrupt
        }

        let stateOffset = lengthByteEnd + metadataLength
        let stateCount = data.count - stateOffset
        guard stateCount > 0, stateCount <= maxStateBytes else {
            throw corrupt
        }

        let metadataData = data[(base + lengthByteEnd)..<(base + stateOffset)]
        let metadata = try decodeValidatedMetadata(metadataData, sessionID: sessionID, stateCount: stateCount)
        let state = data.subdata(in: (base + stateOffset)..<data.endIndex)
        return Self(
            sessionID: sessionID,
            ptySessionID: metadata.ptySessionID,
            streamOffset: metadata.streamOffset,
            shellGeneration: metadata.shellGeneration,
            accountID: metadata.accountID,
            hostNodeID: metadata.hostNodeID,
            serverID: metadata.serverID,
            cols: metadata.cols,
            rows: metadata.rows,
            state: state,
            title: metadata.title,
            workingDirectory: metadata.workingDirectory,
            savedAt: metadata.savedAt,
            controlLease: metadata.controlLease,
            resetParserOnRestore: metadata.resetParserOnRestore ?? false
        )
    }

    private static func decodeValidatedMetadata(
        _ metadataData: Data,
        sessionID: UUID,
        stateCount: Int
    ) throws -> Metadata {
        let corrupt = CocoaError(.fileReadCorruptFile)
        let metadata: Metadata
        do {
            metadata = try PropertyListDecoder().decode(Metadata.self, from: metadataData)
        } catch {
            throw corrupt
        }
        guard metadata.sessionID == sessionID,
              metadata.stateBytes == stateCount,
              isValidFields(
                  ptySessionID: metadata.ptySessionID,
                  shellGeneration: metadata.shellGeneration,
                  accountID: metadata.accountID,
                  hostNodeID: metadata.hostNodeID,
                  cols: metadata.cols,
                  rows: metadata.rows,
                  stateCount: stateCount,
                  controlLease: metadata.controlLease
              ) else {
            throw corrupt
        }
        return metadata
    }

    private static func isValidFields(
        ptySessionID: String?,
        shellGeneration: UInt64?,
        accountID: String,
        hostNodeID: String,
        cols: Int,
        rows: Int,
        stateCount: Int,
        controlLease: String?
    ) -> Bool {
        guard stateCount > 0, stateCount <= maxStateBytes else { return false }
        guard cols > 0, rows > 0 else { return false }
        if let controlLease, controlLease.isEmpty { return false }
        guard !accountID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !hostNodeID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return false
        }
        if let ptySessionID {
            return CheckpointTarget(ptySessionID) != .invalid
        }
        return shellGeneration == nil
    }
}

extension TerminalCheckpoint {
    /// Lease worth writing: this side is the confirmed controller and the host lease is non-empty.
    static func persistedControlLease(role: TerminalControlRole, control: AirTTYPTYControlState?) -> String? {
        guard role == .controller, let control, control.role == .controller,
              let lease = control.controlLease, !lease.isEmpty else { return nil }
        return lease
    }

    /// Lease that should already be on disk. Unconfirmed control (`control == nil` while the link is still live)
    /// keeps `committed`, so an attach cannot wipe a restored lease before the host speaks.
    /// Daemon restart and a confirmed host exit persist nil. Comparison uses `committed`, not the previous memory value.
    static func durableControlLease(
        link: TerminalSessionState.Link,
        role: TerminalControlRole,
        control: AirTTYPTYControlState?,
        committed: String?
    ) -> String? {
        switch link {
        case .daemonRestarting:
            return nil
        case .ended(let exitCode, _) where exitCode != nil:
            return nil
        default:
            guard control != nil else { return committed }
            return persistedControlLease(role: role, control: control)
        }
    }
}
