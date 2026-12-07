#if DEBUG
import Foundation
import os
import SwiftUI

extension MobileIOSFeatureVerificationSuite {
    private final class ConcurrencyTracker: Sendable {
        private struct Counts: Sendable { var active = 0; var peak = 0; var started: Set<String> = [] }
        private let lock = OSAllocatedUnfairLock(initialState: Counts())

        func enter(_ name: String) {
            lock.withLock { s in
                s.active += 1
                if s.active > s.peak { s.peak = s.active }
                s.started.insert(name)
            }
        }
        func leave() { lock.withLock { $0.active = max(0, $0.active - 1) } }
        var peak: Int { lock.withLock { $0.peak } }
        func hasStarted(_ name: String) -> Bool { lock.withLock { $0.started.contains(name) } }
    }

    private final class AsyncGate: Sendable {
        private struct State: Sendable {
            var opened = false; var cancelled = false; var continuation: CheckedContinuation<Void, any Error>?
        }
        private let lock = OSAllocatedUnfairLock(initialState: State())

        func wait() async throws {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { cont in
                    let immediate: Result<Void, any Error>? = lock.withLock { s in
                        if s.cancelled || Task.isCancelled { return .failure(CancellationError()) }
                        if s.opened { return .success(()) }
                        s.continuation = cont; return nil
                    }
                    if let immediate { cont.resume(with: immediate) }
                }
            } onCancel: {
                lock.withLock { s -> CheckedContinuation<Void, any Error>? in
                    s.cancelled = true; defer { s.continuation = nil }; return s.continuation
                }?.resume(throwing: CancellationError())
            }
        }

