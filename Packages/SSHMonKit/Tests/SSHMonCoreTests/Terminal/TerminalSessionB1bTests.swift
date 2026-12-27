import SSHMonShared
#if DEBUG
import XCTest
import SwiftTerm
@testable import SSHMonCore

@MainActor
final class TerminalSessionB1bTests: XCTestCase {
    private let controller = AirTTYTerminalEvent.controlChanged(.init(role: .controller, writeMode: "exclusive"))
    private let observer = AirTTYTerminalEvent.controlChanged(.init(role: .observer, writeMode: "exclusive"))

    @MainActor private final class Fixture {
        let demand = DemandLatch()
        let fake: FakeTerminalPTYTransport
        let core: TerminalSessionCore
        let appearance = makeIsolatedAppearance()
        var count = 1
        var follows = 0
        let activity = CountingProbePlugin.Recorder()

        init(history: Bool = false, immediate: (@Sendable () async throws -> Bool)? = nil) {
            let fake = FakeTerminalPTYTransport(onDemand: { [demand] in demand.signal() })
            self.fake = fake
            var callbacks = TerminalSessionPlatformCallbacks()
            let recorder = FollowRecorder()
            callbacks.inputFollowRequested = { recorder.record?() }
            core = TerminalSessionCore(
                transport: TransportSpy(fake: fake, immediate: immediate), appearance: appearance,
                checkpoints: makeIsolatedCheckpointStore().store, checkpointing: nil,
                hostingResolver: TestHostingResolver(.localDaemon),
                restorationMode: history ? .historyOnly : .automatic,
                plugins: TerminalSessionPlugins.standard + [CountingProbePlugin(recorder: activity)],
                initialSize: .init(cols: 80, rows: 3),
                platformCallbacks: callbacks, scheduler: ManualTerminalSessionScheduler()
            )
            recorder.record = { [weak self] in
                MainActor.assertIsolated()
                XCTAssertEqual(self?.core.state.scroll.isUserScrolling, false)
                self?.follows += 1
            }
        }

        @MainActor final class FollowRecorder { var record: (() -> Void)? }

        func feed(_ events: AirTTYTerminalEvent...) async {
            for event in events { await fake.inject(event) }
            count += events.count
            await demand.wait(count: count)
            await core.waitUntilParserIdle()
        }
    }

    func testPublishedObserverCannotBorrowPendingGrant() async {
        let f = Fixture()
        f.core.start()
        await f.feed(.attached(makeTestAttachedInfo()), observer)
        f.core.driver.parserQueue.suspend()
        await f.fake.inject(controller)
        await f.demand.wait(count: f.count + 1)
        f.core.send(.text("old"))
        f.core.driver.parserQueue.resume()
        await f.core.waitUntilParserIdle()
        let writes = await f.fake.acceptedWrites
        XCTAssertTrue(writes.isEmpty)
        XCTAssertTrue(f.activity.userInputs.isEmpty)
        XCTAssertEqual(f.follows, 0)
        guard case .denied = f.core.state.inputNotice else { return XCTFail("missing denial") }
        await f.core.detach()
    }

    func testPublishedPTYCannotBorrowParsedReplacement() async {
        let f = Fixture()
        f.core.start()
        await f.feed(.attached(makeTestAttachedInfo()), controller)
        let old = f.core.state.link
        f.core.driver.parserQueue.suspend()
        await f.fake.inject(.attached(makeTestAttachedInfo(sessionID: "new", ptySessionID: "pty-2", replacedSession: true)))
        await f.fake.inject(controller)
        await f.demand.wait(count: f.count + 2)
        f.core.driver.parserQueue.resume()
        f.core.driver.parserQueue.sync {}
        XCTAssertEqual(f.core.state.link, old)
        f.core.send(.key(.init(key: .functional(.up))))
        await f.core.waitUntilParserIdle()
        f.core.send(.text("new"))
        await f.core.waitUntilParserIdle()
        let writes = await f.fake.acceptedWrites
        XCTAssertEqual(writes, [Data("new".utf8)])
        XCTAssertEqual(f.activity.userInputs.count, 1)
        XCTAssertEqual(f.follows, 1)
        await f.core.detach()
    }

