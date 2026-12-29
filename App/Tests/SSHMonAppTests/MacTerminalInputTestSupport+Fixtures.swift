import SSHMonShared
import AppKit
import Foundation
import os
@testable import SSHMonCore
import SSHMonTestSupport
@testable import SwiftTerm
import XCTest
@testable import SSHMonApp

// MARK: - Controllable Transport for Real TerminalSessionCore Integration Tests

final class ControlledTerminalPTYTransport: TerminalPTYTransport {
    private let stateLock = OSAllocatedUnfairLock(initialState: State())
    let events: AsyncStream<AirTTYTerminalEvent>
    private let streamContinuation: AsyncStream<AirTTYTerminalEvent>.Continuation
    let immediateWrites: AsyncStream<Data>
    private let immediateWritesContinuation: AsyncStream<Data>.Continuation
    let wireWrites: AsyncStream<(generation: UInt64, data: Data)>
    private let wireWritesContinuation: AsyncStream<(generation: UInt64, data: Data)>.Continuation

    private struct State {
        var currentOffset: UInt64 = 0
        var currentGeneration: UInt64 = 1
        var currentSessionID: String = "ctrl-conn-1"
        var currentPTYSessionID: String = "ctrl-pty-1"
        var nextWriteError: AirTTYConnError?
        var currentControlRole: AirTTYPTYControlState.Role = .controller
        var currentWriteMode: String = "exclusive"
        var writtenPayloads: [Data] = []
        var immediatePayloads: [Data] = []
        var wirePayloads: [(generation: UInt64, data: Data)] = []
        var nextImmediatePause: (
            entered: AsyncStream<Void>.Continuation,
            releaseWaiter: CheckedContinuation<Void, Never>?,
            released: Bool
        )?
    }

    init(role: AirTTYPTYControlState.Role = .controller, writeMode: String = "exclusive") {
        let (stream, cont) = AsyncStream<AirTTYTerminalEvent>.makeStream()
        self.events = stream
        self.streamContinuation = cont
        let (writeStream, writeCont) = AsyncStream<Data>.makeStream()
        self.immediateWrites = writeStream
        self.immediateWritesContinuation = writeCont
        let (wireStream, wireCont) = AsyncStream<(generation: UInt64, data: Data)>.makeStream()
        self.wireWrites = wireStream
        self.wireWritesContinuation = wireCont
        self.stateLock.withLock {
            $0.currentControlRole = role
            $0.currentWriteMode = writeMode
        }
    }

    deinit {
        streamContinuation.finish()
        immediateWritesContinuation.finish()
        wireWritesContinuation.finish()
        let waiter = stateLock.withLock { s -> CheckedContinuation<Void, Never>? in
            let w = s.nextImmediatePause?.releaseWaiter
            s.nextImmediatePause?.entered.finish()
            s.nextImmediatePause = nil
            return w
        }
        waiter?.resume()
    }

    func nextImmediateWrite(_ label: String, timeout: Duration = .seconds(3)) async throws -> Data {
        try await nextAirTTYTestEvent(immediateWrites, label, timeout: timeout) { $0 }
    }

    func nextWireWrite(_ label: String, timeout: Duration = .seconds(3)) async throws -> (generation: UInt64, data: Data) {
        try await nextAirTTYTestEvent(wireWrites, label, timeout: timeout) { $0 }
    }

    /// Arm a deterministic pause on the next `writeImmediately` call so tests can trigger
    /// concurrent events (such as `emitShellReplaced`) mid-delivery with zero sleeps.
    func armNextImmediateWritePause() -> (entered: AsyncStream<Void>, release: @Sendable () -> Void) {
        let (enteredStream, enteredCont) = AsyncStream<Void>.makeStream()
        stateLock.withLock { s in
            s.nextImmediatePause = (entered: enteredCont, releaseWaiter: nil, released: false)
        }
        let release: @Sendable () -> Void = { [weak self] in
            guard let self else { return }
            let waiter = self.stateLock.withLock { s -> CheckedContinuation<Void, Never>? in
                guard var pause = s.nextImmediatePause else { return nil }
                pause.released = true
                let w = pause.releaseWaiter
                pause.releaseWaiter = nil
                s.nextImmediatePause = pause
                return w
            }
            waiter?.resume()
        }
        return (enteredStream, release)
    }

    var writtenPayloads: [Data] { stateLock.withLock { $0.writtenPayloads } }
    var immediatePayloads: [Data] { stateLock.withLock { $0.immediatePayloads } }
    var wirePayloads: [(generation: UInt64, data: Data)] { stateLock.withLock { $0.wirePayloads } }

