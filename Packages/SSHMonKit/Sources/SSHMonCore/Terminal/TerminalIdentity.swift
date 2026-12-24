import Foundation

/// A tab's own identity. A tab holds one or more panes and never shares its
/// identity with any of them, so tab-level state (selection, session list, bot
/// binding, quota relay, notification target, SFTP scope) cannot be keyed by a pane.
///
/// `init(_:)` exists only for real boundaries: persisted records, string protocols
/// and `Identifiable` adapters. Code inside the app passes the typed value.
public struct TerminalTabID: Hashable, Sendable, Codable, CustomStringConvertible {
    public let rawValue: UUID

    public init() { rawValue = UUID() }
    public init(_ rawValue: UUID) { self.rawValue = rawValue }

    /// Encodes as the bare UUID, so stored layouts and bot records keep their bytes.
    public init(from decoder: Decoder) throws {
        rawValue = try decoder.singleValueContainer().decode(UUID.self)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    public var uuidString: String { rawValue.uuidString }
    public var description: String { rawValue.uuidString }
}

/// One pane's identity: the leaf of a tab's layout that owns a PTY. Focus,
/// approvals, timeline events and the PTY itself follow the pane.
public struct TerminalPaneID: Hashable, Sendable, Codable, CustomStringConvertible {
    public let rawValue: UUID

    public init() { rawValue = UUID() }
    public init(_ rawValue: UUID) { self.rawValue = rawValue }

    /// Encodes as the bare UUID, so stored layouts keep their bytes.
    public init(from decoder: Decoder) throws {
        rawValue = try decoder.singleValueContainer().decode(UUID.self)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    public var uuidString: String { rawValue.uuidString }
    public var description: String { rawValue.uuidString }
}
