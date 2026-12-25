import SSHMonShared
import Foundation
import Observation
import os
import SwiftTerm
import XCTest
@testable import SSHMonCore

struct RecordedNotification: Sendable, Equatable {
    let title: String
    let body: String
}

final class RecordedPlatformCallbacks: Sendable {
    private struct Storage: Sendable {
        var clipboardRequests: [TerminalClipboardRequest] = []
        var notifications: [RecordedNotification] = []
        var sizeChanges: [TerminalSize] = []
        var reconnectFailures: [AirTTYConnError] = []
        var commandCompletions: [TerminalCommandCompletion] = []
        var onClipboard: (@Sendable (TerminalClipboardRequest) -> Void)?
        var onNotification: (@Sendable (RecordedNotification) -> Void)?
        var onSizeChanged: (@Sendable (TerminalSize) -> Void)?
        var onReconnectFailed: (@Sendable (AirTTYConnError) -> Void)?
        var onCommandFinished: (@Sendable (TerminalCommandCompletion) -> Void)?
    }
    private let storage = OSAllocatedUnfairLock(initialState: Storage())

    init(
        onClipboard: (@Sendable (TerminalClipboardRequest) -> Void)? = nil,
        onNotification: (@Sendable (RecordedNotification) -> Void)? = nil,
        onSizeChanged: (@Sendable (TerminalSize) -> Void)? = nil,
        onReconnectFailed: (@Sendable (AirTTYConnError) -> Void)? = nil,
        onCommandFinished: (@Sendable (TerminalCommandCompletion) -> Void)? = nil
    ) {
        storage.withLock {
            $0.onClipboard = onClipboard; $0.onNotification = onNotification
            $0.onSizeChanged = onSizeChanged; $0.onReconnectFailed = onReconnectFailed
            $0.onCommandFinished = onCommandFinished
        }
    }

    var callbacks: TerminalSessionPlatformCallbacks {
        TerminalSessionPlatformCallbacks(
            clipboardCopy: { [weak self] request in
                self?.storage.withLock { $0.clipboardRequests.append(request); return $0.onClipboard }?(request)
            },
            notification: { [weak self] title, body in
                let note = RecordedNotification(title: title, body: body)
                self?.storage.withLock { $0.notifications.append(note); return $0.onNotification }?(note)
            },
            sizeChanged: { [weak self] size in
                self?.storage.withLock { $0.sizeChanges.append(size); return $0.onSizeChanged }?(size)
            },
            reconnectFailed: { [weak self] error in
                self?.storage.withLock { $0.reconnectFailures.append(error); return $0.onReconnectFailed }?(error)
            },
            commandFinished: { [weak self] completion in
                self?.storage.withLock { $0.commandCompletions.append(completion); return $0.onCommandFinished }?(completion)
            }
        )
    }

    var clipboardRequests: [TerminalClipboardRequest] { storage.withLock { $0.clipboardRequests } }
    var clipboardCopies: [Data] { storage.withLock { $0.clipboardRequests.map(\.data) } }
    var notifications: [RecordedNotification] { storage.withLock { $0.notifications } }
    var sizeChanges: [TerminalSize] { storage.withLock { $0.sizeChanges } }
    var reconnectFailures: [AirTTYConnError] { storage.withLock { $0.reconnectFailures } }
    var commandCompletions: [TerminalCommandCompletion] { storage.withLock { $0.commandCompletions } }
}

final class ManualTerminalSessionScheduler: TerminalSessionScheduling {
    private final class Token: TerminalSessionTimerToken {
        let id: UInt64
        private struct State: @unchecked Sendable { var cancelled = false; weak var scheduler: ManualTerminalSessionScheduler? }
        private let state: OSAllocatedUnfairLock<State>
        init(id: UInt64, scheduler: ManualTerminalSessionScheduler) {
            self.id = id; self.state = OSAllocatedUnfairLock(initialState: State(cancelled: false, scheduler: scheduler))
        }
        var isCancelled: Bool { state.withLock { $0.cancelled } }
        func cancel() {
            let target = state.withLock { s -> ManualTerminalSessionScheduler? in
                guard !s.cancelled else { return nil }
                s.cancelled = true; defer { s.scheduler = nil }; return s.scheduler
            }
            target?.remove(id: id)
        }
    }

