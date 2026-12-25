#if DEBUG
import Foundation
import XCTest
@testable import SSHMonCore

final class FakeTerminalPTYTransportTests: XCTestCase {
    func testImmediateWriteRequiresTheCurrentAttachment() async throws {
        let route = AirTTYRoute(kind: .direct, engine: .sshcore, rttMs: 8, observedAt: Date())
        let info = AirTTYTerminalAttachedInfo(
            sessionID: "current", ptySessionID: "pty", route: route, resumed: true,
            replayFrom: 42, replayUntil: 42, shellGeneration: 1, replacedSession: false, accessScope: .owner
        )
        let transport: any TerminalPTYTransport = FakeTerminalPTYTransport(script: [
            .attached(info), .shellReplaced(generation: 2), .daemonRestarting
        ])
        await transport.start(.new, permit: AirTTYTerminalStartPermit.standalone(.new)!)
        var events = transport.events.makeAsyncIterator()
        let data = Data([42])
        let attached = await events.next()
        XCTAssertEqual(attached, .attached(info))
        let stale = try await transport.writeImmediately(data, forSessionID: "previous", token: .init(handleID: "current", generation: 1, isCurrent: { true }))
        XCTAssertFalse(stale)
        let sent = try await transport.writeImmediately(data, forSessionID: "current", token: .init(handleID: "current", generation: 1, isCurrent: { true }))
        XCTAssertTrue(sent)
        let replacement = await events.next()
        XCTAssertEqual(replacement, .shellReplaced(generation: 2))
        let restarting = await events.next()
        XCTAssertEqual(restarting, .daemonRestarting)
        let disconnected = try await transport.writeImmediately(data, forSessionID: "current", token: .init(handleID: "current", generation: 2, isCurrent: { true }))
        XCTAssertFalse(disconnected)
        await transport.close()
    }

    func testScriptAdvancesOnlyOnDemandAndEndsOnce() async {
        let seg = AirTTYTerminalOutput(bytes: Data([1]), kind: .live, offsets: 0..<1, shellGeneration: 1)
        let script: [AirTTYTerminalEvent] = [.output(seg), .daemonRestarting, .input(.discarded(bytes: 2))]
        let fake = FakeTerminalPTYTransport(script: script)
        let transport: any TerminalPTYTransport = fake
        await transport.start(.new, permit: AirTTYTerminalStartPermit.standalone(.new)!)
        var events = transport.events.makeAsyncIterator()
        for (index, expected) in script.enumerated() {
            let remaining = await fake.remainingEventCount
            XCTAssertEqual(remaining, script.count - index)
            let event = await events.next()
            XCTAssertEqual(event, expected)
        }
        await fake.inject(.ended(exitCode: 7, error: nil))
        let ended = await events.next()
        let eof = await events.next()
        XCTAssertEqual(ended, .ended(exitCode: 7, error: nil))
        XCTAssertNil(eof)
    }

    func testRecordsCallsAndRejectsImmediateWritesWithoutAnAttachment() async throws {
        let fake = FakeTerminalPTYTransport()
        let transport: any TerminalPTYTransport = fake
        let size = TerminalSize(cols: 120, rows: 24)
        let data = Data([2])
        let restore = AirTTYPTYResume(ptySessionID: "pty-restore", resumeOffset: 64)
        await transport.start(.restore(restore), permit: AirTTYTerminalStartPermit.standalone(.restore(restore))!)
        await transport.write(data, token: .init(handleID: nil, generation: nil, isCurrent: { true }))
        let sent = try await transport.writeImmediately(data, forSessionID: "stale", token: .init(handleID: nil, generation: nil, isCurrent: { true }))
        XCTAssertFalse(sent)
        _ = await transport.resize(size, token: .init(handleID: nil, generation: nil, isCurrent: { true }))
        await transport.reconnectNow()
        await transport.detach()
        await transport.close()
        let calls = await fake.calls
        XCTAssertEqual(calls, [
            .start(.restore(restore)), .write(data, expectedGeneration: nil),
            .writeImmediately(data, forSessionID: "stale", expectedGeneration: nil), .resize(size),
            .reconnectNow, .detach, .close
        ])
    }

    func testCancellingConsumerDoesNotRequireAnotherEvent() async {
        let pending = expectation(description: "consumer waiting for event")
        let fake = FakeTerminalPTYTransport(onDemand: { pending.fulfill() })
        await fake.start(.new, permit: AirTTYTerminalStartPermit.standalone(.new)!)
        let task = Task {
            var events = fake.events.makeAsyncIterator()
            return await events.next()
        }
        await fulfillment(of: [pending], timeout: 5)
        task.cancel()
        let result = await task.value
        XCTAssertNil(result)
        await fake.inject(.output(.init(bytes: Data([0]), kind: .live, offsets: 0..<1, shellGeneration: 1)))
        let remaining = await fake.remainingEventCount
        XCTAssertEqual(remaining, 0)
    }
}
#endif
