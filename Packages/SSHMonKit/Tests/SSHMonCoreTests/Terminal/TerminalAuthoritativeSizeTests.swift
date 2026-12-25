import Foundation
import os
import SSHMonTestSupport
import SwiftTerm
import XCTest
@testable import SSHMonCore

@MainActor
final class TerminalAuthoritativeSizeTests: XCTestCase {
    private static let controller = AirTTYPTYControlState(
        role: .controller, writeMode: "exclusive", controllerDeviceName: "MyMac"
    )
    private static let observer = AirTTYPTYControlState(
        role: .observer, writeMode: "exclusive", controllerDeviceName: "OtherMac"
    )

    // MARK: - 1. Wire / Capability / Splitter / Overflow Reset (incl. same-offset zero-recovery)

    func testOutputSizeCodecAndSplitterStrictBoundariesAndOverflowInvalidation() throws {
        let decoder = AirTTYConnectionJSON.makeDecoder()
        let encoder = AirTTYConnectionJSON.makeEncoder(sortedKeys: true)
        let baseline = Set(AirTTYProtocolHandshake.baseline)

        let valid = AirTTYPTYControlMessage.outputSize(.init(cols: 94, rows: 37, atOffset: 0))
        let encoded = try encoder.encode(valid)
        let decoded = try decoder.decode(AirTTYPTYControlMessage.self, from: encoded)
        XCTAssertEqual(decoded, valid)
        XCTAssertNoThrow(try decoded.validate(capabilities: baseline))
        XCTAssertThrowsError(try decoded.validate(capabilities: baseline.subtracting(["pty.outputSize"])))

        for bad in [
            #"{"type":"outputSize","cols":80,"rows":24}"#,
            #"{"type":"outputSize","cols":1,"rows":24,"atOffset":0}"#,
            #"{"type":"outputSize","cols":80,"rows":0,"atOffset":0}"#,
            #"{"type":"outputSize","cols":65536,"rows":24,"atOffset":0}"#,
            #"{"type":"outputSize","cols":80,"rows":65536,"atOffset":0}"#,
            #"{"type":"outputSize","cols":80,"rows":24,"atOffset":-1}"#
        ] {
            XCTAssertThrowsError(try decoder.decode(AirTTYPTYControlMessage.self, from: Data(bad.utf8)), bad)
        }

        let session = AirTTYPTYSessionControlMessage(
            ptySessionId: "pty-sz", resumed: true, replayFrom: 0, replayUntil: 4,
            shellGeneration: 1, control: Self.controller, accessScope: .owner
        )
        var missingSplitter = try AirTTYPTYFrameSplitter(session: session)
        try missingSplitter.applyOutputGeneration(.init(shellGeneration: 1, atOffset: 0))
        XCTAssertThrowsError(try missingSplitter.splitData(Data("hi".utf8))) { error in
            let conn = error as? AirTTYConnError
            XCTAssertEqual(conn?.code, .internal)
            XCTAssertEqual(conn?.retryable, false)
        }

        // Multi-boundary split + replayEnded at same offset + consecutive silent same-offset size.
        var splitter = try AirTTYPTYFrameSplitter(session: session)
        try splitter.applyOutputGeneration(.init(shellGeneration: 1, atOffset: 0))
        XCTAssertEqual(try splitter.applyOutputSize(.init(cols: 80, rows: 24, atOffset: 0)), [.outputSize(cols: 80, rows: 24, atOffset: 0)])
        XCTAssertEqual(try splitter.applyOutputSize(.init(cols: 100, rows: 30, atOffset: 0)), [.outputSize(cols: 100, rows: 30, atOffset: 0)])
        XCTAssertEqual(try splitter.applyOutputSize(.init(cols: 120, rows: 40, atOffset: 2)), [])
        XCTAssertEqual(try splitter.applyOutputSize(.init(cols: 94, rows: 37, atOffset: 4)), [])
        XCTAssertEqual(try splitter.applyOutputSize(.init(cols: 140, rows: 50, atOffset: 6)), [])
        XCTAssertEqual(try splitter.splitData(Data("abcdef".utf8)), [
            .output(.init(bytes: Data("ab".utf8), kind: .replay, offsets: 0..<2, shellGeneration: 1)),
            .outputSize(cols: 120, rows: 40, atOffset: 2),
            .output(.init(bytes: Data("cd".utf8), kind: .replay, offsets: 2..<4, shellGeneration: 1)),
            .replayEnded(at: 4),
            .outputSize(cols: 94, rows: 37, atOffset: 4),
            .output(.init(bytes: Data("ef".utf8), kind: .live, offsets: 4..<6, shellGeneration: 1)),
            .outputSize(cols: 140, rows: 50, atOffset: 6)
        ])

        // Overflow reset with baseOffset > offset + recoveryBytes > 0 invalidates size.
        XCTAssertEqual(try splitter.applyOverflowReset(baseOffset: 100, recoveryBytes: 4), [.streamGap(resumeAt: 100)])
        XCTAssertThrowsError(try splitter.splitData(Data("SY".utf8))) { error in
            XCTAssertEqual((error as? AirTTYConnError)?.retryable, false)
        }
        XCTAssertEqual(try splitter.applyOutputSize(.init(cols: 110, rows: 32, atOffset: 100)), [.outputSize(cols: 110, rows: 32, atOffset: 100)])
        XCTAssertEqual(try splitter.splitData(Data("SY".utf8)), [.output(.init(bytes: Data("SY".utf8), kind: .synthetic, offsets: 100..<100, shellGeneration: 1))])
        XCTAssertEqual(try splitter.splitData(Data("NCok".utf8)), [
            .output(.init(bytes: Data("NC".utf8), kind: .synthetic, offsets: 100..<100, shellGeneration: 1)),
            .output(.init(bytes: Data("ok".utf8), kind: .live, offsets: 100..<102, shellGeneration: 1))
        ])

        // Overflow reset at SAME offset with ZERO recoveryBytes MUST ALSO invalidate authoritative size (P1 #2)
        // AND clear any pipelined future `outputSize` boundaries so post-overflow `outputSize(atOffset: 102)` never falsely regresses!
        XCTAssertEqual(try splitter.applyOutputSize(.init(cols: 150, rows: 45, atOffset: 200)), [])
        XCTAssertEqual(try splitter.applyOverflowReset(baseOffset: 102, recoveryBytes: 0), [])
        XCTAssertThrowsError(try splitter.splitData(Data("stale".utf8))) { error in
            XCTAssertEqual((error as? AirTTYConnError)?.retryable, false)
        }
        XCTAssertEqual(try splitter.applyOutputSize(.init(cols: 90, rows: 30, atOffset: 102)), [.outputSize(cols: 90, rows: 30, atOffset: 102)])
        XCTAssertEqual(try splitter.splitData(Data("ok".utf8)), [.output(.init(bytes: Data("ok".utf8), kind: .live, offsets: 102..<104, shellGeneration: 1))])

        // replayBoundary clears pending/current sizes and increments replayLeg.
        XCTAssertEqual(try splitter.applyOutputSize(.init(cols: 132, rows: 43, atOffset: 105)), [])
        let boundaryEvents = try splitter.applyReplayBoundary(.init(currentOffset: 104, shellGeneration: 1, control: Self.observer))
        XCTAssertEqual(splitter.replayLeg, 1)
        XCTAssertEqual(boundaryEvents, [.replayLegChanged(leg: 1, inReplay: false), .controlChanged(Self.observer), .replayEnded(at: 104)])
        XCTAssertThrowsError(try splitter.splitData(Data("x".utf8)))
    }