    private struct Entry: Sendable {
        let id: UInt64; let fireAt: ContinuousClock.Instant
        let queue: DispatchQueue; let handler: @Sendable () -> Void; let token: Token
    }
    private struct State: Sendable {
        var now: ContinuousClock.Instant; var nextID: UInt64 = 0; var entries: [Entry] = []; var scheduledCount = 0
    }
    private let state: OSAllocatedUnfairLock<State>
    init(start: ContinuousClock.Instant = .now) { self.state = OSAllocatedUnfairLock(initialState: State(now: start)) }
    var now: ContinuousClock.Instant { state.withLock { $0.now } }
    var pendingTimerCount: Int { state.withLock { $0.entries.count } }
    var totalScheduledCount: Int { state.withLock { $0.scheduledCount } }

    func scheduleOneShot(
        on queue: DispatchQueue, after delay: Duration, handler: @escaping @Sendable () -> Void
    ) -> any TerminalSessionTimerToken {
        let clamped = delay < .zero ? .zero : delay
        return state.withLock { current in
            current.nextID &+= 1; current.scheduledCount += 1
            let token = Token(id: current.nextID, scheduler: self)
            current.entries.append(Entry(
                id: current.nextID, fireAt: current.now + clamped, queue: queue, handler: handler, token: token
            ))
            return token
        }
    }

    private func remove(id: UInt64) { state.withLock { $0.entries.removeAll { $0.id == id } } }

    func advance(by duration: Duration) async {
        await advance(to: state.withLock { $0.now + max(.zero, duration) })
    }

    func advance(to target: ContinuousClock.Instant) async {
        while true {
            let nextEntry: Entry? = state.withLock { current in
                current.entries.removeAll { $0.token.isCancelled }
                var bestIdx: Int?
                for idx in current.entries.indices where current.entries[idx].fireAt <= target {
                    if let cur = bestIdx {
                        let a = current.entries[idx], b = current.entries[cur]
                        if a.fireAt < b.fireAt || (a.fireAt == b.fireAt && a.id < b.id) { bestIdx = idx }
                    } else {
                        bestIdx = idx
                    }
                }
                guard let idx = bestIdx else {
                    if target > current.now { current.now = target }
                    return nil
                }
                let entry = current.entries.remove(at: idx)
                if entry.fireAt > current.now { current.now = entry.fireAt }
                return entry
            }
            guard let entry = nextEntry else { return }
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                entry.queue.async {
                    if !entry.token.isCancelled { entry.handler() }
                    cont.resume()
                }
            }
        }
    }
}

struct CountingProbePlugin: TerminalSessionPlugin {
    final class Recorder: Sendable {
        private let lock = OSAllocatedUnfairLock(initialState: ([ContinuousClock.Instant](), [TerminalInputKind]()))
        func recordProbe(at now: ContinuousClock.Instant) { lock.withLock { $0.0.append(now) } }
        func recordUserInput(_ kind: TerminalInputKind) { lock.withLock { $0.1.append(kind) } }
        var probeTimestamps: [ContinuousClock.Instant] { lock.withLock { $0.0 } }
        var userInputs: [TerminalInputKind] { lock.withLock { $0.1 } }
    }

    let recorder: Recorder
    let requestedInterval: Duration?
    var stateKey: WritableKeyPath<TerminalSessionState, String> { \.title }
    var screenProbeInterval: Duration? { requestedInterval }

    init(recorder: Recorder, interval: Duration? = .milliseconds(100)) {
        self.recorder = recorder; self.requestedInterval = interval
    }

    mutating func handle(_ signal: TerminalSignal, screen: any TerminalScreenReader, now: ContinuousClock.Instant) -> String? {
        switch signal {
        case .probeTick: recorder.recordProbe(at: now)
        case .userInput(let kind): recorder.recordUserInput(kind)
        default: break
        }
        return nil
    }
}

