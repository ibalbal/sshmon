import Foundation
import SSHMonTestSupport
import XCTest
@testable import SSHMonCore

/// Real-socket tests proving presentation-based auth dedup (real nil->prompt / switch counts, zero Set dedup),
/// requestContext preservation, no-auth resume (0 prompts), true pre-header ticket barrier concurrency safety,
/// queued PTY input never answering auth, late old-epoch rejection, and cancel/authFailure non-recreate (#10, B5, M8).
final class AirTTYTerminalAttachmentAuthDedupTests: XCTestCase {
    private static let waitLimit: Duration = .seconds(5)

    // Verifies requestContext preservation (.foreground -> .background -> .foreground, same owner, interactive=true)
    // and real-socket managed resume requiring no auth -> 0 prompts and 0 respond requests.
    func testRequestContextPreservationAndNoAuthManagedResumeProducesZeroPrompts() async throws {
        let owner = UUID()
        let service = FakeConnectionService()
        await service.emitLink(.up(epoch: "e1"))
        let fake = AirTTYTerminalAttachment(
            service: service, target: connectionTestTarget, size: connectionTestSize,
            term: "xterm", requestContext: .init(source: .foreground, owner: owner)
        )
        let fakePuller = TerminalEventPuller(fake.events)
        await fake.start(.new)
        let info1 = try await pullAttachedHead(fakePuller, "fake 1")
        try XCTUnwrap(service.ptyHandles[info1.sessionID]).interruptTransport(
            AirTTYConnError(code: .daemonUnavailable, message: "Restart 1", stage: .channel)
        )
        try await fakePuller.expect(.daemonRestarting, "restarting 1")
        await service.emitLink(.down)
        await service.emitLink(.up(epoch: "e2"))
        let info2 = try await pullAttachedHead(fakePuller, "fake 2")
        try XCTUnwrap(service.ptyHandles[info2.sessionID]).interruptTransport(
            AirTTYConnError(code: .daemonUnavailable, message: "Restart 2", stage: .channel)
        )
        try await fakePuller.expect(.daemonRestarting, "restarting 2")
        await fake.reconnectNow()
        _ = try await pullAttachedHead(fakePuller, "fake 3")
        XCTAssertEqual(service.openedPTYRequestContexts, [
            .init(source: .foreground, owner: owner),
            .init(source: .background, owner: owner),
            .init(source: .foreground, owner: owner)
        ])
        XCTAssertEqual(service.openedPTYRequests.map(\.interactive), [true, true, true])
        XCTAssertTrue(service.recordedPromptAnswers.isEmpty)
        await fake.close()

        let server = ConnectionSocketScript()
        try await withSocketScriptCleanup(server: server) { register in
            let epoch1 = "noauth-e1", epoch2 = "noauth-e2"
            await server.enqueue(scriptEvents, .stream(epoch: epoch1, try AttachmentWireFixture.sseSnapshot(epoch: epoch1)))
            await server.enqueue(scriptTicket, try AttachmentWireFixture.ticketReply(sessionID: "s-na1", ticket: "tna1"))
            let head1 = try Self.head("pty-na") + AttachmentWireFixture.outputGenerationFrame(1, atOffset: 0)
                + AttachmentWireFixture.outputSizeFrame(80, 24, atOffset: 0)
                + streamFrame(AttachmentWireFixture.dataFrame, Data("hello".utf8))
            await server.enqueue(Self.ptyPath("tna1"), .upgrade(head1, steps: [.close]))

            await server.enqueue(scriptEvents, .stream(epoch: epoch2, try AttachmentWireFixture.sseSnapshot(epoch: epoch2)))
            await server.enqueue(scriptTicket, try AttachmentWireFixture.ticketReply(sessionID: "s-na2", ticket: "tna2"))
            await server.enqueue(Self.ptyPath("tna2"), .upgrade(try Self.head("pty-na", resumed: true, offset: 5) + AttachmentWireFixture.exitControlFrame(0)))

            let (_, recorder, _, puller) = try await startObservedAttachment(server: server, epoch: epoch1, owner: owner, register: register)
            _ = try await pullAttachedHead(puller, "na 1")
            _ = try await puller.next("na size 1")
            _ = try await puller.next("na output 1")
            try await puller.expect(.daemonRestarting, "na restarting")

            try await server.request(scriptEvents, index: 0, timeout: Self.waitLimit).close()
            let resumed = try await pullAttachedHead(puller, "na 2")
            XCTAssertTrue(resumed.resumed)
            XCTAssertEqual(resumed.replayFrom, 5)
            try await puller.expect(.ended(exitCode: 0, error: nil), "na ended")

            let t1 = try AttachmentWireFixture.decodeTicket(try await server.request(scriptTicket, index: 0, timeout: Self.waitLimit))
            let t2 = try AttachmentWireFixture.decodeTicket(try await server.request(scriptTicket, index: 1, timeout: Self.waitLimit))
            XCTAssertEqual([t1.interactive, t2.interactive], [true, true])
            XCTAssertEqual(t2.pty?.resume, AirTTYPTYResume(ptySessionID: "pty-na", resumeOffset: 5))

            let summary = await recorder.stop()
            XCTAssertTrue(summary.autoAppearances.isEmpty)
            XCTAssertTrue(summary.switches.isEmpty)
            XCTAssertTrue(summary.manualReviewAppearances.isEmpty)
            let observed = await counts(server, [scriptHello, scriptTicket, Self.ptyPath("tna1"), Self.ptyPath("tna2")])
            XCTAssertEqual(observed, [2, 2, 1, 1])
        }
    }