    func testZeroOutputExitWithoutOutputSizeSucceedsCleanly() async throws {
        try await withAttachmentServer { server in
            let epoch = "zero-exit"
            await server.enqueue(scriptEvents, .stream(epoch: epoch, try AttachmentWireFixture.sseSnapshot(epoch: epoch)))
            await server.enqueue(scriptTicket, try AttachmentWireFixture.ticketReply(sessionID: "s-zero", ticket: "tzero"))
            let head = try AttachmentWireFixture.sessionFrame(ptySessionID: "pty-zero", replayFrom: 0, replayUntil: 0)
                + AttachmentWireFixture.routeFrame()
                + AttachmentWireFixture.exitControlFrame(0)
            await server.enqueue("GET /v1/conn/stream/pty?ticket=tzero", .upgrade(head))

            let client = ConnectionClient(transport: server)
            let attachment = AirTTYTerminalAttachment(
                service: client, target: connectionTestTarget, size: connectionTestSize,
                term: "xterm", requestContext: .init(source: .background)
            )
            let puller = TerminalEventPuller(attachment.events)
            await attachment.start(.new)
            _ = try await puller.next("attached")
            guard case .controlChanged(let initialCtrl) = try await puller.next("ctrl") else { return XCTFail("expected ctrl") }
            XCTAssertEqual(initialCtrl.arbitrationEpoch, 1, "Initial real-socket controlChanged must deliver splitter-minted epoch 1")
            try await puller.expect(.replayEnded(at: 0), "replayEnd")
            try await puller.expect(.ended(exitCode: 0, error: nil), "zero-output exit allowed")
        }
    }

