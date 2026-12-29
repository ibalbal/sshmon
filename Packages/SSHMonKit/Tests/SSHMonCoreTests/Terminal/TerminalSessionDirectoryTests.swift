import XCTest
@testable import SSHMonCore

final class TerminalSessionDirectoryTests: XCTestCase {
    private typealias Actions = Set<TerminalSessionAction>
    private let instant = ContinuousClock.now
    private let date = Date(timeIntervalSince1970: 100)
    private let ref = TerminalOpenTabRef(windowID: "window", tabID: TerminalTabID(), paneID: TerminalPaneID())
    private func key(_ node: String = "peer") -> TerminalSessionKey {
        .hosted(accountID: "a", hostNodeID: node, ptySessionID: "p")
    }

    private func info(shared: Bool = false, exited: Bool = false, shareID: String? = "share") -> AirTTYPTYSessionInfo {
        AirTTYPTYSessionInfo(ptySessionID: "p", shellGeneration: 2, name: "session", nameIsDefault: false,
            opener: .init(kind: shared ? .share : .ownDevice, deviceName: "mac", shareID: shared ? shareID : nil,
                          shareLabel: nil, shareExpiresAt: nil),
            route: .init(kind: .local, engine: nil, via: nil, rttMs: 0, bypassTUN: false,
                         interface: nil, peerService: nil, observedAt: date),
            serverID: "host", labels: nil, attachments: [], cols: 80, rows: 24, baseOffset: 0,
            currentOffset: 1, exited: exited, exitCode: exited ? 7 : nil, createdAt: date,
            lastActivityAt: date, detachedAt: nil)
    }

    private func archive(_ key: TerminalSessionKey, time: Double = 0) -> TerminalCheckpointRef {
        .init(key: key, sessionID: UUID(), serverID: "archive", title: "test", savedAt: date.addingTimeInterval(time))
    }

    private func rows(_ hosts: [String: TerminalHostListResult], tabs: [TerminalOpenTab] = [],
                      archives: [TerminalCheckpointRef] = [], account: String = "a",
                      denials: [TerminalSessionKey: TerminalSessionDenial] = [:],
                      failures: [TerminalSessionKey: TerminalRemovalFailure] = [:])
        -> [TerminalSessionGroup: [TerminalSessionRow]] {
        TerminalSessionDirectory.rows(.init(accountID: account, localNodeID: "mac", hostLists: hosts,
            denials: denials, openTabs: tabs, checkpoints: archives, pendingRemovals: failures))
    }

    func testMissingHostKeepsOnlyAccountBoundRemoval() throws {
        for confirmed in [true, false] {
            let failure = TerminalRemovalFailure(hostExitConfirmed: confirmed)
            for (account, node, count) in [("a", "peer", 1), ("a", "", 0), ("b", "peer", 0)] {
                let id = key(node)
                let result = rows([:], tabs: [.init(key: id, ref: ref, state: .history, attachedAt: nil)],
                                  archives: [archive(id)], account: account, failures: [id: failure])
                XCTAssertEqual(result.values.flatMap { $0 }.count, count)
                if count == 1, let row = result[confirmed ? .lastScreen : .active]?.first {
                    XCTAssertEqual(row.actions, [.retryRemoval])
                    XCTAssertEqual(row.removalFailure, failure)
                    XCTAssertNil(row.checkpoint)
                    XCTAssertNil(row.openTab)
                    XCTAssertEqual(row.liveness, confirmed ? .ended(exitCode: nil) : .unknownOffline)
                } else if count == 1 { XCTFail("Missing retry") }
            }
        }
    }