/// Release-compilable streaming transport for throughput and concurrency tests (NO #if DEBUG).
final class ReleaseBenchmarkTransport: TerminalPTYTransport {
    private struct State: Sendable {
        var started = false
        var finished = false
        var sentAttached = false
        var sentEnded = false
        var closeRequested = false
        var cursor = 0
        var deliveredChunks = 0
        var firstByteTimestamp: ContinuousClock.Instant?
        var pendingWaiter: CheckedContinuation<Void, Never>?
        var endExitCode: Int32? = 0
    }

    private let corpus: Data
    private let chunkSize: Int
    private let attachedInfo: AirTTYTerminalAttachedInfo
    private let holdOpenUntilClosed: Bool
    private let state = OSAllocatedUnfairLock(initialState: State())

    init(
        corpus: Data,
        chunkSize: Int = 32_768,
        attachedInfo: AirTTYTerminalAttachedInfo = makeTestAttachedInfo(sessionID: "bench-session"),
        holdOpenUntilClosed: Bool = false
    ) {
        self.corpus = corpus
        self.chunkSize = max(1, chunkSize)
        self.attachedInfo = attachedInfo
        self.holdOpenUntilClosed = holdOpenUntilClosed
    }

    var firstByteTimestamp: ContinuousClock.Instant? { state.withLock { $0.firstByteTimestamp } }
    var deliveredChunks: Int { state.withLock { $0.deliveredChunks } }
    var deliveredBytes: Int { state.withLock { $0.cursor } }

    nonisolated var events: AsyncStream<AirTTYTerminalEvent> {
        AsyncStream(unfolding: { [self] in await self.nextEvent() }, onCancel: { [self] in self.finishStream() })
    }

    func start(_ intent: AirTTYTerminalOpenIntent, permit: AirTTYTerminalStartPermit) async -> AirTTYTerminalStartResult {
        let result = state.withLock { value in permit.commit(intent) { value.started = true } }
        if result == .started { wakeWaiter { _ in } }
        return result
    }
    func write(_ data: Data, token: TerminalWriteToken) async {}
    func claimControl(
        forSessionID sessionID: String, expectedGeneration: UInt64,
        expectedReplayLeg: UInt64, expectedArbitrationEpoch: UInt64,
        size: TerminalSize, isCurrent: @escaping @Sendable () -> Bool
    ) async throws -> Bool {
        _ = (expectedReplayLeg, expectedArbitrationEpoch)
        return sessionID == attachedInfo.sessionID && expectedGeneration == attachedInfo.shellGeneration && isCurrent()
    }
    func writeImmediately(_ data: Data, forSessionID sessionID: String, token: TerminalWriteToken) async throws -> Bool { sessionID == attachedInfo.sessionID && token.generation == attachedInfo.shellGeneration }
    @discardableResult
    func resize(_ size: TerminalSize, token: TerminalWriteToken) async -> Bool { token.isCurrent() }
    func reconnectNow() async {}
    func detach() async { wakeWaiter { $0.cursor = corpus.count; $0.endExitCode = nil; $0.closeRequested = true } }
    func close() async { wakeWaiter { $0.cursor = corpus.count; $0.endExitCode = 0; $0.closeRequested = true } }
    private func finishStream() { wakeWaiter { $0.finished = true } }

    private func wakeWaiter(_ mutate: @Sendable (inout State) -> Void) {
        let waiter = state.withLock { s -> CheckedContinuation<Void, Never>? in
            mutate(&s); defer { s.pendingWaiter = nil }; return s.pendingWaiter
        }
        waiter?.resume()
    }

    private func waitUntil(_ ready: @Sendable (State) -> Bool) async {
        guard !state.withLock({ ready($0) }) else { return }
        await withCheckedContinuation { cont in
            let nowReady = state.withLock { s -> Bool in
                if ready(s) { return true }
                s.pendingWaiter = cont; return false
            }
            if nowReady { cont.resume() }
        }
    }