    func testPublishedSharedInputFollowsOnceAcrossHandoff() async {
        let f = Fixture()
        f.core.start()
        await f.feed(.attached(makeTestAttachedInfo()), .controlChanged(.init(role: .controller, writeMode: "shared")),
                     .output(makeOutputSegment("1\r\n2\r\n3\r\n4\r\n5", at: 0)))
        f.core.scroll(.toLine(0))
        XCTAssertTrue(f.core.state.scroll.isUserScrolling)
        f.core.driver.parserQueue.suspend()
        f.core.send(.text("ok"))
        await f.fake.inject(.controlChanged(.init(role: .observer, writeMode: "shared")))
        await f.demand.wait(count: f.count + 1)
        f.core.driver.parserQueue.resume()
        await f.core.waitUntilParserIdle()
        let writes = await f.fake.acceptedWrites
        XCTAssertEqual(writes, [Data("ok".utf8)])
        XCTAssertEqual(f.activity.userInputs.count, 1)
        XCTAssertEqual(f.follows, 1)
        XCTAssertFalse(f.core.state.scroll.isUserScrolling)
        await f.core.detach()
    }

    func testR8NestedPasteMarkersReachFixedPoint() throws {
        let markers = ["\u{1b}[200~", "\u{1b}[201~", "\u{9b}200~", "\u{9b}201~"]
        for outer in markers {
            for inner in markers {
                let nested = String(outer.dropLast(2)) + inner + outer.suffix(2)
                let encoded = try XCTUnwrap(TerminalSessionTextAndSearch.encodePastePayload(
                    "前" + nested + "\r\n后", bracketedPasteMode: false
                ))
                XCTAssertEqual(encoded.data, Data("前\r后".utf8))
                XCTAssertFalse(markers.contains { encoded.data.range(of: Data($0.utf8)) != nil })
                XCTAssertNil(TerminalSessionTextAndSearch.encodePastePayload(nested, bracketedPasteMode: true))
            }
        }
    }

    func testR8NestedPasteMarkersUseOneWrapperForBothInputs() async throws {
        let f = Fixture()
        f.core.start()
        await f.feed(.attached(makeTestAttachedInfo()), controller,
                     .output(makeOutputSegment("\u{1b}[?2004h", at: 0)))
        let target = try XCTUnwrap(f.core.writeTarget)
        let nested = "a\u{1b}[20\u{1b}[201~1~\nb\u{9b}20\u{1b}[20\u{9b}201~0~0~"
        let expected = Data("\u{1b}[200~a\rb\u{1b}[201~".utf8)
        f.core.paste(nested)
        let result = await f.core.deliver(.paste(nested, requireBracketedForMultiline: true), to: target)
        let writes = await f.fake.acceptedWrites
        XCTAssertEqual(result, .written(bytes: expected.count))
        XCTAssertEqual(writes, [expected, expected])
        await f.core.detach()
    }

    func testR8TargetEncodingAndFeedback() async throws {
        let f = Fixture(), other = Fixture()
        let core = f.core
        XCTAssertNil(core.writeTarget)
        core.start()
        await f.feed(.attached(makeTestAttachedInfo()), controller)
        let target = try XCTUnwrap(core.writeTarget)
        XCTAssertEqual(target.sessionID, core.id)
        XCTAssertEqual(target.attachmentID, "sess-1")
        XCTAssertEqual(target.generation, 1)
        other.core.start()
        await other.feed(.attached(makeTestAttachedInfo()), controller)
        let wrong = await other.core.deliver(.text("x"), to: target)
        XCTAssertEqual(wrong, .rejected(.wrongSession))
        let text = await core.deliver(.text("中"), to: target)
        XCTAssertEqual(text, .written(bytes: 3))
        let raw = await core.deliver(.bytes(Data([0, 255])), to: target)
        XCTAssertEqual(raw, .written(bytes: 2))
        let start = "\u{1b}[200~", end = "\u{1b}[201~"
        let empty = await core.deliver(.paste(start + end, requireBracketedForMultiline: true), to: target)
        XCTAssertEqual(empty, .rejected(.empty))
        let paste = TerminalDeliveryRequest.paste(start + "a\r\nb" + end, requireBracketedForMultiline: true)
        let denied = await core.deliver(paste, to: target)
        XCTAssertEqual(denied, .rejected(.bracketedPasteRequired))
        await f.feed(.output(makeOutputSegment("\u{1b}[?2004h", at: 0)))
        XCTAssertEqual(f.follows, 0)
        let written = await core.deliver(paste, to: target)
        await f.feed(.input(.discarded(bytes: 15)))
        XCTAssertEqual(written, .written(bytes: 15))
        let writes = await f.fake.acceptedWrites
        XCTAssertEqual(writes, [Data("中".utf8), Data([0, 255]), Data((start + "a\rb" + end).utf8)])
        XCTAssertEqual(f.follows, 1)
        await core.detach()
        XCTAssertNotNil(other.core.writeTarget)
        await other.feed(observer)
        let claim = await other.core.requestControl()
        XCTAssertEqual(claim, .submitted)
        let requests = await other.fake.calls
        XCTAssertTrue(requests.contains { if case .claimControl = $0 { return true }; return false })
        await other.core.detach()
    }

