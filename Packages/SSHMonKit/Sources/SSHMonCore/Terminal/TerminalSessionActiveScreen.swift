import Foundation
import SwiftTerm

/// Atomic point-in-time active screen + OSC 133 semantic edit-region snapshot captured in a single `parserQueue` slice.
///
/// Ownership invariants:
/// - `isProvenEmptyShellPrompt` delegates exclusively to SwiftTerm's `terminal.liveCommandEditRegion()`, which verifies
///   `activeBlockID != nil` AND `outputGeneration == currentOutputGeneration` on the active `133;B` `.commandInput` block.
///   Historical blocks from prior PTY generations or cold-restored checkpoints NEVER qualify.
/// - Soft-wrapped logical lines (`TerminalSessionRow.isWrapped`) are reconstructed end-to-end across rows.
public struct TerminalActiveScreenSnapshot: Equatable, Sendable {
    public let sessionID: UUID
    public let semanticRevision: UInt64
    public let latestSemanticBlockID: UInt64?
    public let liveCommandInputBlockID: UInt64?
    public let ptyEditMutationGeneration: UInt64
    public let hasRunningSemanticCommand: Bool
    public let hasSemanticCommandBoundary: Bool
    public let cursorRow: Int
    public let cursorColumn: Int
    public let isAlternateScreen: Bool
    public let isCursorHidden: Bool
    public let hasRecognizedShellPrompt: Bool
    public let rawCursorPrefix: String
    public let rawCursorSuffix: String
    public let hasNonEmptyLinesBelowCursor: Bool
    public let promptCommandInput: String
    public let fullPromptCommandInput: String
    public let visibleLines: [String]
    public let isPasswordPrompt: Bool

    /// True ONLY when SwiftTerm proves a live current-generation OSC 133 `133;B` active command-input region
    /// with zero characters before cursor, after cursor, and below the edit region.
    public var isProvenEmptyShellPrompt: Bool {
        !isAlternateScreen
            && !isPasswordPrompt
            && !hasRunningSemanticCommand
            && hasSemanticCommandBoundary
            && fullPromptCommandInput.isEmpty
            && rawCursorSuffix.isEmpty
            && !hasNonEmptyLinesBelowCursor
    }

    /// True when at a recognized idle shell prompt with the cursor positioned at the very end
    /// of the logical edit buffer (no characters to the right of cursor or on continuation rows below).
    public var isCursorAtEndOfPromptLine: Bool {
        !isAlternateScreen
            && !isPasswordPrompt
            && !hasRunningSemanticCommand
            && hasRecognizedShellPrompt
            && rawCursorSuffix.isEmpty
            && !hasNonEmptyLinesBelowCursor
    }

    public init(
        sessionID: UUID,
        semanticRevision: UInt64 = 0,
        latestSemanticBlockID: UInt64? = nil,
        liveCommandInputBlockID: UInt64? = nil,
        ptyEditMutationGeneration: UInt64 = 0,
        hasRunningSemanticCommand: Bool = false,
        hasSemanticCommandBoundary: Bool = false,
        cursorRow: Int = 0,
        cursorColumn: Int = 0,
        isAlternateScreen: Bool = false,
        isCursorHidden: Bool = false,
        hasRecognizedShellPrompt: Bool = false,
        rawCursorPrefix: String = "",
        rawCursorSuffix: String = "",
        hasNonEmptyLinesBelowCursor: Bool = false,
        promptCommandInput: String = "",
        fullPromptCommandInput: String = "",
        visibleLines: [String] = [],
        isPasswordPrompt: Bool = false
    ) {
        self.sessionID = sessionID
        self.semanticRevision = semanticRevision
        self.latestSemanticBlockID = latestSemanticBlockID
        self.liveCommandInputBlockID = liveCommandInputBlockID
        self.ptyEditMutationGeneration = ptyEditMutationGeneration
        self.hasRunningSemanticCommand = hasRunningSemanticCommand
        self.hasSemanticCommandBoundary = hasSemanticCommandBoundary
        self.cursorRow = cursorRow
        self.cursorColumn = cursorColumn
        self.isAlternateScreen = isAlternateScreen
        self.isCursorHidden = isCursorHidden
        self.hasRecognizedShellPrompt = hasRecognizedShellPrompt
        self.rawCursorPrefix = rawCursorPrefix
        self.rawCursorSuffix = rawCursorSuffix
        self.hasNonEmptyLinesBelowCursor = hasNonEmptyLinesBelowCursor
        self.promptCommandInput = promptCommandInput
        self.fullPromptCommandInput = fullPromptCommandInput
        self.visibleLines = visibleLines
        self.isPasswordPrompt = isPasswordPrompt
    }
}