    // MARK: - 2. Core Configuration Coalescing, Shared Theme Switch (Zero Resize & Zero Checkpoint Dirty), Writer Non-Looping

    func testRemoteApplyConfigurationPreservesAuthoritativeGridAndDeterministicInterleavings() async throws {
        let transport = FakeTerminalPTYTransport(script: [
            .attached(makeAttachedInfo(sessionID: "s-cfg")),
            .controlChanged(AirTTYPTYControlState(role: .observer, writeMode: "shared", controllerDeviceName: "Mac")),
            .replayEnded(at: 0),
            .outputSize(cols: 94, rows: 37, atOffset: 0),
            .output(.init(bytes: Data("HOST-94x37".utf8), kind: .live, offsets: 0..<10, shellGeneration: 1))
        ])
        let core = makeCore(transport: transport, initialSize: TerminalSize(cols: 80, rows: 24))
        core.start()
        let gridReady = await waitUntil(core, timeoutSeconds: 5.0) {
            $0.state.gridSize == TerminalSize(cols: 94, rows: 37) && $0.state.canWrite
        }
        XCTAssertTrue(gridReady, "authoritative grid 94x37")
        await core.waitUntilParserIdle()
        let baselineResizes = (await transport.calls).compactMap { if case .resize(let s) = $0 { return s }; return nil }
        let dirtyBeforeTheme = core.driver.checkpointController.dirtySequence

        // Theme-only change at unchanged capacity (80x24): ZERO resize, grid stays 94x37, AND checkpoint stays clean (P2 #2)!
        let themeResult = await core.applyConfiguration(makeConfig(revision: 1, cols: 80, rows: 24, themeSeed: 1))
        XCTAssertEqual(themeResult, .applied)
        await core.waitUntilParserIdle()
        XCTAssertEqual(core.state.gridSize, TerminalSize(cols: 94, rows: 37))
        XCTAssertEqual(core.driver.checkpointController.dirtySequence, dirtyBeforeTheme, "Theme-only remote config must not dirty checkpoints")
        let resizesAfterTheme = (await transport.calls).compactMap { if case .resize(let s) = $0 { return s }; return nil }
        XCTAssertEqual(resizesAfterTheme.count, baselineResizes.count)

        // Deterministic Interleaving #1: ordered MainActor FIFO submission while parserQueue is suspended.
        let cfg1 = makeConfig(revision: 2, cols: 120, rows: 40, themeSeed: 1)
        let cfg2 = makeConfig(revision: 3, cols: 120, rows: 40, themeSeed: 2)
        let queue = core.driver.parserQueue
        queue.suspend()
        let r1 = Task { @MainActor in await core.applyConfiguration(cfg1) }
        let r2 = Task { @MainActor in await core.applyConfiguration(cfg2) }
        let resume1 = Task { @MainActor in queue.resume() }
        await resume1.value
        let (v1, v2) = await (r1.value, r2.value)
        XCTAssertEqual(v1, .superseded)
        XCTAssertEqual(v2, .applied)
        await core.driver.writer.drain()
        let sent1 = (await transport.calls).compactMap { if case .resize(let s) = $0 { return s }; return nil }
        XCTAssertEqual(sent1.last, TerminalSize(cols: 120, rows: 40))
        XCTAssertEqual(core.state.gridSize, TerminalSize(cols: 94, rows: 37))

        // Deterministic Interleaving #2: cfg3 (125x41) followed by ordered core.resize(140x50) before resuming parserQueue.
        let cfg3 = makeConfig(revision: 4, cols: 125, rows: 41, themeSeed: 3)
        queue.suspend()
        let cfgTask = Task { @MainActor in await core.applyConfiguration(cfg3) }
        let mergeAndResume = Task { @MainActor in core.resize(TerminalSize(cols: 140, rows: 50)); queue.resume() }
        await mergeAndResume.value
        _ = await cfgTask.value
        await core.driver.writer.drain()
        let sent2 = (await transport.calls).compactMap { if case .resize(let s) = $0 { return s }; return nil }
        XCTAssertEqual(sent2.last, TerminalSize(cols: 140, rows: 50), "Newer resize must win without regressing to 125x41")
        await core.detach()
    }