    func testHostedMatrix() throws {
        typealias Case = (TerminalHostListResult, TerminalOpenTab.State?, Bool,
                          TerminalSessionLiveness, TerminalSessionGroup, Actions)
        let owner: TerminalHostListResult = .listed(.owner, [info()], requestedAt: instant)
        let guest: TerminalHostListResult = .listed(.guest, [info(shared: true)], requestedAt: instant)
        let offline: TerminalHostListResult = .unreachable(.owner)
        let ended = TerminalSessionLiveness.ended(exitCode: nil)
        let history: Actions = [.viewHistory, .forgetHistory, .reconnectNew]
        let cases: [Case] = [
            (owner, nil, false, .live, .active, [.attach, .rename, .terminate]),
            (owner, nil, true, .live, .active, [.attach, .rename, .terminate, .forgetHistory]),
            (owner, .attached, true, .live, .active, [.focus, .rename, .terminate, .forgetHistory, .detach]),
            (owner, .history, true, .live, .active, [.focus, .attach, .closeDisplay, .rename, .terminate, .forgetHistory]),
            (owner, .exited(exitCode: 4), true, .ended(exitCode: 4), .lastScreen,
             [.focus, .closeDisplay, .forgetHistory, .reconnectNew]),
            (.listed(.owner, [info(exited: true)], requestedAt: instant), nil, true, .ended(exitCode: 7), .lastScreen, history),
            (.listed(.owner, [], requestedAt: instant), nil, true, ended, .lastScreen, history),
            (.listed(.owner, [], requestedAt: instant), .failed, true, ended, .lastScreen, [.focus, .closeDisplay, .forgetHistory]),
            (owner, .failed, true, .live, .active, [.focus, .attach, .detach, .forgetHistory, .rename, .terminate]),
            (offline, nil, true, .unknownOffline, .active, [.viewHistory, .forgetHistory]),
            (offline, .history, true, .unknownOffline, .active, [.focus, .closeDisplay, .forgetHistory]),
            (offline, .failed, true, .unknownOffline, .active, [.focus, .detach, .forgetHistory]),
            (offline, .exited(exitCode: nil), true, ended, .lastScreen,
             [.focus, .closeDisplay, .forgetHistory, .reconnectNew]),
            (guest, nil, false, .live, .active, [.attach, .terminate]),
            (guest, .attached, false, .live, .active, [.focus, .terminate, .forgetHistory, .detach]),
            (.listed(.guest, [], requestedAt: instant), nil, true, .unknownOffline, .active, [.viewHistory, .forgetHistory]),
            (.unreachable(.guest), .attached, false, .unknownOffline, .active, [.focus, .forgetHistory, .detach]),
            (.listed(.guest, [info(shared: true, exited: true)], requestedAt: instant), nil, true,
             .ended(exitCode: 7), .lastScreen, history)
        ]
        for node in ["mac", "peer"] {
            for (index, item) in cases.enumerated() {
                let (list, state, saved, life, group, actions) = item
                let id = key(node)
                let tabs = state.map { [TerminalOpenTab(key: id, ref: ref, state: $0, attachedAt: $0 == .attached ? instant : nil)] } ?? []
                let result = rows([node: list], tabs: tabs, archives: saved ? [archive(id)] : [])
                let label = "\(node) case \(index)"
                XCTAssertEqual(result.values.flatMap { $0 }.count, 1, label)
                let row = try XCTUnwrap(result[group]?.first, label)
                XCTAssertEqual(row.id, id, label)
                XCTAssertEqual(row.liveness, life, label)
                XCTAssertEqual(row.actions, actions, label)
            }
        }
    }