    // Real-socket dedup across same-epoch SSE disconnect/reconnect directed redelivery, explicit user re-view,
    // legitimate new challenges (sequential + direct prompt-to-prompt switch), and real late old-epoch rejection.
    func testRealSocketPromptDedupSnapshotReplayNewChallengeAndLateOldEpoch() async throws {
        let server = ConnectionSocketScript()
        let releaseAuth = ConnectionScriptGate(), releaseExit = ConnectionScriptGate()
        try await withSocketScriptCleanup(server: server, gates: [releaseAuth, releaseExit]) { register in
            let owner = UUID(), epoch1 = "auth-e1", epoch2 = "auth-e2"
            await server.enqueue(scriptEvents, .stream(epoch: epoch1, try AttachmentWireFixture.sseSnapshot(epoch: epoch1)))
            await server.enqueue(scriptTicket, try AttachmentWireFixture.ticketReply(sessionID: "s-auth", ticket: "tauth"))
            await server.enqueue(Self.ptyPath("tauth"), .upgrade(Data(), steps: [
                .wait(releaseAuth), .write(try AttachmentWireFixture.sessionFrame(ptySessionID: "pty-auth") + AttachmentWireFixture.routeFrame()),
                .wait(releaseExit), .write(try AttachmentWireFixture.exitControlFrame(0))
            ]))
            for id in ["p-1", "p-2", "p-3"] { await server.enqueue(Self.promptPath(id), .response(status: "204 No Content")) }

            let (client, recorder, _, puller) = try await startObservedAttachment(server: server, epoch: epoch1, owner: owner, register: register)
            let sse1 = try await server.request(scriptEvents, index: 0, timeout: Self.waitLimit)
            _ = try await server.request(Self.ptyPath("tauth"), timeout: Self.waitLimit)

            // 1. p-1 arrives, duplicates on same stream, then SSE disconnects & reconnects with directed redelivery.
            try await registerTestPromptSource(client, epoch: epoch1, sessionID: "s-auth", owner: owner)
            let p1ID = AirTTYPromptPresenter.Item.ID(epoch: epoch1, promptID: "p-1")
            let p1JSON = try AttachmentWireFixture.ssePrompt(promptID: "p-1", sessionID: "s-auth", kind: "hostKeyUnknown")
            try await sse1.sendDirectedPrompt(p1JSON)
            _ = try await recorder.waitUntil("p-1 shown") { $0.current == p1ID }
            try await sse1.sendDirectedPrompt(p1JSON)
            try await sse1.sendSSE("daemonStatus", "\(epoch1):3", Self.sseRevision(1))
            _ = try await recorder.waitUntil("dup p-1 processed") { $0.daemonStatusRevision == 1 }

            await server.enqueue(scriptEvents, .stream(epoch: epoch1, try AttachmentWireFixture.sseSnapshot(epoch: epoch1, seq: 4)))
            sse1.close()
            _ = try await recorder.waitUntil("sse1 disconnected") { $0.link == .down && $0.current == nil }

            let sse2 = try await server.request(scriptEvents, index: 1, timeout: Self.waitLimit)
            try await sse2.waitForResponseComplete(timeout: Self.waitLimit)
            try await sse2.sendDirectedPrompt(p1JSON)
            try await sse2.sendSSE("daemonStatus", "\(epoch1):5", Self.sseRevision(2))
            let afterReplay = try await recorder.waitUntil("same-epoch replay processed") { $0.link == .up(epoch: epoch1) && $0.daemonStatusRevision == 2 }
            XCTAssertNil(afterReplay.current)
            XCTAssertEqual(afterReplay.waiting, [p1ID])
            XCTAssertEqual(afterReplay.autoAppearances, [p1ID])
            let helloSameEpoch = await server.requestCount(scriptHello)
            XCTAssertEqual(helloSameEpoch, 1)

            // Explicit user review re-opens p-1 without counting as an auto-presentation.
            let reviewed = await recorder.beginReview(owner: owner)
            XCTAssertEqual(reviewed, p1ID)
            try await respondAndClose(client: client, sse: sse2, recorder: recorder,
                                      promptID: "p-1", sessionID: "s-auth", answer: .init(accepted: true))

            // 2. Legitimate new challenge p-2 auto-presents once; queued p-3 switches directly p-2 -> p-3 on close.
            let p2ID = AirTTYPromptPresenter.Item.ID(epoch: epoch1, promptID: "p-2")
            let p3ID = AirTTYPromptPresenter.Item.ID(epoch: epoch1, promptID: "p-3")
            try await sse2.sendDirectedPrompt(try AttachmentWireFixture.ssePrompt(promptID: "p-2", sessionID: "s-auth", kind: "password"))
            _ = try await recorder.waitUntil("p-2 shown") { $0.current == p2ID }
            try await sse2.sendDirectedPrompt(try AttachmentWireFixture.ssePrompt(promptID: "p-3", sessionID: "s-auth", kind: "oneTimeCode"))
            _ = try await recorder.waitUntil("p-3 queued") { $0.waiting == [p3ID] }

            try await client.respond(promptID: "p-2", AirTTYPromptAnswer(accepted: true, secret: "pw-secret"))
            try await sse2.sendDirectedPrompt(try AttachmentWireFixture.ssePromptClosed(promptID: "p-2", sessionID: "s-auth"), closed: true)
            _ = try await recorder.waitUntil("switch p-2 -> p-3") { $0.current == p3ID }
            try await respondAndClose(client: client, sse: sse2, recorder: recorder,
                                      promptID: "p-3", sessionID: "s-auth", answer: .init(accepted: true, secret: "123456"))

            // Auth completes on epoch1 -> PTY attaches cleanly before epoch2 starts.
            releaseAuth.release()
            _ = try await pullAttachedHead(puller, "auth")

            // 3. Transition to epoch2, then inject a real late old-epoch prompt -> rejected, 0 presentations.
            await server.enqueue(scriptEvents, .stream(
                epoch: epoch2,
                try AttachmentWireFixture.sseSnapshot(epoch: epoch2, seq: 1, extra: sseBytes("daemonStatus", "\(epoch2):0", Self.sseRevision(3))),
                allowClientDisconnect: true
            ))
            sse2.close()
            let sse3 = try await server.request(scriptEvents, index: 2, timeout: Self.waitLimit)
            try await sse3.waitForResponseComplete(timeout: Self.waitLimit)
            _ = try await recorder.waitUntil("epoch2 up") { $0.link == .up(epoch: epoch2) && $0.daemonStatusRevision == 3 }

            try await sse3.sendDirectedPrompt(try AttachmentWireFixture.ssePrompt(promptID: "p-stale-old", sessionID: "s-auth"))
            try await sse3.sendSSE("daemonStatus", "\(epoch2):2", Self.sseRevision(4))
            let afterStale = try await recorder.waitUntil("stale provider prompt ignored") { $0.link == .up(epoch: epoch2) && $0.daemonStatusRevision == 4 }
            XCTAssertNil(afterStale.current)
            XCTAssertTrue(afterStale.waiting.isEmpty)

            releaseExit.release()
            try await puller.expect(.ended(exitCode: 0, error: nil), "ended")

            let summary = await recorder.stop()
            XCTAssertEqual(summary.autoAppearances, [p1ID, p2ID])
            XCTAssertEqual(summary.switches, [.init(from: p2ID, to: p3ID)])
            XCTAssertEqual(summary.manualReviewAppearances, [p1ID])
            let observed = await counts(server, [
                scriptHello, scriptTicket, Self.ptyPath("tauth"),
                Self.promptPath("p-1"), Self.promptPath("p-2"), Self.promptPath("p-3"), Self.promptPath("p-stale-old")
            ])
            XCTAssertEqual(observed, [2, 1, 1, 1, 1, 1, 0])
        }
    }

