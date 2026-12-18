import Foundation
import SSHMonTestSupport
import XCTest
@testable import SSHMonCore

/// Real-socket tests covering P2-00 §2 Clauses 5 & 10:
/// cross-handle resume `attachIntent` + `controlLease`, fail-closed observer preservation,
/// demotion & undelivered-demotion handling, Q44 recreate lease clearing, and capability checks before side effects.
final class AirTTYTerminalAttachmentClause5RoleTests: XCTestCase {
    // Confirmed controller with lease sends `.auto` + `controlLease`; without lease fails closed to `.observe`.
    func testClause5ConfirmedControllerWithLeaseUsesAutoAndWithoutLeaseFailsClosedToObserve() async throws {
        for (initialLease, expectedIntent, expectedLease) in [
            ("lease-ctrl-1" as String?, AirTTYPTYAttachIntent.auto, "lease-ctrl-1" as String?),
            (nil as String?, AirTTYPTYAttachIntent.observe, nil as String?)
        ] {
            try await withAttachmentServer { server in
                let tag = initialLease == nil ? "nolease" : "lease"
                let epoch1 = "c5-\(tag)-1"; let epoch2 = "c5-\(tag)-2"
                await server.enqueue(scriptEvents, .stream(epoch: epoch1, try AttachmentWireFixture.sseSnapshot(epoch: epoch1)))
                await server.enqueue(scriptTicket, try AttachmentWireFixture.ticketReply(sessionID: "s1-\(tag)", ticket: "t1-\(tag)"))
                let head1 = try AttachmentWireFixture.sessionFrame(
                    ptySessionID: "pty-\(tag)", resumed: false, replayFrom: 0, replayUntil: 0,
                    role: "controller", writeMode: "exclusive", controllerDeviceName: "MyMac", controlLease: initialLease
                ) + AttachmentWireFixture.routeFrame()
                await server.enqueue("GET /v1/conn/stream/pty?ticket=t1-\(tag)", .upgrade(head1, steps: [.close]))

                await server.enqueue(scriptEvents, .stream(epoch: epoch2, try AttachmentWireFixture.sseSnapshot(epoch: epoch2)))
                await server.enqueue(scriptTicket, try AttachmentWireFixture.ticketReply(sessionID: "s2-\(tag)", ticket: "t2-\(tag)"))
                let nextRole = expectedIntent == .auto ? "controller" : "observer"
                let head2 = try AttachmentWireFixture.sessionFrame(
                    ptySessionID: "pty-\(tag)", resumed: true, replayFrom: 0, replayUntil: 0,
                    role: nextRole, writeMode: "exclusive", controllerDeviceName: expectedIntent == .auto ? "MyMac" : nil,
                    controlLease: expectedLease
                ) + AttachmentWireFixture.routeFrame() + AttachmentWireFixture.exitControlFrame(0)
                await server.enqueue("GET /v1/conn/stream/pty?ticket=t2-\(tag)", .upgrade(head2))

                let client = ConnectionClient(transport: server)
                try await AttachmentWireFixture.waitForLinkUp(client, epoch: epoch1)
                let attachment = AirTTYTerminalAttachment(
                    service: client, target: connectionTestTarget, size: connectionTestSize,
                    term: "xterm", requestContext: .init(source: .background)
                )
                let puller = TerminalEventPuller(attachment.events)
                await attachment.start(.new)

                _ = try await puller.next("att1"); _ = try await puller.next("ctrl1"); _ = try await puller.next("end1")
                try await puller.expect(.daemonRestarting, "restarting")
                try await server.request(scriptEvents, index: 0, timeout: .seconds(5)).close()

                _ = try await puller.next("att2")
                try await puller.expect(
                    .controlChanged(.init(
                        role: expectedIntent == .auto ? .controller : .observer,
                        writeMode: "exclusive",
                        controllerDeviceName: expectedIntent == .auto ? "MyMac" : nil,
                        controlLease: expectedLease
                    )),
                    "ctrl2 \(tag)"
                )
                try await puller.expect(.replayEnded(at: 0), "end2")
                try await puller.expect(.ended(exitCode: 0, error: nil), "ended")

                let resumeReq = try AttachmentWireFixture.decodeTicket(try await server.request(scriptTicket, index: 1, timeout: .seconds(5)))
                XCTAssertEqual(resumeReq.pty?.resume, AirTTYPTYResume(
                    ptySessionID: "pty-\(tag)", resumeOffset: 0,
                    attachIntent: expectedIntent, controlLease: expectedLease
                ))
            }
        }
    }