    func testSharedObserverReconnectWithOfflineRevisionDoesNotAutoResizeWhileLiveResizeStillWorks() async throws {
        let sharedObserver = AirTTYPTYControlState(role: .observer, writeMode: "shared", controllerDeviceName: "OtherMac")
        // 1. Same-handle `.reconnecting` -> offline resize -> `.reconnected` as shared observer (R3 P1 #1): ZERO resize!
        let sameHandleTransport = FakeTerminalPTYTransport(script: [
            .attached(makeAttachedInfo(sessionID: "s-sh-same")),
            .controlChanged(sharedObserver),
            .replayEnded(at: 0)
        ])
        let sameCore = makeCore(transport: sameHandleTransport, initialSize: TerminalSize(cols: 80, rows: 24))
        sameCore.start()
        let sameOnline = await waitUntil(sameCore, timeoutSeconds: 5.0) { $0.state.controlState == sharedObserver && $0.state.canWrite }
        XCTAssertTrue(sameOnline, "same-handle shared observer online")
        await sameHandleTransport.inject(.reconnecting(attempt: 1, retryInSeconds: 1.0))
        let sameReconnecting = await waitUntil(sameCore, timeoutSeconds: 5.0) { $0.state.link == .reconnecting(attempt: 1, retryIn: 1.0) }
        XCTAssertTrue(sameReconnecting, "same-handle reconnecting")
        sameCore.resize(TerminalSize(cols: 120, rows: 40))
        await sameHandleTransport.inject(.reconnected)
        let sameReconnected = await waitUntil(sameCore, timeoutSeconds: 5.0) { if case .attached = $0.state.link { return true }; return false }
        XCTAssertTrue(sameReconnected, "same-handle reconnected")
        await sameCore.waitUntilParserIdle(); await sameCore.driver.writer.drain()
        let afterSameReconnect = (await sameHandleTransport.calls).compactMap { if case .resize(let s) = $0 { return s }; return nil }
        XCTAssertTrue(afterSameReconnect.isEmpty, "Same-handle shared observer reconnect must NOT submit offline layout revision")
        await sameCore.detach()

        // 2. Replacement-handle reconnect as shared observer (R2 P1 #1) + subsequent live shared-writer resize!
        let transport = FakeTerminalPTYTransport(script: [
            .attached(makeAttachedInfo(sessionID: "s-sh1")), .controlChanged(Self.controller),
            .replayEnded(at: 0), .daemonRestarting
        ])
        let core = makeCore(transport: transport, initialSize: TerminalSize(cols: 80, rows: 24))
        core.start()
        let restarting = await waitUntil(core, timeoutSeconds: 5.0) { $0.state.link == .daemonRestarting }
        XCTAssertTrue(restarting, "entered daemonRestarting")
        core.resize(TerminalSize(cols: 120, rows: 40))
        await transport.inject(.attached(makeAttachedInfo(sessionID: "s-sh2")))
        await transport.inject(.controlChanged(sharedObserver))
        await transport.inject(.replayEnded(at: 0))
        let reconnectedShared = await waitUntil(core, timeoutSeconds: 5.0) { $0.state.controlState == sharedObserver }
        XCTAssertTrue(reconnectedShared, "reconnected as shared observer")
        await core.waitUntilParserIdle(); await core.driver.writer.drain()
        let afterReconnect = (await transport.calls).compactMap { if case .resize(let s) = $0 { return s }; return nil }
        XCTAssertTrue(afterReconnect.isEmpty, "Replacement shared observer reconnect must NOT auto-submit offline revision")
        core.resize(TerminalSize(cols: 130, rows: 42))
        await core.driver.writer.drain()
        let afterLive = (await transport.calls).compactMap { if case .resize(let s) = $0 { return s }; return nil }
        XCTAssertEqual(afterLive, [TerminalSize(cols: 130, rows: 42)])
        await core.detach()
    }

