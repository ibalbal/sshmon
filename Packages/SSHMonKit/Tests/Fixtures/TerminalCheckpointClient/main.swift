import SSHMonShared
#if os(macOS)
import Darwin
import Foundation
import Observation
import os
#if DEBUG
@testable import SSHMonCore
#else
import SSHMonCore
#endif
import SwiftTerm

private struct ClientConfig: Sendable {
    let socketPath: String
    let stateDir: String
    let checkpointDir: String
    let sessionID: UUID
    let ptySessionID: String
    let accountID: String
    let hostNodeID: String
    let initialMarker: String
    let burstDoneMarker: String
    let postOverflowMarker: String
}

private struct ClientEvidence: Codable, Sendable {
    let clientPID: Int32
    let ptySessionID: String
    let attachAccessScope: String
    let controlRole: String
    let replayFrom: UInt64
    let replayUntil: UInt64
    let attachedShellGeneration: UInt64
    let pausedAtOffset: UInt64
    let streamGapResumeOffsets: [UInt64]
    let syntheticSegmentCount: Int
    let syntheticByteCount: Int
    let syntheticAnchors: [UInt64]
    let syntheticBeforeGeneration: UInt64?
    let syntheticAfterGeneration: UInt64?
    let syntheticBeforeOffset: UInt64
    let syntheticAfterOffset: UInt64
    let consumerParkedInPause: Bool
    let l2CapacityWaitCount: Int
    let l2PeakBufferedBytes: Int
    let preGapLastRealOffset: UInt64
    let postGapFirstRealOffset: UInt64?
    let postGapLastRealOffset: UInt64
    let totalRealBytes: UInt64
    let parsedOffset: UInt64
    let parsedShellGeneration: UInt64?
    let writableShellGeneration: UInt64?
    let checkpointStreamOffset: UInt64
    let checkpointShellGeneration: UInt64?
    let checkpointSavedAtEpoch: Double
    let restoreGap: Bool
}

private struct LocalDaemonHostingResolver: TerminalHostingResolver {
    func hosting(for attachment: AirTTYTerminalAttachedInfo) -> TerminalHosting { .localDaemon }
}

private final class ClientGate: Sendable {
    private struct State: Sendable {
        var signaled = false
        var waiters: [CheckedContinuation<Void, Never>] = []
    }
    private let state = OSAllocatedUnfairLock(initialState: State())

    func signal() {
        let ready = state.withLock { s -> [CheckedContinuation<Void, Never>] in
            guard !s.signaled else { return [] }
            s.signaled = true
            let list = s.waiters
            s.waiters.removeAll()
            return list
        }
        for waiter in ready { waiter.resume() }
    }

    func wait() async {
        guard !state.withLock({ $0.signaled }) else { return }
        await withCheckedContinuation { cont in
            let done = state.withLock { s -> Bool in
                if s.signaled { return true }
                s.waiters.append(cont)
                return false
            }
            if done { cont.resume() }
        }
    }
}

private final class GatingRecordingTransport: TerminalPTYTransport {
    struct Metrics: Sendable {
        var replayFrom: UInt64 = 0
        var replayUntil: UInt64 = 0
        var attachedShellGeneration: UInt64 = 0
        var accessScope: String = "nil"
        var streamGapResumeOffsets: [UInt64] = []
        var syntheticSegmentCount = 0
        var syntheticByteCount = 0
        var syntheticAnchors: [UInt64] = []
        var lastKnownOffset: UInt64 = 0
        var preGapLastRealOffset: UInt64 = 0
        var postGapFirstRealOffset: UInt64?
        var postGapLastRealOffset: UInt64 = 0
        var totalRealBytes: UInt64 = 0
    }

    private struct GateState: Sendable {
        var pauseArmed = false
        var resumed = false
        var parkedInPause = false
        var onConsumerParked: (@Sendable () -> Void)?
        var pauseWaiter: CheckedContinuation<Void, Never>?
        var metrics = Metrics()
    }

    /// `AsyncStream(unfolding:)` invokes `next()` strictly serially from its single consumer.
    private final class StreamPuller: @unchecked Sendable {
        private var iterator: AsyncStream<AirTTYTerminalEvent>.AsyncIterator
        private let owner: GatingRecordingTransport