    // Observer (even after controller leaves) AND demoted controller (via presence_update or control_denied)
    // ALWAYS resume with `.observe` and `controlLease == nil`, never auto-promoting.
    func testClause5ObserverAfterControllerLeavesAndDemotedControllerAlwaysResumeObserve() async throws {
        for mode in ["observer_controller_left", "demoted_presence", "demoted_control_denied"] {
            try await withAttachmentServer { server in
                let epoch1 = "c5-\(mode)-1"; let epoch2 = "c5-\(mode)-2"
                await server.enqueue(scriptEvents, .stream(epoch: epoch1, try AttachmentWireFixture.sseSnapshot(epoch: epoch1)))
                await server.enqueue(scriptTicket, try AttachmentWireFixture.ticketReply(sessionID: "s1-\(mode)", ticket: "t1"))

                var wire1: Data
                if mode == "observer_controller_left" {
                    wire1 = try AttachmentWireFixture.sessionFrame(
                        ptySessionID: "pty-\(mode)", resumed: false, replayFrom: 0, replayUntil: 0,
                        role: "observer", writeMode: "exclusive", controllerDeviceName: "OtherMac", controlLease: nil
                    ) + AttachmentWireFixture.routeFrame()
                        + AttachmentWireFixture.presenceFrame(yourRole: "observer", writeMode: "exclusive", controllerDeviceName: nil)
                } else {
                    wire1 = try AttachmentWireFixture.sessionFrame(
                        ptySessionID: "pty-\(mode)", resumed: false, replayFrom: 0, replayUntil: 0,
                        role: "controller", writeMode: "exclusive", controllerDeviceName: "MyMac", controlLease: "lease-demote"
                    ) + AttachmentWireFixture.routeFrame()
                    if mode == "demoted_presence" {
                        wire1.append(try AttachmentWireFixture.presenceFrame(
                            yourRole: "observer", writeMode: "exclusive", controllerDeviceName: "OtherMac"
                        ))
                    } else {
                        wire1.append(try AttachmentWireFixture.controlDeniedFrame(
                            reason: "demoted", yourRole: "observer", writeMode: "exclusive", controllerDeviceName: "OtherMac"
                        ))
                    }
                }
                await server.enqueue("GET /v1/conn/stream/pty?ticket=t1", .upgrade(wire1, steps: [.close]))

                await server.enqueue(scriptEvents, .stream(epoch: epoch2, try AttachmentWireFixture.sseSnapshot(epoch: epoch2)))
                await server.enqueue(scriptTicket, try AttachmentWireFixture.ticketReply(sessionID: "s2-\(mode)", ticket: "t2"))
                let head2 = try AttachmentWireFixture.sessionFrame(
                    ptySessionID: "pty-\(mode)", resumed: true, replayFrom: 0, replayUntil: 0,
                    role: "observer", writeMode: "exclusive", controllerDeviceName: nil, controlLease: nil
                ) + AttachmentWireFixture.routeFrame() + AttachmentWireFixture.exitControlFrame(0)
                await server.enqueue("GET /v1/conn/stream/pty?ticket=t2", .upgrade(head2))

                let client = ConnectionClient(transport: server)
                try await AttachmentWireFixture.waitForLinkUp(client, epoch: epoch1)
                let attachment = AirTTYTerminalAttachment(
                    service: client, target: connectionTestTarget, size: connectionTestSize,
                    term: "xterm", requestContext: .init(source: .background)
                )
                let puller = TerminalEventPuller(attachment.events)
                await attachment.start(.new)

                _ = try await puller.next("att1"); _ = try await puller.next("ctrl1"); _ = try await puller.next("end1")
                _ = try await puller.next("demoteOrVacant ctrl")
                if mode == "demoted_control_denied" {
                    try await puller.expect(.controlDenied(reason: "demoted", kind: .write), "write denied")
                }
                try await puller.expect(.daemonRestarting, "restarting")
                try await server.request(scriptEvents, index: 0, timeout: .seconds(5)).close()

                _ = try await puller.next("att2")
                try await puller.expect(
                    .controlChanged(.init(role: .observer, writeMode: "exclusive", controllerDeviceName: nil, controlLease: nil)),
                    "observer preserved on resume"
                )
                try await puller.expect(.replayEnded(at: 0), "end2")
                try await puller.expect(.ended(exitCode: 0, error: nil), "ended")

                let resumeReq = try AttachmentWireFixture.decodeTicket(try await server.request(scriptTicket, index: 1, timeout: .seconds(5)))
                XCTAssertEqual(resumeReq.pty?.resume, AirTTYPTYResume(
                    ptySessionID: "pty-\(mode)", resumeOffset: 0, attachIntent: .observe, controlLease: nil
                ))
            }
        }
    }