    private func nextEvent() async -> AirTTYTerminalEvent? {
        await waitUntil { $0.started || $0.finished }
        while true {
            enum Step { case event(AirTTYTerminalEvent), waitClose, eof }
            let step: Step = state.withLock { s in
                guard !s.finished else { return .eof }
                if !s.sentAttached { s.sentAttached = true; return .event(.attached(attachedInfo)) }
                if s.cursor < corpus.count {
                    if s.firstByteTimestamp == nil { s.firstByteTimestamp = ContinuousClock.now }
                    let start = s.cursor, end = min(corpus.count, start + chunkSize)
                    s.cursor = end; s.deliveredChunks += 1
                    return .event(.output(AirTTYTerminalOutput(
                        bytes: corpus.subdata(in: start..<end), kind: .live,
                        offsets: UInt64(start)..<UInt64(end), shellGeneration: attachedInfo.shellGeneration
                    )))
                }
                if holdOpenUntilClosed && !s.closeRequested { return .waitClose }
                if !s.sentEnded { s.sentEnded = true; s.finished = true; return .event(.ended(exitCode: s.endExitCode, error: nil)) }
                return .eof
            }
            switch step {
            case .event(let e): return e
            case .waitClose: await waitUntil { $0.closeRequested || $0.finished }
            case .eof: return nil
            }
        }
    }
}

#if DEBUG
/// Event-driven demand counter for `FakeTerminalPTYTransport(onDemand:)` (zero polling).
final class DemandLatch: Sendable {
    private struct State: Sendable { var count = 0; var waiters: [(target: Int, cont: CheckedContinuation<Void, Never>)] = [] }
    private let state = OSAllocatedUnfairLock(initialState: State())

    func signal() {
        let ready: [CheckedContinuation<Void, Never>] = state.withLock { s in
            s.count += 1; var out: [CheckedContinuation<Void, Never>] = []
            s.waiters.removeAll { w in guard s.count >= w.target else { return false }; out.append(w.cont); return true }
            return out
        }
        for cont in ready { cont.resume() }
    }

    func wait(count target: Int) async {
        guard state.withLock({ $0.count < target }) else { return }
        await withCheckedContinuation { cont in
            let done = state.withLock { s -> Bool in if s.count >= target { return true }; s.waiters.append((target, cont)); return false }
            if done { cont.resume() }
        }
    }
}

/// Deterministic call-observing wrapper around `FakeTerminalPTYTransport` (zero polling).
final class TransportSpy: TerminalPTYTransport {
    let fake: FakeTerminalPTYTransport
    private let onCall: (@Sendable (FakeTerminalPTYTransport.Call) -> Void)?
    private let claim: (@Sendable () async throws -> Bool)?
    private let immediate: (@Sendable () async throws -> Bool)?
    init(fake: FakeTerminalPTYTransport, onCall: (@Sendable (FakeTerminalPTYTransport.Call) -> Void)? = nil, claim: (@Sendable () async throws -> Bool)? = nil, immediate: (@Sendable () async throws -> Bool)? = nil) {
        self.immediate = immediate; self.fake = fake; self.claim = claim; self.onCall = onCall
    }
    nonisolated var events: AsyncStream<AirTTYTerminalEvent> { fake.events }
    func start(_ intent: AirTTYTerminalOpenIntent, permit: AirTTYTerminalStartPermit) async -> AirTTYTerminalStartResult { let r = await fake.start(intent, permit: permit); if r == .started { onCall?(.start(intent)) }; return r }
    func write(_ data: Data, token: TerminalWriteToken) async { await fake.write(data, token: token); onCall?(.write(data, expectedGeneration: token.generation)) }
    func claimControl(forSessionID sessionID: String, expectedGeneration: UInt64, expectedReplayLeg: UInt64, expectedArbitrationEpoch: UInt64, size: TerminalSize, isCurrent: @escaping @Sendable () -> Bool) async throws -> Bool {
        let sent = await fake.claimControl(forSessionID: sessionID, expectedGeneration: expectedGeneration, expectedReplayLeg: expectedReplayLeg, expectedArbitrationEpoch: expectedArbitrationEpoch, size: size, isCurrent: isCurrent)
        if let claim { return try await claim() }; return sent
    }
    func writeImmediately(_ data: Data, forSessionID sessionID: String, token: TerminalWriteToken) async throws -> Bool {
        if let immediate, try await !immediate() { return false }
        let ok = await fake.writeImmediately(data, forSessionID: sessionID, token: token)
        onCall?(.writeImmediately(data, forSessionID: sessionID, expectedGeneration: token.generation)); return ok
    }
    @discardableResult
    func resize(_ size: TerminalSize, token: TerminalWriteToken) async -> Bool { let sent = await fake.resize(size, token: token); if sent { onCall?(.resize(size)) }; return sent }
    func reconnectNow() async { await fake.reconnectNow(); onCall?(.reconnectNow) }
    func detach() async { await fake.detach(); onCall?(.detach) }
    func close() async { await fake.close(); onCall?(.close) }
}
#endif

