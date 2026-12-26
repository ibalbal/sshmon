import SSHMonShared
import CryptoKit
import Dispatch
import Foundation
import Observation
import os
import SSHMonCore
import SwiftTerm

private let benchmarkSentinel = "AIRTTY-BENCH-END-SENTINEL-20261214"
private let defaultFilterName = "fiftyMiBThroughputAndMainThreadHeartbeat"
private let defaultSourceLogRelativePath = "docs/refactor/phase-1-evidence/p1-06-test-all.log"
private let expectedDefaultSourceBytes = 118_465
private let expectedDefaultSourceSHA256 = "265f6cb315e5dfcdb0ca542c249755bbb7497d79df8a8bedf49649ff565cf156"

private struct BenchArguments: Sendable {
    let filter: String
    let corpusPath: String?
}

private struct RealCorpusPayload: Sendable {
    let sourceFileDisplay: String
    let sourceBytes: Int
    let sourceSHA256: String
    let data: Data
    let corpusSHA256: String
}

private func sha256Hex(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

private func defaultSourceLogURL() -> URL {
    URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent() // TerminalSessionBench
        .deletingLastPathComponent() // Benchmarks
        .deletingLastPathComponent() // SSHMonKit
        .deletingLastPathComponent() // Packages
        .deletingLastPathComponent() // repo root
        .appendingPathComponent(defaultSourceLogRelativePath)
}

private struct HeartbeatSnapshot: Sendable {
    let sampleCount: Int
    let maxGapMs: Double
    let totalElapsedMs: Double
}

private func durationSeconds(_ duration: Duration) -> Double {
    let c = duration.components
    return Double(c.seconds) + Double(c.attoseconds) / 1e18
}

private final class MainThreadHeartbeatMonitor: @unchecked Sendable {
    private struct State {
        var startedAt: ContinuousClock.Instant = .now
        var lastTick: ContinuousClock.Instant = .now
        var sampleCount = 0
        var maxGapMs = 0.0
        var totalElapsedMs = 0.0
        var stopped = false
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let timer: DispatchSourceTimer

    init(periodMs: Int = 10) {
        timer = DispatchSource.makeTimerSource(queue: .main)
        let now = ContinuousClock.now
        state.withLock {
            $0.startedAt = now
            $0.lastTick = now
        }
        timer.schedule(
            deadline: .now() + .milliseconds(periodMs),
            repeating: .milliseconds(periodMs),
            leeway: .milliseconds(1)
        )
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let tick = ContinuousClock.now
            self.state.withLock { s in
                guard !s.stopped else { return }
                let gapMs = durationSeconds(tick - s.lastTick) * 1000.0
                s.lastTick = tick
                s.sampleCount += 1
                if gapMs > s.maxGapMs { s.maxGapMs = gapMs }
                s.totalElapsedMs = durationSeconds(tick - s.startedAt) * 1000.0
            }
        }
        timer.resume()
    }

    func stop() -> HeartbeatSnapshot {
        timer.cancel()
        let now = ContinuousClock.now
        return state.withLock { s in
            s.stopped = true
            let tailGapMs = durationSeconds(now - s.lastTick) * 1000.0
            if s.sampleCount > 0, tailGapMs > s.maxGapMs {
                s.maxGapMs = tailGapMs
            }
            let elapsedMs = max(s.totalElapsedMs, durationSeconds(now - s.startedAt) * 1000.0)
            return HeartbeatSnapshot(
                sampleCount: s.sampleCount,
                maxGapMs: s.maxGapMs,
                totalElapsedMs: elapsedMs
            )
        }
    }
}

private final class BenchTransport: TerminalPTYTransport {
    private struct State: Sendable {
        var started = false
        var finished = false
        var sentAttached = false
        var sentEnded = false
        var cursor = 0
        var deliveredChunks = 0
        var firstByteTimestamp: ContinuousClock.Instant?
        var pendingStart: CheckedContinuation<Void, Never>?
    }

    private let corpus: Data
    private let chunkSize: Int
    private let attachedInfo: AirTTYTerminalAttachedInfo
    private let state = OSAllocatedUnfairLock(initialState: State())

    init(corpus: Data, chunkSize: Int = 32_768) {
        self.corpus = corpus
        self.chunkSize = max(1, chunkSize)
        let route = AirTTYRoute(kind: .local, engine: .netd, rttMs: 0, observedAt: Date(timeIntervalSince1970: 1_700_000_000))
        self.attachedInfo = AirTTYTerminalAttachedInfo(
            sessionID: "release-bench-session", ptySessionID: "release-bench-pty", route: route,
            resumed: false, replayFrom: 0, replayUntil: 0, shellGeneration: 1, replacedSession: false, accessScope: .owner
        )
    }

    var firstByteTimestamp: ContinuousClock.Instant? { state.withLock { $0.firstByteTimestamp } }
    var deliveredChunks: Int { state.withLock { $0.deliveredChunks } }
    nonisolated var events: AsyncStream<AirTTYTerminalEvent> {
        AsyncStream(unfolding: { [self] in await self.nextEvent() }, onCancel: { [self] in self.finishStream() })
    }

    func start(_ intent: AirTTYTerminalOpenIntent, permit: AirTTYTerminalStartPermit) async -> AirTTYTerminalStartResult {
        let (result, waiter) = state.withLock { value in
            let result = permit.commit(intent) { value.started = true }
            defer { value.pendingStart = nil }
            return (result, value.pendingStart)
        }
        waiter?.resume()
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
    func writeImmediately(_ data: Data, forSessionID sessionID: String, token: TerminalWriteToken) async throws -> Bool {
        sessionID == attachedInfo.sessionID && token.generation == attachedInfo.shellGeneration
    }
    @discardableResult
    func resize(_ size: TerminalSize, token: TerminalWriteToken) async -> Bool { token.isCurrent() }
    func reconnectNow() async {}
    func detach() async { finishStream() }
    func close() async { finishStream() }

    private func finishStream() {
        let waiter = state.withLock { s -> CheckedContinuation<Void, Never>? in
            s.finished = true
            defer { s.pendingStart = nil }
            return s.pendingStart
        }
        waiter?.resume()
    }

    private func waitUntilStarted() async {
        guard !state.withLock({ $0.started || $0.finished }) else { return }
        await withCheckedContinuation { cont in
            let ready = state.withLock { s -> Bool in
                if s.started || s.finished { return true }
                s.pendingStart = cont
                return false
            }
            if ready { cont.resume() }
        }
    }

    private func nextEvent() async -> AirTTYTerminalEvent? {
        await waitUntilStarted()
        return state.withLock { s -> AirTTYTerminalEvent? in
            guard !s.finished else { return nil }
            if !s.sentAttached {
                s.sentAttached = true
                return .attached(attachedInfo)
            }
            if s.cursor < corpus.count {
                if s.firstByteTimestamp == nil {
                    s.firstByteTimestamp = ContinuousClock.now
                }
                let start = s.cursor
                let end = min(corpus.count, start + chunkSize)
                s.cursor = end
                s.deliveredChunks += 1
                return .output(
                    AirTTYTerminalOutput(
                        bytes: corpus.subdata(in: start..<end),
                        kind: .live,
                        offsets: UInt64(start)..<UInt64(end),
                        shellGeneration: attachedInfo.shellGeneration
                    )
                )
            }
            if !s.sentEnded {
                s.sentEnded = true
                s.finished = true
                return .ended(exitCode: 0, error: nil)
            }
            return nil
        }
    }
}

private struct CorpusLoadError: Error, Sendable {
    let message: String
}

private func loadRealLogCorpus(customPath: String?, exactBytes targetBytes: Int) -> Result<RealCorpusPayload, CorpusLoadError> {
    let url = customPath.map { URL(fileURLWithPath: $0) } ?? defaultSourceLogURL()
    let displayPath = customPath ?? defaultSourceLogRelativePath
    let sourceData: Data
    do { sourceData = try Data(contentsOf: url) }
    catch { return .failure(CorpusLoadError(message: "Failed to read source log corpus at \(url.path): \(error)")) }
    guard !sourceData.isEmpty else { return .failure(CorpusLoadError(message: "Source log corpus at \(url.path) is empty")) }

    let sourceDigest = sha256Hex(sourceData)
    if customPath == nil || url.lastPathComponent == "p1-06-test-all.log" {
        guard sourceData.count == expectedDefaultSourceBytes else {
            return .failure(CorpusLoadError(message: "Source log byte count mismatch: got \(sourceData.count), expected \(expectedDefaultSourceBytes)"))
        }
        guard sourceDigest == expectedDefaultSourceSHA256 else {
            return .failure(CorpusLoadError(message: "Source log SHA-256 mismatch: got \(sourceDigest), expected \(expectedDefaultSourceSHA256)"))
        }
    }

    let trailer = Data(("\r\n" + benchmarkSentinel + "\r\n").utf8)
    precondition(targetBytes > trailer.count)
    let bodyLimit = targetBytes - trailer.count
    var buffer = Data()
    buffer.reserveCapacity(targetBytes)
    while buffer.count < bodyLimit {
        let remaining = bodyLimit - buffer.count
        buffer.append(sourceData.count <= remaining ? sourceData : sourceData.prefix(remaining))
    }
    buffer.append(trailer)
    precondition(buffer.count == targetBytes)

    return .success(RealCorpusPayload(
        sourceFileDisplay: displayPath, sourceBytes: sourceData.count,
        sourceSHA256: sourceDigest, data: buffer, corpusSHA256: sha256Hex(buffer)
    ))
}

private func renderFrameLines(_ frame: TerminalRenderFrame) -> [String] {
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

@MainActor
private func waitUntil(
    _ session: TerminalSessionCore,
    timeoutSeconds: Double,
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
                    done = true
                    return true
                }
                if shouldResume {
                    timer.cancel()
                    continuation.resume(returning: value)
                }
            }
            let remainingNs = max(1, Int(min(Double(Int.max / 2), durationSeconds(remaining) * 1e9)))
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

private struct BenchHostingResolver: TerminalHostingResolver {
    func hosting(for attachment: AirTTYTerminalAttachedInfo) -> TerminalHosting {
        .localDaemon
    }
}

@MainActor
private func runFiftyMiBBenchmark(args: BenchArguments) async -> Int32 {
    let targetBytes = 50 * 1024 * 1024
    let chunkSize = 32_768
    let payload: RealCorpusPayload
    switch loadRealLogCorpus(customPath: args.corpusPath, exactBytes: targetBytes) {
    case .success(let loaded):
        payload = loaded
    case .failure(let err):
        fputs("BENCH FAIL: \(err.message)\n", stderr)
        fflush(stderr)
        return 1
    }

    let defaults = AirTTYPreferences()
    let appearance = TerminalAppearanceStore(defaults: defaults)
    appearance.scrollbackLines = 10_000

    let checkpointDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("airtty-bench-cp-\(UUID().uuidString)")
    defer {
        do { try FileManager.default.removeItem(at: checkpointDir) } catch {}
    }
    let checkpoints = TerminalCheckpointStore(directory: checkpointDir)

    let transport = BenchTransport(corpus: payload.data, chunkSize: chunkSize)
    let session = TerminalSessionCore(
        transport: transport,
        appearance: appearance,
        checkpoints: checkpoints,
        checkpointing: nil,
        hostingResolver: BenchHostingResolver(),
        opening: .new,
        initialSize: TerminalSize(cols: 120, rows: 36)
    )

    let heartbeat = MainThreadHeartbeatMonitor(periodMs: 10)
    session.start()

    let finished = await waitUntil(session, timeoutSeconds: 60.0) { core in
        core.state.link == .ended(exitCode: 0, error: nil)
            && core.metrics.parsedOffset == UInt64(targetBytes)
            && core.metrics.totalParsedBytes == UInt64(targetBytes)
    }

    var frame = TerminalRenderFrame()
    let copied = session.renderSource.copyFrame(into: &frame)
    let frameHasSentinel = renderFrameLines(frame).contains(where: { $0.contains(benchmarkSentinel) })
    let top = frame.scroll.bottomLine
    let screenTail = await session.screenText(
        range: TerminalTextRange(startRow: top, startCol: 0, endRow: top + frame.rows, endCol: frame.cols)
    )
    let sentinelVerified = copied && frameHasSentinel && screenTail.contains(benchmarkSentinel)

    let endTime = ContinuousClock.now
    let hb = heartbeat.stop()

    let firstByte = transport.firstByteTimestamp
    let elapsedSeconds = firstByte.map { durationSeconds(endTime - $0) } ?? -1.0
    let mib = Double(targetBytes) / (1024.0 * 1024.0)
    let throughputMiBPerSec = elapsedSeconds > 0 ? (mib / elapsedSeconds) : 0.0

    var failures: [String] = []
    if !finished { failures.append("Session did not reach final .ended state within 60s") }
    if firstByte == nil { failures.append("Transport never delivered first byte") }
    if session.metrics.parsedOffset != UInt64(targetBytes) {
        failures.append("parsedOffset \(session.metrics.parsedOffset) != \(targetBytes)")
    }
    if session.metrics.totalParsedBytes != UInt64(targetBytes) {
        failures.append("totalParsedBytes \(session.metrics.totalParsedBytes) != \(targetBytes)")
    }
    if session.state.link != .ended(exitCode: 0, error: nil) {
        failures.append("final link \(session.state.link) != .ended(exitCode: 0, error: nil)")
    }
    if !sentinelVerified { failures.append("Sentinel \(benchmarkSentinel) not verified in frame and screenText") }
    if throughputMiBPerSec < 3.42 {
        failures.append("throughput \(String(format: "%.2f", throughputMiBPerSec)) MiB/s < 3.42 MiB/s")
    }
    if hb.sampleCount <= 0 { failures.append("heartbeat sampleCount == 0") }
    if hb.maxGapMs > 100.0 {
        failures.append("heartbeat maxGapMs \(String(format: "%.2f", hb.maxGapMs)) ms > 100.0 ms")
    }

    var isDebugBuild = false
    assert({ isDebugBuild = true; return true }())
    let buildConfig = isDebugBuild ? "debug" : "release"

    let report = """
    === P2-02b-1b 50 MiB Throughput & Main-Thread Heartbeat Evidence ===
    build_configuration: \(buildConfig)
    filter: \(args.filter)
    source_log_file: \(payload.sourceFileDisplay)
    source_log_bytes: \(payload.sourceBytes)
    source_log_sha256: \(payload.sourceSHA256)
    corpus_bytes: \(targetBytes) (\(String(format: "%.2f", mib)) MiB)
    corpus_sha256: \(payload.corpusSHA256)
    chunk_bytes: \(chunkSize)
    delivered_chunks: \(transport.deliveredChunks)
    elapsed_seconds: \(String(format: "%.4f", elapsedSeconds))
    throughput_mib_per_sec: \(String(format: "%.2f", throughputMiBPerSec)) (threshold >= 3.42 MiB/s)
    heartbeat_period_ms: 10.0
    heartbeat_samples: \(hb.sampleCount)
    heartbeat_max_gap_ms: \(String(format: "%.2f", hb.maxGapMs)) (threshold <= 100.0 ms)
    heartbeat_total_elapsed_ms: \(String(format: "%.2f", hb.totalElapsedMs))
    parsed_offset: \(session.metrics.parsedOffset)
    total_parsed_bytes: \(session.metrics.totalParsedBytes)
    final_link: \(session.state.link)
    sentinel_verified: \(sentinelVerified)
    status: \(failures.isEmpty ? "PASS" : "FAIL")
    ====================================================================
    """
    print(report)
    if !failures.isEmpty {
        for failure in failures {
            fputs("BENCH FAIL: \(failure)\n", stderr)
        }
    }
    fflush(stdout)
    fflush(stderr)
    return failures.isEmpty ? 0 : 1
}

private func parseArguments(_ args: [String]) -> BenchArguments {
    var filter = defaultFilterName
    var corpusPath: String? = nil
    var index = 1
    while index < args.count {
        let arg = args[index]
        if arg == "--filter", index + 1 < args.count { filter = args[index + 1]; index += 2 }
        else if arg.hasPrefix("--filter=") { filter = String(arg.dropFirst("--filter=".count)); index += 1 }
        else if arg == "--corpus", index + 1 < args.count { corpusPath = args[index + 1]; index += 2 }
        else if arg.hasPrefix("--corpus=") { corpusPath = String(arg.dropFirst("--corpus=".count)); index += 1 }
        else { index += 1 }
    }
    return BenchArguments(filter: filter, corpusPath: corpusPath)
}

private let benchArgs = parseArguments(CommandLine.arguments)
guard benchArgs.filter == defaultFilterName || defaultFilterName.contains(benchArgs.filter) else {
    fputs("Unknown benchmark filter '\(benchArgs.filter)'. Supported: \(defaultFilterName)\n", stderr)
    exit(2)
}

Task { @MainActor in
    let exitCode = await runFiftyMiBBenchmark(args: benchArgs)
    exit(exitCode)
}

dispatchMain()
