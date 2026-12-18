import CryptoKit
import Foundation
import os
import SwiftTerm
import XCTest
@testable import SSHMonCore

/// Release-compilable throughput and independent main-thread heartbeat benchmark (NO #if DEBUG).
@MainActor
final class TerminalSessionThroughputTests: XCTestCase {
    private static let sentinel = "[AIRTTY-BENCH-SENTINEL-FINAL-OK]"

    private struct HeartbeatSnapshot: Sendable {
        let sampleCount: Int
        let maxGapMs: Double
        let totalElapsedMs: Double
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
            timer.schedule(deadline: .now() + .milliseconds(periodMs), repeating: .milliseconds(periodMs), leeway: .milliseconds(1))
            timer.setEventHandler { [weak self] in
                guard let self else { return }
                let tick = ContinuousClock.now
                self.state.withLock { s in
                    guard !s.stopped else { return }
                    let gapMs = durationToSeconds(tick - s.lastTick) * 1000.0
                    s.lastTick = tick
                    s.sampleCount += 1
                    if gapMs > s.maxGapMs { s.maxGapMs = gapMs }
                    s.totalElapsedMs = durationToSeconds(tick - s.startedAt) * 1000.0
                }
            }
            timer.resume()
        }

        func stop() -> HeartbeatSnapshot {
            timer.cancel()
            let now = ContinuousClock.now
            return state.withLock { s in
                s.stopped = true
                let tailGapMs = durationToSeconds(now - s.lastTick) * 1000.0
                if s.sampleCount > 0, tailGapMs > s.maxGapMs {
                    s.maxGapMs = tailGapMs
                }
                let elapsedMs = max(s.totalElapsedMs, durationToSeconds(now - s.startedAt) * 1000.0)
                return HeartbeatSnapshot(sampleCount: s.sampleCount, maxGapMs: s.maxGapMs, totalElapsedMs: elapsedMs)
            }
        }
    }

    private static func makeDeterministicLogCorpus(exactBytes targetBytes: Int) -> (data: Data, sha256Hex: String) {
        let trailer = Data(("\r\n" + sentinel + "\r\n").utf8)
        precondition(targetBytes > trailer.count)
        let bodyLimit = targetBytes - trailer.count
        var buffer = Data()
        buffer.reserveCapacity(targetBytes)

        // Prebuild 64 realistic ANSI-colored log line variants for deterministic high-speed generation.
        var templates: [Data] = []
        templates.reserveCapacity(64)
        for idx in 0..<64 {
            let level = (idx % 8 == 0) ? "\u{1b}[1;33m[WARN]\u{1b}[0m" : "\u{1b}[1;34m[INFO]\u{1b}[0m"
            let sec = String(format: "%02d", idx % 60)
            let ms = String(format: "%03d", (idx * 17) % 1000)
            let line = "\u{1b}[32m2026-12-14T08:00:\(sec).\(ms)Z\u{1b}[0m \(level) worker-\(idx % 8) batch=\(String(format: "%04d", idx)) pct=\(idx % 100)% status=ok\r\n"
            templates.append(Data(line.utf8))
        }

        var lineIdx = 0
        while buffer.count < bodyLimit {
            let chunk = templates[lineIdx & 63]
            lineIdx += 1
            let remaining = bodyLimit - buffer.count
            if chunk.count <= remaining {
                buffer.append(chunk)
            } else {
                buffer.append(Data(repeating: UInt8(ascii: "."), count: remaining))
            }
        }
        buffer.append(trailer)
        precondition(buffer.count == targetBytes)

        let digest = SHA256.hash(data: buffer)
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return (buffer, hex)
    }

    func testThroughputSanitySmallCorpus() async {
        let targetBytes = 256 * 1024
        let (corpus, _) = Self.makeDeterministicLogCorpus(exactBytes: targetBytes)
        let transport = ReleaseBenchmarkTransport(corpus: corpus, chunkSize: 32_768)
        let session = TerminalSessionCore(
            transport: transport,
            appearance: makeIsolatedAppearance(scrollbackLines: 2_000),
            checkpoints: makeIsolatedCheckpointStore().store,
            checkpointing: nil,
            hostingResolver: TestHostingResolver(.localDaemon),
            opening: .new,
            initialSize: TerminalSize(cols: 120, rows: 36)
        )

        session.start()
        let finished = await waitUntil(session, timeoutSeconds: 15.0) { core in
            core.state.link == .ended(exitCode: 0, error: nil)
                && core.metrics.parsedOffset == UInt64(targetBytes)
                && core.metrics.totalParsedBytes == UInt64(targetBytes)
        }
        XCTAssertTrue(finished)
        XCTAssertEqual(session.metrics.parsedOffset, UInt64(targetBytes))
        XCTAssertEqual(session.metrics.totalParsedBytes, UInt64(targetBytes))

        var frame = TerminalRenderFrame()
        XCTAssertTrue(session.renderSource.copyFrame(into: &frame))
        let rendered = renderFrameLines(frame)
        XCTAssertTrue(rendered.contains(where: { $0.contains(Self.sentinel) }))

        let top = frame.scroll.bottomLine
        let tailText = await session.screenText(
            range: TerminalTextRange(startRow: top, startCol: 0, endRow: top + frame.rows, endCol: frame.cols)
        )
        XCTAssertTrue(tailText.contains(Self.sentinel))
    }

    func testBenchmarkFiftyMiBThroughputAndMainThreadHeartbeat() async throws {
        guard ProcessInfo.processInfo.environment["AIRTTY_P202B1B_BENCH"] == "1" else {
            throw XCTSkip("Opt-in benchmark (set AIRTTY_P202B1B_BENCH=1)")
        }

        let targetBytes = 50 * 1024 * 1024
        let chunkSize = 32_768
        let (corpus, sha256Hex) = Self.makeDeterministicLogCorpus(exactBytes: targetBytes)
        let transport = ReleaseBenchmarkTransport(corpus: corpus, chunkSize: chunkSize)
        let session = TerminalSessionCore(
            transport: transport,
            appearance: makeIsolatedAppearance(scrollbackLines: 10_000),
            checkpoints: makeIsolatedCheckpointStore().store,
            checkpointing: nil,
            hostingResolver: TestHostingResolver(.localDaemon),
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
        XCTAssertTrue(finished, "50 MiB benchmark did not reach final .ended state in time")

        var frame = TerminalRenderFrame()
        let copied = session.renderSource.copyFrame(into: &frame)
        let frameHasSentinel = renderFrameLines(frame).contains(where: { $0.contains(Self.sentinel) })
        let top = frame.scroll.bottomLine
        let screenTail = await session.screenText(
            range: TerminalTextRange(startRow: top, startCol: 0, endRow: top + frame.rows, endCol: frame.cols)
        )
        let sentinelVerified = copied && frameHasSentinel && screenTail.contains(Self.sentinel)

        let endTime = ContinuousClock.now
        let hb = heartbeat.stop()

        let firstByte = try XCTUnwrap(transport.firstByteTimestamp, "Transport never delivered first byte")
        let elapsedSeconds = durationToSeconds(endTime - firstByte)
        let mib = Double(targetBytes) / (1024.0 * 1024.0)
        let throughputMiBPerSec = mib / max(0.000_001, elapsedSeconds)

        let report = """
        === P2-02b-1b 50 MiB Throughput & Main-Thread Heartbeat Evidence ===
        corpus_bytes: \(targetBytes) (\(String(format: "%.2f", mib)) MiB)
        corpus_sha256: \(sha256Hex)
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
        sentinel_verified: \(sentinelVerified)
        ====================================================================
        """
        print(report)
        fflush(stdout)

        XCTAssertEqual(session.metrics.parsedOffset, UInt64(targetBytes))
        XCTAssertEqual(session.metrics.totalParsedBytes, UInt64(targetBytes))
        XCTAssertEqual(session.state.link, .ended(exitCode: 0, error: nil))
        XCTAssertTrue(sentinelVerified, "Final sentinel marker was not rendered on screen")
        XCTAssertGreaterThanOrEqual(throughputMiBPerSec, 3.42)
        XCTAssertGreaterThan(hb.sampleCount, 0)
        XCTAssertLessThanOrEqual(hb.maxGapMs, 100.0)
    }
}
