import Foundation
import SwiftTerm

/// Single owner of the parsed PTY / shell-process output producer identity on `parserQueue`.
/// Records the attachment host on `.attached` without advancing semantic output generation, and
/// advances SwiftTerm's semantic output generation through the single entry point
/// `advanceSemanticOutputGeneration()` at one place only: right before the first `feed` of a
/// non-empty, non-synthetic output segment whose `(host, shellGeneration)` differs from the last
/// segment actually fed into the buffer.
struct PTYOutputIdentity: Equatable {
    enum AttachmentHost: Equatable {
        /// Managed PTY identified by its persistent `ptySessionID` and replacement epoch.
        case managed(ptySessionID: String, replacementEpoch: UInt64)
        /// Unmanaged PTY (e.g., direct SSH without `ptySessionID`), scoped to one attachment.
        case unmanaged(attachEpoch: UInt64, handleID: String?, sessionID: String)
    }

    private struct Producer: Equatable {
        let host: AttachmentHost?
        let shellGeneration: UInt64
    }

    private var replacementEpoch: UInt64 = 0
    private var currentHost: AttachmentHost?
    private var lastFedProducer: Producer?

    mutating func reset() {
        replacementEpoch = 0
        currentHost = nil
        lastFedProducer = nil
    }

    /// Records the attachment identity for subsequent output segments without advancing
    /// semantic output generation.
    mutating func recordAttachment(_ info: AirTTYTerminalAttachedInfo, stamp: WriteAdmissionStamp) {
        if info.replacedSession {
            replacementEpoch &+= 1
        }
        if let ptyID = info.ptySessionID, !ptyID.isEmpty {
            currentHost = .managed(ptySessionID: ptyID, replacementEpoch: replacementEpoch)
        } else {
            currentHost = .unmanaged(
                attachEpoch: stamp.attachEpoch,
                handleID: stamp.handleID,
                sessionID: info.sessionID
            )
        }
    }

    /// Evaluates a non-empty, non-synthetic output segment BEFORE its first `feed` into the buffer.
    /// Advances the engine's semantic output generation once when the producing PTY or shell
    /// differs from the last segment actually fed.
    mutating func prepareNonEmptyOutputFeed(
        shellGeneration: UInt64,
        stateGuard: TerminalStateGuard
    ) -> Bool {
        let producer = Producer(host: currentHost, shellGeneration: shellGeneration)
        defer { lastFedProducer = producer }
        guard let previous = lastFedProducer, previous != producer else {
            return false
        }
        stateGuard.advanceSemanticOutputGeneration()
        return true
    }
}

extension TerminalModeSnapshot {
    init(_ guardModes: TerminalGuardModeSnapshot) {
        self.init(
            alternateScreen: guardModes.alternateScreen,
            bracketedPasteMode: guardModes.bracketedPasteMode,
            mouseReportingEnabled: guardModes.mouseReportingEnabled,
            mouseButtonMotionEnabled: guardModes.mouseButtonMotionEnabled,
            mouseAnyMotionEnabled: guardModes.mouseAnyMotionEnabled,
            cursorHidden: guardModes.cursorHidden,
            synchronizedOutput: guardModes.synchronizedOutput
        )
    }
}

extension TerminalStateGuard {
    @discardableResult
    func applySemanticSummary(to state: inout TerminalSessionState) -> UInt64 {
        let summary = semanticStateSummary()
        state.modes = TerminalModeSnapshot(summary.modes)
        state.semanticRevision = summary.revision
        return summary.revision
    }
}

extension TerminalSessionCore {
    private func unavailableSemanticSnapshot() -> TerminalSemanticSnapshot {
        TerminalSemanticSnapshot(
            sessionID: id,
            revision: 0,
            bufferGeneration: 0,
            reflowGeneration: 0,
            historyTrimBaseline: 0,
            blocks: []
        )
    }

    /// Reads an atomic point-in-time semantic snapshot between parse slices (§13.6.1).
    /// Returns a redacted empty snapshot when the session is unauthorized, forgotten, or mid-restore.
    public func semanticSnapshot() async -> TerminalSemanticSnapshot {
        guard canRead else { return unavailableSemanticSnapshot() }
        let snapshot = await driver.semanticSnapshot()
        return canRead ? snapshot : unavailableSemanticSnapshot()
    }

    /// Extracts logical command output validated against this Core, `revision`, and `blockID` (§13.6.1).
    public func commandOutput(
        blockID: UInt64,
        revision: UInt64,
        includeCommand: Bool
    ) async throws -> String {
        guard canRead else { throw TerminalSemanticReadError.unavailable }
        let text = try await driver.commandOutput(
            blockID: blockID,
            revision: revision,
            includeCommand: includeCommand
        )
        guard canRead else { throw TerminalSemanticReadError.unavailable }
        return text
    }
}

extension TerminalSessionParserDriver {
    func semanticSnapshot() async -> TerminalSemanticSnapshot {
        await withCheckedContinuation { cont in
            parserQueue.async { [sessionID, stateGuard, scope = checkpointController.scope] in
                guard scope.isLive else {
                    cont.resume(returning: TerminalSemanticSnapshot(
                        sessionID: sessionID,
                        revision: 0,
                        bufferGeneration: 0,
                        reflowGeneration: 0,
                        historyTrimBaseline: 0,
                        blocks: []
                    ))
                    return
                }
                let raw = stateGuard.semanticSnapshot()
                cont.resume(returning: TerminalSemanticSnapshot(
                    sessionID: sessionID,
                    revision: raw.revision,
                    bufferGeneration: raw.bufferGeneration,
                    reflowGeneration: raw.reflowGeneration,
                    historyTrimBaseline: raw.historyTrimBaseline,
                    blocks: raw.blocks
                ))
            }
        }
    }

    func commandOutput(
        blockID: UInt64,
        revision: UInt64,
        includeCommand: Bool
    ) async throws -> String {
        try await withCheckedThrowingContinuation { cont in
            parserQueue.async { [stateGuard, scope = checkpointController.scope] in
                guard scope.isLive else {
                    cont.resume(throwing: TerminalSemanticReadError.unavailable)
                    return
                }
                do {
                    let output = try stateGuard.extractCommandOutput(
                        blockID: blockID,
                        revision: revision,
                        includeCommand: includeCommand
                    )
                    guard scope.isLive else {
                        cont.resume(throwing: TerminalSemanticReadError.unavailable)
                        return
                    }
                    cont.resume(returning: output)
                } catch let error as TerminalGuardSemanticReadError {
                    switch error {
                    case .stale:
                        cont.resume(throwing: TerminalSemanticReadError.stale)
                    case .notFound:
                        cont.resume(throwing: TerminalSemanticReadError.notFound)
                    case .unavailable:
                        cont.resume(throwing: TerminalSemanticReadError.unavailable)
                    }
                } catch {
                    cont.resume(throwing: TerminalSemanticReadError.unavailable)
                }
            }
        }
    }
}