extension TerminalSessionCore {
    /// True while this session instance remains live, un-forgotten, and authorized for terminal reads.
    public var isReadableSession: Bool { canRead }

    /// Captures the active screen lines, full logical edit region, and live OSC 133 semantic command boundary
    /// atomically in one `parserQueue` slice. Returns an empty snapshot when unauthorized, forgotten, or restoring.
    public func activeScreenSnapshot() async -> TerminalActiveScreenSnapshot {
        guard canRead else { return TerminalActiveScreenSnapshot(sessionID: instanceID) }
        let snapshot = await driver.activeScreenSnapshot(coreInstanceID: instanceID)
        return canRead ? snapshot : TerminalActiveScreenSnapshot(sessionID: instanceID)
    }

    /// Reads the currently selected terminal text if a valid selection exists.
    public func currentSelectedText() async -> String? {
        guard canRead else { return nil }
        let text = await driver.selectedText()
        return canRead ? text : nil
    }

    /// Captures a finished OSC 133 block's command text, output, current semantic revision, and active screen privacy flags
    /// atomically in ONE `parserQueue` slice. Returns `nil` when the session is forgotten, unauthorized (`!canRead`), or non-live (`!scope.isLive`).
    public func completedBlockContext(blockID: UInt64) async -> TerminalCompletedBlockContext? {
        guard canRead else { return nil }
        guard let ctx = await driver.completedBlockContext(blockID: blockID) else { return nil }
        #if DEBUG
        if let hook = driver.afterCompletedBlockReadHookLock.withLock({ $0 }) {
            await hook()
        }
        #endif
        return canRead ? ctx : nil
    }

    #if DEBUG
    func setAfterCompletedBlockReadHook(_ hook: (@Sendable () async -> Void)?) {
        driver.afterCompletedBlockReadHookLock.withLock { $0 = hook }
    }
    #endif
}

public struct TerminalCompletedBlockContext: Equatable, Sendable {
    public let semanticRevision: UInt64
    public let blockCommandText: String?
    public let output: String?
    public let isAlternateScreen: Bool
    public let isPasswordPrompt: Bool

    public init(
        semanticRevision: UInt64,
        blockCommandText: String?,
        output: String?,
        isAlternateScreen: Bool,
        isPasswordPrompt: Bool
    ) {
        self.semanticRevision = semanticRevision
        self.blockCommandText = blockCommandText
        self.output = output
        self.isAlternateScreen = isAlternateScreen
        self.isPasswordPrompt = isPasswordPrompt
    }
}