    func testR9AppearanceAndFollow() async throws {
        let defaults = AirTTYPreferences()
        let store = TerminalAppearanceStore(defaults: defaults)
        XCTAssertTrue(store.scrollToBottomOnInput)
        store.scrollToBottomOnInput = false
        store.scrollToBottomOnInput = false
        XCTAssertEqual(store.version, 1)
        XCTAssertFalse(TerminalAppearanceStore(defaults: defaults).scrollToBottomOnInput)
        let f = Fixture()
        let core = f.core
        core.start()
        await f.feed(.attached(makeTestAttachedInfo()), controller,
                     .output(makeOutputSegment("1\r\n2\r\n3\r\n4\r\n5", at: 0)))
        for enabled in [false, true] {
            f.appearance.scrollToBottomOnInput = enabled
            core.scroll(.toLine(0))
            XCTAssertTrue(core.state.scroll.isUserScrolling)
            core.send(.text("abc"))
            core.send(.key(.init(key: .functional(.enter))))
            core.send(.key(.init(key: .functional(.backspace))))
            core.send(.key(.init(key: .none, text: "中", textKind: .imeCommitted)))
            core.paste("p")
            core.send(.bytes(Data([65])))
            core.send(.key(.init(key: .none, text: "中", textKind: .composing)))
            core.send(.key(.init(key: .none)))
            await core.waitUntilParserIdle()
            XCTAssertEqual(f.follows, enabled ? 5 : 0)
            XCTAssertEqual(core.state.scroll.isUserScrolling, !enabled)
        }
        core.driver.parserQueue.suspend()
        core.send(.text("x"))
        core.scroll(.toLine(0))
        core.driver.parserQueue.resume()
        await core.waitUntilParserIdle()
        XCTAssertTrue(core.state.scroll.isUserScrolling)
        XCTAssertEqual(f.follows, 5)
        await core.detach()
    }

    func testR8InvalidationAcrossControlAndHandleChanges() async throws {
        let f = Fixture()
        let core = f.core
        core.start()
        await f.feed(.attached(makeTestAttachedInfo()), controller)
        let old = try XCTUnwrap(core.writeTarget)
        func check(_ target: TerminalWriteTarget, _ reason: TerminalDeliveryRejection) async {
            let result = await core.deliver(.text("stale"), to: target)
            XCTAssertEqual(result, .rejected(reason))
        }
        await f.feed(observer)
        XCTAssertNil(core.writeTarget)
        await check(old, .notWritable)
        await f.feed(controller)
        await check(old, .notWritable)
        let fresh = try XCTUnwrap(core.writeTarget)
        await f.feed(.shellReplaced(generation: 2))
        await check(fresh, .staleGeneration)
        let replaced = try XCTUnwrap(core.writeTarget)
        await f.feed(.attached(makeTestAttachedInfo(shellGeneration: 2)), controller)
        await check(replaced, .notAttached)
        let same = try XCTUnwrap(core.writeTarget)
        await f.feed(.attached(makeTestAttachedInfo(sessionID: "new", replacedSession: true)), controller)
        await check(same, .notAttached)
        await core.detach()
        await check(old, .closed)
        let calls = await f.fake.acceptedWrites
        XCTAssertTrue(calls.isEmpty)
        let history = Fixture(history: true)
        XCTAssertNil(history.core.writeTarget)
    }

    func testR8TransportResultsAndSingleLinePaste() async throws {
        let failure = AirTTYConnError(code: .timedOut, message: "partial")
        for expected in [TerminalDeliveryResult.rejected(.notSent), .indeterminate(failure), .written(bytes: 1)] {
            let f = Fixture {
                if case .indeterminate = expected { throw failure }
                return expected == .written(bytes: 1)
            }
            f.core.start()
            await f.feed(.attached(makeTestAttachedInfo()), controller)
            let target = try XCTUnwrap(f.core.writeTarget)
            let result = await f.core.deliver(.paste("x", requireBracketedForMultiline: true), to: target)
            XCTAssertEqual(result, expected)
            await f.core.detach()
        }
    }

    // On MainActor the task submits its reservation before the first suspension.
    private func enqueue(_ core: TerminalSessionCore, _ target: TerminalWriteTarget,
                         text: String = "b") async -> Task<TerminalDeliveryResult, Never> {
        let started = TestAsyncGate()
        let task = Task {
            started.signal()
            return await core.deliver(.text(text), to: target)
        }
        await started.wait()
        await withCheckedContinuation { done in core.driver.parserQueue.async { done.resume() } }
        return task
    }