    // Proves truly queued PTY input (.input(.queued(...)) observed BEFORE prompt answer) during both
    // in-stream .reconnecting and daemon-restart reopen auth NEVER answers any auth prompt.
    func testRealSocketQueuedPTYInputNeverAnswersAuthPrompt() async throws {
        let server = ConnectionSocketScript()
        let releaseDrop1 = ConnectionScriptGate(), releaseAuth2 = ConnectionScriptGate(), releaseExit2 = ConnectionScriptGate()
        try await withSocketScriptCleanup(server: server, gates: [releaseDrop1, releaseAuth2, releaseExit2]) { register in
            let owner = UUID(), epoch = "queue-e1"
            await server.enqueue(scriptEvents, .stream(epoch: epoch, try AttachmentWireFixture.sseSnapshot(epoch: epoch)))
            await server.enqueue(scriptTicket, try AttachmentWireFixture.ticketReply(sessionID: "s-q1", ticket: "tq1"))
            await server.enqueue(Self.ptyPath("tq1"), .upgrade(try Self.head("pty-q"), steps: [.wait(releaseDrop1), .close]))
            await server.enqueue(Self.promptPath("p-qlive"), .response(status: "204 No Content"))

            await server.enqueue(scriptTicket, try AttachmentWireFixture.ticketReply(sessionID: "s-q2", ticket: "tq2"))
            await server.enqueue(Self.ptyPath("tq2"), .upgrade(Data(), steps: [
                .wait(releaseAuth2), .write(try Self.head("pty-q", resumed: true)),
                .wait(releaseExit2), .write(try AttachmentWireFixture.exitControlFrame(0))
            ]))
            await server.enqueue(Self.promptPath("p-qreopen"), .response(status: "204 No Content"))

            let (client, recorder, attachment, puller) = try await startObservedAttachment(server: server, epoch: epoch, owner: owner, register: register)
            _ = try await pullAttachedHead(puller, "q 1")
            let sse = try await server.request(scriptEvents, index: 0, timeout: Self.waitLimit)

            // Phase A: Genuine in-stream .reconnecting queueing while re-auth prompt is active.
            try await sse.sendSSE("state", "\(epoch):1", try AttachmentWireFixture.sseState(sessionID: "s-q1", phase: "reconnecting", attempt: 1, retryInSeconds: 2))
            try await puller.expect(.reconnecting(attempt: 1, retryInSeconds: 2), "in-stream reconnecting")
            try await registerTestPromptSource(client, epoch: epoch, sessionID: "s-q1", owner: owner, source: .background)
            let liveID = AirTTYPromptPresenter.Item.ID(epoch: epoch, promptID: "p-qlive")
            try await sse.sendDirectedPrompt(try AttachmentWireFixture.ssePrompt(promptID: "p-qlive", sessionID: "s-q1"))
            _ = try await recorder.waitUntil("live prompt waiting") { $0.waiting == [liveID] }
            let reviewedLive = await recorder.beginReview(owner: owner)
            XCTAssertEqual(reviewedLive, liveID)

            let liveInput = Data("typed-during-reconnecting\n".utf8)
            await attachment.write(liveInput, token: attachment.testToken(1))
            try await puller.expect(.input(.queued(totalBytes: liveInput.count)), "live input queued")
            let liveBefore = await server.requestCount(Self.promptPath("p-qlive"))
            XCTAssertEqual(liveBefore, 0)

            try await respondAndClose(client: client, sse: sse, recorder: recorder,
                                      promptID: "p-qlive", sessionID: "s-q1", answer: .init(accepted: true, secret: "real-live-pw"))
            let liveReq = try await server.request(Self.promptPath("p-qlive"), timeout: Self.waitLimit)
            XCTAssertEqual(try Self.decodeAnswer(liveReq).secret, "real-live-pw")
            try await sse.sendSSE("state", "\(epoch):4", try AttachmentWireFixture.sseState(sessionID: "s-q1", phase: "connected"))
            let pair = [try await puller.next("post-reconnect 1"), try await puller.next("post-reconnect 2")]
            XCTAssertTrue(pair.contains(.reconnected))
            XCTAssertTrue(pair.contains(.input(.discarded(bytes: liveInput.count))))

            // Phase B: Daemon restart queueing + foreground manual reconnect auth + flush to PTY wire.
            releaseDrop1.release()
            try await puller.expect(.daemonRestarting, "q restarting")
            let chunk1 = Data("queued-before-auth\n".utf8), chunk2 = Data("queued-during-auth\n".utf8)
            await attachment.write(chunk1, token: attachment.testToken(1))
            try await puller.expect(.input(.queued(totalBytes: chunk1.count)), "queued during restart")

            await attachment.reconnectNow()
            let pty2 = try await server.request(Self.ptyPath("tq2"), timeout: Self.waitLimit)
            try await registerTestPromptSource(client, epoch: epoch, sessionID: "s-q2", owner: owner)
            let reopenID = AirTTYPromptPresenter.Item.ID(epoch: epoch, promptID: "p-qreopen")
            try await sse.sendDirectedPrompt(try AttachmentWireFixture.ssePrompt(promptID: "p-qreopen", sessionID: "s-q2"))
            _ = try await recorder.waitUntil("reopen prompt shown") { $0.current == reopenID }

            await attachment.write(chunk2, token: attachment.testToken(1))
            try await puller.expect(.input(.queued(totalBytes: chunk1.count + chunk2.count)), "queued while auth shown")
            let reopenBefore = await server.requestCount(Self.promptPath("p-qreopen"))
            XCTAssertEqual(reopenBefore, 0)

            try await respondAndClose(client: client, sse: sse, recorder: recorder,
                                      promptID: "p-qreopen", sessionID: "s-q2", answer: .init(accepted: true, secret: "real-reopen-pw"))
            let reopenReq = try await server.request(Self.promptPath("p-qreopen"), timeout: Self.waitLimit)
            XCTAssertEqual(try Self.decodeAnswer(reopenReq).secret, "real-reopen-pw")

            releaseAuth2.release()
            let info2 = try await pullAttachedHead(puller, "q 2")
            XCTAssertTrue(info2.resumed)
            try await puller.expect(.input(.flushed(bytes: chunk1.count + chunk2.count)), "queued input flushed to PTY")
            let (frameType, framePayload) = try await pty2.readFrame(timeout: Self.waitLimit)
            XCTAssertEqual(frameType, AttachmentWireFixture.dataFrame)
            XCTAssertEqual(framePayload, chunk1 + chunk2)
            releaseExit2.release()
            try await puller.expect(.ended(exitCode: 0, error: nil), "q ended")

            let summary = await recorder.stop()
            XCTAssertEqual(summary.autoAppearances, [reopenID])
            XCTAssertEqual(summary.manualReviewAppearances, [liveID])
            let observed = await counts(server, [Self.promptPath("p-qlive"), Self.promptPath("p-qreopen")])
            XCTAssertEqual(observed, [1, 1])
        }
    }