    func testFailedForcedPromotionSyncRetainsObligationAcrossReplayLegAdvance() async throws {
        final class RejectLeg0Transport: TerminalPTYTransport {
            let fake: FakeTerminalPTYTransport
            let attempts = OSAllocatedUnfairLock(initialState: [(TerminalSize, UInt64)]())
            let rejectLeg0 = OSAllocatedUnfairLock(initialState: false)
            let leg1Attempted = ConnectionScriptGate()
            init(_ fake: FakeTerminalPTYTransport) { self.fake = fake }
            nonisolated var events: AsyncStream<AirTTYTerminalEvent> { fake.events }
            func start(_ i: AirTTYTerminalOpenIntent, permit: AirTTYTerminalStartPermit) async -> AirTTYTerminalStartResult { await fake.start(i, permit: permit) }
            func write(_ d: Data, token: TerminalWriteToken) async { await fake.write(d, token: token) }
            func writeImmediately(_ d: Data, forSessionID s: String, token: TerminalWriteToken) async throws -> Bool { await fake.writeImmediately(d, forSessionID: s, token: token) }
            func claimControl(forSessionID s: String, expectedGeneration g: UInt64, expectedReplayLeg l: UInt64, expectedArbitrationEpoch e: UInt64, size: TerminalSize, isCurrent: @escaping @Sendable () -> Bool) async throws -> Bool { await fake.claimControl(forSessionID: s, expectedGeneration: g, expectedReplayLeg: l, expectedArbitrationEpoch: e, size: size, isCurrent: isCurrent) }
            @discardableResult
            func resize(_ size: TerminalSize, token: TerminalWriteToken) async -> Bool {
                attempts.withLock { $0.append((size, token.replayLeg)) }
                if token.replayLeg == 1 { leg1Attempted.release() }
                if token.replayLeg == 0 && rejectLeg0.withLock({ $0 }) { return false }
                return await fake.resize(size, token: token)
            }
            func reconnectNow() async { await fake.reconnectNow() }; func detach() async { await fake.detach() }; func close() async { await fake.close() }
        }

        let fake = FakeTerminalPTYTransport(script: [
            .attached(makeAttachedInfo(sessionID: "s-fp")),
            .controlChanged(Self.controller),
            .replayEnded(at: 0)
        ])
        let transport = RejectLeg0Transport(fake)
        defer { transport.leg1Attempted.release() }
        let core = TerminalSessionCore(
            transport: transport, appearance: makeIsolatedAppearance(),
            checkpoints: makeIsolatedCheckpointStore().store, checkpointing: nil,
            hostingResolver: TestHostingResolver(.localDaemon), opening: .new,
            initialSize: TerminalSize(cols: 80, rows: 24)
        )
        core.start()
        let online = await waitUntil(core, timeoutSeconds: 5.0) { $0.state.canWrite }
        XCTAssertTrue(online, "controller online")
        // 1. Controller submits 120x40 (now localLayoutRevision == lastSubmittedResizeRevision == 1).
        core.resize(TerminalSize(cols: 120, rows: 40))
        await core.driver.writer.drain()
        XCTAssertEqual(transport.attempts.withLock { $0.count }, 1)

        // 2. Demote, another controller resizes host to 160x48, arm leg-0 rejection, then auto-promote WITHOUT local layout change!
        await fake.inject(.controlChanged(Self.observer))
        await fake.inject(.outputSize(cols: 160, rows: 48, atOffset: 0))
        let demoted = await waitUntil(core, timeoutSeconds: 5.0) { $0.state.gridSize == TerminalSize(cols: 160, rows: 48) && !$0.state.canWrite }
        XCTAssertTrue(demoted, "demoted at 160x48")
        transport.rejectLeg0.withLock { $0 = true }
        await fake.inject(.controlChanged(Self.controller))
        let promoted = await waitUntil(core, timeoutSeconds: 5.0) { $0.state.canWrite }
        XCTAssertTrue(promoted, "auto-promoted")
        try await withAirTTYTestDeadline("failed promotion sync drains without looping") {
            await core.driver.writer.drain()
        }
        XCTAssertEqual(transport.attempts.withLock { $0.count }, 2, "Failed forced promotion sync must attempt once on leg 0")

        // 3. Core catches up to replayLeg 1 -> retained promotion obligation retries ONCE and succeeds with 120x40 (R2 P1 #2)!
        await fake.inject(.replayLegChanged(leg: 1, inReplay: false))
        try await transport.leg1Attempted.wait("leg-1 forced promotion retry succeeded", timeout: .seconds(5))
        await core.driver.writer.drain()
        let all = transport.attempts.withLock { $0 }
        XCTAssertEqual(all.count, 3)
        XCTAssertEqual(all[2].0, TerminalSize(cols: 120, rows: 40)); XCTAssertEqual(all[2].1, 1)

        // 4. Replay-blocked promotion -> demotion back to shared observer with unchanged submitted revision MUST NOT emit
        // a stale forced resize once replay ends (R3 P1 #2)!
        let sharedObserver = AirTTYPTYControlState(role: .observer, writeMode: "shared", controllerDeviceName: "OtherMac")
        await fake.inject(.controlChanged(sharedObserver))
        let becameShared = await waitUntil(core, timeoutSeconds: 5.0) { $0.state.controlState == sharedObserver }
        XCTAssertTrue(becameShared, "demoted to shared observer")
        await fake.inject(.replayLegChanged(leg: 2, inReplay: true))
        await fake.inject(.controlChanged(Self.controller))
        await fake.inject(.controlChanged(sharedObserver))
        await fake.inject(.replayEnded(at: 0))
        await core.waitUntilParserIdle(); await core.driver.writer.drain()
        XCTAssertEqual(transport.attempts.withLock { $0.count }, 3, "Demotion to shared observer during replay must retire forced promotion obligation")
        await core.detach()
    }