        init(_ stream: AsyncStream<AirTTYTerminalEvent>, owner: GatingRecordingTransport) {
            self.iterator = stream.makeAsyncIterator()
            self.owner = owner
        }

        func next() async -> AirTTYTerminalEvent? {
            await owner.waitIfPaused()
            guard let event = await iterator.next() else { return nil }
            await owner.waitIfPaused()
            owner.record(event)
            return event
        }
    }

    private let inner: AirTTYTerminalAttachment
    private let state = OSAllocatedUnfairLock(initialState: GateState())

    init(inner: AirTTYTerminalAttachment) {
        self.inner = inner
    }

    nonisolated var events: AsyncStream<AirTTYTerminalEvent> {
        let puller = StreamPuller(inner.events, owner: self)
        return AsyncStream(unfolding: { await puller.next() })
    }

    func armPause(onConsumerParked: @escaping @Sendable () -> Void) {
        state.withLock {
            $0.pauseArmed = true
            $0.onConsumerParked = onConsumerParked
        }
    }

    func didParkInPause() -> Bool { state.withLock { $0.parkedInPause } }

    func releasePause() {
        let waiter = state.withLock { s -> CheckedContinuation<Void, Never>? in
            s.resumed = true
            s.pauseArmed = false
            defer { s.pauseWaiter = nil }
            return s.pauseWaiter
        }
        waiter?.resume()
    }

    func snapshotMetrics() -> Metrics { state.withLock { $0.metrics } }

    fileprivate func waitIfPaused() async {
        let shouldWait = state.withLock { $0.pauseArmed && !$0.resumed }
        guard shouldWait else { return }
        await withCheckedContinuation { cont in
            let action = state.withLock { s -> (resumeNow: Bool, notify: (@Sendable () -> Void)?) in
                if !s.pauseArmed || s.resumed { return (true, nil) }
                s.parkedInPause = true
                s.pauseWaiter = cont
                let notify = s.onConsumerParked
                s.onConsumerParked = nil
                return (false, notify)
            }
            action.notify?()
            if action.resumeNow { cont.resume() }
        }
    }

    fileprivate func record(_ event: AirTTYTerminalEvent) {
        state.withLock { s in
            switch event {
            case .attached(let info):
                s.metrics.replayFrom = info.replayFrom
                s.metrics.replayUntil = info.replayUntil
                s.metrics.attachedShellGeneration = info.shellGeneration
                s.metrics.accessScope = info.accessScope?.rawValue ?? "nil"
                s.metrics.lastKnownOffset = info.replayFrom
            case .streamGap(let resumeAt):
                s.metrics.streamGapResumeOffsets.append(resumeAt)
                s.metrics.lastKnownOffset = resumeAt
            case .output(let seg):
                if seg.kind == .synthetic {
                    s.metrics.syntheticSegmentCount += 1
                    s.metrics.syntheticByteCount += seg.bytes.count
                    s.metrics.syntheticAnchors.append(seg.offsets.lowerBound)
                    // Synthetic recovery bytes do NOT advance stream offset.
                } else {
                    s.metrics.totalRealBytes &+= UInt64(seg.bytes.count)
                    s.metrics.lastKnownOffset = seg.offsets.upperBound
                    if s.metrics.streamGapResumeOffsets.isEmpty {
                        s.metrics.preGapLastRealOffset = seg.offsets.upperBound
                    } else {
                        if s.metrics.postGapFirstRealOffset == nil {
                            s.metrics.postGapFirstRealOffset = seg.offsets.lowerBound
                        }
                        s.metrics.postGapLastRealOffset = seg.offsets.upperBound
                    }
                }
            default:
                break
            }
        }
    }

