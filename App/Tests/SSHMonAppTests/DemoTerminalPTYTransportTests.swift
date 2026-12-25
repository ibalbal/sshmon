import Foundation
import SSHMonTestSupport
import SwiftTerm
import XCTest
@testable import SSHMonApp
@testable import SSHMonCore

@MainActor
final class DemoTerminalPTYTransportTests: XCTestCase {
    func testDemoTransportEmitsCanonicalEventSequenceAndEchoesWithContiguousOffsets() async throws {
        let transport = DemoTerminalPTYTransport(
            scenario: .remotePreview(hostDisplayName: "prod-web-01", initialDirectory: "~/app")
        )
        let permit = try XCTUnwrap(AirTTYTerminalStartPermit.standalone(.new))
        let firstStart = await transport.start(.new, permit: permit)
        XCTAssertEqual(firstStart, .started)

        let repeatPermit = try XCTUnwrap(AirTTYTerminalStartPermit.standalone(.new))
        let secondStart = await transport.start(.new, permit: repeatPermit)
        XCTAssertEqual(secondStart, .alreadyStarted)

        var iterator = transport.events.makeAsyncIterator()

        let ev0 = await iterator.next()
        guard case .attached(let attached)? = ev0 else {
            return XCTFail("Expected .attached first, got \(String(describing: ev0))")
        }
        XCTAssertNil(attached.ptySessionID)
        XCTAssertNil(attached.accessScope)
        XCTAssertFalse(attached.resumed)
        XCTAssertFalse(attached.replacedSession)
        XCTAssertEqual(attached.replayFrom, 0)
        XCTAssertEqual(attached.replayUntil, 0)
        XCTAssertEqual(attached.shellGeneration, 1)
        XCTAssertEqual(attached.route.kind, .local)
        XCTAssertNoThrow(try attached.route.validate())

        let ev1 = await iterator.next()
        guard case .controlChanged(let control)? = ev1 else {
            return XCTFail("Expected .controlChanged second, got \(String(describing: ev1))")
        }
        XCTAssertEqual(control.role, .controller)
        XCTAssertEqual(control.writeMode, "exclusive")
        XCTAssertNil(control.controlLease)

        let ev2 = await iterator.next()
        XCTAssertEqual(ev2, .replayEnded(at: 0))

        let ev2Size = await iterator.next()
        XCTAssertEqual(ev2Size, .outputSize(cols: 80, rows: 24, atOffset: 0))

        let ev3 = await iterator.next()
        guard case .output(let initialOutput)? = ev3 else {
            return XCTFail("Expected initial .output(.live), got \(String(describing: ev3))")
        }
        XCTAssertEqual(initialOutput.kind, .live)
        XCTAssertEqual(initialOutput.shellGeneration, 1)
        XCTAssertEqual(initialOutput.offsets.lowerBound, 0)
        XCTAssertEqual(initialOutput.offsets.count, initialOutput.bytes.count)
        let bannerText = String(decoding: initialOutput.bytes, as: UTF8.self)
        XCTAssertTrue(bannerText.contains("prod-web-01"))
        XCTAssertTrue(bannerText.contains("\u{1b}]133;A\u{07}"))

        // Valid write echoes contiguous offsets; stale generation and mismatched session are discarded.
        let validToken = TerminalWriteToken(
            handleID: attached.writeHandleID,
            generation: 1,
            isCurrent: { true }
        )
        await transport.write(Data("uname -a\r".utf8), token: validToken)
        let ev4 = await iterator.next()
        guard case .output(let echoOutput)? = ev4 else {
            return XCTFail("Expected echoed .output(.live), got \(String(describing: ev4))")
        }
        XCTAssertEqual(echoOutput.kind, .live)
        XCTAssertEqual(echoOutput.shellGeneration, 1)
        XCTAssertEqual(echoOutput.offsets.lowerBound, initialOutput.offsets.upperBound)
        XCTAssertEqual(echoOutput.offsets.count, echoOutput.bytes.count)
        let echoText = String(decoding: echoOutput.bytes, as: UTF8.self)
        XCTAssertTrue(echoText.contains("uname -a"))
        XCTAssertTrue(echoText.contains("\r\n"))

        let staleToken = TerminalWriteToken(
            handleID: attached.writeHandleID,
            generation: 99,
            isCurrent: { true }
        )
        let acceptedStale = try await transport.writeImmediately(
            Data("stale".utf8),
            forSessionID: attached.sessionID,
            token: staleToken
        )
        XCTAssertFalse(acceptedStale)
        let ev5 = await iterator.next()
        XCTAssertEqual(ev5, .input(.discarded(bytes: 5)))

        let wrongSession = try await transport.writeImmediately(
            Data("wrong".utf8),
            forSessionID: "other-session",
            token: validToken
        )
        XCTAssertFalse(wrongSession)
        let ev6 = await iterator.next()
        XCTAssertEqual(ev6, .input(.discarded(bytes: 5)))

        await transport.detach()
        let ev7 = await iterator.next()
        XCTAssertEqual(ev7, .ended(exitCode: nil, error: nil))
        let eof = await iterator.next()
        XCTAssertNil(eof)
    }