    func setNextWriteError(_ error: AirTTYConnError?) {
        stateLock.withLock { $0.nextWriteError = error }
    }

    func resetWrites() {
        stateLock.withLock {
            $0.writtenPayloads.removeAll()
            $0.immediatePayloads.removeAll()
            $0.wirePayloads.removeAll()
        }
    }

    func start(_ intent: AirTTYTerminalOpenIntent, permit: AirTTYTerminalStartPermit) async -> AirTTYTerminalStartResult {
        let snap = stateLock.withLock { $0 }
        let info = AirTTYTerminalAttachedInfo(
            sessionID: snap.currentSessionID,
            ptySessionID: snap.currentPTYSessionID,
            route: AirTTYRoute(kind: .direct, engine: .sshcore, rttMs: 4, observedAt: Date()),
            resumed: false,
            replayFrom: 0,
            replayUntil: 0,
            shellGeneration: snap.currentGeneration,
            replacedSession: false
        )
        streamContinuation.yield(.attached(info))
        streamContinuation.yield(.controlChanged(AirTTYPTYControlState(
            role: snap.currentControlRole,
            writeMode: snap.currentWriteMode,
            controllerDeviceName: snap.currentControlRole == .controller ? "This Mac" : "Other Mac"
        )))
        streamContinuation.yield(.replayEnded(at: 0))
        return .started
    }

    func emit(_ event: AirTTYTerminalEvent) {
        streamContinuation.yield(event)
    }

    func emitOutput(_ text: String) {
        let data = Data(text.utf8)
        let (start, end, gen) = stateLock.withLock { s -> (UInt64, UInt64, UInt64) in
            let start = s.currentOffset
            s.currentOffset += UInt64(data.count)
            return (start, s.currentOffset, s.currentGeneration)
        }
        streamContinuation.yield(.output(AirTTYTerminalOutput(
            bytes: data,
            kind: .live,
            offsets: start..<end,
            shellGeneration: gen
        )))
    }

    /// Parser idle alone does not cover output still queued in the transport stream.
    @MainActor
    func waitForOutput(in core: TerminalSessionCore) async throws {
        let end = stateLock.withLock { $0.currentOffset }
        try await waitForAirTTYTerminalState(
            "PTY output through byte \(end)",
            diagnostics: { "parsedOffset=\(core.metrics.parsedOffset)" }
        ) {
            core.metrics.parsedOffset >= end
        }
        await core.waitUntilParserIdle()
    }

    func emitControl(_ role: AirTTYPTYControlState.Role, writeMode: String = "exclusive") {
        stateLock.withLock {
            $0.currentControlRole = role
            $0.currentWriteMode = writeMode
        }
        streamContinuation.yield(.controlChanged(AirTTYPTYControlState(
            role: role,
            writeMode: writeMode,
            controllerDeviceName: role == .controller ? "This Mac" : "Other Mac"
        )))
    }

    func emitShellReplaced(nextGeneration: UInt64? = nil) {
        let gen = stateLock.withLock { s -> UInt64 in
            let resolved = nextGeneration ?? (s.currentGeneration + 1)
            s.currentGeneration = resolved
            return resolved
        }
        streamContinuation.yield(.shellReplaced(generation: gen))
    }

    func write(_ data: Data, token: TerminalWriteToken) async {
        let recorded: (generation: UInt64, data: Data)? = stateLock.withLock { s in
            if let gen = token.generation, gen != s.currentGeneration { return nil }
            s.writtenPayloads.append(data)
            let record = (generation: s.currentGeneration, data: data)
            s.wirePayloads.append(record)
            return record
        }
        if let recorded {
            wireWritesContinuation.yield(recorded)
        }
    }