extension TerminalSessionParserDriver {
    func activeScreenSnapshot(coreInstanceID: UUID) async -> TerminalActiveScreenSnapshot {
        await withCheckedContinuation { cont in
            parserQueue.async { [stateGuard, scope = checkpointController.scope] in
                guard scope.isLive else {
                    cont.resume(returning: TerminalActiveScreenSnapshot(sessionID: coreInstanceID))
                    return
                }
                let semantic = stateGuard.semanticSnapshot()
                let latestFinishedBlock = semantic.blocks.last(where: { $0.phase == .finished })

                let captured = stateGuard.readContent { terminal -> TerminalActiveScreenSnapshot in
                    let isRunningCmd = terminal.hasLiveRunningSemanticCommand()
                    let latestBlockID: UInt64? = isRunningCmd
                        ? (semantic.blocks.last(where: { $0.phase == .running })?.id ?? latestFinishedBlock?.id)
                        : latestFinishedBlock?.id
                    let reader = TerminalSessionScreenReader(terminal: terminal)
                    defer { reader.invalidate() }
                    let visible = reader.visibleLines
                    let buf = terminal.buffer
                    let trimBase = semantic.historyTrimBaseline
                    let cursorAbsRow = max(0, buf.yBase + reader.cursorRow)
                    func bufferLine(at absRow: Int) -> BufferLine? {
                        guard absRow >= 0 else { return nil }
                        return terminal.getScrollInvariantLine(row: trimBase + absRow)
                    }
                    func isRowWrapped(_ absRow: Int) -> Bool {
                        terminal.sessionRow(at: absRow)?.isWrapped == true
                    }

                    var logicalStartRow = cursorAbsRow
                    while logicalStartRow > 0, isRowWrapped(logicalStartRow) {
                        logicalStartRow -= 1
                    }
                    var logicalEndRow = cursorAbsRow
                    while isRowWrapped(logicalEndRow + 1) {
                        logicalEndRow += 1
                    }

                    let rawLogicalPrefix = (bufferLine(at: cursorAbsRow) != nil)
                        ? Self.extractBufferSpan(
                            in: terminal, trimBaseline: trimBase,
                            startRow: logicalStartRow, startCol: 0,
                            endRow: cursorAbsRow, endColExclusive: reader.cursorColumn,
                            trimTrailingOnEnd: false
                        )
                        : ""

                    var hasSemanticBoundary = false
                    var liveEditBlockID: UInt64?
                    var recognizedPrompt = false
                    var editBeforeCursor = ""
                    var editAfterCursor = ""
                    var hasLinesBelow: Bool

                    // Delegate live current-generation OSC 133 `133;B` proof directly to SwiftTerm (`Terminal.liveCommandEditRegion()`).
                    if !isRunningCmd, let liveRegion = terminal.liveCommandEditRegion() {
                        hasSemanticBoundary = true
                        liveEditBlockID = liveRegion.blockID
                        recognizedPrompt = true
                        editBeforeCursor = liveRegion.textBeforeCursor
                        editAfterCursor = liveRegion.textAfterCursor
                        hasLinesBelow = liveRegion.hasNonEmptyScreenRowsBelowEdit
                    } else {
                        editAfterCursor = (bufferLine(at: cursorAbsRow) != nil)
                            ? Self.extractBufferSpan(
                                in: terminal, trimBaseline: trimBase,
                                startRow: cursorAbsRow, startCol: reader.cursorColumn,
                                endRow: logicalEndRow, endColExclusive: nil,
                                trimTrailingOnEnd: true
                            )
                            : ""
                        let afterEditScreenRow = max(reader.cursorRow + 1, (logicalEndRow - buf.yBase) + 1)
                        if afterEditScreenRow < visible.count {
                            hasLinesBelow = visible[max(0, afterEditScreenRow)...].contains {
                                !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            }
                        } else {
                            hasLinesBelow = false
                        }
                    }

                    let isPassword = AirTTYCopilotSanitizer.isPasswordOrSecretPrompt(
                        visibleLines: visible,
                        cursorPrefix: rawLogicalPrefix,
                        cursorRow: reader.cursorRow
                    )
                    if isPassword {
                        hasSemanticBoundary = false
                        liveEditBlockID = nil
                        recognizedPrompt = false
                        editBeforeCursor = ""
                        editAfterCursor = ""
                    } else if !hasSemanticBoundary {
                        let parsed = AirTTYCopilotSanitizer.parsePromptEditLine(
                            rawCursorPrefix: rawLogicalPrefix,
                            rawCursorSuffix: editAfterCursor,
                            hasRunningCommand: isRunningCmd,
                            isPasswordPrompt: false,
                            isAlternateScreen: reader.isAlternateScreen
                        )
                        recognizedPrompt = parsed.recognizedPrompt
                        editBeforeCursor = parsed.inputBeforeCursor
                    }

                    let fullEdit = recognizedPrompt ? (editBeforeCursor + editAfterCursor) : ""
                    return TerminalActiveScreenSnapshot(
                        sessionID: coreInstanceID,
                        semanticRevision: semantic.revision,
                        latestSemanticBlockID: latestBlockID,
                        liveCommandInputBlockID: liveEditBlockID,
                        ptyEditMutationGeneration: self.ptyEditMutationGeneration,
                        hasRunningSemanticCommand: isRunningCmd,
                        hasSemanticCommandBoundary: hasSemanticBoundary,
                        cursorRow: reader.cursorRow,
                        cursorColumn: reader.cursorColumn,
                        isAlternateScreen: reader.isAlternateScreen,
                        isCursorHidden: reader.isCursorHidden,
                        hasRecognizedShellPrompt: recognizedPrompt,
                        rawCursorPrefix: isPassword ? "" : rawLogicalPrefix,
                        rawCursorSuffix: isPassword ? "" : editAfterCursor,
                        hasNonEmptyLinesBelowCursor: hasLinesBelow,
                        promptCommandInput: isPassword ? "" : editBeforeCursor,
                        fullPromptCommandInput: isPassword ? "" : fullEdit,
                        visibleLines: isPassword ? [] : visible,
                        isPasswordPrompt: isPassword
                    )
                }
                cont.resume(returning: captured)
            }
        }
    }