    // Concurrent auto-recovery + manual reconnectNow using a TRUE pre-header ticket barrier:
    // verifies zero response bytes sent before release, exact old/new reconnect=0, ticket=2, and 0 duplicate presentation.
    func testRealSocketConcurrentRecoveryAndManualReconnectWithPreHeaderTicketBarrier() async throws {
        let server = ConnectionSocketScript()
        let ticket2Paused = ConnectionScriptGate(), releaseTicket2 = ConnectionScriptGate(), releaseAuth2 = ConnectionScriptGate()
        try await withSocketScriptCleanup(server: server, gates: [ticket2Paused, releaseTicket2, releaseAuth2]) { register in
            let owner = UUID(), epoch1 = "race-e1", epoch2 = "race-e2"
            await server.enqueue(scriptEvents, .stream(epoch: epoch1, try AttachmentWireFixture.sseSnapshot(epoch: epoch1)))
            await server.enqueue(scriptTicket, try AttachmentWireFixture.ticketReply(sessionID: "s-r1", ticket: "tr1"))
            await server.enqueue(Self.ptyPath("tr1"), .upgrade(try Self.head("pty-race"), steps: [.close]))

            await server.enqueue(scriptEvents, .stream(epoch: epoch2, try AttachmentWireFixture.sseSnapshot(epoch: epoch2)))
            let ticket2Body = try fixtureJSON("ticket.response.json", replacing: ["sessionId": "s-r2", "ticket": "tr2"])
            await server.enqueue(scriptTicket, .response(body: ticket2Body, beforeResponse: [.signal(ticket2Paused), .wait(releaseTicket2)]))
            let head2 = try Self.head("pty-race", resumed: true) + AttachmentWireFixture.exitControlFrame(0)
            await server.enqueue(Self.ptyPath("tr2"), .upgrade(Data(), steps: [.wait(releaseAuth2), .write(head2)]))
            await server.enqueue(Self.promptPath("p-race"), .response(status: "204 No Content"))

            let (client, recorder, attachment, puller) = try await startObservedAttachment(server: server, epoch: epoch1, owner: owner, register: register)
            _ = try await pullAttachedHead(puller, "r 1")
            try await puller.expect(.daemonRestarting, "r restarting")

            try await server.request(scriptEvents, index: 0, timeout: Self.waitLimit).close()
            try await ticket2Paused.wait("ticket #2 paused before HTTP status/headers", timeout: Self.waitLimit)

            // Zero response bytes written yet: upgrade #2 cannot start and concurrent reconnectNow must not issue reconnect/ticket.
            let pausedBefore = await counts(server, [Self.ptyPath("tr2")])
            XCTAssertEqual(pausedBefore, [0])
            await attachment.reconnectNow()
            let pausedAfter = await counts(server, [scriptTicket, Self.ptyPath("tr2"), Self.reconnectPath("s-r1"), Self.reconnectPath("s-r2")])
            XCTAssertEqual(pausedAfter, [2, 0, 0, 0])

            releaseTicket2.release()
            _ = try await server.request(Self.ptyPath("tr2"), timeout: Self.waitLimit)
            let sse2 = try await server.request(scriptEvents, index: 1, timeout: Self.waitLimit)
            try await sse2.waitForResponseComplete(timeout: Self.waitLimit)

            // Auto-recovery uses .background: prompt waits (0 auto-popups) even across same-epoch replay.
            try await registerTestPromptSource(client, epoch: epoch2, sessionID: "s-r2", owner: owner, source: .background)
            let raceID = AirTTYPromptPresenter.Item.ID(epoch: epoch2, promptID: "p-race")
            let raceJSON = try AttachmentWireFixture.ssePrompt(promptID: "p-race", sessionID: "s-r2")
            try await sse2.sendDirectedPrompt(raceJSON)
            _ = try await recorder.waitUntil("race prompt waiting") { $0.waiting == [raceID] }
            let replay2 = try AttachmentWireFixture.sseSnapshot(epoch: epoch2, seq: 2)
            await server.enqueue(scriptEvents, .stream(epoch: epoch2, replay2))
            sse2.close()
            let sse3 = try await server.request(scriptEvents, index: 2, timeout: Self.waitLimit)
            try await sse3.waitForResponseComplete(timeout: Self.waitLimit)
            try await sse3.sendDirectedPrompt(raceJSON)
            try await sse3.sendSSE("daemonStatus", "\(epoch2):3", Self.sseRevision(5))
            let afterReplay = try await recorder.waitUntil("race replay processed") { $0.link == .up(epoch: epoch2) && $0.daemonStatusRevision == 5 }
            XCTAssertNil(afterReplay.current)
            XCTAssertEqual(afterReplay.waiting, [raceID])

            let reviewed = await recorder.beginReview(owner: owner)
            XCTAssertEqual(reviewed, raceID)
            try await respondAndClose(client: client, sse: sse3, recorder: recorder,
                                      promptID: "p-race", sessionID: "s-r2", answer: .init(accepted: true, secret: "race-pw"))
            releaseAuth2.release()

            let info2 = try await pullAttachedHead(puller, "r 2")
            XCTAssertTrue(info2.resumed)
            try await puller.expect(.ended(exitCode: 0, error: nil), "r ended")

            let summary = await recorder.stop()
            XCTAssertTrue(summary.autoAppearances.isEmpty)
            XCTAssertTrue(summary.switches.isEmpty)
            XCTAssertEqual(summary.manualReviewAppearances, [raceID])
            let observed = await counts(server, [
                scriptHello, scriptTicket, Self.ptyPath("tr1"), Self.ptyPath("tr2"),
                Self.reconnectPath("s-r1"), Self.reconnectPath("s-r2"), Self.promptPath("p-race")
            ])
            XCTAssertEqual(observed, [2, 2, 1, 1, 0, 0, 1])
        }
    }