    func writeImmediately(_ data: Data, forSessionID sessionID: String, token: TerminalWriteToken) async throws -> Bool {
        let enteredCont: AsyncStream<Void>.Continuation? = stateLock.withLock { s in
            guard let pause = s.nextImmediatePause, !pause.released else { return nil }
            return pause.entered
        }
        if let enteredCont {
            enteredCont.yield(())
            enteredCont.finish()
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let shouldResumeNow = stateLock.withLock { s -> Bool in
                    guard var pause = s.nextImmediatePause else { return true }
                    if pause.released {
                        s.nextImmediatePause = nil
                        return true
                    }
                    pause.releaseWaiter = continuation
                    s.nextImmediatePause = pause
                    return false
                }
                if shouldResumeNow {
                    continuation.resume()
                }
            }
            stateLock.withLock { s in
                if s.nextImmediatePause?.released == true {
                    s.nextImmediatePause = nil
                }
            }
        }
        let maybeError = stateLock.withLock { s -> AirTTYConnError? in
            let err = s.nextWriteError
            s.nextWriteError = nil
            return err
        }
        if let err = maybeError { throw err }
        let recorded: (generation: UInt64, data: Data)? = stateLock.withLock { s in
            guard sessionID == s.currentSessionID else { return nil }
            if let gen = token.generation, gen != s.currentGeneration { return nil }
            s.immediatePayloads.append(data)
            let record = (generation: s.currentGeneration, data: data)
            s.wirePayloads.append(record)
            return record
        }
        if let recorded {
            immediateWritesContinuation.yield(data)
            wireWritesContinuation.yield(recorded)
            return true
        }
        return false
    }

    func claimControl(forSessionID sessionID: String, expectedGeneration: UInt64, expectedReplayLeg: UInt64, expectedArbitrationEpoch: UInt64, size: TerminalSize, isCurrent: @escaping @Sendable () -> Bool) async throws -> Bool {
        _ = (expectedReplayLeg, expectedArbitrationEpoch)
        return isCurrent() && stateLock.withLock { $0.currentSessionID == sessionID && $0.currentGeneration == expectedGeneration }
    }

    @discardableResult
    func resize(_ size: TerminalSize, token: TerminalWriteToken) async -> Bool { token.isCurrent() }
    func reconnectNow() async {}
    func detach() async { streamContinuation.finish() }
    func close() async {
        streamContinuation.yield(.ended(exitCode: 0, error: nil))
        streamContinuation.finish()
    }
}

// MARK: - Snapshot Builders for Pixel-Exact Geometry Tests

enum MacTerminalSnapshotFixture {
    static func makeSnapshot(
        lines textLines: [String],
        sessionID: UInt64 = 1,
        bindingGeneration: UInt64 = 1,
        bufferGeneration: UInt64 = 1,
        historyTrimBaseline: Int = 0,
        reflowGeneration: UInt64 = 0,
        viewportStartLine: Int = 0,
        textContentRevision: UInt64 = 1,
        columns: Int = 80,
        rows: Int = 24,
        cellWidth: Double = 8.0,
        cellHeight: Double = 16.0,
        scale: Double = 2.0,
        insets: TerminalEdgeInsets = .zero,
        subrowOffset: Double = 0,
        wrappedRows: Set<Int> = [],
        hyperlinks: [Int: [Int: String]] = [:],
        selection: TerminalSelectionRange? = nil,
        inputAnchor: TerminalInputAnchor = .zero,
        insertionPointRect: TerminalRect? = nil,
        preeditGeometry: TerminalPreeditGeometry? = nil
    ) -> TerminalPresentedSnapshot {
        let metrics = TerminalCellMetrics(widthPoints: cellWidth, heightPoints: cellHeight, scale: scale, baselinePoints: 4.0)
        let widthPts = insets.horizontal + Double(columns) * cellWidth
        let heightPts = insets.vertical + Double(rows) * cellHeight
        let layout = TerminalLayoutSnapshot(
            revision: 1,
            drawableSize: TerminalPixelSize(width: Int((widthPts * scale).rounded()), height: Int((heightPts * scale).rounded())),
            scale: scale,
            cellMetrics: metrics,
            columns: columns,
            rows: rows,
            contentInsets: insets,
            subrowOffset: subrowOffset
        )
        var presented: [TerminalPresentedLine] = []
        var nextLogicalID: UInt64 = 100
        var logicalOffset = 0
        for (idx, text) in textLines.enumerated() {
            let absRow = viewportStartLine + idx
            let isWrapped = wrappedRows.contains(idx)
            if !isWrapped {
                nextLogicalID += 1
                logicalOffset = 0
            }
            var mappings: [TerminalCellTextMapping] = []
            var col = 0
            var utf16Cursor = 0
            for (gIdx, ch) in text.enumerated() {
                let len = ch.utf16.count
                let span = isWideCharacter(ch) ? 2 : 1
                mappings.append(TerminalCellTextMapping(
                    column: col,
                    columnSpan: span,
                    utf16Range: utf16Cursor..<(utf16Cursor + len),
                    graphemeIndex: gIdx,
                    isPlaceholder: false
                ))
                col += span
                utf16Cursor += len
            }
            let topY = layout.rowTopPoints(viewportRow: idx)
            let rect = TerminalRect(x: insets.leading, y: topY, width: Double(columns) * cellWidth, height: cellHeight)
            presented.append(TerminalPresentedLine(
                identity: UInt64(absRow + 1),
                absoluteRow: absRow,
                historyRow: historyTrimBaseline + absRow,
                viewportRow: idx,
                text: text,
                isWrappedFromPrevious: isWrapped,
                cellMappings: mappings,
                hyperlinks: hyperlinks[idx] ?? [:],
                lineRect: rect,
                logicalLineID: nextLogicalID,
                logicalCellOffset: logicalOffset
            ))
            logicalOffset += columns
        }
        let resolvedInsertion = insertionPointRect ?? layout.cellRectPoints(
            viewportRow: max(0, min(rows - 1, inputAnchor.viewportRow)),
            column: max(0, min(columns - 1, inputAnchor.col)),
            columnSpan: 1
        )
        return TerminalPresentedSnapshot(
            sessionID: sessionID,
            bindingGeneration: bindingGeneration,
            bufferGeneration: bufferGeneration,
            historyTrimBaseline: historyTrimBaseline,
            viewportStartLine: viewportStartLine,
            sceneRevision: textContentRevision,
            textContentRevision: textContentRevision,
            layout: layout,
            visibleLines: presented,
            selection: selection,
            inputAnchor: inputAnchor,
            insertionPointRect: resolvedInsertion,
            preeditGeometry: preeditGeometry,
            reflowGeneration: reflowGeneration
        )
    }

