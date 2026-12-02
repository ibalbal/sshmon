//
//  SemanticCommandBlock.swift
//  SwiftTerm
//
//  Public OSC 133 semantic shell command block models and buffer-line marker primitives.
//

import Foundation

/// Lifecycle phase of an OSC 133 semantic shell command block.
public enum SemanticCommandPhase: Sendable, Equatable {
    /// `OSC 133 ; A` received: primary prompt is being rendered.
    case prompt
    /// `OSC 133 ; B` received: interactive command input region has begun.
    case commandInput
    /// `OSC 133 ; C` received: command has started executing and emitting output.
    case running
    /// `OSC 133 ; D [; exitCode]` received (or superseded by a subsequent prompt): execution finished.
    case finished
}

/// Structured command block reconstructed from OSC 133 semantic markers in a terminal `Buffer`.
/// All row indices are 0-based buffer coordinates in `0 ..< displayBuffer.lines.count`.
public struct SemanticCommandBlock: Identifiable, Equatable, Sendable {
    public let id: UInt64
    public let phase: SemanticCommandPhase
    public let promptRowRange: ClosedRange<Int>
    public let promptStartCol: Int
    public let commandRowRange: ClosedRange<Int>?
    public let commandStartCol: Int?
    public let outputRowRange: ClosedRange<Int>?
    public let commandText: String?
    public let exitCode: Int?
    public let startTime: Date?
    public let endTime: Date?

    /// Internal exact column anchors used for precise output/command text extraction.
    let outputStartCol: Int?
    let outputEndColExclusive: Int?

    public init(
        id: UInt64,
        phase: SemanticCommandPhase,
        promptRowRange: ClosedRange<Int>,
        promptStartCol: Int,
        commandRowRange: ClosedRange<Int>?,
        commandStartCol: Int?,
        outputRowRange: ClosedRange<Int>?,
        commandText: String?,
        exitCode: Int?,
        startTime: Date?,
        endTime: Date?,
        outputStartCol: Int? = nil,
        outputEndColExclusive: Int? = nil
    ) {
        self.id = id
        self.phase = phase
        self.promptRowRange = promptRowRange
        self.promptStartCol = promptStartCol
        self.commandRowRange = commandRowRange
        self.commandStartCol = commandStartCol
        self.outputRowRange = outputRowRange
        self.commandText = commandText
        self.exitCode = exitCode
        self.startTime = startTime
        self.endTime = endTime
        self.outputStartCol = outputStartCol
        self.outputEndColExclusive = outputEndColExclusive
    }

    /// 0-based buffer row where the prompt started.
    public var promptStartRow: Int { promptRowRange.lowerBound }

    /// Full buffer row span covering prompt, command input, and output.
    public var fullRowRange: ClosedRange<Int> {
        let lower = promptRowRange.lowerBound
        var upper = promptRowRange.upperBound
        if let cmd = commandRowRange {
            upper = max(upper, cmd.upperBound)
        }
        if let out = outputRowRange {
            upper = max(upper, out.upperBound)
        }
        return lower...max(lower, upper)
    }

    /// Wall-clock execution duration once the command has finished.
    public var duration: TimeInterval? {
        guard let startTime, let endTime else { return nil }
        return max(0, endTime.timeIntervalSince(startTime))
    }

    /// `true` when `exitCode == 0`, `false` when non-zero, `nil` while running or when exit status was omitted.
    public var isSuccess: Bool? {
        exitCode.map { $0 == 0 }
    }

    /// Returns finished duration or live elapsed runtime if the command is currently `.running`.
    public func liveDuration(now: Date = Date()) -> TimeInterval? {
        if let duration {
            return duration
        }
        guard phase == .running, let startTime else { return nil }
        return max(0, now.timeIntervalSince(startTime))
    }
}

struct BufferLineSemanticMarker: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case promptStart
        case commandStart
        case commandExecuted
        case commandFinished(exitCode: Int?)
    }

    var kind: Kind
    var blockID: UInt64
    var col: Int
}

struct SemanticBlockMetadata: Equatable, Sendable {
    var id: UInt64
    var phase: SemanticCommandPhase
    var commandText: String?
    var exitCode: Int?
    var promptTime: Date
    var startTime: Date?
    var endTime: Date?
}