    // Undelivered demotion before disconnect: client sends stale lease once, host rejects it and attaches as observer,
    // clearing client lease so any subsequent resume sends `.observe` + `nil`.
    func testClause5UndeliveredDemotionStaleLeaseDowngradesToObserverAndClearsLease() async throws {
        try await withAttachmentServer { server in
            let e1 = "c5-undel-1"; let e2 = "c5-undel-2"; let e3 = "c5-undel-3"
            await server.enqueue(scriptEvents, .stream(epoch: e1, try AttachmentWireFixture.sseSnapshot(epoch: e1)))
            await server.enqueue(scriptTicket, try AttachmentWireFixture.ticketReply(sessionID: "s1", ticket: "t1"))
            let head1 = try AttachmentWireFixture.sessionFrame(
                ptySessionID: "pty-undel", resumed: false, replayFrom: 0, replayUntil: 0,
                role: "controller", writeMode: "exclusive", controllerDeviceName: "MyMac", controlLease: "stale-lease"
            ) + AttachmentWireFixture.routeFrame()
            await server.enqueue("GET /v1/conn/stream/pty?ticket=t1", .upgrade(head1, steps: [.close]))

            await server.enqueue(scriptEvents, .stream(epoch: e2, try AttachmentWireFixture.sseSnapshot(epoch: e2)))
            await server.enqueue(scriptTicket, try AttachmentWireFixture.ticketReply(sessionID: "s2", ticket: "t2"))
            // Host invalidated stale-lease while disconnected -> attaches as observer without lease.
            let head2 = try AttachmentWireFixture.sessionFrame(
                ptySessionID: "pty-undel", resumed: true, replayFrom: 0, replayUntil: 0,
                role: "observer", writeMode: "exclusive", controllerDeviceName: nil, controlLease: nil
            ) + AttachmentWireFixture.routeFrame()
            await server.enqueue("GET /v1/conn/stream/pty?ticket=t2", .upgrade(head2, steps: [.close]))

            await server.enqueue(scriptEvents, .stream(epoch: e3, try AttachmentWireFixture.sseSnapshot(epoch: e3)))
            await server.enqueue(scriptTicket, try AttachmentWireFixture.ticketReply(sessionID: "s3", ticket: "t3"))
            let head3 = try AttachmentWireFixture.sessionFrame(
                ptySessionID: "pty-undel", resumed: true, replayFrom: 0, replayUntil: 0,
                role: "observer", writeMode: "exclusive", controllerDeviceName: nil, controlLease: nil
            ) + AttachmentWireFixture.routeFrame() + AttachmentWireFixture.exitControlFrame(0)
            await server.enqueue("GET /v1/conn/stream/pty?ticket=t3", .upgrade(head3))

            let client = ConnectionClient(transport: server)
            try await AttachmentWireFixture.waitForLinkUp(client, epoch: e1)
            let attachment = AirTTYTerminalAttachment(
                service: client, target: connectionTestTarget, size: connectionTestSize,
                term: "xterm", requestContext: .init(source: .background)
            )
            let puller = TerminalEventPuller(attachment.events)
            await attachment.start(.new)

            _ = try await puller.next("att1"); _ = try await puller.next("ctrl1"); _ = try await puller.next("end1")
            try await puller.expect(.daemonRestarting, "restarting 1")
            try await server.request(scriptEvents, index: 0, timeout: .seconds(5)).close()

            _ = try await puller.next("att2")
            try await puller.expect(.controlChanged(.init(role: .observer, writeMode: "exclusive", controllerDeviceName: nil, controlLease: nil)), "ctrl2 observer")
            try await puller.expect(.replayEnded(at: 0), "end2")
            try await puller.expect(.daemonRestarting, "restarting 2")
            try await server.request(scriptEvents, index: 1, timeout: .seconds(5)).close()

            _ = try await puller.next("att3"); _ = try await puller.next("ctrl3"); _ = try await puller.next("end3")
            try await puller.expect(.ended(exitCode: 0, error: nil), "ended")

            let r2 = try AttachmentWireFixture.decodeTicket(try await server.request(scriptTicket, index: 1, timeout: .seconds(5)))
            let r3 = try AttachmentWireFixture.decodeTicket(try await server.request(scriptTicket, index: 2, timeout: .seconds(5)))
            XCTAssertEqual(r2.pty?.resume, AirTTYPTYResume(ptySessionID: "pty-undel", resumeOffset: 0, attachIntent: .auto, controlLease: "stale-lease"))
            XCTAssertEqual(r3.pty?.resume, AirTTYPTYResume(ptySessionID: "pty-undel", resumeOffset: 0, attachIntent: .observe, controlLease: nil))
        }
    }

