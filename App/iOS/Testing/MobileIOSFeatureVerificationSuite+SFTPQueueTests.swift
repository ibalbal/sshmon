#if DEBUG
import Darwin
import Foundation
import os
import SwiftUI

extension MobileIOSFeatureVerificationSuite {
    private final class ConcurrencyTracker: Sendable {
        private struct Counts: Sendable { var active = 0; var peak = 0; var started: Set<String> = [] }
        private let lock = OSAllocatedUnfairLock(initialState: Counts())
        func enter(_ name: String) {
            lock.withLock { s in
                s.active += 1; if s.active > s.peak { s.peak = s.active }; s.started.insert(name)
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
        func wait(ignoreCancellation: Bool = false) async throws {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { cont in
                    let immediate: Result<Void, any Error>? = lock.withLock { s in
                        if !ignoreCancellation && (s.cancelled || Task.isCancelled) { return .failure(CancellationError()) }
                        if s.opened { return .success(()) }
                        s.continuation = cont; return nil
                    }
                    if let immediate { cont.resume(with: immediate) }
                }
            } onCancel: {
                guard !ignoreCancellation else { return }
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
            try await verifyTransferQueueCoreAndRetryOverlap()
            try verifyDownloadStagingSanitization()
            try await verifyHandshakeCancelAndReadPrefixBounds()
            try verifySyntaxHighlighterAndRedaction()
        }
    }

    private static func verifyTransferQueueCoreAndRetryOverlap() async throws {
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
        guard queue.runningCount == 2, queue.queuedCount == 1, queue.item(for: j3)?.state == .queued else {
            throw TestFailure("Expected 2 running + 1 queued immediately after enqueueing 3 jobs")
        }
        try await waitUntil("j1/j2 start") { tracker.hasStarted("j1") && tracker.hasStarted("j2") }
        guard tracker.peak == 2, !tracker.hasStarted("j3") else { throw TestFailure("Expected peak 2") }

        queue.cancel(id: j1)
        guard queue.item(for: j1)?.state == .cancelled, queue.item(for: j2)?.state == .running else {
            throw TestFailure("Cancelling j1 did not preserve sibling j2")
        }
        try await waitUntil("j3 promotes") { tracker.hasStarted("j3") }
        g2.open(); g3.open()
        try await waitUntil("j2/j3 finish") { queue.isIdle }
        guard queue.item(for: j2)?.state == .completed, queue.item(for: j2)?.fraction == 1.0,
              queue.item(for: j3)?.state == .completed, tracker.peak == 2, queue.retainedJobCount == 1 else {
            throw TestFailure("Expected j2/j3 completed with jobs dropped (retained=\(queue.retainedJobCount))")
        }

        // Same-item cancel + immediate retry must NOT overlap while attempt 1 is still unwinding,
        // while a distinct sibling job can still fill the spare slot.
        let unwindGate = AsyncGate()
        let attemptCount = OSAllocatedUnfairLock(initialState: 0)
        let activeSameID = OSAllocatedUnfairLock(initialState: (cur: 0, peak: 0))
        let rID = queue.enqueue(direction: .download, fileName: "same.bin", remotePath: "/tmp/same.bin", totalBytes: 32) { _ in
            let n = attemptCount.withLock { c -> Int in c += 1; return c }
            activeSameID.withLock { s in s.cur += 1; s.peak = max(s.peak, s.cur) }
            defer { activeSameID.withLock { $0.cur -= 1 } }
            if n == 1 { try await unwindGate.wait(ignoreCancellation: true); throw CancellationError() }
        }
        try await waitUntil("rID attempt 1 starts") { attemptCount.withLock { $0 == 1 } }
        queue.cancel(id: rID)
        guard queue.retry(id: rID), queue.item(for: rID)?.state == .queued else {
            throw TestFailure("Expected immediate retry of unwinding rID to stay queued")
        }
        let siblingRan = OSAllocatedUnfairLock(initialState: false)
        _ = queue.enqueue(direction: .upload, fileName: "sib.bin", remotePath: "/tmp/sib.bin", totalBytes: 8) { _ in
            siblingRan.withLock { $0 = true }
        }
        try await waitUntil("sibling runs while rID unwinds") { siblingRan.withLock { $0 } }
        guard attemptCount.withLock({ $0 == 1 }) else {
            throw TestFailure("Same-item retry overlapped before attempt 1 finished unwinding")
        }
        unwindGate.open()
        try await waitUntil("rID retry finishes") { queue.isIdle }
        guard queue.item(for: rID)?.state == .completed, activeSameID.withLock({ $0.peak == 1 }) else {
            throw TestFailure("Expected rID retry completion with peak overlap 1")
        }
        queue.clearCompleted()
        guard queue.completedCount == 0, queue.items.map(\.id) == [j1] else {
            throw TestFailure("Expected clearCompleted to leave only cancelled j1")
        }
        queue.cancelAll(clearJobs: true)
        guard queue.retainedJobCount == 0 else {
            throw TestFailure("Expected cancelAll(clearJobs: true) to release all closures")
        }
    }

    private static func verifyDownloadStagingSanitization() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("sftp-stage-root", isDirectory: true)
        for bad in ["../../../../Documents/evil", "a/b", "..", ".", "", "foo:bar\\baz\0\n"] {
            let url = MobileSFTPBrowserSheet.makeSafeDownloadURL(
                baseDir: root, remotePath: "/r/\(bad)", fileName: bad, transferID: UUID()
            )
            guard MobileSFTPBrowserSheet.isStrictlyInside(url, root: root),
                  url.deletingLastPathComponent().deletingLastPathComponent().standardizedFileURL == root.standardizedFileURL,
                  url.lastPathComponent != ".", url.lastPathComponent != "..",
                  !url.lastPathComponent.contains("/"), !url.lastPathComponent.contains("\\"),
                  !url.lastPathComponent.contains(":"), !url.lastPathComponent.contains("\0"),
                  url.lastPathComponent.utf8.count <= 200 else {
                throw TestFailure("Unsafe staging URL for \(bad): \(url.path)")
            }
        }
        let longASCII = MobileSFTPBrowserSheet.sanitizeDownloadFileName(String(repeating: "a", count: 300) + ".json")
        let longCJK = MobileSFTPBrowserSheet.sanitizeDownloadFileName(String(repeating: "你", count: 100) + ".md")
        guard longASCII.utf8.count <= 200, longASCII.hasSuffix(".json"),
              longCJK.utf8.count <= 200, longCJK.hasSuffix(".md"),
              !MobileSFTPBrowserSheet.isStrictlyInside(root, root: root),
              !MobileSFTPBrowserSheet.isStrictlyInside(root.deletingLastPathComponent(), root: root) else {
            throw TestFailure("Filename UTF-8 byte clamp or root containment check failed")
        }
    }