    func testR8SharedFIFOAndBudget() async throws {
        let entered = TestAsyncGate(), release = TestAsyncGate()
        let f = Fixture {
            await release.wait(onParked: { entered.signal() })
            return true
        }
        let core = f.core
        core.start()
        await f.feed(.attached(makeTestAttachedInfo()), controller)
        let target = try XCTUnwrap(core.writeTarget)
        let first = await enqueue(core, target, text: "a")
        await entered.wait()
        core.send(.text("u"))
        let second = await enqueue(core, target)
        let driver = core.driver
        let reply = try XCTUnwrap(driver.inputGate.captureParsed(.reply(generation: 1)))
        XCTAssertTrue(driver.writer.enqueueWriteImmediately(Data([114]), admission: reply))
        let denied = await core.deliver(.bytes(Data(count: 65534)), to: target)
        XCTAssertEqual(denied, .rejected(.queueFull))
        core.paste(String(repeating: "p", count: 65534))
        release.signal()
        let a = await first.value, b = await second.value
        XCTAssertEqual([a, b], [.written(bytes: 1), .written(bytes: 1)])
        await core.waitUntilParserIdle()
        let writes = await f.fake.acceptedWrites
        XCTAssertEqual(writes, ["a", "u", "b", "r"].map { Data($0.utf8) })
        XCTAssertEqual(f.follows, 1)
        let big = String(repeating: "p", count: 65537)
        let direct = await core.deliver(.paste(big, requireBracketedForMultiline: true), to: target)
        XCTAssertEqual(direct, .written(bytes: 65537))
        await core.detach()
    }

    func testR8CancelQueuedAndInFlight() async throws {
        let entered = TestAsyncGate(), release = TestAsyncGate()
        let f = Fixture {
            await release.wait(onParked: { entered.signal() })
            return true
        }
        let core = f.core
        core.start()
        await f.feed(.attached(makeTestAttachedInfo()), controller)
        let target = try XCTUnwrap(core.writeTarget)
        let active = await enqueue(core, target)
        await entered.wait()
        let queued = await enqueue(core, target)
        for _ in 1..<TerminalSessionTransportWriter.maxQueuedEntries { core.send(.bytes(Data([1]))) }
        let denied = await core.deliver(.text("full"), to: target)
        XCTAssertEqual(denied, .rejected(.queueFull))
        queued.cancel()
        let cancelled = await queued.value
        XCTAssertEqual(cancelled, .rejected(.notSent))
        active.cancel()
        let interrupted = await active.value
        guard case .indeterminate(let error) = interrupted else { return XCTFail("unconfirmed write") }
        XCTAssertEqual(error.code, .cancelled)
        release.signal()
        await core.waitUntilParserIdle()
        let writes = await f.fake.acceptedWrites
        XCTAssertEqual(writes, Array(repeating: Data([1]), count: 127))
        await core.detach()
    }

    func testR8PurgeBeforeBlockedWriterReturns() async throws {
        enum Invalidation: CaseIterable { case revoke, detach, close }
        for event in Invalidation.allCases {
            let entered = TestAsyncGate(), release = TestAsyncGate()
            let f = Fixture {
                await release.wait(onParked: { entered.signal() })
                return true
            }
            let core = f.core
            core.start()
            await f.feed(.attached(makeTestAttachedInfo()), controller)
            let target = try XCTUnwrap(core.writeTarget)
            let active = await enqueue(core, target)
            await entered.wait()
            let pending = await enqueue(core, target)
            switch event {
            case .detach: await core.detach()
            case .close: _ = await core.close(expecting: target.identity)
            case .revoke:
                await f.fake.inject(observer)
                await f.fake.inject(controller)
                await f.demand.wait(count: 5)
            }
            let rejected = await pending.value
            XCTAssertEqual(rejected, .rejected(event == .revoke ? .notWritable : .closed))
            let interrupted = await active.value
            if case .indeterminate = interrupted {} else { XCTFail("unconfirmed write") }
            release.signal()
            await core.waitUntilParserIdle()
            let writes = await f.fake.acceptedWrites
            XCTAssertTrue(writes.isEmpty)
            await core.detach()
        }
    }