    private static func extractBufferSpan(
        in terminal: Terminal,
        trimBaseline: Int,
        startRow: Int,
        startCol: Int,
        endRow: Int,
        endColExclusive: Int?,
        trimTrailingOnEnd: Bool
    ) -> String {
        guard startRow <= endRow else { return "" }
        let clampedStart = max(0, startRow)
        let clampedEnd = max(clampedStart, endRow)

        var out = ""
        for row in clampedStart...clampedEnd {
            guard let line = terminal.getScrollInvariantLine(row: trimBaseline + row) else { continue }
            if row > clampedStart && terminal.sessionRow(at: row)?.isWrapped != true {
                out.append("\n")
            }
            let left = (row == clampedStart) ? min(max(0, startCol), line.count) : 0
            let right = (row == clampedEnd && endColExclusive != nil) ? min(max(left, endColExclusive!), line.count) : line.count
            guard left < right else { continue }
            let nextIsWrapped = (terminal.sessionRow(at: row + 1)?.isWrapped == true)
            let trimRight = (row < clampedEnd) ? !nextIsWrapped : trimTrailingOnEnd
            out.append(
                line.translateToString(
                    trimRight: trimRight,
                    startCol: left,
                    endCol: right,
                    skipNullCellsFollowingWide: true
                ) { TerminalSessionScreenReader.cellCharacter($0, in: terminal) }
            )
        }
        return out
    }

    func completedBlockContext(blockID: UInt64) async -> TerminalCompletedBlockContext? {
        await withCheckedContinuation { cont in
            parserQueue.async { [stateGuard, scope = checkpointController.scope] in
                guard scope.isLive else {
                    cont.resume(returning: nil)
                    return
                }
                let semantic = stateGuard.semanticSnapshot()
                let cmdText = semantic.blocks.first(where: { $0.id == blockID })?.commandText
                let privacy = stateGuard.readContent { terminal -> (alt: Bool, pwd: Bool) in
                    let reader = TerminalSessionScreenReader(terminal: terminal)
                    defer { reader.invalidate() }
                    let trimBase = semantic.historyTrimBaseline
                    let cursorAbsRow = max(0, terminal.buffer.yBase + reader.cursorRow)
                    var logicalStartRow = cursorAbsRow
                    while logicalStartRow > 0, terminal.sessionRow(at: logicalStartRow)?.isWrapped == true {
                        logicalStartRow -= 1
                    }
                    let prefix = Self.extractBufferSpan(
                        in: terminal, trimBaseline: trimBase, startRow: logicalStartRow, startCol: 0,
                        endRow: cursorAbsRow, endColExclusive: reader.cursorColumn, trimTrailingOnEnd: false
                    )
                    let isPwd = AirTTYCopilotSanitizer.isPasswordOrSecretPrompt(
                        visibleLines: reader.visibleLines, cursorPrefix: prefix, cursorRow: reader.cursorRow
                    )
                    return (reader.isAlternateScreen, isPwd)
                }
                let extractedOutput: String?
                if privacy.pwd {
                    extractedOutput = nil
                } else {
                    do {
                        extractedOutput = try stateGuard.extractCommandOutput(
                            blockID: blockID, revision: semantic.revision, includeCommand: false
                        )
                    } catch {
                        extractedOutput = nil
                    }
                }
                cont.resume(returning: TerminalCompletedBlockContext(
                    semanticRevision: semantic.revision,
                    blockCommandText: cmdText,
                    output: extractedOutput,
                    isAlternateScreen: privacy.alt,
                    isPasswordPrompt: privacy.pwd
                ))
            }
        }
    }
}