    func testRejectedResizeConsumesOnceWithoutRetryLoopAndRetriesOnReplayLegAdvance() async throws {
        final class RejectOnceLeg0Transport: TerminalPTYTransport {
            let fake: FakeTerminalPTYTransport
            let attempts = OSAllocatedUnfairLock(initialState: [(TerminalSize, UInt64)]())
            let acceptFromLeg = OSAllocatedUnfairLock(initialState: UInt64(1))
            let leg1Attempted = ConnectionScriptGate()
            init(_ fake: FakeTerminalPTYTransport) { self.fake = fake }
            nonisolated var events: AsyncStream<AirTTYTerminalEvent> { fake.events }
            func start(_ i: AirTTYTerminalOpenIntent, permit: AirTTYTerminalStartPermit) async -> AirTTYTerminalStartResult { await fake.start(i, permit: permit) }
            func write(_ d: Data, token: TerminalWriteToken) async { await fake.write(d, token: token) }
            func writeImmediately(_ d: Data, forSessionID s: String, token: TerminalWriteToken) async throws -> Bool { await fake.writeImmediately(d, forSessionID: s, token: token) }
            func claimControl(forSessionID s: String, expectedGeneration g: UInt64, expectedReplayLeg l: UInt64, expectedArbitrationEpoch e: UInt64, size: TerminalSize, isCurrent: @escaping @Sendable () -> Bool) async throws -> Bool { await fake.claimControl(forSessionID: s, expectedGeneration: g, expectedReplayLeg: l, expectedArbitrationEpoch: e, size: size, isCurrent: isCurrent) }
            @discardableResult
            func resize(_ size: TerminalSize, token: TerminalWriteToken) async -> Bool {
                attempts.withLock { $0.append((size, token.replayLeg)) }
                if token.replayLeg == 1 { leg1Attempted.release() }
                guard token.replayLeg >= acceptFromLeg.withLock({ $0 }) else { return false }
                return await fake.resize(size, token: token)
            }
            func reconnectNow() async { await fake.reconnectNow() }; func detach() async { await fake.detach() }; func close() async { await fake.close() }
        }

        let fake = FakeTerminalPTYTransport(script: [
            .attached(makeAttachedInfo(sessionID: "s-rej")),
            .controlChanged(Self.controller),
            .replayEnded(at: 0)
        ])
        let transport = RejectOnceLeg0Transport(fake)
        defer { transport.leg1Attempted.release() }
        let core = TerminalSessionCore(
            transport: transport, appearance: makeIsolatedAppearance(),
            checkpoints: makeIsolatedCheckpointStore().store, checkpointing: nil,
            hostingResolver: TestHostingResolver(.localDaemon), opening: .new,
            initialSize: TerminalSize(cols: 80, rows: 24)
        )
        core.start()
        let online = await waitUntil(core, timeoutSeconds: 5.0) { $0.state.canWrite }
        XCTAssertTrue(online, "controller online")
        await core.waitUntilParserIdle()

        // Leg-0 resize returns false -> MUST NOT busy-loop and drain() MUST complete after exactly 1 attempt (P1 #3)!
        core.resize(TerminalSize(cols: 118, rows: 36))
        try await withAirTTYTestDeadline("writer drains after rejected resize") {
            await core.driver.writer.drain()
        }
        let afterReject = transport.attempts.withLock { $0 }
        XCTAssertEqual(afterReject.count, 1, "Rejected resize must attempt exactly once without spinning")
        XCTAssertEqual(afterReject[0].0, TerminalSize(cols: 118, rows: 36))
        XCTAssertEqual(afterReject[0].1, 0)

        // Advancing replayLeg to 1 supplies a new admission identity -> writer automatically retries once and succeeds!
        await fake.inject(.replayLegChanged(leg: 1, inReplay: false))
        try await transport.leg1Attempted.wait("leg-1 retry succeeded", timeout: .seconds(5))
        await core.driver.writer.drain()
        let finalAttempts = transport.attempts.withLock { $0 }
        XCTAssertEqual(finalAttempts.count, 2)
        XCTAssertEqual(finalAttempts[1].0, TerminalSize(cols: 118, rows: 36))
        XCTAssertEqual(finalAttempts[1].1, 1)
        await core.detach()
    }