    // Q44 sessionNotFound recreate clears old session ID, old controlLease, and queued input;
    // subsequent resume of recreated session uses ONLY the new session's lease.
    func testClause5Q44RecreateClearsOldLeaseAndUsesNewSessionLease() async throws {
        try await withAttachmentServer { server in
            let e1 = "c5-q44-1"; let e2 = "c5-q44-2"; let e3 = "c5-q44-3"
            await server.enqueue(scriptEvents, .stream(epoch: e1, try AttachmentWireFixture.sseSnapshot(epoch: e1)))
            await server.enqueue(scriptTicket, try AttachmentWireFixture.ticketReply(sessionID: "s1", ticket: "t1"))
            let head1 = try AttachmentWireFixture.sessionFrame(
                ptySessionID: "pty-old", resumed: false, replayFrom: 0, replayUntil: 0,
                role: "controller", writeMode: "exclusive", controllerDeviceName: "Mac", controlLease: "lease-old"
            ) + AttachmentWireFixture.routeFrame()
            await server.enqueue("GET /v1/conn/stream/pty?ticket=t1", .upgrade(head1, steps: [.close]))

            await server.enqueue(scriptEvents, .stream(epoch: e2, try AttachmentWireFixture.sseSnapshot(epoch: e2)))
            let missing = AirTTYConnError(code: .sessionNotFound, message: "Lost", retryable: false, stage: .channel)
            await server.enqueue(scriptTicket, try AttachmentWireFixture.errorReply(status: "404 Not Found", error: missing))
            await server.enqueue(scriptTicket, try AttachmentWireFixture.ticketReply(sessionID: "s2", ticket: "t2"))
            let head2 = try AttachmentWireFixture.sessionFrame(
                ptySessionID: "pty-new", resumed: false, replayFrom: 0, replayUntil: 0,
                role: "controller", writeMode: "exclusive", controllerDeviceName: "Mac", controlLease: "lease-new"
            ) + AttachmentWireFixture.routeFrame()
            await server.enqueue("GET /v1/conn/stream/pty?ticket=t2", .upgrade(head2, steps: [.close]))

            await server.enqueue(scriptEvents, .stream(epoch: e3, try AttachmentWireFixture.sseSnapshot(epoch: e3)))
            await server.enqueue(scriptTicket, try AttachmentWireFixture.ticketReply(sessionID: "s3", ticket: "t3"))
            let head3 = try AttachmentWireFixture.sessionFrame(
                ptySessionID: "pty-new", resumed: true, replayFrom: 0, replayUntil: 0,
                role: "controller", writeMode: "exclusive", controllerDeviceName: "Mac", controlLease: "lease-new"
            ) + AttachmentWireFixture.routeFrame() + AttachmentWireFixture.exitControlFrame(0)
            await server.enqueue("GET /v1/conn/stream/pty?ticket=t3", .upgrade(head3))

            let client = ConnectionClient(transport: server)
            try await AttachmentWireFixture.waitForLinkUp(client, epoch: e1)
            let attachment = AirTTYTerminalAttachment(
                service: client, target: connectionTestTarget, size: connectionTestSize,
                term: "xterm", requestContext: .init(source: .background)
            )
            let puller = TerminalEventPuller(attachment.events)
            await attachment.start(.new)

            _ = try await puller.next("att1"); _ = try await puller.next("ctrl1"); _ = try await puller.next("end1")
            try await puller.expect(.daemonRestarting, "restarting 1")
            await attachment.write(Data("old-queued".utf8), token: attachment.testToken(1))
            try await puller.expect(.input(.queued(totalBytes: 10)), "queued")
            try await server.request(scriptEvents, index: 0, timeout: .seconds(5)).close()

            try await puller.expect(.input(.discarded(bytes: 10)), "old queued discarded")
            guard case .attached(let info2) = try await puller.next("att2") else { return XCTFail("expected att2") }
            XCTAssertTrue(info2.replacedSession); XCTAssertEqual(info2.ptySessionID, "pty-new")
            _ = try await puller.next("ctrl2"); _ = try await puller.next("end2")
            try await puller.expect(.daemonRestarting, "restarting 2")
            try await server.request(scriptEvents, index: 1, timeout: .seconds(5)).close()

            _ = try await puller.next("att3"); _ = try await puller.next("ctrl3"); _ = try await puller.next("end3")
            try await puller.expect(.ended(exitCode: 0, error: nil), "ended")

            let t1 = try AttachmentWireFixture.decodeTicket(try await server.request(scriptTicket, index: 1, timeout: .seconds(5)))
            let t2 = try AttachmentWireFixture.decodeTicket(try await server.request(scriptTicket, index: 2, timeout: .seconds(5)))
            let t3 = try AttachmentWireFixture.decodeTicket(try await server.request(scriptTicket, index: 3, timeout: .seconds(5)))
            XCTAssertEqual(t1.pty?.resume, AirTTYPTYResume(ptySessionID: "pty-old", resumeOffset: 0, attachIntent: .auto, controlLease: "lease-old"))
            XCTAssertNil(t2.pty?.resume)
            XCTAssertEqual(t3.pty?.resume, AirTTYPTYResume(ptySessionID: "pty-new", resumeOffset: 0, attachIntent: .auto, controlLease: "lease-new"))
        }
    }