    // Auth cancel and non-retryable auth failure terminate cleanly with 0 recreate and 0 retry
    // on both initial open (with real prompt) and running-session recovery (hasEverAttached == true).
    func testRealSocketAuthCancelAndFailureStopWithoutRecreateOrRetry() async throws {
        for item in [(AirTTYConnectionErrorCode.cancelled, false, "cancelled"), (.authFailed, true, "answered")] {
            let server = ConnectionSocketScript(), releaseError = ConnectionScriptGate()
            try await withSocketScriptCleanup(server: server, gates: [releaseError]) { register in
                let epoch = "stop-\(item.0.rawValue)", promptID = "p-\(item.0.rawValue)"
                let failure = AirTTYConnError(code: item.0, message: "Stopped: \(item.0.rawValue)", retryable: false, stage: .auth)
                await server.enqueue(scriptEvents, .stream(epoch: epoch, try AttachmentWireFixture.sseSnapshot(epoch: epoch)))
                await server.enqueue(scriptTicket, try AttachmentWireFixture.ticketReply(sessionID: "s-\(epoch)", ticket: epoch))
                await server.enqueue(Self.ptyPath(epoch), .upgrade(Data(), steps: [.wait(releaseError), .write(try AttachmentWireFixture.errorControlFrame(failure))]))
                await server.enqueue(Self.promptPath(promptID), .response(status: "204 No Content"))

                let (client, recorder, _, puller) = try await startObservedAttachment(server: server, epoch: epoch, owner: nil, register: register)
                let sse = try await server.request(scriptEvents, index: 0, timeout: Self.waitLimit)
                _ = try await server.request(Self.ptyPath(epoch), timeout: Self.waitLimit)
                try await registerTestPromptSource(client, epoch: epoch, sessionID: "s-\(epoch)")
                let expectedID = AirTTYPromptPresenter.Item.ID(epoch: epoch, promptID: promptID)
                try await sse.sendDirectedPrompt(try AttachmentWireFixture.ssePrompt(promptID: promptID, sessionID: "s-\(epoch)"))
                _ = try await recorder.waitUntil("stop prompt shown") { $0.current == expectedID }
                try await respondAndClose(
                    client: client, sse: sse, recorder: recorder, promptID: promptID,
                    sessionID: "s-\(epoch)", answer: .init(accepted: item.1, secret: item.1 ? "wrong" : nil), reason: item.2
                )
                releaseError.release()

                try await puller.expect(.ended(exitCode: nil, error: failure), "ended \(item.0)")
                try await puller.expect(nil, "eof \(item.0)")
                let summary = await recorder.stop()
                XCTAssertEqual(summary.autoAppearances, [expectedID])
                let observed = await counts(server, [scriptHello, scriptTicket, Self.ptyPath(epoch), Self.promptPath(promptID)])
                XCTAssertEqual(observed, [1, 1, 1, 1])
            }
        }

        // Running-session recovery (hasEverAttached == true) encountering authFailed MUST NOT auto-recreate.
        let server = ConnectionSocketScript()
        try await withSocketScriptCleanup(server: server) { register in
            let epoch1 = "runfail-e1", epoch2 = "runfail-e2"
            let failure = AirTTYConnError(code: .authFailed, message: "Re-auth failed", retryable: false, stage: .auth)
            await server.enqueue(scriptEvents, .stream(epoch: epoch1, try AttachmentWireFixture.sseSnapshot(epoch: epoch1)))
            await server.enqueue(scriptTicket, try AttachmentWireFixture.ticketReply(sessionID: "s-rf1", ticket: "trf1"))
            await server.enqueue(Self.ptyPath("trf1"), .upgrade(try Self.head("pty-rf"), steps: [.close]))
            await server.enqueue(scriptEvents, .stream(epoch: epoch2, try AttachmentWireFixture.sseSnapshot(epoch: epoch2)))
            await server.enqueue(scriptTicket, try AttachmentWireFixture.ticketReply(sessionID: "s-rf2", ticket: "trf2"))
            await server.enqueue(Self.ptyPath("trf2"), .upgrade(try AttachmentWireFixture.errorControlFrame(failure)))

            let (_, recorder, _, puller) = try await startObservedAttachment(server: server, epoch: epoch1, owner: nil, register: register)
            _ = try await pullAttachedHead(puller, "rf 1")
            try await puller.expect(.daemonRestarting, "rf restarting")
            try await server.request(scriptEvents, index: 0, timeout: Self.waitLimit).close()
            try await puller.expect(.ended(exitCode: nil, error: failure), "rf ended")
            try await puller.expect(nil, "rf eof")
            let summary = await recorder.stop()
            XCTAssertTrue(summary.autoAppearances.isEmpty)
            let observed = await counts(server, [scriptHello, scriptTicket, Self.ptyPath("trf1"), Self.ptyPath("trf2")])
            XCTAssertEqual(observed, [2, 2, 1, 1])
        }
    }