    private static func isWideCharacter(_ ch: Character) -> Bool {
        guard let scalar = ch.unicodeScalars.first else { return false }
        if scalar.properties.isEmojiPresentation { return true }
        switch scalar.value {
        case 0x4E00...0x9FFF, 0x3000...0x303F, 0xFF00...0xFFEF, 0x3400...0x4DBF, 0xAC00...0xD7A3:
            return true
        default:
            return false
        }
    }
}

@MainActor
func makeRealCoreForInputTests(
    role: AirTTYPTYControlState.Role = .controller,
    writeMode: String = "exclusive",
    cols: Int = 80,
    rows: Int = 12,
    scrollbackLines: Int = 1_000,
    callbacks: TerminalSessionPlatformCallbacks = .init()
) async throws -> (
    core: TerminalSessionCore,
    transport: ControlledTerminalPTYTransport,
    appearance: TerminalAppearanceStore,
    checkpoints: TerminalCheckpointStore,
    tempDir: URL
) {
    let tempDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("airtty-05c-c-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    let defaults = AirTTYPreferences()
    let appearance = TerminalAppearanceStore(defaults: defaults)
    appearance.scrollbackLines = scrollbackLines
    let checkpoints = TerminalCheckpointStore(directory: tempDir)
    let transport = ControlledTerminalPTYTransport(role: role, writeMode: writeMode)
    let core = TerminalSessionCore(
        transport: transport,
        appearance: appearance,
        checkpoints: checkpoints,
        checkpointing: nil,
        hostingResolver: DemoTerminalHostingResolver(),
        opening: .new,
        initialSize: TerminalSize(cols: cols, rows: rows),
        platformCallbacks: callbacks
    )
    core.start()
    try await waitUntilMainActor("core attached with control role") {
        if case .attached = core.state.link, core.state.controlState?.role == role { return true }
        return false
    }
    return (core, transport, appearance, checkpoints, tempDir)
}

@MainActor
func waitUntilMainActor(
    _ description: String,
    timeout: Duration = .seconds(3),
    condition: @escaping @MainActor () -> Bool
) async throws {
    let (changes, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    defer { continuation.finish() }
    let observe: @MainActor () -> Bool = {
        withObservationTracking(condition, onChange: { continuation.yield(()) })
    }
    if observe() { return }
    try await nextAirTTYTestEvent(changes, description, timeout: timeout, matching: { @MainActor _ in
        observe() ? () : nil
    })
}

func removeTemporaryDirectory(_ url: URL, file: StaticString = #filePath, line: UInt = #line) {
    guard FileManager.default.fileExists(atPath: url.path) else { return }
    do {
        try FileManager.default.removeItem(at: url)
    } catch {
        XCTFail("Failed to remove temp directory \(url.path): \(error)", file: file, line: line)
    }
}
