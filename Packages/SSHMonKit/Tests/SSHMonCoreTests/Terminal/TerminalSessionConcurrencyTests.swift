import Foundation
import os
import SwiftTerm
import XCTest
@testable import SSHMonCore

/// ThreadSanitizer concurrency stress suite exercising parser queue, render thread copyFrame,
/// main-actor scroll/select/resize/input, async search/screenText/selectedText, and clean detach/close.
@MainActor
final class TerminalSessionConcurrencyTests: XCTestCase {
    private final class RenderPump: @unchecked Sendable {
        private let renderQueue = DispatchQueue(label: "com.airtty.test.tsan.render", qos: .userInteractive)
        private let invalidation = TerminalRenderInvalidation()
        private let binding: TerminalRenderBinding
        private let renderSource: TerminalRenderSource
        private let state = OSAllocatedUnfairLock(initialState: (stopped: false, copiedFrames: 0))
        private var frame = TerminalRenderFrame()

        init(renderSource: TerminalRenderSource) {
            self.renderSource = renderSource
            self.binding = renderSource.bind(to: invalidation)
            invalidation.setWakeHandler { [weak self] in
                self?.scheduleCopy()
            }
            scheduleCopy()
        }

        private func scheduleCopy() {
            renderQueue.async { [weak self] in
                guard let self else { return }
                guard !self.state.withLock({ $0.stopped }) else { return }
                _ = self.invalidation.takePending()
                if self.renderSource.copyFrame(into: &self.frame) {
                    self.state.withLock { $0.copiedFrames += 1 }
                }
            }
        }

        func stop() async -> Int {
            state.withLock { $0.stopped = true }
            invalidation.close()
            binding.unbind()
            return await withCheckedContinuation { cont in
                renderQueue.async { [self] in
                    cont.resume(returning: self.state.withLock { $0.copiedFrames })
                }
            }
        }
    }

    private static func makeStressCorpus(lines: Int) -> Data {
        var out = Data()
        out.reserveCapacity(lines * 96)
        for idx in 0..<lines {
            let line = "\u{1b}[36m[TSAN-\(idx)]\u{1b}[0m alpha beta_token_\(idx % 32) needle-\(idx % 10) 你好 payload\r\n"
            out.append(Data(line.utf8))
        }
        return out
    }

    func testConcurrentOutputScrollSelectRenderCopySearchResizeAndCleanDetach() async {
        let corpus = Self.makeStressCorpus(lines: 8_000)
        let transport = ReleaseBenchmarkTransport(
            corpus: corpus,
            chunkSize: 4_096,
            attachedInfo: makeTestAttachedInfo(sessionID: "tsan-detach")
        )
        let session = TerminalSessionCore(
            transport: transport,
            appearance: makeIsolatedAppearance(scrollbackLines: 4_000),
            checkpoints: makeIsolatedCheckpointStore().store,
            checkpointing: nil,
            hostingResolver: TestHostingResolver(.localDaemon),
            opening: .new,
            initialSize: TerminalSize(cols: 80, rows: 24)
        )

        let pump = RenderPump(renderSource: session.renderSource)
        session.start()

        // Interleave main-actor viewport/input/resize mutations and concurrent off-lock async queries
        // while high-rate output is streaming on parserQueue and RenderPump copies frames concurrently.
        for round in 0..<12 {
            session.scroll(.lines(-4))
            session.select(.range(TerminalSelectionRange(startRow: 0, startCol: 0, endRow: 0, endCol: 12)))
            session.select(.word(row: 0, col: 10))
            session.select(.line(row: 1))
            session.send(.text("echo \(round)\r"))
            session.paste("chunk-\(round)\n")
            let cols = (round % 2 == 0) ? 96 : 80
            let rows = (round % 2 == 0) ? 28 : 24
            session.resize(TerminalSize(cols: cols, rows: rows))

            async let searchSummary = session.search(
                TerminalSearchQuery(text: "needle-\(round % 10)", caseSensitive: true)
            )
            async let selected = session.selectedText()
            async let text = session.screenText(range: TerminalTextRange(startRow: 0, startCol: 0, endRow: 5, endCol: 60))

            let (summary, _, _) = await (searchSummary, selected, text)
            XCTAssertGreaterThanOrEqual(summary.matchCount, 0)
            session.scroll(.toBottom)
            session.select(.clear)
        }

        await session.detach()
        let copiedFrames = await pump.stop()

        if case .ended = session.state.link {
            // Expected clean terminal state after detach
        } else {
            XCTFail("Expected .ended after detach, got \(session.state.link)")
        }
        XCTAssertGreaterThan(copiedFrames, 0)
        XCTAssertGreaterThan(session.metrics.totalParsedBytes, 0)
    }

    func testConcurrentOutputStormSearchAndHostClose() async throws {
        let corpus = Self.makeStressCorpus(lines: 6_000)
        let transport = ReleaseBenchmarkTransport(
            corpus: corpus,
            chunkSize: 4_096,
            attachedInfo: makeTestAttachedInfo(sessionID: "tsan-close"),
            holdOpenUntilClosed: true
        )
        let session = TerminalSessionCore(
            transport: transport,
            appearance: makeIsolatedAppearance(scrollbackLines: 2_000),
            checkpoints: makeIsolatedCheckpointStore().store,
            checkpointing: nil,
            hostingResolver: TestHostingResolver(.localDaemon),
            opening: .new,
            initialSize: TerminalSize(cols: 100, rows: 30)
        )

        let pump = RenderPump(renderSource: session.renderSource)
        session.start()

        for step in 0..<8 {
            session.scroll(.pages(-1))
            session.select(.all)
            async let hit = session.search(TerminalSearchQuery(text: "TSAN-[0-9]+", caseSensitive: true, isRegex: true))
            async let snippet = session.screenText(range: TerminalTextRange(startRow: 0, startCol: 0, endRow: 3, endCol: 40))
            _ = await (hit, snippet)
            session.resize(TerminalSize(cols: 80 + (step % 3) * 10, rows: 24 + (step % 2) * 4))
            session.scroll(.toBottom)
        }

        let attached = await waitUntil(session) { $0.currentAttachmentIdentity != nil }
        XCTAssertTrue(attached)
        let target = try XCTUnwrap(session.currentAttachmentIdentity)
        let outcome = await session.close(expecting: target)
        XCTAssertEqual(outcome, .confirmedHostExit(exitCode: 0))
        let copiedFrames = await pump.stop()

        XCTAssertEqual(session.state.link, .ended(exitCode: 0, error: nil))
        XCTAssertEqual(session.lastCloseOutcome, .confirmedHostExit(exitCode: 0))
        XCTAssertGreaterThan(copiedFrames, 0)
    }
}