    private func startObservedAttachment(
        server: ConnectionSocketScript, epoch: String, owner: UUID?,
        register: @escaping @Sendable (@escaping @Sendable () async -> Void) -> Void
    ) async throws -> (ConnectionClient, PromptPresentationRecorder, AirTTYTerminalAttachment, TerminalEventPuller) {
        let client = ConnectionClient(transport: server), recorder = PromptPresentationRecorder()
        await recorder.start(observing: client)
        register { _ = await recorder.stop() }
        _ = try await recorder.waitUntil("\(epoch) up") { $0.link == .up(epoch: epoch) }
        let attachment = AirTTYTerminalAttachment(
            service: client, target: connectionTestTarget, size: connectionTestSize,
            term: "xterm", requestContext: .init(source: .foreground, owner: owner)
        )
        register { await attachment.close() }
        let puller = TerminalEventPuller(attachment.events)
        await attachment.start(.new)
        return (client, recorder, attachment, puller)
    }

    private func respondAndClose(
        client: ConnectionClient, sse: ConnectionScriptRequest, recorder: PromptPresentationRecorder,
        promptID: String, sessionID: String, answer: AirTTYPromptAnswer, reason: String = "answered"
    ) async throws {
        try await client.respond(promptID: promptID, answer)
        try await sse.sendDirectedPrompt(try AttachmentWireFixture.ssePromptClosed(promptID: promptID, sessionID: sessionID, reason: reason), closed: true)
        _ = try await recorder.waitUntil("\(promptID) cleared") { $0.current == nil && $0.waiting.isEmpty }
    }