    func start(_ intent: AirTTYTerminalOpenIntent, permit: AirTTYTerminalStartPermit) async -> AirTTYTerminalStartResult { return await inner.start(intent, permit: permit) }
    func write(_ data: Data, token: TerminalWriteToken) async { await inner.write(data, token: token) }
    func claimControl(forSessionID id: String, expectedGeneration gen: UInt64, expectedReplayLeg leg: UInt64, expectedArbitrationEpoch epoch: UInt64, size: TerminalSize, isCurrent: @escaping @Sendable () -> Bool) async throws -> Bool { try await inner.claimControl(forSessionID: id, expectedGeneration: gen, expectedReplayLeg: leg, expectedArbitrationEpoch: epoch, size: size, isCurrent: isCurrent) }
    func writeImmediately(_ data: Data, forSessionID id: String, token: TerminalWriteToken) async throws -> Bool { try await inner.writeImmediately(data, forSessionID: id, token: token) }
    @discardableResult
    func resize(_ size: TerminalSize, token: TerminalWriteToken) async -> Bool { await inner.resize(size, token: token) }
    func reconnectNow() async { await inner.reconnectNow() }
    func detach() async { await inner.detach() }
    func close() async { await inner.close() }
}

private func frameContains(_ core: TerminalSessionCore, marker: String) -> Bool {
    var frame = TerminalRenderFrame()
    _ = core.renderSource.copyFrame(into: &frame)
    for line in frame.lines {
        var text = ""
        text.reserveCapacity(line.cells.count)
        for (col, cell) in line.cells.enumerated() {
            if let g = line.graphemes[col] { text.append(g) }
            else {
                let ch = cell.getCharacter()
                if ch == "\u{0}" { if cell.width != 0 { text.append(" ") } } else { text.append(ch) }
            }
        }
        if text.contains(marker) { return true }
    }
    return false
}

@MainActor
private func waitForCondition(
    _ core: TerminalSessionCore,
    timeoutSeconds: Double = 25.0,
    predicate: @escaping @MainActor (TerminalSessionCore) -> Bool
) async -> Bool {
    if predicate(core) { return true }
    let deadline = ContinuousClock.now + .milliseconds(Int(timeoutSeconds * 1000))
    while !predicate(core) {
        let remaining = deadline - ContinuousClock.now
        if remaining <= .zero { return false }
        let woke: Bool = await withCheckedContinuation { cont in
            let doneLock = OSAllocatedUnfairLock(initialState: false)
            let timer = DispatchSource.makeTimerSource(queue: .main)
            let finish: @Sendable (Bool) -> Void = { value in
                let shouldResume = doneLock.withLock { done -> Bool in
                    guard !done else { return false }
                    done = true; return true
                }
                if shouldResume {
                    timer.cancel()
                    cont.resume(returning: value)
                }
            }
            let c = remaining.components
            let secs = Double(c.seconds) + Double(c.attoseconds) / 1e18
            let ns = max(1, Int(min(Double(Int.max / 2), secs * 1e9)))
            timer.schedule(deadline: .now() + .nanoseconds(ns), leeway: .milliseconds(1))
            timer.setEventHandler { finish(false) }
            timer.resume()
            withObservationTracking {
                _ = core.state
                _ = core.metrics
                if predicate(core) { finish(true) }
            } onChange: {
                DispatchQueue.main.async { finish(true) }
            }
        }
        if !woke { return predicate(core) }
    }
    return true
}

private func emitLine(_ text: String) {
    print(text)
    fflush(stdout)
}

private func failAndExit(_ message: String) -> Never {
    fputs("CLIENT_ERROR: \(message)\n", stderr)
    fflush(stderr)
    Darwin.exit(2)
}

private func parseConfig(_ args: [String]) -> ClientConfig {
    var map: [String: String] = [:]
    var idx = 1
    while idx + 1 < args.count {
        map[args[idx]] = args[idx + 1]
        idx += 2
    }
    func req(_ key: String) -> String {
        guard let v = map[key], !v.isEmpty else { failAndExit("missing arg \(key)") }
        return v
    }
    guard let sessionID = UUID(uuidString: req("--session-id")) else { failAndExit("invalid --session-id") }
    return ClientConfig(
        socketPath: req("--socket"),
        stateDir: req("--state-dir"),
        checkpointDir: req("--checkpoint-dir"),
        sessionID: sessionID,
        ptySessionID: req("--pty-session-id"),
        accountID: req("--account-id"),
        hostNodeID: req("--host-node-id"),
        initialMarker: req("--initial-marker"),
        burstDoneMarker: req("--burst-done-marker"),
        postOverflowMarker: req("--post-overflow-marker")
    )
}