    func testOwnerManagingVisitorSupportsWatchTabWithStrictCheckpointIsolation() throws {
        // 1. Unopened live visitor session (even with a colliding owner tab, owner archive, AND owner removal failure)
        //    exposes .attach + .terminate (+ .revokeShare on localDaemon) and NEVER exposes owner tab/archive/failure.
        for (node, share, expected) in [
            ("mac", "s" as String?, Actions([.attach, .terminate, .revokeShare])),
            ("mac", nil, [.attach, .terminate]),
            ("peer", "s", [.attach, .terminate])
        ] {
            let id = key(node)
            let collidingOwnerTab = TerminalOpenTab(key: id, ref: ref, state: .disconnected, attachedAt: nil, isSharedGuestWatch: false)
            let result = rows([node: .listed(.owner, [info(shared: true, shareID: share)], requestedAt: instant)],
                              tabs: [collidingOwnerTab], archives: [archive(id)],
                              failures: [id: .init(hostExitConfirmed: true)])
            let row = try XCTUnwrap(result[.active]?.first)
            XCTAssertEqual(row.actions, expected)
            XCTAssertEqual(row.liveness, .live)
            XCTAssertNil(row.openTab, "Colliding owner pane must never be attached to a visitor row")
            XCTAssertNil(row.checkpoint)
            XCTAssertNil(row.removalFailure)
            XCTAssertNil(result[.lastScreen]?.first)
        }

        // 2. Open watch tab (`isSharedGuestWatch: true`) exposes .focus + .closeDisplay + .terminate (+ .revokeShare),
        //    never .forgetHistory / .rename / .detach, and still isolates owner checkpoints & failures.
        for (node, share, expected) in [
            ("mac", "s" as String?, Actions([.focus, .closeDisplay, .terminate, .revokeShare])),
            ("mac", nil, [.focus, .closeDisplay, .terminate]),
            ("peer", "s", [.focus, .closeDisplay, .terminate])
        ] {
            let id = key(node)
            let watchTab = TerminalOpenTab(key: id, ref: ref, state: .attached, attachedAt: instant, isSharedGuestWatch: true)
            let result = rows([node: .listed(.owner, [info(shared: true, shareID: share)], requestedAt: instant)],
                              tabs: [watchTab], archives: [archive(id)],
                              failures: [id: .init(hostExitConfirmed: false)])
            let row = try XCTUnwrap(result[.active]?.first)
            XCTAssertEqual(row.actions, expected)
            XCTAssertEqual(row.openTab, ref)
            XCTAssertNil(row.checkpoint)
            XCTAssertNil(row.removalFailure)
            XCTAssertNil(result[.lastScreen]?.first)
        }

        // 3. Disconnected or failed open watch tab while guest PTY is still live also exposes .attach to reconnect.
        for state in [TerminalOpenTab.State.disconnected, .failed] {
            let id = key("mac")
            let watchTab = TerminalOpenTab(key: id, ref: ref, state: state, attachedAt: nil, isSharedGuestWatch: true)
            let result = rows(["mac": .listed(.owner, [info(shared: true, shareID: "s")], requestedAt: instant)],
                              tabs: [watchTab], archives: [archive(id)])
            let row = try XCTUnwrap(result[.active]?.first)
            XCTAssertEqual(row.actions, [.focus, .closeDisplay, .attach, .terminate, .revokeShare])
            XCTAssertEqual(row.openTab, ref)
            XCTAssertNil(row.checkpoint)
        }
    }

    func testVisitorExitDoesNotExposeLocalHistoryOrOfferAnotherTermination() throws {
        // Without an open watch tab, exited visitor exposes neither history nor termination.
        let closed = rows(["peer": .listed(.owner, [info(shared: true, exited: true)], requestedAt: instant)],
                          tabs: [], archives: [archive(key())])
        let closedRow = try XCTUnwrap(closed[.lastScreen]?.first)
        XCTAssertEqual(closedRow.liveness, .ended(exitCode: 7))
        XCTAssertEqual(closedRow.actions, [])
        XCTAssertNil(closedRow.checkpoint)
        XCTAssertNil(closedRow.openTab)

        // With an open watch tab, host can focus/close the watch display only, never terminate or read owner checkpoints.
        let watched = rows(["peer": .listed(.owner, [info(shared: true, exited: true)], requestedAt: instant)],
                           tabs: [.init(key: key(), ref: ref, state: .exited(exitCode: 7), attachedAt: nil, isSharedGuestWatch: true)],
                           archives: [archive(key())])
        let watchedRow = try XCTUnwrap(watched[.lastScreen]?.first)
        XCTAssertEqual(watchedRow.liveness, .ended(exitCode: 7))
        XCTAssertEqual(watchedRow.actions, [.focus, .closeDisplay])
        XCTAssertNil(watchedRow.checkpoint)
        XCTAssertEqual(watchedRow.openTab, ref)

        // After host list drops the exited visitor record altogether, the still-open watch tab MUST remain
        // visitor-scoped ([.focus, .closeDisplay] ONLY) and never degrade into owner history/reconnect actions.
        let dropped = rows(["peer": .listed(.owner, [], requestedAt: instant + .seconds(1))],
                           tabs: [.init(key: key(), ref: ref, state: .attached, attachedAt: instant, isSharedGuestWatch: true)],
                           archives: [archive(key())])
        let droppedRow = try XCTUnwrap(dropped[.lastScreen]?.first)
        XCTAssertEqual(droppedRow.liveness, .ended(exitCode: nil))
        XCTAssertEqual(droppedRow.actions, [.focus, .closeDisplay])
        XCTAssertNil(droppedRow.checkpoint)
        XCTAssertEqual(droppedRow.openTab, ref)
    }