        func open() {
            lock.withLock { s -> CheckedContinuation<Void, any Error>? in
                s.opened = true; defer { s.continuation = nil }; return s.continuation
            }?.resume(returning: ())
        }
    }

    static func runSFTPQueueAndPreviewChecks(
        check: (String, () throws -> Void) -> Void,
        checkAsync: (String, @MainActor () async throws -> Void) async -> Void
    ) async {
        await checkAsync("18. SFTP 2-Way Transfer Queue Isolation & Inline Syntax Preview Highlighter") {
            let queue = MobileSFTPTransferQueue(maxConcurrent: 2)
            let tracker = ConcurrencyTracker()
            let (g1, g2, g3) = (AsyncGate(), AsyncGate(), AsyncGate())

            let j1 = queue.enqueue(direction: .upload, fileName: "a.bin", remotePath: "/tmp/a.bin", totalBytes: 512) { report in
                tracker.enter("j1"); defer { tracker.leave() }; report(64, 512); try await g1.wait()
            }
            let j2 = queue.enqueue(direction: .download, fileName: "b.bin", remotePath: "/tmp/b.bin", totalBytes: 256) { report in
                tracker.enter("j2"); defer { tracker.leave() }; report(128, 256); try await g2.wait(); report(256, 256)
            }
            let j3 = queue.enqueue(direction: .upload, fileName: "c.bin", remotePath: "/tmp/c.bin", totalBytes: 128) { report in
                tracker.enter("j3"); defer { tracker.leave() }; try await g3.wait(); report(128, 128)
            }

            guard queue.runningCount == 2, queue.queuedCount == 1,
                  queue.item(for: j1)?.state == .running,
                  queue.item(for: j2)?.state == .running,
                  queue.item(for: j3)?.state == .queued else {
                throw TestFailure("Expected 2 running + 1 queued immediately after enqueueing 3 jobs")
            }
            try await waitUntil("j1/j2 start") { tracker.hasStarted("j1") && tracker.hasStarted("j2") }
            guard tracker.peak == 2, !tracker.hasStarted("j3") else {
                throw TestFailure("Expected peak concurrency 2 and j3 still queued (peak=\(tracker.peak))")
            }

            // Cancelling #1 must NOT kill #2 and must promote #3 once #1 unwinds.
            queue.cancel(id: j1)
            guard queue.item(for: j1)?.state == .cancelled, queue.item(for: j2)?.state == .running else {
                throw TestFailure("Cancelling j1 did not preserve sibling j2")
            }
            try await waitUntil("j3 promotes after j1 cancel") { tracker.hasStarted("j3") }
            guard tracker.peak == 2 else {
                throw TestFailure("Concurrency ceiling violated after cancel/promote: peak=\(tracker.peak)")
            }

            g2.open(); g3.open()
            try await waitUntil("j2/j3 finish") { queue.isIdle }
            guard queue.item(for: j1)?.state == .cancelled,
                  queue.item(for: j2)?.state == .completed,
                  queue.item(for: j2)?.fraction == 1.0,
                  queue.item(for: j3)?.state == .completed else {
                throw TestFailure("Expected j1 cancelled and j2/j3 completed, got \(queue.items.map(\.state))")
            }

            // Retry failed job & verify clearCompleted preserves non-completed entries.
            let attempts = OSAllocatedUnfairLock(initialState: 0)
            let j4 = queue.enqueue(direction: .upload, fileName: "retry.txt", remotePath: "/tmp/retry.txt", totalBytes: 16) { _ in
                if attempts.withLock({ n -> Int in n += 1; return n }) == 1 { throw TestFailure("transient") }
            }
            try await waitUntil("j4 fails first attempt") { queue.isIdle }
            guard queue.item(for: j4)?.failureMessage != nil, queue.retry(id: j4) else {
                throw TestFailure("Expected j4 failure and retry acceptance")
            }
            try await waitUntil("j4 succeeds retry") { queue.isIdle }
            guard queue.item(for: j4)?.state == .completed else {
                throw TestFailure("Expected j4 to complete on retry")
            }
            queue.clearCompleted()
            guard queue.completedCount == 0, queue.items.map(\.id) == [j1] else {
                throw TestFailure("Expected clearCompleted to leave only cancelled j1")
            }

            try verifySyntaxHighlighter()
        }
    }

    private static func verifySyntaxHighlighter() throws {
        guard let pretty = MobileSFTPSyntaxHighlighter.prettyPrintJSON(#"{"b":1,"a":[true,"x",null]}"#),
              pretty.contains("\n"),
              let aIdx = pretty.range(of: "\"a\"")?.lowerBound,
              let bIdx = pretty.range(of: "\"b\"")?.lowerBound,
              aIdx < bIdx,
              MobileSFTPSyntaxHighlighter.prettyPrintJSON("{invalid") == nil,
              MobileSFTPSyntaxHighlighter.prettyPrintJSON("\"fragment\"") == nil else {
            throw TestFailure("JSON pretty-print validation failed")
        }
        let jsonDoc = MobileSFTPSyntaxHighlighter.highlight(pretty, language: .json, isDark: true)
        guard jsonDoc.lines.contains(where: { $0.runs.count >= 2 }) else {
            throw TestFailure("JSON highlighter produced no multi-run syntax styling")
        }

        let mdSample = "# Heading\nUse **bold**, `code`, and [AirTTY](https://example.com)\n```swift\nlet v = 1\n```"
        let mdDoc = MobileSFTPSyntaxHighlighter.highlight(mdSample, language: .markdown, isDark: false)
        guard mdDoc.lines.count == 5,
              String(mdDoc.lines[1].characters) == "Use **bold**, `code`, and [AirTTY](https://example.com)",
              mdDoc.lines[1].runs.count >= 4 else {
            throw TestFailure("Markdown highlight text preservation or styling failed")
        }

        let swiftDoc = MobileSFTPSyntaxHighlighter.highlight("@Observable final class S { let n = 42 // ok\n}", language: .swift)
        let goDoc = MobileSFTPSyntaxHighlighter.highlight("package main\nfunc main() { _ = \"hi\" }", language: .go)
        guard swiftDoc.lines[0].runs.count >= 5, goDoc.lines[1].runs.count >= 4 else {
            throw TestFailure("Swift/Go syntax highlight produced insufficient styled runs")
        }

        guard !MobileSFTPSyntaxHighlighter.isLikelyBinary(Data()),
              MobileSFTPSyntaxHighlighter.isLikelyBinary(Data([0x41, 0x00, 0x42])),
              MobileSFTPSyntaxHighlighter.isLikelyBinary(Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])),
              MobileSFTPSyntaxHighlighter.isLikelyBinary(Data([0x7F, 0x45, 0x4C, 0x46, 0x02])),
              MobileSFTPSyntaxHighlighter.isLikelyBinary(Data([0xFF, 0xFE, 0xC0, 0xAF, 0x80])) else {
            throw TestFailure("Binary detection failed on NUL/PNG/ELF/invalid UTF-8 samples")
        }

        let cutCJK = Data("你好".utf8).prefix(5)
        guard case .text("你", true, 5, 6) = MobileSFTPSyntaxHighlighter.decodePreview(cutCJK, totalSize: 6, truncated: true) else {
            throw TestFailure("Truncated multibyte UTF-8 preview decoding failed")
        }

        let hugeLine = "let blob = \"" + String(repeating: "x", count: 5000) + "\""
        let start = ContinuousClock.now
        let guarded = MobileSFTPSyntaxHighlighter.highlight("\(hugeLine)\nlet ok = 1", language: .swift)
        guard guarded.skippedLongLineCount == 1, guarded.lines[0].runs.count == 1,
              guarded.lines[1].runs.count >= 3, ContinuousClock.now - start < .milliseconds(250) else {
            throw TestFailure("Long-line (>2048 chars) syntax guard failed")
        }

        let redacted = MobileSFTPSyntaxHighlighter.redactSecrets(in: "Authorization: Bearer super_secret_token_99\nkey=sk-proj-abcdefghijkl1234")
        guard !redacted.contains("super_secret_token_99"), !redacted.contains("sk-proj-abcdefghijkl1234") else {
            throw TestFailure("Secret redaction failed before copy")
        }
    }

    private static func waitUntil(_ label: String, timeoutMs: Int = 1500, condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .milliseconds(timeoutMs)
        while !condition() {
            if ContinuousClock.now >= deadline { throw TestFailure("Timed out waiting for \(label)") }
            try await Task.sleep(for: .milliseconds(5))
        }
    }
}
#endif