    // Clause 10: Missing `pty.resumeIntent` or `pty.closeRequest` rejects with `.upgradeRequired` before any `/ticket` side effect.
    func testClause10MissingResumeIntentOrCloseRequestFailsBeforeTicketSideEffects() async throws {
        for omitted in ["pty.resumeIntent", "pty.closeRequest"] {
            try await withAttachmentServer { server in
                let caps = AirTTYProtocolHandshake.baseline.filter { $0 != omitted }
                let handshake = AirTTYProtocolHandshake(
                    protocolVersion: "2.0", minProtocolVersion: "2.0",
                    clientKind: "netd", clientVersion: "test", capabilities: caps
                )
                await server.enqueue(scriptHello, try .hello(instance: "old-\(omitted)", handshake: handshake))

                let client = ConnectionClient(transport: server)
                let attachment = AirTTYTerminalAttachment(
                    service: client, target: connectionTestTarget, size: connectionTestSize,
                    term: "xterm", requestContext: .init(source: .foreground)
                )
                let puller = TerminalEventPuller(attachment.events)
                await attachment.start(.new)

                guard case .ended(nil, let error?) = try await puller.next("upgradeRequired \(omitted)") else {
                    return XCTFail("Expected .ended(nil, upgradeRequired) for missing \(omitted)")
                }
                XCTAssertEqual(error.code, .upgradeRequired)
                XCTAssertEqual(error.upgrade?.missingCapabilities, [omitted])
                try await puller.expect(nil, "eof")
                let ticketCount = await server.requestCount(scriptTicket)
                XCTAssertEqual(ticketCount, 0, "Missing \(omitted) must block before /ticket side effects")
            }
        }
    }
}