    func testDemoTransportRestoreIntentEndsWithSessionNotFound() async throws {
        let transport = DemoTerminalPTYTransport(
            scenario: .localPreview(directory: "~/work", launchCommand: "zsh -l")
        )
        let intent = AirTTYTerminalOpenIntent.restore(
            AirTTYPTYResume(ptySessionID: "pty-missing", resumeOffset: 0, attachIntent: .observe, controlLease: nil)
        )
        let permit = try XCTUnwrap(AirTTYTerminalStartPermit.standalone(intent))
        let result = await transport.start(intent, permit: permit)
        XCTAssertEqual(result, .started)

        var iterator = transport.events.makeAsyncIterator()
        let ev0 = await iterator.next()
        guard case .ended(let exitCode, let error)? = ev0 else {
            return XCTFail("Expected .ended(.sessionNotFound), got \(String(describing: ev0))")
        }
        XCTAssertNil(exitCode)
        XCTAssertEqual(error?.code, .sessionNotFound)
        let eof = await iterator.next()
        XCTAssertNil(eof)
    }

    func testDemoTransportLargeEchoChunksWithin64KiBBudgetWithContiguousOffsets() async throws {
        let transport = DemoTerminalPTYTransport(
            scenario: .custom(sessionID: "demo-chunk", initialOutput: "", promptPrefix: "$ ")
        )
        let permit = try XCTUnwrap(AirTTYTerminalStartPermit.standalone(.new))
        let startResult = await transport.start(.new, permit: permit)
        XCTAssertEqual(startResult, .started)

        var iterator = transport.events.makeAsyncIterator()
        guard case .attached(let attached)? = await iterator.next(),
              case .controlChanged? = await iterator.next(),
              case .replayEnded(at: 0)? = await iterator.next(),
              case .outputSize(cols: 80, rows: 24, atOffset: 0)? = await iterator.next() else {
            return XCTFail("Expected attached -> controlChanged -> replayEnded(0) -> outputSize(80,24,0)")
        }

        let payload = Data(repeating: UInt8(ascii: "A"), count: 140_000)
        let token = TerminalWriteToken(handleID: attached.writeHandleID, generation: 1, isCurrent: { true })
        await transport.write(payload, token: token)

        var collected = 0
        var chunkCount = 0
        var expectedLower: UInt64 = 0
        while collected < payload.count {
            guard case .output(let seg)? = await iterator.next() else {
                return XCTFail("Unexpected stream end after \(collected) bytes")
            }
            XCTAssertEqual(seg.kind, .live)
            XCTAssertLessThanOrEqual(seg.bytes.count, DemoTerminalPTYTransport.maxSegmentBytes)
            XCTAssertEqual(seg.offsets.lowerBound, expectedLower)
            XCTAssertEqual(seg.offsets.count, seg.bytes.count)
            expectedLower = seg.offsets.upperBound
            collected += seg.bytes.count
            chunkCount += 1
        }
        XCTAssertGreaterThanOrEqual(chunkCount, 3)

        await transport.close()
        let endEvent = await iterator.next()
        XCTAssertEqual(endEvent, .ended(exitCode: 0, error: nil))
    }