func durationToSeconds(_ duration: Duration) -> Double { let c = duration.components; return Double(c.seconds) + Double(c.attoseconds) / 1e18 }

@MainActor
func makeIsolatedAppearance(scrollbackLines: Int = 10_000) -> TerminalAppearanceStore {
    let defaults = AirTTYPreferences()
    let store = TerminalAppearanceStore(defaults: defaults)
    store.scrollbackLines = scrollbackLines
    return store
}

func makeTestRoute(kind: AirTTYRouteKind = .direct, engine: AirTTYEngine = .sshcore, rttMs: Int = 8) -> AirTTYRoute {
    AirTTYRoute(kind: kind, engine: engine, rttMs: rttMs, observedAt: Date(timeIntervalSince1970: 1_700_000_000))
}

func makeTestAttachedInfo(
    sessionID: String = "sess-1",
    ptySessionID: String? = "pty-1",
    route: AirTTYRoute = makeTestRoute(),
    resumed: Bool = false,
    replayFrom: UInt64 = 0,
    replayUntil: UInt64 = 0,
    shellGeneration: UInt64 = 1,
    replacedSession: Bool = false,
    accessScope: AirTTYAttachAccessScope? = .owner
) -> AirTTYTerminalAttachedInfo {
    AirTTYTerminalAttachedInfo(
        sessionID: sessionID, ptySessionID: ptySessionID, route: route, resumed: resumed,
        replayFrom: replayFrom, replayUntil: replayUntil, shellGeneration: shellGeneration,
        replacedSession: replacedSession, accessScope: accessScope
    )
}

func makeOutputSegment(_ text: String, kind: AirTTYTerminalOutput.Kind = .live, at offset: UInt64, shellGeneration: UInt64 = 1) -> AirTTYTerminalOutput {
    let bytes = Data(text.utf8)
    return AirTTYTerminalOutput(bytes: bytes, kind: kind, offsets: offset..<(offset + UInt64(bytes.count)), shellGeneration: shellGeneration)
}

func makeSyntheticSegment(_ text: String, at anchor: UInt64, shellGeneration: UInt64 = 1) -> AirTTYTerminalOutput {
    AirTTYTerminalOutput(bytes: Data(text.utf8), kind: .synthetic, offsets: anchor..<anchor, shellGeneration: shellGeneration)
}

func renderFrameLines(_ frame: TerminalRenderFrame) -> [String] {
    frame.lines.map { line in
        var text = ""
        text.reserveCapacity(line.cells.count)
        for (col, cell) in line.cells.enumerated() {
            if let grapheme = line.graphemes[col] {
                text.append(grapheme)
            } else {
                let ch = cell.getCharacter()
                if ch == "\u{0}" {
                    if cell.width != 0 { text.append(" ") }
                } else {
                    text.append(ch)
                }
            }
        }
        while text.last == " " { text.removeLast() }
        return text
    }
}

