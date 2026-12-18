#if DEBUG
import Foundation
import XCTest
@testable import SSHMonCore

final class FakeConnectionServiceTests: XCTestCase {
    func declared(_ target: AirTTYConnectionTarget, like request: AirTTYConnectionTarget) -> AirTTYConnectionTarget {
        var copy = target
        XCTAssertTrue(AirTTYSourceRevisions.isCanonical(request.credentialRevision))
        copy.credentialRevision = request.credentialRevision
        return copy
    }

    private static let fixedDate = Date(timeIntervalSince1970: 1_796_709_600)

    // MARK: - Helpers

    func makeTarget(id: String = "srv-fake-1", host: String = "203.0.113.10", port: Int = 22) -> AirTTYConnectionTarget {
        AirTTYConnectionTarget(serverID: id, host: host, port: port, username: "tester", authMethod: "automatic", timeoutSeconds: 15)
    }
    private func makeRoute(_ kind: AirTTYRouteKind, engine: AirTTYEngine? = nil, rttMs: Int = 5, bypassTUN: Bool = false, peerService: AirTTYPeerService? = nil) -> AirTTYRoute {
        AirTTYRoute(kind: kind, engine: engine ?? (kind == .local ? nil : .sshcore), rttMs: rttMs, bypassTUN: bypassTUN, peerService: peerService, observedAt: Self.fixedDate)
    }
    func err(_ code: AirTTYConnectionErrorCode, _ stage: AirTTYConnectionErrorStage? = nil, _ msg: String = "injected") -> AirTTYConnError {
        AirTTYConnError(code: code, message: msg, stage: stage)
    }
    func eq<T: Equatable>(_ actual: T, _ expected: T, file: StaticString = #filePath, line: UInt = #line) { XCTAssertEqual(actual, expected, file: file, line: line) }
    private func expectNil<T>(_ actual: T?, file: StaticString = #filePath, line: UInt = #line) { XCTAssertNil(actual, file: file, line: line) }
    private func collect<T: Sendable>(_ stream: AsyncStream<T>) async -> [T] {
        var items: [T] = []
        for await item in stream { items.append(item) }
        return items
    }
    private func drainUTF8(_ stream: AsyncStream<Data>) async -> String {
        String(decoding: await collect(stream).reduce(into: Data()) { $0.append($1) }, as: UTF8.self)
    }
    func assertThrowsConnError(
        code expectedCode: AirTTYConnectionErrorCode,
        stage expectedStage: AirTTYConnectionErrorStage? = nil,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ operation: () async throws -> Void
    ) async {
        do {
            try await operation()
            XCTFail("Expected AirTTYConnError(code: \(expectedCode)), but succeeded", file: file, line: line)
        } catch let error as AirTTYConnError {
            XCTAssertEqual(error.code, expectedCode, file: file, line: line)
            if let expectedStage { XCTAssertEqual(error.stage, expectedStage, file: file, line: line) }
        } catch {
            XCTFail("Expected AirTTYConnError(code: \(expectedCode)), got \(error)", file: file, line: line)
        }
    }

    // MARK: - Tests

    func testRouteSequenceLiveUpdatesAndLateSubscriberReplay() async throws {
        let service = FakeConnectionService()
        let target = makeTarget()
        let lan = makeRoute(.lan, rttMs: 2, bypassTUN: true)
        let direct = makeRoute(.direct, rttMs: 18)
        let peerMesh = makeRoute(.meshDirect, engine: .netd, rttMs: 11, peerService: .peer)
        let relay = makeRoute(.meshRelay, rttMs: 64)
        service.scriptRoutes([lan, direct])
        let pty1 = try await service.openPTY(
            target, size: TerminalSize(cols: 80, rows: 24), term: "xterm-256color",
            requestContext: .init(source: .background)
        )
        let pty2 = try await service.openPTY(
            target, size: TerminalSize(cols: 120, rows: 40), term: "xterm-256color",
            requestContext: .init(source: .background)
        )
        XCTAssertEqual(pty1.route, lan)
        XCTAssertEqual(pty2.route, direct)

        var live = await service.events.session(pty1.sessionID).makeAsyncIterator()
        await eq(live.next(), .some(nil))
        await service.emitRouteUpdate(relay, forSession: pty1.sessionID)
        XCTAssertEqual(pty1.route, relay)
        var latePTY = await service.events.session(pty1.sessionID).makeAsyncIterator()
        await eq((latePTY.next() ?? nil)?.route, relay)
        await eq((live.next() ?? nil)?.route, relay)

        var first = await service.events.session(pty2.sessionID).makeAsyncIterator()
        await eq(first.next(), .some(nil))
        await service.scriptRouteUpdates([direct, peerMesh], forSession: pty2.sessionID)
        await eq((first.next() ?? nil)?.route, direct)
        await eq((first.next() ?? nil)?.route, peerMesh)
        var late = await service.events.session(pty2.sessionID).makeAsyncIterator()
        await eq((late.next() ?? nil)?.route, peerMesh)
        await service.reset()
        await eq(late.next(), .some(nil))
        await expectNil(late.next())
    }

    func testStateUpdatesSequenceReplayAndReconnectNow() async throws {
        let service = FakeConnectionService()
        let tcpReset = err(.unreachable, .tcp, "TCP reset")
        let retry1 = AirTTYSessionState.reconnecting(attempt: 1, retryInSeconds: 1, error: tcpReset)
        let closed0 = AirTTYSessionState.closed(exitCode: 0)
        let scripted: [AirTTYSessionState] = [.connecting, .connected, retry1, closed0]
        var iter1 = await service.events.session("sess-1").makeAsyncIterator()
        await eq(iter1.next(), .some(nil))
        await service.scriptStateUpdates(scripted, forSession: "sess-1")
        for expected in scripted { await eq((iter1.next() ?? nil)?.state, expected) }
        var late1 = await service.events.session("sess-1").makeAsyncIterator()
        await eq((late1.next() ?? nil)?.state, closed0)

        var live = await service.events.session("sess-2").makeAsyncIterator()
        await eq(live.next(), .some(nil))
        await service.emitStateUpdate(.connecting, forSession: "sess-2")
        await service.emitStateUpdate(.connected, forSession: "sess-2")
        await eq((live.next() ?? nil)?.state, AirTTYSessionState.connecting)
        await eq((live.next() ?? nil)?.state, AirTTYSessionState.connected)
        var lateLive = await service.events.session("sess-2").makeAsyncIterator()
        await eq((lateLive.next() ?? nil)?.state, AirTTYSessionState.connected)
        let retry2 = AirTTYSessionState.reconnecting(attempt: 2, retryInSeconds: 2, error: tcpReset)
        await service.emitStateUpdate(retry2, forSession: "sess-2")
        await eq((live.next() ?? nil)?.state, retry2)
        await eq((lateLive.next() ?? nil)?.state, retry2)

        try await service.reconnectNow(sessionID: "sess-2")
        service.enqueueError(err(.sessionNotFound, .channel, "Expired"), for: .reconnectNow)
        await assertThrowsConnError(code: .sessionNotFound, stage: .channel) { try await service.reconnectNow(sessionID: "sess-missing") }
        XCTAssertEqual(service.recordedReconnectSessionIDs, ["sess-2", "sess-missing"])
    }

    func testPromptChallengeHostKeyChangedPromptClosedAndAnswerRecording() async throws {
        let service = FakeConnectionService()
        let changed = AirTTYPrompt(
            promptID: "p-hk", sessionID: "sess-1", kind: .hostKeyChanged, host: "198.51.100.5", port: 22,
            username: "ops", algorithm: "ssh-ed25519", fingerprint: "SHA256:newJumpKey",
            title: "Jump host key changed", serverID: "srv-fake-1", jumpHop: 0,
            publicKey: "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAITestNewJumpKey",
            previousAlgorithm: "ssh-ed25519", previousFingerprint: "SHA256:oldJumpKey"
        )
        let challenge = AirTTYPrompt(
            promptID: "p-ch", sessionID: "sess-1", kind: .challenge, host: "203.0.113.10", port: 22,
            username: "ops", title: "Two-factor challenge", instruction: "Answer all prompts",
            questions: [AirTTYPromptQuestion(text: "Password:", echo: false), AirTTYPromptQuestion(text: "OTP:", echo: true)]
        )
        await service.scriptPrompts([changed])
        var updates = await service.events.updates().makeAsyncIterator()
        await eq(updates.next()?.prompts, [changed.id: changed])
        await service.emitPrompt(challenge)
        let received = await updates.next()?.prompts
        XCTAssertEqual(received, [changed.id: changed, challenge.id: challenge])
        XCTAssertEqual(received?[changed.id]?.jumpHop, 0)
        XCTAssertEqual(received?[changed.id]?.previousFingerprint, "SHA256:oldJumpKey")
        XCTAssertEqual(received?[challenge.id]?.questions?.count, 2)

        let closedEvents = [
            AirTTYPromptClosedEvent(promptID: "p-hk", sessionID: "sess-1", reason: .answered),
            AirTTYPromptClosedEvent(promptID: "p-ch", sessionID: "sess-1", reason: .timedOut),
        ]
        let cancelled = AirTTYPromptClosedEvent(promptID: "p-pw", sessionID: "sess-1", reason: .cancelled)
        await service.scriptPromptClosed(closedEvents)
        await eq(updates.next()?.prompts, [challenge.id: challenge])
        await eq(updates.next()?.prompts, [:])
        let password = AirTTYPrompt(
            promptID: cancelled.promptID, sessionID: cancelled.sessionID, kind: .password,
            host: "203.0.113.10", port: 22, username: "ops", title: "Password"
        )
        await service.emitPrompt(password)
        await eq(updates.next()?.prompts, [password.id: password])
        await service.emitPromptClosed(cancelled)
        await eq(updates.next()?.prompts, [:])

        let ans1 = AirTTYPromptAnswer(promptID: "p-ch", accepted: true, answers: ["test-only-pw", "123456"])
        let ans2 = AirTTYPromptAnswer(accepted: false, reason: .cancelled)
        try await service.respond(promptID: "p-ch", ans1)
        try await service.respond(promptID: "p-pw", ans2)
        XCTAssertEqual(service.recordedPromptAnswers, [.init(promptID: "p-ch", answer: ans1), .init(promptID: "p-pw", answer: ans2)])
    }

    func testPTYResumeMetadataOutputDetachWaitExitWriteResizeAndClose() async throws {
        let service = FakeConnectionService()
        let proto: any ConnectionService = service
        let target = makeTarget()
        let size = TerminalSize(cols: 80, rows: 24)
        service.scriptPTYMetadata([.init(ptySessionID: "pty-1", resumed: false, detachOffset: 100, exitCode: 0)])
        service.scriptPTYOutputs([[Data("boot\r\n".utf8)]])

        let handle = try await proto.openPTY(
            target, size: size, term: "xterm-256color",
            requestContext: .init(source: .background)
        )
        let fakePTY = try XCTUnwrap(handle as? FakePTYHandle)
        XCTAssertFalse(handle.clientInstanceID.isEmpty)
        var inputEvents = handle.inputEvents.makeAsyncIterator()
        fakePTY.emitInputEvent(.discarded(bytes: 2))
        await eq(inputEvents.next(), .discarded(bytes: 2))
        XCTAssertTrue(service.ptyHandles[handle.sessionID] === fakePTY)
        XCTAssertEqual(service.openedPTYRequests[0], .init(sessionID: handle.sessionID, target: declared(target, like: service.openedPTYRequests[0].target), size: size, term: "xterm-256color", resume: nil, interactive: true))
        XCTAssertEqual(handle.ptySessionID, "pty-1")
        XCTAssertFalse(handle.resumed)

        fakePTY.emitOutput(Data("raw:".utf8))
        fakePTY.emitOutput("ok")
        let payload = Data("pwd\n".utf8)
        let resized = TerminalSize(cols: 132, rows: 43)
        try await handle.write(payload)
        try await handle.resize(resized)
        XCTAssertEqual(fakePTY.writtenData, [payload])
        XCTAssertEqual(fakePTY.resizedSizes, [resized])
        fakePTY.scriptWriteError(err(.unreachable, .channel, "Broken pipe"))
        await assertThrowsConnError(code: .unreachable, stage: .channel) { try await handle.write(Data("x".utf8)) }
        fakePTY.scriptResizeError(err(.internal, .channel, "Resize failed"))
        await assertThrowsConnError(code: .internal, stage: .channel) { try await handle.resize(TerminalSize(cols: 100, rows: 30)) }

        // detachOffset (100) + initial (6) + emitted (4 + 2) = 112; finishes output; waitExit() -> nil.
        let offset = await handle.detach()
        XCTAssertEqual(offset, 112)
        XCTAssertTrue(fakePTY.isDetached)
        XCTAssertEqual(fakePTY.detachCount, 1)
        await eq(drainUTF8(handle.output), "boot\r\nraw:ok")
        try await expectNil(handle.waitExit())
        await handle.close()
        XCTAssertTrue(fakePTY.isClosed)

        let resume = AirTTYPTYResume(ptySessionID: "pty-1", resumeOffset: offset)
        service.scriptPTYMetadata([.init(ptySessionID: "pty-1", resumed: true, detachOffset: offset, exitCode: 42)])
        service.scriptPTYOutputStrings([["hello ", "airtty"]])
        let resumed = try await service.openPTY(
            target, size: size, term: "xterm-256color", resume: resume, interactive: false,
            requestContext: .init(source: .background)
        )
        let fakeResumed = try XCTUnwrap(resumed as? FakePTYHandle)
        XCTAssertFalse(resumed.clientInstanceID.isEmpty)
        XCTAssertNotEqual(resumed.clientInstanceID, handle.clientInstanceID)
        XCTAssertEqual(service.openedPTYRequests[1].resume, resume)
        XCTAssertFalse(service.openedPTYRequests[1].interactive)
        XCTAssertEqual(resumed.ptySessionID, "pty-1")
        XCTAssertTrue(resumed.resumed)
        fakeResumed.finishOutput()
        await eq(drainUTF8(resumed.output), "hello airtty")
        try await eq(resumed.waitExit(), Int32(42))
        fakeResumed.scriptExitCode(9)
        try await eq(resumed.waitExit(), Int32(9))
        fakeResumed.scriptExitError(err(.internal, .channel, "PTY aborted"))
        await assertThrowsConnError(code: .internal, stage: .channel) { _ = try await resumed.waitExit() }
        await resumed.close()

        let third = try await proto.openPTY(
            target, size: size, term: "xterm", interactive: false,
            requestContext: .init(source: .background)
        )
        let fakeThird = try XCTUnwrap(third as? FakePTYHandle)
        fakeThird.emitOutput("abc")
        fakeThird.scriptDetachOffset(999)
        await eq(third.detach(), 999)
    }

    func testExecTimeoutSFTPAndMonitorOptionsScripting() async throws {
        let service = FakeConnectionService()
        let proto: any ConnectionService = service
        let target = makeTarget(host: "198.51.100.20")

        service.scriptExecResults([(stdout: [Data("out-1\n".utf8), Data("out-2\n".utf8)], stderr: [Data("warn\n".utf8)], exitCode: 7)])
        let exec1 = try await proto.openExec(target, command: "uname -a", requestContext: .init(source: .background))
        let fakeExec1 = try XCTUnwrap(exec1 as? FakeExecHandle)
        XCTAssertEqual(service.openedExecRequests[0].timeoutSeconds, 60)
        XCTAssertTrue(service.openedExecRequests[0].interactive)
        await eq(drainUTF8(exec1.stdout), "out-1\nout-2\n")
        await eq(drainUTF8(exec1.stderr), "warn\n")
        try await eq(exec1.waitExit(), 7)
        fakeExec1.scriptExitError(err(.timedOut, .channel, "Timed out"))
        await assertThrowsConnError(code: .timedOut, stage: .channel) { _ = try await exec1.waitExit() }
        await exec1.close()
        XCTAssertTrue(fakeExec1.isClosed)
        let exec2 = try await service.openExec(
            target, command: "id", timeoutSeconds: 30, interactive: false,
            requestContext: .init(source: .background)
        )
        XCTAssertEqual(service.openedExecRequests[1].timeoutSeconds, 30)
        XCTAssertFalse(service.openedExecRequests[1].interactive)
        try await eq(exec2.waitExit(), 0)

        service.scriptSFTPReads([[Data("abcdef".utf8)]])
        let sftp = try await service.openSFTP(target, interactive: false, requestContext: .init(source: .background))
        let fakeSFTP = try XCTUnwrap(sftp as? FakeSFTPHandle)
        XCTAssertEqual(service.openedSFTPTargets, [declared(target, like: try XCTUnwrap(service.openedSFTPTargets.first))])
        XCTAssertFalse(service.openedSFTPRequests[0].interactive)
        try await eq(sftp.read(maxBytes: 4), Data("abcd".utf8))
        try await eq(sftp.read(maxBytes: 4), Data("ef".utf8))
        try await eq(sftp.read(maxBytes: 4), Data())
        fakeSFTP.enqueueRead(Data("gh".utf8))
        try await eq(sftp.read(maxBytes: 8), Data("gh".utf8))
        let pkt = Data([0x01, 0x02, 0x03])
        try await sftp.write(pkt)
        XCTAssertEqual(fakeSFTP.writtenData, [pkt])
        fakeSFTP.scriptReadError(err(.unreachable, .channel, "Read failed"))
        await assertThrowsConnError(code: .unreachable, stage: .channel) { _ = try await sftp.read(maxBytes: 4) }
        fakeSFTP.scriptWriteError(err(.internal, .channel, "Write failed"))
        await assertThrowsConnError(code: .internal, stage: .channel) { try await sftp.write(pkt) }
        await sftp.close()
        XCTAssertTrue(fakeSFTP.isClosed)

        let opts = AirTTYMonitorOptions(script: "echo main", basicScript: "echo basic", slowScript: "echo slow", detailInitiallyActive: true)
        service.scriptMonitorLines([["cpu=12", "mem=48"]])
        let monitor = try await service.openMonitor(
            target, options: opts, interactive: false,
            requestContext: .init(source: .background)
        )
        let fakeMonitor = try XCTUnwrap(monitor as? FakeMonitorHandle)
        XCTAssertEqual(service.openedMonitorTargets, [declared(target, like: try XCTUnwrap(service.openedMonitorTargets.first))])
        XCTAssertEqual(service.openedMonitorRequests[0].options, opts)
        XCTAssertFalse(service.openedMonitorRequests[0].interactive)
        fakeMonitor.emitLine("disk=70")
        fakeMonitor.finishLines()
        var lines = [String]()
        for try await line in monitor.lines { lines.append(line) }
        XCTAssertEqual(lines, ["cpu=12", "mem=48", "disk=70"])
        try await monitor.setDetailActive(true)
        try await monitor.setDetailActive(false)
        XCTAssertEqual(fakeMonitor.detailActiveHistory, [true, false])
        fakeMonitor.scriptDetailError(err(.internal, .channel, "Toggle failed"))
        await assertThrowsConnError(code: .internal, stage: .channel) { try await monitor.setDetailActive(true) }
        await monitor.close()
        XCTAssertTrue(fakeMonitor.isClosed)
    }

    func testSyncForwardsForwardStatusesAndEvictIdle() async throws {
        let service = FakeConnectionService()
        let proto: any ConnectionService = service
        let t1 = makeTarget(id: "srv-1", host: "203.0.113.10")
        let t2 = makeTarget(id: "srv-2", host: "203.0.113.11")
        let r1 = ForwardSpec(id: "fwd-web", kind: .local, bindPort: 8080, targetHost: "203.0.113.10", targetPort: 80)
        let r2 = ForwardSpec(id: "fwd-db", enabled: false, kind: .local, bindPort: 5432, targetHost: "203.0.113.11", targetPort: 5432)

        try await eq(proto.syncForwards(serverID: "srv-1", target: t1, rules: [r1],
            requestContext: .init(source: .background)
        ), [AirTTYForwardStatus(ruleID: "fwd-web", state: .active, boundAddress: "127.0.0.1:8080")])
        try await eq(proto.syncForwards(serverID: "srv-2", target: t2, rules: [r2], interactive: false,
            requestContext: .init(source: .background)
        ), [AirTTYForwardStatus(ruleID: "fwd-db", state: .stopped, boundAddress: "127.0.0.1:5432")])
        try await eq(proto.forwardStatuses(serverID: "srv-1").map(\.ruleID), ["fwd-web"])
        try await eq(proto.forwardStatuses().map(\.ruleID), ["fwd-web", "fwd-db"])
        XCTAssertEqual(service.recordedForwardStatusQueries, ["srv-1", nil])
        try await eq(service.syncForwards(serverID: "srv-1", target: nil, rules: [], interactive: true,
            requestContext: .init(source: .background)
        ), [])
        try await eq(proto.forwardStatuses().map(\.ruleID), ["fwd-db"])
        XCTAssertEqual(service.recordedForwardSyncs.map(\.interactive), [true, false, true])
        XCTAssertNil(service.recordedForwardSyncs[2].target)

        let scriptedSync = [AirTTYForwardStatus(ruleID: "fwd-s", state: .reconnecting, boundAddress: "127.0.0.1:9090")]
        let scriptedStatus = [AirTTYForwardStatus(ruleID: "fwd-e", state: .error, error: "in use")]
        service.scriptForwardSyncResults([.success(scriptedSync), .failure(err(.opensshUnsupported, .channel))])
        service.scriptForwardStatusResults([.success(scriptedStatus), .failure(err(.opensshUnsupported, .channel))])
        try await eq(proto.syncForwards(serverID: "srv-1", target: t1, rules: [r1],
            requestContext: .init(source: .background)
        ), scriptedSync)
        await assertThrowsConnError(code: .opensshUnsupported, stage: .channel) {
            _ = try await proto.syncForwards(
                serverID: "srv-1", target: t1, rules: [r1],
                requestContext: .init(source: .background)
            )
        }
        try await eq(proto.forwardStatuses(serverID: "srv-1"), scriptedStatus)
        await assertThrowsConnError(code: .opensshUnsupported, stage: .channel) { _ = try await proto.forwardStatuses() }

        _ = try await proto.openSFTP(t1, requestContext: .init(source: .background))
        _ = try await proto.openMonitor(t1, requestContext: .init(source: .background))
        _ = try await proto.openMonitor(t1, interactive: false, requestContext: .init(source: .background))
        _ = try await proto.openExec(t1, command: "true", interactive: false, requestContext: .init(source: .background))

        try await eq(proto.evictIdle(serverID: "srv-1"), 0)
        service.scriptEvictResults([.success(2), .failure(err(.internal, .channel))])
        try await eq(proto.evictIdle(serverID: "srv-1"), 2)
        await assertThrowsConnError(code: .internal, stage: .channel) { _ = try await proto.evictIdle(serverID: "srv-2") }
        XCTAssertEqual(service.recordedEvictServerIDs, ["srv-1", "srv-1", "srv-2"])
    }

    func testFakeTrustServiceReplaceScopedUserAndHashedEntries() async throws {
        let service = FakeConnectionService()
        XCTAssertTrue((service.trust as? FakeTrustService) === service.fakeTrust)
        let userEntry = AirTTYTrustEntry(id: "0000000000000001", host: "198.51.100.20", port: 22, algorithm: "ssh-ed25519", fingerprintSHA256: "SHA256:user", publicKey: "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAITestUserKey", source: .user, addedAt: Self.fixedDate, scope: "via bastion-1", hashed: false)
        let hashedApp = AirTTYTrustEntry(id: "0000000000000002", host: "(hashed)", port: 22, algorithm: "ssh-ed25519", fingerprintSHA256: "SHA256:hashed", publicKey: "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAITestHashedKey", source: .app, addedAt: Self.fixedDate, scope: "mesh:peer-node-1", hashed: true)
        let scopedApp = AirTTYTrustEntry(id: "0000000000000003", host: "192.0.2.30", port: 2222, algorithm: "ssh-ed25519", fingerprintSHA256: "SHA256:scoped", publicKey: "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAITestScopedKey", source: .app, addedAt: Self.fixedDate, scope: "jump:0", hashed: false)
        let trust = FakeTrustService(entries: [userEntry, hashedApp, scopedApp])
        try await eq(trust.list(), [userEntry, hashedApp, scopedApp])

        let key1 = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAITestAppKeyOne"
        let key2 = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAITestAppKeyTwo"
        try await trust.accept(host: "203.0.113.10", port: 22, publicKey: key1, replace: false)
        try await trust.accept(host: "203.0.113.10", port: 22, publicKey: key1, replace: false)
        await assertThrowsConnError(code: .hostKeyChanged, stage: .hostIdentity) { try await trust.accept(host: "203.0.113.10", port: 22, publicKey: key2, replace: false) }
        try await trust.accept(host: "203.0.113.10", port: 22, publicKey: key2, replace: true)
        let replaced = try await trust.list().first { $0.host == "203.0.113.10" && $0.port == 22 }
        XCTAssertEqual(replaced?.publicKey, key2)
        XCTAssertEqual(replaced?.source, .app)

        let directTarget = AirTTYConnectionTarget(serverID: "direct", host: "203.0.113.10")
        try await trust.reset(target: directTarget)
        try await trust.remove(id: scopedApp.id)
        await assertThrowsConnError(code: .invalidRequest, stage: nil) {
            try await trust.remove(id: scopedApp.id)
        }
        for entry in [userEntry, hashedApp] {
            await assertThrowsConnError(code: .trustReadOnly, stage: .hostIdentity) {
                try await trust.remove(id: entry.id)
            }
        }
        await assertThrowsConnError(code: .trustReadOnly, stage: .hostIdentity) {
            try await trust.reset(target: AirTTYConnectionTarget(serverID: "user", host: "198.51.100.20"))
        }
        await assertThrowsConnError(code: .trustReadOnly, stage: .hostIdentity) {
            try await trust.reset(target: AirTTYConnectionTarget(serverID: "hashed", host: "(hashed)"))
        }
        XCTAssertEqual(trust.resetTargets.first, directTarget)
        let preserved = try await trust.list()
        XCTAssertEqual(preserved, [userEntry, hashedApp])
        XCTAssertEqual(preserved.map(\.scope), ["via bastion-1", "mesh:peer-node-1"])
        trust.enqueueError(err(.internal, .hostIdentity, "disk err"))
        await assertThrowsConnError(code: .internal, stage: .hostIdentity) { _ = try await trust.list() }
    }

    func testFakePreferencesPreservesBypassTUNSupportedOnUpdate() async throws {
        let service = FakeConnectionService()
        let prefs = service.fakePreferences
        XCTAssertTrue((service.preferences as? FakeConnectionPreferencesService) === prefs)
        try await eq(prefs.get(), AirTTYConnectionPreferences(bypassTUN: false, perHost: [:], bypassTUNSupported: false))
        try await eq(FakeConnectionPreferencesService(initial: AirTTYConnectionPreferences(bypassTUNSupported: true)).get().bypassTUNSupported, true)

        prefs.setBypassTUNSupported(true)
        let rawUpdate = AirTTYConnectionPreferences(bypassTUN: true, perHost: ["203.0.113.10:22": .off, "192.0.2.5:2222": .on], bypassTUNSupported: false)
        try await prefs.update(rawUpdate)
        try await eq(prefs.get(), AirTTYConnectionPreferences(bypassTUN: true, perHost: rawUpdate.perHost, bypassTUNSupported: true))
        XCTAssertEqual(prefs.updatedHistory, [rawUpdate])

        prefs.setBypassTUNSupported(false)
        let secondUpdate = AirTTYConnectionPreferences(bypassTUN: false, perHost: [:], bypassTUNSupported: true)
        try await prefs.update(secondUpdate)
        try await eq(prefs.get().bypassTUNSupported, false)
        XCTAssertEqual(prefs.updatedHistory, [rawUpdate, secondUpdate])
        prefs.enqueueError(err(.internal, .route, "unavailable"))
        await assertThrowsConnError(code: .internal, stage: .route) { _ = try await prefs.get() }
    }
}
#endif