@main
struct TerminalCheckpointClientMain {
    static func main() async {
        #if DEBUG
        if CommandLine.arguments.dropFirst().first == "transaction" {
            do { try await runCrashTransaction(CommandLine.arguments) }
            catch { failAndExit("transaction: \(error)") }
            return
        }
        #endif
        let cfg = parseConfig(CommandLine.arguments)
        let resumeGate = ClientGate()
        let eofGate = ClientGate()
        DispatchQueue(label: "com.airtty.cpclient.stdin").async {
            while let line = readLine() {
                if line.trimmingCharacters(in: .whitespacesAndNewlines) == "RESUME" {
                    resumeGate.signal()
                }
            }
            eofGate.signal()
        }
        await runClient(cfg: cfg, resumeGate: resumeGate, eofGate: eofGate)
    }

    @MainActor
    private static func runClient(cfg: ClientConfig, resumeGate: ClientGate, eofGate: ClientGate) async {
        let client = ConnectionClient(transport: UnixSocketTransport(socketPath: cfg.socketPath, stateDirectory: cfg.stateDir))
        let target = AirTTYConnectionTarget(serverID: "local-r3-client", local: true, host: "", port: 0, username: "")
        let attachment = AirTTYTerminalAttachment(
            service: client, target: target, size: TerminalSize(cols: 120, rows: 36),
            term: "xterm-256color", name: "r3-observer", labels: [:], requestContext: .init(source: .background)
        )
        let transport = GatingRecordingTransport(inner: attachment)
        let store = TerminalCheckpointStore(directory: URL(fileURLWithPath: cfg.checkpointDir, isDirectory: true))
        guard let login = store.signIn(account: cfg.accountID) else { failAndExit("checkpoint sign-in failed") }
        let context = TerminalCheckpointContext(login: login, hostNodeID: cfg.hostNodeID, policy: .persist)
        let defaults = AirTTYPreferences()
        let appearance = TerminalAppearanceStore(defaults: defaults); appearance.scrollbackLines = 5_000
        let core = TerminalSessionCore(
            id: cfg.sessionID, transport: transport, appearance: appearance,
            checkpoints: store, checkpointing: context, hostingResolver: LocalDaemonHostingResolver(),
            restoring: nil, restorationMode: .automatic,
            opening: .restore(AirTTYPTYResume(ptySessionID: cfg.ptySessionID, resumeOffset: 0, attachIntent: .observe, controlLease: nil)),
            initialSize: TerminalSize(cols: 120, rows: 36)
        )
        core.start()

        let attachedReady = await waitForCondition(core) { c in
            guard case .attached(let info) = c.state.link else { return false }
            return info.ptySessionID == cfg.ptySessionID && info.accessScope == .owner
                && c.state.controlRole == .observer && c.state.checkpoint.eligibility == .enabled
                && frameContains(c, marker: cfg.initialMarker)
        }
        guard attachedReady else { failAndExit("timed out waiting for observer attach and initial marker") }

        let l2WaitEmitted = OSAllocatedUnfairLock(initialState: false)
        #if DEBUG
        attachment.setL2BufferHooks(AirTTYStreamBufferHooks(onCapacityWaitEnter: { metrics in
            if l2WaitEmitted.withLock({ e in if e { return false }; e = true; return true }) {
                emitLine("L2_CAPACITY_WAIT count=\(metrics.capacityWaitCount) peakBytes=\(metrics.peakBufferedBytes)")
            }
        }))
        #endif
        transport.armPause { emitLine("OBSERVER_PAUSED") }
        let pausedOffset = core.metrics.parsedOffset
        emitLine("READY_TO_PAUSE pid=\(getpid()) pausedOffset=\(pausedOffset)")

        await resumeGate.wait()
        #if DEBUG
        let l2BeforeResume = attachment.l2BufferMetrics()
        let (l2CapacityWaitCount, l2PeakBufferedBytes) = (l2BeforeResume.capacityWaitCount, l2BeforeResume.peakBufferedBytes)
        #else
        let (l2CapacityWaitCount, l2PeakBufferedBytes) = (0, 0)
        #endif
        transport.releasePause()

        let overflowReady = await waitForCondition(core, timeoutSeconds: 25.0) { c in
            let m = transport.snapshotMetrics()
            return !m.streamGapResumeOffsets.isEmpty
                && m.syntheticByteCount > 0
                && c.state.restoreGap
                && frameContains(c, marker: cfg.burstDoneMarker)
        }
        guard overflowReady else {
            let m = transport.snapshotMetrics()
            failAndExit("overflow not observed: gaps=\(m.streamGapResumeOffsets) synth=\(m.syntheticByteCount)")
        }
        emitLine("OVERFLOW_OBSERVED")

        let postReady = await waitForCondition(core, timeoutSeconds: 25.0) { c in
            frameContains(c, marker: cfg.postOverflowMarker)
        }
        guard postReady else { failAndExit("timed out waiting for post-overflow marker") }

        await core.saveCheckpoint()
        guard core.state.checkpoint.lastSavedAt != nil, core.state.checkpoint.failure == nil else {
            failAndExit("explicit saveCheckpoint failed: \(core.state.checkpoint)")
        }
        let loaded: AirTTYCheckpointRead?
        do {
            guard let access = core.checkpointAccess else { failAndExit("no account access") }
            loaded = try await store.load(sessionID: cfg.sessionID, using: access)
        } catch { failAndExit("checkpoint load failed: \(error)") }
        guard let diskCP = loaded?.checkpoint else {
            failAndExit("checkpoint missing on disk after explicit saveCheckpoint()")
        }

        let metrics = transport.snapshotMetrics()
        let roleStr = (core.state.controlRole == .observer) ? "observer" : "controller"
        #if DEBUG
        guard let trace = core.driver.syntheticTrace.value.withLock({ $0 }) else { failAndExit("no synthetic parse") }
        #else
        let trace: (before: UInt64, after: UInt64, beforeGeneration: UInt64?, afterGeneration: UInt64?) = (0, 0, nil, nil)
        failAndExit("R3 requires a debug parser probe")
        #endif
        let evidence = ClientEvidence(
            clientPID: getpid(),
            ptySessionID: cfg.ptySessionID,
            attachAccessScope: metrics.accessScope,
            controlRole: roleStr,
            replayFrom: metrics.replayFrom,
            replayUntil: metrics.replayUntil,
            attachedShellGeneration: metrics.attachedShellGeneration,
            pausedAtOffset: pausedOffset,
            streamGapResumeOffsets: metrics.streamGapResumeOffsets,
            syntheticSegmentCount: metrics.syntheticSegmentCount,
            syntheticByteCount: metrics.syntheticByteCount,
            syntheticAnchors: metrics.syntheticAnchors,
            syntheticBeforeGeneration: trace.beforeGeneration, syntheticAfterGeneration: trace.afterGeneration,
            syntheticBeforeOffset: trace.before,
            syntheticAfterOffset: trace.after,
            consumerParkedInPause: transport.didParkInPause(),
            l2CapacityWaitCount: l2CapacityWaitCount,
            l2PeakBufferedBytes: l2PeakBufferedBytes,
            preGapLastRealOffset: metrics.preGapLastRealOffset,
            postGapFirstRealOffset: metrics.postGapFirstRealOffset,
            postGapLastRealOffset: metrics.postGapLastRealOffset,
            totalRealBytes: metrics.totalRealBytes,
            parsedOffset: core.metrics.parsedOffset,
            parsedShellGeneration: core.metrics.parsedShellGeneration,
            writableShellGeneration: core.metrics.writableShellGeneration,
            checkpointStreamOffset: diskCP.streamOffset,
            checkpointShellGeneration: diskCP.shellGeneration,
            checkpointSavedAtEpoch: diskCP.savedAt.timeIntervalSince1970,
            restoreGap: core.state.restoreGap
        )

        do {
            let json = try JSONEncoder().encode(evidence)
            emitLine("CHECKPOINT_SAVED \(String(decoding: json, as: UTF8.self))")
        } catch {
            failAndExit("failed to encode evidence: \(error)")
        }

        // Park alive WITHOUT calling detach() or close(); test runner will abruptly SIGKILL us!
        await eofGate.wait()
    }
}
#else
@main
struct TerminalCheckpointClientMain {
    static func main() {}
}
#endif