/// Event-driven @Observable condition waiter (zero polling).
@MainActor
func waitUntil(
    _ session: TerminalSessionCore,
    timeoutSeconds: Double = 10.0,
    predicate: @escaping @MainActor (TerminalSessionCore) -> Bool
) async -> Bool {
    if predicate(session) { return true }
    let deadline = ContinuousClock.now + .milliseconds(Int(max(1.0, timeoutSeconds * 1000.0)))
    while !predicate(session) {
        let remaining = deadline - ContinuousClock.now
        if remaining <= .zero { return false }
        let woke: Bool = await withCheckedContinuation { continuation in
            let doneLock = OSAllocatedUnfairLock(initialState: false)
            let timer = DispatchSource.makeTimerSource(queue: .main)
            let finish: @Sendable (Bool) -> Void = { value in
                let shouldResume = doneLock.withLock { done -> Bool in
                    guard !done else { return false }
                    done = true; return true
                }
                if shouldResume {
                    timer.cancel()
                    continuation.resume(returning: value)
                }
            }
            let remainingNs = max(1, Int(min(Double(Int.max / 2), durationToSeconds(remaining) * 1e9)))
            timer.schedule(deadline: .now() + .nanoseconds(remainingNs), leeway: .milliseconds(1))
            timer.setEventHandler { finish(false) }
            timer.resume()
            withObservationTracking {
                _ = session.state
                _ = session.metrics
                if predicate(session) { finish(true) }
            } onChange: {
                DispatchQueue.main.async { finish(true) }
            }
        }
        if !woke { return predicate(session) }
    }
    return true
}

@MainActor
func advanceAndSettle(scheduler: ManualTerminalSessionScheduler, session: TerminalSessionCore, by duration: Duration) async {
    await scheduler.advance(by: duration)
    await session.waitUntilParserIdle()
}

struct TestHostingResolver: TerminalHostingResolver {
    private let resolve: @Sendable (AirTTYTerminalAttachedInfo) -> TerminalHosting
    init(_ hosting: TerminalHosting) { self.resolve = { _ in hosting } }
    init(_ resolve: @escaping @Sendable (AirTTYTerminalAttachedInfo) -> TerminalHosting) { self.resolve = resolve }
    func hosting(for attachment: AirTTYTerminalAttachedInfo) -> TerminalHosting { resolve(attachment) }
}

final class ManualCheckpointDateClock: Sendable {
    private let lock: OSAllocatedUnfairLock<Date>
    init(_ initial: Date = Date(timeIntervalSince1970: 1_700_000_000)) { self.lock = OSAllocatedUnfairLock(initialState: initial) }
    var now: Date { lock.withLock { $0 } }
    var provider: @Sendable () -> Date { { [self] in self.now } }
    func set(_ date: Date) { lock.withLock { $0 = date } }
    func advance(by seconds: TimeInterval) { lock.withLock { $0 = $0.addingTimeInterval(seconds) } }
}
typealias MutableCheckpointDateClock = ManualCheckpointDateClock

func makeIsolatedCheckpointStore(capacity: Int = 256 << 20) -> (store: TerminalCheckpointStore, directory: URL) {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("airtty-cp-test-\(UUID().uuidString)", isDirectory: true)
    return (TerminalCheckpointStore(directory: dir, capacity: capacity), dir)
}

struct TestCheckpointSpec: Sendable {
    let accountID: String
    let hostNodeID: String
    let policy: TerminalCheckpointContext.Policy

    func signedIn(to store: TerminalCheckpointStore) -> TerminalCheckpointContext {
        guard let login = store.signIn(account: accountID) else { preconditionFailure("fixture login blocked") }
        return TerminalCheckpointContext(login: login, hostNodeID: hostNodeID, policy: policy)
    }
}

func makeTestCheckpointContext(
    accountID: String = "acct-test", hostNodeID: String = "node-local",
    policy: TerminalCheckpointContext.Policy = .persist
) -> TestCheckpointSpec {
    TestCheckpointSpec(accountID: accountID, hostNodeID: hostNodeID, policy: policy)
}