    // MARK: - 3. Immediate resize -> requestControl, .historyOnly Reflow, DECCOLM & presence_update Guards

    func testImmediateResizeThenRequestControlWithoutWaitUntilParserIdleCarriesLatestSize() async throws {
        let transport = FakeTerminalPTYTransport(script: [
            .attached(makeAttachedInfo(sessionID: "s-imm")),
            .controlChanged(Self.observer),
            .replayEnded(at: 0),
            .outputSize(cols: 80, rows: 24, atOffset: 0)
        ])
        let core = makeCore(transport: transport, initialSize: TerminalSize(cols: 80, rows: 24))
        core.start()
        let obsReady = await waitUntil(core, timeoutSeconds: 5.0) { $0.state.controlState == Self.observer }
        XCTAssertTrue(obsReady, "attached as observer")
        await core.waitUntilParserIdle()

        core.resize(TerminalSize(cols: 120, rows: 40))
        let result = await core.requestControl()
        XCTAssertEqual(result, .submitted)
        let calls = await transport.calls
        XCTAssertTrue(calls.contains(.claimControl("s-imm", 1, TerminalSize(cols: 120, rows: 40))))
        await core.detach()
    }

    func testHistoryOnlyReflowsLocallyAndHostedDECCOLMAndPresenceNeverMutateGrid() async throws {
        let transport = FakeTerminalPTYTransport(script: [
            .attached(makeAttachedInfo(sessionID: "s-dec")),
            .controlChanged(Self.controller),
            .replayEnded(at: 0),
            .outputSize(cols: 94, rows: 37, atOffset: 0),
            .output(.init(bytes: Data("\u{1B}[?40h\u{1B}[?3hhello".utf8), kind: .live, offsets: 0..<16, shellGeneration: 1)),
            .controlChanged(AirTTYPTYControlState(role: .observer, writeMode: "exclusive", controllerDeviceName: "Mac"))
        ])
        let core = makeCore(transport: transport, initialSize: TerminalSize(cols: 80, rows: 24))
        core.start()
        let parsed = await waitUntil(core, timeoutSeconds: 5.0) {
            $0.metrics.parsedOffset >= 16 && $0.state.controlState?.role == .observer
        }
        XCTAssertTrue(parsed, "parsed DECCOLM and presence")
        await core.waitUntilParserIdle()
        XCTAssertEqual(core.state.gridSize, TerminalSize(cols: 94, rows: 37))
        await core.detach()

        let seed = TerminalStateGuard(options: .init(cols: 80, rows: 24, scrollback: 1_000))
        _ = seed.feed(Array("archived-line\r\n".utf8)[...])
        let ctx = makeTestCheckpointContext()
        let (store, _) = makeIsolatedCheckpointStore()
        let cp = TerminalCheckpoint(
            sessionID: UUID(), ptySessionID: "pty-hist-sz", streamOffset: 15, shellGeneration: 1,
            accountID: ctx.accountID, hostNodeID: ctx.hostNodeID, cols: 80, rows: 24,
            state: try seed.serializeState(), title: "Archived", workingDirectory: "/tmp",
            savedAt: Date(timeIntervalSince1970: 1_700_000_500)
        )
        let historyTransport = FakeTerminalPTYTransport()
        let historyCore = TerminalSessionCore(
            id: cp.sessionID, transport: historyTransport, appearance: makeIsolatedAppearance(),
            checkpoints: store, checkpointing: ctx.signedIn(to: store),
            hostingResolver: TestHostingResolver(.localDaemon), restoring: cp,
            restorationMode: .historyOnly, initialSize: TerminalSize(cols: 80, rows: 24)
        )
        historyCore.start()
        let histPublished = await waitUntil(historyCore, timeoutSeconds: 5.0) { $0.state.isHistoryOnly }
        XCTAssertTrue(histPublished, "historyOnly published")
        let res = await historyCore.applyConfiguration(makeConfig(revision: 1, cols: 112, rows: 34, themeSeed: 0))
        XCTAssertEqual(res, .applied)
        await historyCore.waitUntilParserIdle()
        XCTAssertEqual(historyCore.state.gridSize, TerminalSize(cols: 112, rows: 34))
        let historyCalls = await historyTransport.calls
        XCTAssertTrue(historyCalls.isEmpty)
        await historyCore.detach()
    }