    func testDemoTransportRunsEndToEndThroughTerminalSessionCoreWithoutCheckpoints() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("airtty-demo-cp-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        addTeardownBlock {
            do {
                if FileManager.default.fileExists(atPath: tempDir.path) {
                    try FileManager.default.removeItem(at: tempDir)
                }
            } catch {
                XCTFail("Failed to remove temporary checkpoint directory: \(error)")
            }
        }

        let store = TerminalCheckpointStore(directory: tempDir)
        let appearance = makeTestAppearanceStore()
        let transport = DemoTerminalPTYTransport(
            scenario: .remotePreview(hostDisplayName: "demo-box", initialDirectory: "~/demo")
        )
        let resolver = DemoTerminalHostingResolver()

        let core = TerminalSessionCore(
            transport: transport,
            appearance: appearance,
            checkpoints: store,
            checkpointing: nil,
            hostingResolver: resolver,
            opening: .new,
            initialSize: TerminalSize(cols: 80, rows: 24)
        )
        core.start()

        try await waitForAirTTYTerminalState("Demo core attaches as writable controller") {
            if case .attached = core.state.link {
                return core.state.canWrite && core.state.controlRole == .controller
            }
            return false
        }
        await core.waitUntilParserIdle()

        XCTAssertEqual(core.state.checkpoint.eligibility, .disabled)
        let initialScreen = await core.screenText(
            range: TerminalSelectionRange(startRow: 0, startCol: 0, endRow: 23, endCol: 80)
        )
        XCTAssertTrue(initialScreen.contains("demo-box"))

        let semantic = await core.semanticSnapshot()
        XCTAssertGreaterThanOrEqual(semantic.blocks.count, 2)

        let baselineOffset = core.metrics.parsedOffset
        XCTAssertGreaterThan(baselineOffset, 0)

        core.send(.text("hello"))
        core.send(.key(TerminalKeyEvent(key: .functional(.enter), text: "\r")))

        try await waitForAirTTYTerminalState("Demo core parses echoed text") {
            core.metrics.parsedOffset > baselineOffset
        }
        await core.waitUntilParserIdle()

        let afterEcho = await core.screenText(
            range: TerminalSelectionRange(startRow: 0, startCol: 0, endRow: 23, endCol: 80)
        )
        XCTAssertTrue(afterEcho.contains("hello"))

        let target = try XCTUnwrap(core.writeTarget)
        let delivery = await core.deliver(.text("review-note"), to: target)
        guard case .written(let writtenBytes) = delivery else {
            return XCTFail("Expected .written from Demo deliver, got \(delivery)")
        }
        XCTAssertEqual(writtenBytes, "review-note".utf8.count)

        if case .attached(let info) = core.state.link {
            XCTAssertEqual(resolver.hosting(for: info), .unknown)
        } else {
            XCTFail("Expected attached link state")
        }
        await core.saveCheckpoint()
        let diskEntries = try FileManager.default.contentsOfDirectory(atPath: tempDir.path)
        XCTAssertTrue(diskEntries.isEmpty, "Demo session must never persist checkpoints: \(diskEntries)")

        let outcome = await core.close(expecting: target.identity)
        XCTAssertEqual(outcome, .confirmedHostExit(exitCode: 0))
        XCTAssertEqual(core.lastCloseOutcome, .confirmedHostExit(exitCode: 0))
        XCTAssertEqual(core.state.link, .ended(exitCode: 0, error: nil))
    }
}