    func testGuestScopeAndUnverifiedHosts() {
        for node in ["", "  ", "unverified"] {
            let id = key(node)
            let host: [String: TerminalHostListResult] = node == "unverified" ? [:] : [node: .listed(.owner, [info()], requestedAt: instant)]
            let result = rows(host, tabs: [.init(key: id, ref: ref, state: .attached, attachedAt: instant)], archives: [archive(id)],
                              failures: node == "unverified" ? [:] : [id: .init(hostExitConfirmed: false)])
            XCTAssertTrue(result.values.joined().isEmpty)
        }
        let other = rows(["peer": .listed(.guest, [info()], requestedAt: instant)])
        XCTAssertTrue(other.values.joined().isEmpty)
        let own = rows(["peer": .listed(.guest, [info(shared: true)], requestedAt: instant)])
        XCTAssertEqual(own[.active]?.first?.callerRole, .guest)
    }

    func testDirectMatrix() throws {
        let session = UUID()
        let id = TerminalSessionKey.direct(sessionID: session)
        let cp = TerminalCheckpointRef(key: id, sessionID: session, serverID: "ssh", title: "x", savedAt: date)
        let cases: [(TerminalOpenTab.State?, TerminalSessionLiveness, TerminalSessionGroup, Actions)] = [
            (.attached, .live, .active, [.focus, .closeDisplay]),
            (.failed, .unknownOffline, .active, [.focus, .closeDisplay]),
            (.disconnected, .ended(exitCode: nil), .lastScreen, [.focus, .closeDisplay, .reconnectNew, .forgetHistory]),
            (.history, .ended(exitCode: nil), .lastScreen, [.focus, .closeDisplay, .reconnectNew, .forgetHistory]),
            (nil, .ended(exitCode: nil), .lastScreen, [.viewHistory, .reconnectNew, .forgetHistory])
        ]
        for (state, life, group, actions) in cases {
            let tabs = state.map { [TerminalOpenTab(key: id, ref: ref, state: $0, attachedAt: $0 == .attached ? instant : nil)] } ?? []
            let row = try XCTUnwrap(rows([:], tabs: tabs, archives: [cp])[group]?.first)
            XCTAssertEqual(row.actions, actions)
            XCTAssertEqual(row.liveness, life)
            XCTAssertEqual(row.serverID, "ssh")
        }
    }

    func testIdentityAndMetadata() throws {
        let other = TerminalSessionKey.hosted(accountID: "b", hostNodeID: "peer", ptySessionID: "p")
        let newest = archive(key(), time: 5)
        let tab = TerminalOpenTab(key: key(), ref: ref, state: .attached, attachedAt: instant)
        let denial = TerminalSessionDenial(reason: "observer")
        let result = rows(["peer": .listed(.owner, [info(), info()], requestedAt: instant), "mac": .listed(.owner, [info()], requestedAt: instant)],
            tabs: [.init(key: key(), ref: .init(tabID: TerminalTabID()), state: .history, attachedAt: nil), tab],
            archives: [newest, archive(key()), archive(other), archive(key("unverified"))], denials: [key(): denial])
        XCTAssertEqual(result[.active]?.count, 2)
        XCTAssertNil(result[.lastScreen]?.first)
        let row = try XCTUnwrap(result[.active]?.first { $0.id == key() })
        XCTAssertEqual(row.openTab, ref)
        XCTAssertEqual(row.checkpoint, newest)
        XCTAssertEqual(row.hostInfo, info())
        XCTAssertEqual(row.serverID, "host")
        XCTAssertEqual(row.lastDenial, denial)
        XCTAssertTrue(row.actions.contains(.terminate))
        XCTAssertTrue(rows(["peer": .listed(.owner, [info()], requestedAt: instant)], tabs: [tab], account: "").values.joined().isEmpty)
        XCTAssertTrue(rows([:], tabs: [tab], archives: [newest]).values.joined().isEmpty)
    }

