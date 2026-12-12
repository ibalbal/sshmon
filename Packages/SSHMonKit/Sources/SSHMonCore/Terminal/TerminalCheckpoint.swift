// P2-00 §6.1. The parser owns the opaque state and its matching output offset.
import Foundation

public struct TerminalCheckpoint: Sendable, Equatable {
    public static let formatVersion: UInt16 = 1
    public let sessionID: UUID
    public let ptySessionID: String?
    public let streamOffset: UInt64
    public let cols: Int
    public let rows: Int
    public let state: Data
    public let title: String
    public let workingDirectory: String?
    public let savedAt: Date

    public init(
        sessionID: UUID, ptySessionID: String?, streamOffset: UInt64, cols: Int, rows: Int,
        state: Data, title: String, workingDirectory: String?, savedAt: Date
    ) {
        self.sessionID = sessionID
        self.ptySessionID = ptySessionID
        self.streamOffset = streamOffset
        self.cols = cols
        self.rows = rows
        self.state = state
        self.title = title
        self.workingDirectory = workingDirectory
        self.savedAt = savedAt
    }
}

// On disk: magic | UInt16 version | UInt32 metadata length | binary plist | raw state.
// Integers in the fixed header are big endian. The plist preserves dates and UInt64 offsets.
extension TerminalCheckpoint {
    private static let magic = Data("AirTTYCP".utf8)
    private static let maxStateBytes = 32 * 1024 * 1024

    enum EncodingFailure: Error {
        case stateTooLarge, invalidDimensions, metadataTooLarge
    }

    private struct Metadata: Codable {
        let sessionID: UUID
        let ptySessionID: String?
        let streamOffset: UInt64
        let cols: Int
        let rows: Int
        let title: String
        let workingDirectory: String?
        let savedAt: Date
        let stateBytes: Int
    }

    func header() throws -> Data {
        guard state.count <= Self.maxStateBytes else { throw EncodingFailure.stateTooLarge }
        guard cols > 0, rows > 0 else { throw EncodingFailure.invalidDimensions }
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let metadata = try encoder.encode(Metadata(
            sessionID: sessionID, ptySessionID: ptySessionID, streamOffset: streamOffset,
            cols: cols, rows: rows, title: title, workingDirectory: workingDirectory,
            savedAt: savedAt, stateBytes: state.count
        ))
        guard let length = UInt32(exactly: metadata.count) else { throw EncodingFailure.metadataTooLarge }
        var header = Self.magic
        withUnsafeBytes(of: Self.formatVersion.bigEndian) { header.append(contentsOf: $0) }
        withUnsafeBytes(of: length.bigEndian) { header.append(contentsOf: $0) }
        header.append(metadata)
        return header
    }

    /// Only a recognized but incompatible version returns nil. Other failures are read errors.
    static func decode(_ data: Data, sessionID: UUID) throws -> Self? {
        let corrupt = CocoaError(.fileReadCorruptFile)
        let versionEnd = magic.count + MemoryLayout<UInt16>.size
        let lengthEnd = versionEnd + MemoryLayout<UInt32>.size
        guard data.starts(with: magic), data.count >= versionEnd else { throw corrupt }
        let version = data[magic.count..<versionEnd].reduce(UInt16(0)) { ($0 << 8) | UInt16($1) }
        guard version == formatVersion else { return nil }
        guard data.count >= lengthEnd else { throw corrupt }
        let length = data[versionEnd..<lengthEnd].reduce(0) { ($0 << 8) | Int($1) }
        let stateStart = lengthEnd + length
        guard stateStart <= data.count, data.count - stateStart <= maxStateBytes else { throw corrupt }
        let metadata = try PropertyListDecoder().decode(Metadata.self, from: data[lengthEnd..<stateStart])
        guard metadata.sessionID == sessionID, metadata.stateBytes == data.count - stateStart,
              metadata.cols > 0, metadata.rows > 0 else { throw corrupt }
        return Self(
            sessionID: sessionID, ptySessionID: metadata.ptySessionID, streamOffset: metadata.streamOffset,
            cols: metadata.cols, rows: metadata.rows, state: Data(data[stateStart...]),
            title: metadata.title, workingDirectory: metadata.workingDirectory, savedAt: metadata.savedAt
        )
    }
}
