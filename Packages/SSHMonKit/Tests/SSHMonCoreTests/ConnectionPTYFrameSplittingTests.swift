import Foundation
import SSHMonTestSupport
import XCTest
@testable import SSHMonCore

@MainActor
final class ConnectionPTYFrameSplittingTests: XCTestCase {
    private static let controllerState = AirTTYPTYControlState(
        role: .controller, writeMode: "exclusive", controllerDeviceName: "Mac"
    )

    func testOutputGenerationStampingNeverGuessesFromShellReplaced() async throws {
        try await withAttachmentServer { server in
            await server.enqueue(scriptEvents, .stream(epoch: "gen-stamp"))
            await server.enqueue(scriptTicket, .response(body: try wireFixture("ticket.response.json")))
            let session = try AirTTYConnectionJSON.makeEncoder().encode(AirTTYPTYSessionControlMessage(
                ptySessionId: "pty-session-example", resumed: false, replayFrom: 0, replayUntil: 0,
                shellGeneration: 1, control: Self.controllerState, accessScope: .owner
            ))
            let allowExit = ConnectionScriptGate()
            defer { allowExit.release() }
            let payload = streamFrame(8, session)
                + streamFrame(8, try wireFixture("stream.pty.route.json"))
                + streamFrame(8, try AirTTYConnectionJSON.makeEncoder().encode(AirTTYPTYOutputGenerationControlMessage(shellGeneration: 1, atOffset: 0)))
                + (try AttachmentWireFixture.outputSizeFrame(80, 24, atOffset: 0))
                // Priority shellReplaced arrives BEFORE gen-1 backlog bytes drain.
                + streamFrame(8, try wireFixture("p2/pty.control.shellReplaced.json"))
                + streamFrame(1, Data("old".utf8))
                + streamFrame(8, try AirTTYConnectionJSON.makeEncoder().encode(AirTTYPTYOutputGenerationControlMessage(shellGeneration: 2, atOffset: 3)))
                + streamFrame(1, Data("new".utf8))
            await server.enqueue(scriptUpgrade("pty"), .upgrade(
                payload, steps: [.wait(allowExit), .write(streamFrame(3, Data(#"{"exitCode":0}"#.utf8)))]
            ))

            let attachment = AirTTYTerminalAttachment(
                service: ConnectionClient(transport: server), target: connectionTestTarget,
                size: connectionTestSize, term: "xterm", requestContext: .init(source: .background)
            )
            let puller = TerminalEventPuller(attachment.events)
            await attachment.start(.new)
            _ = try await puller.next("attached")
            try await puller.expect(.controlChanged(Self.controllerState), "controlChanged")
            try await puller.expect(.replayEnded(at: 0), "replayEnded")
            try await puller.expect(.outputSize(cols: 80, rows: 24, atOffset: 0), "outputSize")
            try await puller.expect(.shellReplaced(generation: 2), "shellReplaced 2")
            try await puller.expect(.output(.init(bytes: Data("old".utf8), kind: .live, offsets: 0..<3, shellGeneration: 1)), "old gen 1")
            try await puller.expect(.output(.init(bytes: Data("new".utf8), kind: .live, offsets: 3..<6, shellGeneration: 2)), "new gen 2")

            let peer = try await server.request(scriptUpgrade("pty"), timeout: .seconds(5))
            let ackFrame = try await withAirTTYTestDeadline("ackShellGeneration on wire", unblock: { peer.close() }) {
                try await peer.readFrame()
            }
            XCTAssertEqual(ackFrame.0, AirTTYPTYFrame.control)
            XCTAssertEqual(try AirTTYConnectionJSON.makeDecoder().decode(AirTTYPTYAckShellGenerationControlMessage.self, from: ackFrame.1), .init(shellGeneration: 2))

            allowExit.release()
            try await puller.expect(.ended(exitCode: 0, error: nil), "ended")
            try await puller.expect(nil, "eof")
        }
    }

    func testMidFrameGenerationReplayAndRecoveryCombinedSplit() throws {
        let session = AirTTYPTYSessionControlMessage(
            ptySessionId: "pty-1", resumed: true, replayFrom: 50, replayUntil: 105,
            shellGeneration: 2, control: Self.controllerState, accessScope: .owner
        )
        var splitter = try AirTTYPTYFrameSplitter(session: session)
        let gapEvents = try splitter.applyOverflowReset(baseOffset: 100, recoveryBytes: 2)
        XCTAssertEqual(gapEvents, [.streamGap(resumeAt: 100)])
        try splitter.applyOutputGeneration(.init(shellGeneration: 1, atOffset: 100))
        try splitter.applyOutputGeneration(.init(shellGeneration: 2, atOffset: 103))
        XCTAssertEqual(
            try splitter.applyOutputSize(.init(cols: 80, rows: 24, atOffset: 100)),
            [.outputSize(cols: 80, rows: 24, atOffset: 100)]
        )

        let events = try splitter.splitData(Data("RR1234567".utf8))
        XCTAssertEqual(events, [
            .output(.init(bytes: Data("RR".utf8), kind: .synthetic, offsets: 100..<100, shellGeneration: 1)),
            .output(.init(bytes: Data("123".utf8), kind: .replay, offsets: 100..<103, shellGeneration: 1)),
            .output(.init(bytes: Data("45".utf8), kind: .replay, offsets: 103..<105, shellGeneration: 2)),
            .replayEnded(at: 105),
            .output(.init(bytes: Data("67".utf8), kind: .live, offsets: 105..<107, shellGeneration: 2))
        ])
    }

    func testOneMiBFrameSplitsIntoAtMost64KiBSegmentsAcrossReplayBoundary() async throws {
        let server = ConnectionSocketScript()
        await server.enqueue(scriptEvents, .stream(epoch: "one-mib"))
        await server.enqueue(scriptTicket, .response(body: try wireFixture("ticket.response.json")))
        let totalSize = 1024 * 1024
        let replayUntil: UInt64 = 100_000
        let bigPayload = Data((0..<totalSize).map { UInt8($0 & 0xFF) })
        let session = try AirTTYConnectionJSON.makeEncoder().encode(AirTTYPTYSessionControlMessage(
            ptySessionId: "pty-big", resumed: true,
            replayFrom: 0, replayUntil: replayUntil, shellGeneration: 1,
            control: Self.controllerState, accessScope: .owner
        ))
        let wirePayload = streamFrame(8, session)
            + streamFrame(8, try wireFixture("stream.pty.route.json"))
            + streamFrame(8, try AirTTYConnectionJSON.makeEncoder().encode(
                AirTTYPTYOutputGenerationControlMessage(shellGeneration: 1, atOffset: 0)
            ))
            + (try AttachmentWireFixture.outputSizeFrame(80, 24, atOffset: 0))
            + streamFrame(1, bigPayload)
            + streamFrame(3, Data(#"{"exitCode":0}"#.utf8))
        await server.enqueue(scriptUpgrade("pty"), .upgrade(wirePayload))

        let attachment = AirTTYTerminalAttachment(
            service: ConnectionClient(transport: server), target: connectionTestTarget,
            size: connectionTestSize, term: "xterm", requestContext: .init(source: .background)
        )
        await attachment.start(.new)
        let events = try await withAirTTYTestDeadline("1 MiB frame split delivery") {
            var collected: [AirTTYTerminalEvent] = []
            for await event in attachment.events { collected.append(event) }
            return collected
        }

        var reassembled = Data()
        var expectedOffset: UInt64 = 0
        var replayEndedOffsets: [UInt64] = []
        var maxSegmentBytes = 0
        for event in events {
            switch event {
            case .output(let segment):
                XCTAssertLessThanOrEqual(segment.bytes.count, 64 * 1024)
                maxSegmentBytes = max(maxSegmentBytes, segment.bytes.count)
                XCTAssertEqual(segment.offsets.lowerBound, expectedOffset)
                XCTAssertEqual(segment.offsets.count, segment.bytes.count)
                if expectedOffset < replayUntil {
                    XCTAssertEqual(segment.kind, .replay)
                    XCTAssertLessThanOrEqual(segment.offsets.upperBound, replayUntil)
                } else {
                    XCTAssertEqual(segment.kind, .live)
                }
                expectedOffset = segment.offsets.upperBound
                reassembled.append(segment.bytes)
            case .replayEnded(let at):
                XCTAssertEqual(at, expectedOffset)
                replayEndedOffsets.append(at)
            case .attached, .controlChanged, .outputSize, .ended(exitCode: 0, error: nil):
                break
            case .streamGap, .shellReplaced, .routeChanged, .controlDenied,
                 .reconnecting, .reconnected, .input, .daemonRestarting, .reconnectFailed, .replayLegChanged, .ended:
                XCTFail("Unexpected event during 1 MiB split: \(event)")
            }
        }
        XCTAssertEqual(maxSegmentBytes, 64 * 1024)
        XCTAssertEqual(replayEndedOffsets, [replayUntil])
        XCTAssertEqual(expectedOffset, UInt64(totalSize))
        XCTAssertEqual(reassembled, bigPayload)
        await server.stop()
    }

    func testControlDeniedUpdatedRoleEmitsControlChangedBeforeControlDenied() async throws {
        let server = ConnectionSocketScript()
        await server.enqueue(scriptEvents, .stream(epoch: "ctrl-denied"))
        await server.enqueue(scriptTicket, .response(body: try wireFixture("ticket.response.json")))
        let session = try AirTTYConnectionJSON.makeEncoder().encode(AirTTYPTYSessionControlMessage(
            ptySessionId: "pty-ctrl", resumed: false,
            replayFrom: 0, replayUntil: 0, shellGeneration: 1,
            control: Self.controllerState, accessScope: .owner
        ))
        let deniedWithUpdate = Data(#"{"type":"control_denied","yourRole":"observer","writeMode":"exclusive","controllerDeviceName":"Other Mac","reason":"control held elsewhere"}"#.utf8)
        let deniedSameRole = Data(#"{"type":"control_denied","yourRole":"observer","writeMode":"exclusive","controllerDeviceName":"Other Mac","reason":"still observer"}"#.utf8)
        let frames = streamFrame(8, session)
            + streamFrame(8, try wireFixture("stream.pty.route.json"))
            + streamFrame(8, deniedWithUpdate)
            + streamFrame(8, deniedSameRole)
            + streamFrame(3, Data(#"{"exitCode":0}"#.utf8))
        await server.enqueue(scriptUpgrade("pty"), .upgrade(frames))

        let attachment = AirTTYTerminalAttachment(
            service: ConnectionClient(transport: server), target: connectionTestTarget,
            size: connectionTestSize, term: "xterm", requestContext: .init(source: .background)
        )
        await attachment.start(.new)
        let events = try await withAirTTYTestDeadline("controlDenied ordering") {
            var collected: [AirTTYTerminalEvent] = []
            for await event in attachment.events { collected.append(event) }
            return collected
        }
        let expectedObserver = AirTTYPTYControlState(
            role: .observer, writeMode: "exclusive", controllerDeviceName: "Other Mac"
        )
        XCTAssertEqual(Array(events.dropFirst()), [
            .controlChanged(Self.controllerState),
            .replayEnded(at: 0),
            .controlChanged(expectedObserver),
            .controlDenied(reason: "control held elsewhere"),
            .controlDenied(reason: "still observer"),
            .ended(exitCode: 0, error: nil)
        ])
        await server.stop()
    }

    func testInputDroppedMappedOnceInWireOrderWithoutDoubleDelivery() async throws {
        let server = ConnectionSocketScript()
        await server.enqueue(scriptEvents, .stream(epoch: "input-dropped"))
        await server.enqueue(scriptTicket, .response(body: try wireFixture("ticket.response.json")))
        let session = try AirTTYConnectionJSON.makeEncoder().encode(AirTTYPTYSessionControlMessage(
            ptySessionId: "pty-drop", resumed: false,
            replayFrom: 0, replayUntil: 0, shellGeneration: 1,
            control: Self.controllerState, accessScope: .owner
        ))
        let frames = streamFrame(8, session)
            + streamFrame(8, try wireFixture("stream.pty.route.json"))
            + streamFrame(8, try AirTTYConnectionJSON.makeEncoder().encode(
                AirTTYPTYOutputGenerationControlMessage(shellGeneration: 1, atOffset: 0)
            ))
            + (try AttachmentWireFixture.outputSizeFrame(80, 24, atOffset: 0))
            + streamFrame(1, Data("a".utf8))
            + streamFrame(8, try wireFixture("p2/pty.control.inputDropped.json"))
            + streamFrame(1, Data("b".utf8))
            + streamFrame(3, Data(#"{"exitCode":0}"#.utf8))
        await server.enqueue(scriptUpgrade("pty"), .upgrade(frames))

        let attachment = AirTTYTerminalAttachment(
            service: ConnectionClient(transport: server), target: connectionTestTarget,
            size: connectionTestSize, term: "xterm", requestContext: .init(source: .background)
        )
        await attachment.start(.new)
        let events = try await withAirTTYTestDeadline("inputDropped single ordered delivery") {
            var collected: [AirTTYTerminalEvent] = []
            for await event in attachment.events { collected.append(event) }
            return collected
        }
        XCTAssertEqual(Array(events.dropFirst()), [
            .controlChanged(Self.controllerState),
            .replayEnded(at: 0),
            .outputSize(cols: 80, rows: 24, atOffset: 0),
            .output(.init(bytes: Data("a".utf8), kind: .live, offsets: 0..<1, shellGeneration: 1)),
            .input(.discarded(bytes: 7)),
            .output(.init(bytes: Data("b".utf8), kind: .live, offsets: 1..<2, shellGeneration: 1)),
            .ended(exitCode: 0, error: nil)
        ])
        await server.stop()
    }

    func testLazyOutputProjectionMutuallyExclusiveWithOrderedEvents() async throws {
        for claimOrderedFirst in [true, false] {
            let server = ConnectionSocketScript()
            await server.enqueue(scriptEvents, .stream(epoch: "mutex"))
            await server.enqueue(scriptTicket, .response(body: try wireFixture("ticket.response.json")))
            let session = try AirTTYConnectionJSON.makeEncoder().encode(AirTTYPTYSessionControlMessage(
                ptySessionId: "pty-mutex", resumed: false,
                replayFrom: 0, replayUntil: 0, shellGeneration: 1,
                control: Self.controllerState, accessScope: .owner
            ))
            let frames = streamFrame(8, session)
                + streamFrame(8, try wireFixture("stream.pty.route.json"))
                + streamFrame(8, try AirTTYConnectionJSON.makeEncoder().encode(
                    AirTTYPTYOutputGenerationControlMessage(shellGeneration: 1, atOffset: 0)
                ))
                + (try AttachmentWireFixture.outputSizeFrame(80, 24, atOffset: 0))
                + streamFrame(1, Data("hello".utf8))
                + streamFrame(3, Data(#"{"exitCode":0}"#.utf8))
            await server.enqueue(scriptUpgrade("pty"), .upgrade(frames))

            let client = ConnectionClient(transport: server)
            let opened = try await client.openPTY(
                connectionTestTarget, size: connectionTestSize, term: "xterm",
                requestContext: .init(source: .background)
            )
            let pty = try XCTUnwrap(opened as? AirTTYClientPTY)

            if claimOrderedFirst {
                let ordered = pty.orderedEvents
                let raw = pty.output
                var rawBytes = Data()
                for await chunk in raw { rawBytes.append(chunk) }
                XCTAssertTrue(rawBytes.isEmpty, "Secondary raw projection must not consume from ordered stream")
                var received: [AirTTYTerminalEvent] = []
                for await event in ordered { received.append(event) }
                XCTAssertEqual(received, [
                    .outputSize(cols: 80, rows: 24, atOffset: 0),
                    .output(.init(bytes: Data("hello".utf8), kind: .live, offsets: 0..<5, shellGeneration: 1))
                ])
            } else {
                let raw = pty.output
                let ordered = pty.orderedEvents
                var secondary: [AirTTYTerminalEvent] = []
                for await event in ordered { secondary.append(event) }
                XCTAssertTrue(secondary.isEmpty, "Secondary ordered stream must not consume from raw projection")
                var rawBytes = Data()
                for await chunk in raw { rawBytes.append(chunk) }
                XCTAssertEqual(rawBytes, Data("hello".utf8))
            }
            let exitCode = try await pty.waitExit()
            XCTAssertEqual(exitCode, 0)
            await server.stop()
        }
    }

    func testDirectOpenPTYUnwritableObserverDiscardsQueuedInputWithoutFlushing() async throws {
        let server = ConnectionSocketScript()
        await server.enqueue(scriptEvents, .stream(epoch: "obs-direct"))
        let controllerSession = try AirTTYConnectionJSON.makeEncoder().encode(AirTTYPTYSessionControlMessage(
            ptySessionId: "pty-obs", resumed: false, replayFrom: 0, replayUntil: 0,
            shellGeneration: 1, control: Self.controllerState, accessScope: .owner
        ))
        let observerSession = try AirTTYConnectionJSON.makeEncoder().encode(AirTTYPTYSessionControlMessage(
            ptySessionId: "pty-obs", resumed: true, replayFrom: 0, replayUntil: 0,
            shellGeneration: 1,
            control: .init(role: .observer, writeMode: "exclusive", controllerDeviceName: "Other"),
            accessScope: .owner
        ))
        let route = streamFrame(8, try wireFixture("stream.pty.route.json"))
        for session in [controllerSession, observerSession] {
            await server.enqueue(scriptTicket, .response(body: try wireFixture("ticket.response.json")))
            await server.enqueue(scriptUpgrade("pty"), .upgrade(streamFrame(8, session) + route))
        }
        let client = ConnectionClient(transport: server)
        let first = try await client.openPTY(
            connectionTestTarget, size: connectionTestSize, term: "xterm",
            requestContext: .init(source: .background)
        )
        let offset = await first.detach()
        let pending = Data("blocked".utf8)
        try await first.write(pending)
        var oldNotices = first.inputEvents.makeAsyncIterator()
        let queued = await oldNotices.next(isolation: MainActor.shared)
        XCTAssertEqual(queued, .queued(totalBytes: pending.count))

        let resumed = try await client.openPTY(
            connectionTestTarget, size: connectionTestSize, term: "xterm",
            resume: .init(ptySessionID: "pty-obs", resumeOffset: offset),
            requestContext: .init(source: .background)
        )
        let discarded = await oldNotices.next(isolation: MainActor.shared)
        XCTAssertEqual(discarded, .discarded(bytes: pending.count))
        let ended = await oldNotices.next(isolation: MainActor.shared)
        XCTAssertNil(ended)

        let peer = try await server.request(scriptUpgrade("pty"), index: 1)
        await resumed.close()
        let frame = try await withAirTTYTestDeadline("Observer must receive only close frame", unblock: { peer.close() }) {
            try await peer.readFrame()
        }
        XCTAssertEqual(frame.0, AirTTYPTYFrame.close)
        await server.stop()
    }

    func testOutputGenerationPendingBoundariesEnforceCountSpanAndBudgetConstant() async throws {
        // O2: splitter segment limit must share AirTTYStreamBudget.maxOutputSegmentBytes.
        XCTAssertEqual(AirTTYPTYFrameSplitter.maxOutputChunkBytes, AirTTYStreamBudget.maxOutputSegmentBytes)

        let session = AirTTYPTYSessionControlMessage(
            ptySessionId: "pty-m2", resumed: false, replayFrom: 0, replayUntil: 0,
            shellGeneration: 1, control: Self.controllerState, accessScope: .owner
        )
        var splitter = try AirTTYPTYFrameSplitter(session: session)
        try splitter.applyOutputGeneration(.init(shellGeneration: 1, atOffset: 0))
        _ = try splitter.applyOutputSize(.init(cols: 80, rows: 24, atOffset: 0))

        // Fill up to maxPendingGenerationBoundaries distinct future boundaries.
        let limit = AirTTYPTYFrameSplitter.maxPendingGenerationBoundaries
        for idx in 1...limit {
            try splitter.applyOutputGeneration(.init(shellGeneration: UInt64(idx + 1), atOffset: UInt64(idx)))
        }
        // Replacing the last future boundary at the SAME offset must NOT inflate pending count.
        try splitter.applyOutputGeneration(.init(shellGeneration: UInt64(limit + 10), atOffset: UInt64(limit)))

        // One additional distinct future boundary must fail as a non-retryable protocol error.
        XCTAssertThrowsError(
            try splitter.applyOutputGeneration(.init(shellGeneration: UInt64(limit + 11), atOffset: UInt64(limit + 1)))
        ) { error in
            let conn = error as? AirTTYConnError
            XCTAssertEqual(conn?.code, .internal)
            XCTAssertEqual(conn?.stage, .channel)
            XCTAssertEqual(conn?.retryable, false)
        }

        // Excessive offset span ahead of current offset must also fail as non-retryable protocol error.
        var spanSplitter = try AirTTYPTYFrameSplitter(session: session)
        let tooFar = AirTTYPTYFrameSplitter.maxPendingGenerationSpanBytes + 1
        XCTAssertThrowsError(
            try spanSplitter.applyOutputGeneration(.init(shellGeneration: 2, atOffset: tooFar))
        ) { error in
            let conn = error as? AirTTYConnError
            XCTAssertEqual(conn?.code, .internal)
            XCTAssertEqual(conn?.stage, .channel)
            XCTAssertEqual(conn?.retryable, false)
        }

        // Verify excessive future boundaries terminate a real socket PTY stream with protocol error.
        let server = ConnectionSocketScript()
        await server.enqueue(scriptEvents, .stream(epoch: "m2-wire"))
        await server.enqueue(scriptTicket, .response(body: try wireFixture("ticket.response.json")))
        var wire = streamFrame(8, try AirTTYConnectionJSON.makeEncoder().encode(session))
            + streamFrame(8, try wireFixture("stream.pty.route.json"))
        for idx in 1...(limit + 1) {
            wire += streamFrame(8, try AirTTYConnectionJSON.makeEncoder().encode(
                AirTTYPTYOutputGenerationControlMessage(shellGeneration: UInt64(idx + 1), atOffset: UInt64(idx))
            ))
        }
        await server.enqueue(scriptUpgrade("pty"), .upgrade(wire))
        let attachment = AirTTYTerminalAttachment(
            service: ConnectionClient(transport: server), target: connectionTestTarget,
            size: connectionTestSize, term: "xterm", requestContext: .init(source: .background)
        )
        await attachment.start(.new)
        do {
            let events = try await withAirTTYTestDeadline("M2 protocol error on wire") {
                var collected: [AirTTYTerminalEvent] = []
                for await event in attachment.events { collected.append(event) }
                return collected
            }
            guard case .ended(exitCode: nil, error: let failure) = events.last else {
                await server.stop()
                return XCTFail("Expected protocol error termination for excessive future boundaries")
            }
            XCTAssertEqual(failure?.code, .internal)
            XCTAssertEqual(failure?.stage, .channel)
            XCTAssertEqual(failure?.retryable, false)
            await server.stop()
        } catch {
            await attachment.detach()
            await server.stop()
            throw error
        }
    }

    func testOutputGenerationCursorCompactionAcrossManyBoundaries() throws {
        let session = AirTTYPTYSessionControlMessage(
            ptySessionId: "pty-cursor", resumed: false, replayFrom: 0, replayUntil: 0,
            shellGeneration: 1, control: Self.controllerState, accessScope: .owner
        )
        var splitter = try AirTTYPTYFrameSplitter(session: session)
        try splitter.applyOutputGeneration(.init(shellGeneration: 1, atOffset: 0))
        _ = try splitter.applyOutputSize(.init(cols: 80, rows: 24, atOffset: 0))

        // Consume 120 sequential boundaries in batches to exercise cursor advancement & compaction.
        var nextOffset: UInt64 = 0
        var nextGen: UInt64 = 1
        var segments: [AirTTYTerminalOutput] = []
        for _ in 0..<3 {
            let batchCount = 40
            for offsetStep in 1..<batchCount {
                try splitter.applyOutputGeneration(
                    .init(shellGeneration: nextGen + UInt64(offsetStep), atOffset: nextOffset + UInt64(offsetStep * 2))
                )
            }
            // Also register the first boundary of the next batch if not on last batch.
            try splitter.applyOutputGeneration(
                .init(shellGeneration: nextGen + UInt64(batchCount), atOffset: nextOffset + UInt64(batchCount * 2))
            )
            let chunk = Data(repeating: 0x61, count: batchCount * 2)
            let events = try splitter.splitData(chunk)
            for event in events {
                guard case .output(let seg) = event else { return XCTFail("Unexpected event \(event)") }
                segments.append(seg)
            }
            nextOffset += UInt64(batchCount * 2)
            nextGen += UInt64(batchCount)
        }
        XCTAssertEqual(segments.count, 120)
        for (idx, seg) in segments.enumerated() {
            let start = UInt64(idx * 2)
            XCTAssertEqual(seg.offsets, start..<(start + 2))
            XCTAssertEqual(seg.shellGeneration, UInt64(idx + 1))
            XCTAssertEqual(seg.kind, .live)
        }
    }

    func testControlLeasePropagationDemotionAndObserverRejection() throws {
        let initial = AirTTYPTYControlState(
            role: .controller, writeMode: "exclusive", controllerDeviceName: "Mac", controlLease: "lease-1"
        )
        let session = AirTTYPTYSessionControlMessage(ptySessionId: "pty-lease", resumed: false, replayFrom: 0, replayUntil: 0, shellGeneration: 1, control: initial, accessScope: .owner)
        var splitter = try AirTTYPTYFrameSplitter(session: session)
        let decoder = AirTTYConnectionJSON.makeDecoder()

        let promoted = try decoder.decode(AirTTYPTYControlPayload.self, from: Data(
            #"{"type":"presence_update","yourRole":"controller","writeMode":"shared","controllerDeviceName":"Mac","controlLease":"lease-2"}"#.utf8
        ))
        XCTAssertEqual(try splitter.applyPresenceUpdate(promoted), [
            .controlChanged(.init(role: .controller, writeMode: "shared", controllerDeviceName: "Mac", controlLease: "lease-2"))
        ])

        let demoted = try decoder.decode(AirTTYPTYControlPayload.self, from: Data(
            #"{"type":"control_denied","yourRole":"observer","writeMode":"exclusive","controllerDeviceName":"Other","reason":"lost"}"#.utf8
        ))
        XCTAssertEqual(try splitter.applyControlDenied(demoted), [
            .controlChanged(.init(role: .observer, writeMode: "exclusive", controllerDeviceName: "Other", controlLease: nil)),
            .controlDenied(reason: "lost", kind: .write)
        ])
        XCTAssertNil(splitter.controlState.controlLease)

        let illegalObserverLease = try decoder.decode(AirTTYPTYControlPayload.self, from: Data(
            #"{"type":"presence_update","yourRole":"observer","writeMode":"exclusive","controlLease":"bad"}"#.utf8
        ))
        XCTAssertThrowsError(try splitter.applyPresenceUpdate(illegalObserverLease)) { error in
            let conn = error as? AirTTYConnError
            XCTAssertEqual(conn?.code, .internal); XCTAssertEqual(conn?.retryable, false)
        }
    }
}
