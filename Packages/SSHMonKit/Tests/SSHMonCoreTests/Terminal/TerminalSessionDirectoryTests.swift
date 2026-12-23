import XCTest
@testable import SSHMonCore

final class TerminalSessionDirectoryTests: XCTestCase {
    private typealias Actions = Set<TerminalSessionAction>
    private let date = Date(timeIntervalSince1970: 100)
    private let ref = TerminalOpenTabRef(windowID: "window", tabID: UUID(), paneID: UUID())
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
                let result = rows([:], tabs: [.init(key: id, ref: ref, state: .history)],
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
        let owner: TerminalHostListResult = .listed(.owner, [info()])
        let guest: TerminalHostListResult = .listed(.guest, [info(shared: true)])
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
            (.listed(.owner, [info(exited: true)]), nil, true, .ended(exitCode: 7), .lastScreen, history),
            (.listed(.owner, []), nil, true, ended, .lastScreen, history),
            (.listed(.owner, []), .failed, true, ended, .lastScreen, [.focus, .closeDisplay, .forgetHistory]),
            (owner, .failed, true, .live, .active, [.focus, .attach, .detach, .forgetHistory, .rename, .terminate]),
            (offline, nil, true, .unknownOffline, .active, [.viewHistory, .forgetHistory]),
            (offline, .history, true, .unknownOffline, .active, [.focus, .closeDisplay, .forgetHistory]),
            (offline, .failed, true, .unknownOffline, .active, [.focus, .detach, .forgetHistory]),
            (offline, .exited(exitCode: nil), true, ended, .lastScreen,
             [.focus, .closeDisplay, .forgetHistory, .reconnectNew]),
            (guest, nil, false, .live, .active, [.attach, .terminate]),
            (guest, .attached, false, .live, .active, [.focus, .terminate, .forgetHistory, .detach]),
            (.listed(.guest, []), nil, true, .unknownOffline, .active, [.viewHistory, .forgetHistory]),
            (.unreachable(.guest), .attached, false, .unknownOffline, .active, [.focus, .forgetHistory, .detach]),
            (.listed(.guest, [info(shared: true, exited: true)]), nil, true,
             .ended(exitCode: 7), .lastScreen, history)
        ]
        for node in ["mac", "peer"] {
            for (index, item) in cases.enumerated() {
                let (list, state, saved, life, group, actions) = item
                let id = key(node)
                let tabs = state.map { [TerminalOpenTab(key: id, ref: ref, state: $0)] } ?? []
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

    func testOwnerManagingVisitorCannotReadEvenWithLocalCollision() throws {
        for (node, share, expected) in [("mac", "s" as String?, Actions([.terminate, .revokeShare])),
                                       ("mac", nil, [.terminate]), ("peer", "s", [.terminate])] {
            let id = key(node)
            let result = rows([node: .listed(.owner, [info(shared: true, shareID: share)])],
                              tabs: [.init(key: id, ref: ref, state: .attached)], archives: [archive(id)])
            let row = try XCTUnwrap(result[.active]?.first)
            XCTAssertEqual(row.actions, expected)
            XCTAssertNil(row.openTab)
            XCTAssertNil(row.checkpoint)
            XCTAssertNil(result[.lastScreen]?.first)
        }
    }

    func testVisitorExitDoesNotExposeLocalHistoryOrOfferAnotherTermination() throws {
        let result = rows(["peer": .listed(.owner, [info(shared: true, exited: true)])],
                          tabs: [.init(key: key(), ref: ref, state: .exited(exitCode: 8))],
                          archives: [archive(key())])
        let row = try XCTUnwrap(result[.lastScreen]?.first)
        XCTAssertEqual(row.liveness, .ended(exitCode: 7))
        XCTAssertEqual(row.actions, [])
        XCTAssertNil(row.checkpoint)
        XCTAssertNil(row.openTab)
    }

    func testGuestScopeAndUnverifiedHosts() {
        for node in ["", "  ", "unverified"] {
            let id = key(node)
            let host: [String: TerminalHostListResult] = node == "unverified" ? [:] : [node: .listed(.owner, [info()])]
            let result = rows(host, tabs: [.init(key: id, ref: ref, state: .attached)], archives: [archive(id)],
                              failures: node == "unverified" ? [:] : [id: .init(hostExitConfirmed: false)])
            XCTAssertTrue(result.values.joined().isEmpty)
        }
        let other = rows(["peer": .listed(.guest, [info()])])
        XCTAssertTrue(other.values.joined().isEmpty)
        let own = rows(["peer": .listed(.guest, [info(shared: true)])])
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
            let tabs = state.map { [TerminalOpenTab(key: id, ref: ref, state: $0)] } ?? []
            let row = try XCTUnwrap(rows([:], tabs: tabs, archives: [cp])[group]?.first)
            XCTAssertEqual(row.actions, actions)
            XCTAssertEqual(row.liveness, life)
            XCTAssertEqual(row.serverID, "ssh")
        }
    }

    func testIdentityAndMetadata() throws {
        let other = TerminalSessionKey.hosted(accountID: "b", hostNodeID: "peer", ptySessionID: "p")
        let newest = archive(key(), time: 5)
        let tab = TerminalOpenTab(key: key(), ref: ref, state: .attached)
        let denial = TerminalSessionDenial(reason: "observer")
        let result = rows(["peer": .listed(.owner, [info(), info()]), "mac": .listed(.owner, [info()])],
            tabs: [.init(key: key(), ref: .init(tabID: UUID()), state: .history), tab],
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
        XCTAssertTrue(rows(["peer": .listed(.owner, [info()])], tabs: [tab], account: "").values.joined().isEmpty)
        XCTAssertTrue(rows([:], tabs: [tab], archives: [newest]).values.joined().isEmpty)
    }

    func testDirectAndHostedDoNotMergeOnLocalFileID() throws {
        let hosted = archive(key())
        let direct = TerminalSessionKey.direct(sessionID: hosted.sessionID)
        let result = rows(["peer": .listed(.owner, [info()])],
            tabs: [.init(key: direct, ref: ref, state: .attached, serverID: "direct")], archives: [hosted])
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
        let hosts: [String: TerminalHostListResult] = ["peer": .listed(.owner, [info()])]
        let other = TerminalOpenTabRef(windowID: ref.windowID, tabID: ref.tabID, paneID: UUID())
        let failed = TerminalOpenTab(key: key(), ref: other, state: .failed)
        let exited = TerminalOpenTab(key: key(), ref: ref, state: .exited(exitCode: 7))
        let result = rows(hosts, tabs: [failed, exited])
        XCTAssertEqual(result, rows(hosts, tabs: [exited, failed]))
        XCTAssertEqual(result.values.joined().count, 1)
        let row = try XCTUnwrap(result[.lastScreen]?.first)
        XCTAssertEqual(row.openTab, ref)
        XCTAssertEqual(row.liveness, .ended(exitCode: 7))
        XCTAssertEqual(row.actions, [.focus, .closeDisplay, .forgetHistory, .reconnectNew])
    }

    func testEquivalentPanesHaveStableFocusTarget() {
        let hosts: [String: TerminalHostListResult] = ["peer": .listed(.owner, [info()])]
        let other = TerminalOpenTabRef(windowID: ref.windowID, tabID: ref.tabID, paneID: UUID())
        let first = TerminalOpenTab(key: key(), ref: ref, state: .attached)
        let second = TerminalOpenTab(key: key(), ref: other, state: .attached)
        XCTAssertEqual(rows(hosts, tabs: [first, second]), rows(hosts, tabs: [second, first]))
    }
}

extension TerminalSessionDirectoryTests {
    func testSuccessfulButStaleListCannotEndAnAttachedPane() throws {
        for host in ["mac", "peer"] {
            for role in [TerminalSessionCallerRole.owner, .guest] {
                let tab = TerminalOpenTab(key: key(host), ref: ref, state: .attached)
                let result = rows([host: .listed(role, [])], tabs: [tab], archives: [archive(key(host))])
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