    func testR9Q40FollowsIntentOnceRegardlessOfTransportFeedback() async throws {
        let f = Fixture()
        f.core.start()
        await f.feed(.attached(makeTestAttachedInfo()), controller)
        let target = try XCTUnwrap(f.core.writeTarget)
        await f.feed(.reconnecting(attempt: 1, retryInSeconds: 1))
        XCTAssertNil(f.core.writeTarget)
        let denied = await f.core.deliver(.text("business"), to: target)
        XCTAssertEqual(denied, .rejected(.notAttached))
        f.core.send(.text("ab"))
        await f.feed(.input(.queued(totalBytes: 2)))
        XCTAssertEqual(f.follows, 1)
        f.core.paste("cd")
        await f.feed(.input(.queued(totalBytes: 3)), .input(.discarded(bytes: 1)))
        XCTAssertEqual(f.follows, 2)
        f.core.send(.text("ef"))
        await f.feed(.input(.queueFull(rejectedBytes: 2)), .reconnected, .input(.flushed(bytes: 3)))
        XCTAssertEqual(f.follows, 3)
        let writes = await f.fake.acceptedWrites
        XCTAssertEqual(writes, ["ab", "cd", "ef"].map { Data($0.utf8) })
        await f.core.detach()
    }

    func testR9DeniedAndAlternateScreenPreserveHistory() async {
        let f = Fixture()
        let core = f.core
        core.start()
        let lines = "1\r\n2\r\n3\r\n4\r\n5"
        await f.feed(.attached(makeTestAttachedInfo()), observer, .output(makeOutputSegment(lines, at: 0)))
        core.scroll(.toLine(0))
        core.send(.text("ignored"))
        await core.waitUntilParserIdle()
        let enter = "\u{1b}[?1049h"
        await f.feed(controller, .output(makeOutputSegment(enter, at: UInt64(lines.utf8.count))))
        core.send(.text("alternate"))
        await core.waitUntilParserIdle()
        await f.feed(.output(makeOutputSegment("\u{1b}[?1049l", at: UInt64((lines + enter).utf8.count))))
        XCTAssertEqual(f.follows, 0)
        XCTAssertEqual(core.state.scroll.topLine, 0)
        XCTAssertTrue(core.state.scroll.isUserScrolling)
        await core.detach()
    }

    func testR9KittyReportsModifiersWithoutFollowing() async {
        let f = Fixture()
        f.core.start()
        await f.feed(.attached(makeTestAttachedInfo()), controller,
                     .output(makeOutputSegment("\u{1b}[>11u", at: 0)))
        f.core.send(.key(.init(key: .functional(.leftShift), modifiers: [.shift])))
        await f.core.waitUntilParserIdle()
        let writes = await f.fake.acceptedWrites
        XCTAssertEqual(writes.count, 1)
        XCTAssertEqual(f.follows, 0)
        await f.core.detach()
    }

    func testR8CancellationBeforeEncodingAndRelease() async throws {
        var fixture: Fixture? = Fixture()
        let released = { [weak core = fixture?.core] in core == nil }
        fixture?.core.start()
        await fixture?.feed(.attached(makeTestAttachedInfo()), controller)
        let driver = try XCTUnwrap(fixture?.core.driver)
        let target = try XCTUnwrap(fixture?.core.writeTarget)
        let started = TestAsyncGate()
        driver.parserQueue.suspend()
        defer { driver.parserQueue.resume() }
        let task = Task { [weak core = fixture?.core] in
            started.signal()
            return await core?.deliver(.text("cancel"), to: target)
        }
        await started.wait()
        task.cancel()
        let cancelled = await task.value
        XCTAssertEqual(cancelled, .rejected(.notSent))

        // Exercise teardown with a parked parser, without retaining Core in an async call.
        let admission = try XCTUnwrap(driver.inputGate.captureParsed(.delivery))
        let result: TerminalDeliveryResult = await withCheckedContinuation { continuation in
            let delivery = TerminalDelivery(id: UUID(), admission: admission, requireBracketed: false, completion: continuation)
            driver.enqueueInput(.paste("pending"), source: .delivery(delivery))
            fixture = nil
        }
        XCTAssertTrue(released())
        XCTAssertEqual(result, .rejected(.closed))
    }

    func testR8AuthorizationRevocationSettlesPendingReservation() async throws {
        let f = Fixture()
        f.core.start()
        await f.feed(.attached(makeTestAttachedInfo()), controller)
        let target = try XCTUnwrap(f.core.writeTarget)
        let driver = f.core.driver
        driver.parserQueue.suspend()
        let started = TestAsyncGate()
        let task = Task {
            started.signal()
            return await f.core.deliver(.text("pending"), to: target)
        }
        await started.wait()
        driver.publishRevocation()
        let result = await task.value
        driver.parserQueue.resume()
        XCTAssertEqual(result, .rejected(.closed))
        await f.core.detach()
    }
}
#endif