    func testDirectAndHostedDoNotMergeOnLocalFileID() throws {
        let hosted = archive(key())
        let direct = TerminalSessionKey.direct(sessionID: hosted.sessionID)
        let result = rows(["peer": .listed(.owner, [info()], requestedAt: instant)],
            tabs: [.init(key: direct, ref: ref, state: .attached, attachedAt: instant, serverID: "direct")], archives: [hosted])
        let active = try XCTUnwrap(result[.active])
        XCTAssertEqual(active.count, 2)
        XCTAssertEqual(active.first { $0.id == direct }?.serverID, "direct")
        XCTAssertEqual(active.first { $0.id == key() }?.checkpoint, hosted)
        XCTAssertNil(active.first { $0.id == key() }?.openTab)
    }

    func testRemovalRetrySurvivesLossOfSourcesAndNeverTerminatesAgain() throws {
        for confirmed in [true, false] {
            let failure = TerminalRemovalFailure(hostExitConfirmed: confirmed)
            let result = rows(["peer": .unreachable(.owner)], failures: [key(): failure])
            let row = try XCTUnwrap(result[confirmed ? .lastScreen : .active]?.first)
            XCTAssertEqual(row.removalFailure, failure)
            XCTAssertEqual(row.actions, [.retryRemoval])
        }
    }

    func testExitWinsOverFailedPaneInBothOrdersDespiteLiveHostList() throws {
        let hosts: [String: TerminalHostListResult] = ["peer": .listed(.owner, [info()], requestedAt: instant)]
        let other = TerminalOpenTabRef(windowID: ref.windowID, tabID: ref.tabID, paneID: TerminalPaneID())
        let failed = TerminalOpenTab(key: key(), ref: other, state: .failed, attachedAt: nil)
        let exited = TerminalOpenTab(key: key(), ref: ref, state: .exited(exitCode: 7), attachedAt: nil)
        let result = rows(hosts, tabs: [failed, exited])
        XCTAssertEqual(result, rows(hosts, tabs: [exited, failed]))
        XCTAssertEqual(result.values.joined().count, 1)
        let row = try XCTUnwrap(result[.lastScreen]?.first)
        XCTAssertEqual(row.openTab, ref)
        XCTAssertEqual(row.liveness, .ended(exitCode: 7))
        XCTAssertEqual(row.actions, [.focus, .closeDisplay, .forgetHistory, .reconnectNew])
    }

    func testEquivalentPanesHaveStableFocusTarget() {
        let hosts: [String: TerminalHostListResult] = ["peer": .listed(.owner, [info()], requestedAt: instant)]
        let other = TerminalOpenTabRef(windowID: ref.windowID, tabID: ref.tabID, paneID: TerminalPaneID())
        let first = TerminalOpenTab(key: key(), ref: ref, state: .attached, attachedAt: instant)
        let second = TerminalOpenTab(key: key(), ref: other, state: .attached, attachedAt: instant)
        XCTAssertEqual(rows(hosts, tabs: [first, second]), rows(hosts, tabs: [second, first]))

        let missing: [String: TerminalHostListResult] = ["peer": .listed(.owner, [], requestedAt: instant)]
        func pane(_ window: String, at time: ContinuousClock.Instant?) -> TerminalOpenTab {
            .init(key: key(), ref: .init(windowID: window, tabID: ref.tabID), state: .attached, attachedAt: time)
        }
        let latest = pane("a", at: instant + .seconds(1))
        let older = pane("b", at: instant - .seconds(1))
        let connecting = pane("c", at: nil)
        for tabs in [[older, latest, connecting], [connecting, latest, older], [latest, older, connecting]] {
            let row = rows(missing, tabs: tabs)[.active]?.first
            XCTAssertEqual(row?.openTab, latest.ref)
            XCTAssertEqual(row?.liveness, .live)
        }
    }
}