    // MARK: - Helpers

    private func makeAttachedInfo(sessionID: String) -> AirTTYTerminalAttachedInfo {
        var info = AirTTYTerminalAttachedInfo(
            sessionID: sessionID, ptySessionID: "pty-\(sessionID)",
            route: AirTTYRoute(kind: .direct, engine: .sshcore, rttMs: 5, observedAt: Date()),
            resumed: false, replayFrom: 0, replayUntil: 0, shellGeneration: 1,
            replacedSession: false, accessScope: .owner
        )
        info.writeHandleID = "handle-\(sessionID)"
        return info
    }

    private func makeCore(transport: FakeTerminalPTYTransport, initialSize: TerminalSize) -> TerminalSessionCore {
        TerminalSessionCore(
            transport: transport, appearance: makeIsolatedAppearance(),
            checkpoints: makeIsolatedCheckpointStore().store, checkpointing: nil,
            hostingResolver: TestHostingResolver(.localDaemon), opening: .new, initialSize: initialSize
        )
    }

    private func makeConfig(revision: UInt64, cols: Int, rows: Int, themeSeed: Int) -> TerminalEngineConfiguration {
        let metrics = TerminalCellMetrics(widthPoints: 8, heightPoints: 16, scale: 2, baselinePoints: 4)
        let layout = TerminalLayoutSnapshot(
            revision: revision, drawableSize: TerminalPixelSize(width: cols * 16, height: rows * 32),
            scale: 2, cellMetrics: metrics, columns: cols, rows: rows
        )
        let fg = TerminalFrameColor(red8: UInt8(200 + (themeSeed % 50)), green8: 220, blue8: 240)
        let palette = TerminalEnginePalette(ansi16: Array(repeating: fg, count: 16), foreground: fg, background: .black, cursor: nil)
        return TerminalEngineConfiguration(
            revision: revision, layout: layout, palette: palette,
            scrollbackLines: 10_000, cursorStyle: .steadyBlock, osc52Policy: .allow
        )
    }
}