    private func pullAttachedHead(_ puller: TerminalEventPuller, _ label: String) async throws -> AirTTYTerminalAttachedInfo {
        guard case .attached(let info) = try await puller.next("\(label) attached") else {
            throw ConnectionTestFailure.request("expected attached for \(label)")
        }
        _ = try await puller.next("\(label) ctrl")
        _ = try await puller.next("\(label) replayEnd")
        return info
    }

    private func counts(_ server: ConnectionSocketScript, _ keys: [String]) async -> [Int] {
        var result: [Int] = []
        for key in keys { result.append(await server.requestCount(key)) }
        return result
    }

    private static func ptyPath(_ ticket: String) -> String { "GET /v1/conn/stream/pty?ticket=\(ticket)" }
    private static func promptPath(_ id: String) -> String { "POST /v1/conn/prompts/\(id)" }
    private static func reconnectPath(_ sessionID: String) -> String { "POST /v1/conn/sessions/\(sessionID)/reconnect" }
    private static func sseRevision(_ value: UInt64) -> Data { Data(#"{"revision":\#(value)}"#.utf8) }
    private static func head(_ ptyID: String, resumed: Bool = false, offset: UInt64 = 0) throws -> Data {
        try AttachmentWireFixture.sessionFrame(ptySessionID: ptyID, resumed: resumed, replayFrom: offset, replayUntil: offset)
            + AttachmentWireFixture.routeFrame()
    }
    private static func decodeAnswer(_ request: ConnectionScriptRequest) throws -> AirTTYPromptAnswer {
        try AirTTYConnectionJSON.makeDecoder().decode(AirTTYPromptAnswer.self, from: request.body)
    }
}