extension TerminalSessionDirectoryTests {
    func testHostListFreshnessIsIndependentOfDenial() throws {
        let id = key()
        let earlier = instant - .seconds(1)
        let later = instant + .seconds(1)
        let cases: [(ContinuousClock.Instant, TerminalOpenTab.State, [AirTTYPTYSessionInfo], TerminalSessionLiveness)] = [
            (earlier, .attached, [], .live),
            (instant, .attached, [], .live),
            (later, .attached, [], .ended(exitCode: nil)),
            (later, .attached, [info()], .live),
            (earlier, .attached, [info(exited: true)], .ended(exitCode: 7)),
            (earlier, .exited(exitCode: 3), [info()], .ended(exitCode: 3))
        ]
        for (request, state, sessions, expected) in cases {
            let tab = TerminalOpenTab(key: id, ref: ref, state: state, attachedAt: state == .attached ? instant : nil)
            for denial in [nil, TerminalSessionDenial(reason: "previous operation")] {
                let result = rows(["peer": .listed(.owner, sessions, requestedAt: request)],
                                  tabs: [tab], denials: denial.map { [id: $0] } ?? [:])
                let row = try XCTUnwrap(result.values.joined().first)
                XCTAssertEqual(row.liveness, expected)
                XCTAssertEqual(row.lastDenial, denial)
                XCTAssertEqual(row.actions.contains(.reconnectNew), expected != .live)
            }
        }
    }

    func testAttachedPaneAfterDeniedManagementRetainsHistory() throws {
        let id = key()
        let tab = TerminalOpenTab(key: id, ref: ref, state: .attached, attachedAt: instant - .seconds(1))
        let saved = archive(id)
        let denial = TerminalSessionDenial(reason: "denied")
        let cases: [(TerminalHostListResult, TerminalSessionLiveness)] = [
            (.listed(.owner, [], requestedAt: instant), .ended(exitCode: nil)),
            (.listed(.owner, [info()], requestedAt: instant), .live),
            (.unreachable(.owner), .unknownOffline),
            (.listed(.guest, [], requestedAt: instant), .live)
        ]
        for (list, expected) in cases {
            let result = rows(["peer": list], tabs: [tab], archives: [saved], denials: [id: denial])
            let ended = expected == .ended(exitCode: nil)
            let row = try XCTUnwrap(result[ended ? .lastScreen : .active]?.first)
            XCTAssertEqual(row.liveness, expected)
            XCTAssertEqual(row.openTab, ref)
            XCTAssertEqual(row.checkpoint, saved)
            XCTAssertEqual(row.lastDenial, denial)
            XCTAssertEqual(row.actions.contains(.reconnectNew), ended)
        }
    }

    func testSuccessfulButStaleListCannotEndAnAttachedPane() throws {
        for host in ["mac", "peer"] {
            for role in [TerminalSessionCallerRole.owner, .guest] {
                let tab = TerminalOpenTab(key: key(host), ref: ref, state: .attached, attachedAt: instant)
                let result = rows([host: .listed(role, [], requestedAt: instant - .seconds(1))], tabs: [tab], archives: [archive(key(host))])
                let row = try XCTUnwrap(result.values.flatMap { $0 }.first)
                XCTAssertEqual(row.liveness, .live)
                XCTAssertFalse(row.actions.contains(.reconnectNew))
                XCTAssertTrue(row.actions.contains(.detach))
                XCTAssertTrue(row.actions.contains(.focus))
                XCTAssertTrue(row.actions.isDisjoint(with: [.terminate, .rename]))
            }
        }
    }
}

extension TerminalSessionDirectoryTests {
    func testDirectHistoryNeedsOriginalServerToLaunchANewShell() throws {
        let id = UUID()
        for server in [nil, "original"] as [String?] {
            let cp = TerminalCheckpointRef(key: .direct(sessionID: id), sessionID: id,
                                           serverID: server, title: "old", savedAt: date)
            let row = try XCTUnwrap(rows([:], archives: [cp])[.lastScreen]?.first)
            XCTAssertEqual(row.actions.contains(.reconnectNew), server != nil)
            XCTAssertTrue(row.actions.contains(.viewHistory))
            XCTAssertTrue(row.actions.contains(.forgetHistory))
        }
    }
}