    private static func verifyHandshakeCancelAndReadPrefixBounds() async throws {
        // 1. Handshake cancellation unblocks immediately when client is attached before performHandshake().
        var hFDs: [Int32] = [-1, -1]
        guard Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &hFDs) == 0 else { throw TestFailure("socketpair failed") }
        let (hSrv, hCli) = (hFDs[0], hFDs[1])
        defer { _ = Darwin.close(hSrv) }
        let box = MobileSFTPCancellableClientBox()
        let hsTask = Task {
            try await withTaskCancellationHandler {
                let worker = try MobileSFTPFDClient(socketFD: hCli)
                guard box.attach(worker) else { throw CancellationError() }
                defer { box.clear(); worker.close() }
                try await worker.performHandshake()
            } onCancel: { box.cancelAndClose() }
        }
        try? await Task.sleep(for: .milliseconds(25))
        let hsStart = ContinuousClock.now
        hsTask.cancel()
        if case .success = await hsTask.result { throw TestFailure("Expected stalled handshake to cancel") }
        guard ContinuousClock.now - hsStart < .milliseconds(250) else {
            throw TestFailure("Cancelled handshake took too long to unblock")
        }

        // 2. readPrefix clamps oversized server chunks, handles Int.max safely, and fixes shrunk-file EOF.
        var pFDs: [Int32] = [-1, -1]
        guard Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &pFDs) == 0 else { throw TestFailure("socketpair failed") }
        let (pSrv, pCli) = (pFDs[0], pFDs[1])
        let mockSrv = Task.detached {
            defer { _ = Darwin.close(pSrv) }
            var shrunkRead = false
            while let (kind, reqID, pkt) = Self.readMockSFTPPacket(fd: pSrv) {
                switch kind {
                case 1: Self.sendMockSFTPPacket(fd: pSrv, type: 2, body: Self.u32(3))
                case 3:
                    let path = String(decoding: pkt.dropFirst(9), as: UTF8.self)
                    shrunkRead = path.contains("shrunk")
                    Self.sendMockSFTPPacket(fd: pSrv, type: 102, body: Self.u32(reqID) + Self.str("fh1"))
                case 5:
                    let off = Self.parseReadOffset(pkt)
                    if shrunkRead {
                        if off == 0 {
                            let d = Data("tiny".utf8)
                            Self.sendMockSFTPPacket(fd: pSrv, type: 103, body: Self.u32(reqID) + Self.u32(UInt32(d.count)) + d)
                        } else {
                            Self.sendMockSFTPPacket(fd: pSrv, type: 101, body: Self.u32(reqID) + Self.u32(1) + Self.str("EOF") + Self.str(""))
                        }
                    } else {
                        let huge = Data(repeating: 0x41, count: 4096) // Oversized reply for maxBytes = 64
                        Self.sendMockSFTPPacket(fd: pSrv, type: 103, body: Self.u32(reqID) + Self.u32(UInt32(huge.count)) + huge)
                    }
                default:
                    Self.sendMockSFTPPacket(fd: pSrv, type: 101, body: Self.u32(reqID) + Self.u32(0) + Self.str("") + Self.str(""))
                }
            }
        }
        let client = try await MobileSFTPFDClient.connect(socketFD: pCli)
        let capped = try await client.readPrefix(remotePath: "/oversized.txt", maxBytes: 64, expectedSize: 64)
        let shrunk = try await client.readPrefix(remotePath: "/shrunk.txt", maxBytes: Int.max, expectedSize: 99_999)
        client.close(); _ = await mockSrv.value
        guard capped.data.count == 64, capped.truncated,
              shrunk.data == Data("tiny".utf8), !shrunk.truncated, shrunk.totalSize == 4 else {
            throw TestFailure("readPrefix bounds/EOF failed: capped=\(capped.data.count)/\(capped.truncated) shrunk=\(shrunk)")
        }
    }

    private static func verifySyntaxHighlighterAndRedaction() throws {
        guard let pretty = MobileSFTPSyntaxHighlighter.prettyPrintJSON(#"{"b":1,"a":[true,"x",null]}"#),
              pretty.contains("\n"), pretty.range(of: "\"a\"")!.lowerBound < pretty.range(of: "\"b\"")!.lowerBound,
              MobileSFTPSyntaxHighlighter.prettyPrintJSON("{invalid") == nil,
              MobileSFTPSyntaxHighlighter.prettyPrintJSON("\"fragment\"") == nil else {
            throw TestFailure("JSON pretty-print validation failed")
        }
        let deepJSON = String(repeating: "[", count: 80) + "1" + String(repeating: "]", count: 80)
        guard MobileSFTPSyntaxHighlighter.prettyPrintJSON(deepJSON) == nil else {
            throw TestFailure("Deeply nested JSON (>64) was not rejected by pretty-print budget")
        }
        let wideNested = String(repeating: "[", count: 40)
            + Array(repeating: "1", count: 20_000).joined(separator: ",")
            + String(repeating: "]", count: 40)
        guard MobileSFTPSyntaxHighlighter.prettyPrintJSON(wideNested) == nil else {
            throw TestFailure("Memory-amplifying nested JSON was not rejected before formatting")
        }

        let mdSample = "# Heading\nUse **bold**, `code`, and [AirTTY](https://example.com)\n```swift\nlet v = 1\n```"
        let mdDoc = MobileSFTPSyntaxHighlighter.highlight(mdSample, language: .markdown, isDark: false)
        let swiftDoc = MobileSFTPSyntaxHighlighter.highlight("@Observable final class S { let n = 42 // ok\n}", language: .swift)
        let goDoc = MobileSFTPSyntaxHighlighter.highlight("package main\nfunc main() { _ = \"hi\" }", language: .go)
        guard mdDoc.lines.count == 5, mdDoc.lines[1].runs.count >= 4,
              swiftDoc.lines[0].runs.count >= 5, goDoc.lines[1].runs.count >= 4 else {
            throw TestFailure("Markdown/Swift/Go syntax highlight check failed")
        }

        // Worst-case 256 KiB Markdown scans (plain + unmatched `[` + `[[[...[]`) stay strictly linear O(N).
        let bracketBomb = Array(repeating: String(repeating: "[", count: 2046) + "]x", count: 128).joined(separator: "\n")
        let mdStart = ContinuousClock.now
        let bombDoc = MobileSFTPSyntaxHighlighter.highlight(bracketBomb, language: .markdown)
        guard bombDoc.lines.count == 128, bombDoc.lines[0].runs.count == 1,
              ContinuousClock.now - mdStart < .milliseconds(500) else {
            throw TestFailure("Markdown linear O(N) / plain-run coalescing guard failed")
        }

        guard !MobileSFTPSyntaxHighlighter.isLikelyBinary(Data()),
              MobileSFTPSyntaxHighlighter.isLikelyBinary(Data([0x41, 0x00, 0x42])),
              MobileSFTPSyntaxHighlighter.isLikelyBinary(Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])),
              MobileSFTPSyntaxHighlighter.isLikelyBinary(Data([0xFF, 0xFE, 0xC0, 0xAF, 0x80])),
              case .text("你", true, 5, 6) = MobileSFTPSyntaxHighlighter.decodePreview(Data("你好".utf8).prefix(5), totalSize: 6, truncated: true) else {
            throw TestFailure("Binary or truncated UTF-8 CJK detection failed")
        }

        let hugeLine = "let blob = \"" + String(repeating: "x", count: 5000) + "\""
        let guarded = MobileSFTPSyntaxHighlighter.highlight("\(hugeLine)\nlet ok = 1", language: .swift)
        guard guarded.skippedLongLineCount == 1, guarded.lines[0].runs.count == 1, guarded.lines[1].runs.count >= 3 else {
            throw TestFailure("Long-line (>2048 chars) syntax guard failed")
        }

        let secretInput = """
        Authorization: Bearer super_secret_token_99
        Bearer
        keep_next_line_word
        'api_key': 'single_quoted_secret_123'
        "password": "my spaced secret pass"
        token=sk-proj-abcdefghijkl1234
        -----BEGIN PRIVATE KEY-----
        PKCS8BODYDATA
        -----END PRIVATE KEY-----
        -----BEGIN RSA PRIVATE KEY-----
        TRUNCATED_TAIL_WITHOUT_END
        """
        let redacted = MobileSFTPSyntaxHighlighter.redactSecrets(in: secretInput)
        guard !redacted.contains("super_secret_token_99"), redacted.contains("keep_next_line_word"),
              !redacted.contains("single_quoted_secret_123"), !redacted.contains("my spaced secret pass"),
              !redacted.contains("sk-proj-abcdefghijkl1234"), !redacted.contains("PKCS8BODYDATA"),
              !redacted.contains("TRUNCATED_TAIL_WITHOUT_END") else {
            throw TestFailure("Secret redaction missed one or more secret patterns: \(redacted)")
        }
        let pemBomb = String(repeating: "-----BEGIN RSA PRIVATE KEY-----\n", count: 4000)
        let pemStart = ContinuousClock.now
        let pemOut = MobileSFTPSyntaxHighlighter.redactSecrets(in: pemBomb)
        guard pemOut == "[REDACTED_PRIVATE_KEY]", ContinuousClock.now - pemStart < .milliseconds(250) else {
            throw TestFailure("Repeated unclosed PEM redaction was slow or incomplete")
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
