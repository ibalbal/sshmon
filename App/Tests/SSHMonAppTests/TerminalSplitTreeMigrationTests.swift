import AppKit
import Foundation
import SSHMonTestSupport
import SwiftUI
import XCTest
@testable import SwiftTerm
@testable import SSHMonApp
@testable import SSHMonCore
@testable import SSHMonSSHMac

final class TerminalSplitTreeMigrationTests: XCTestCase {

    let testRoute = AirTTYRoute(
        kind: .direct,
        engine: .sshcore,
        rttMs: 8,
        observedAt: Date(timeIntervalSince1970: 1_765_171_200)
    )

    // MARK: - A1: Single-leaf initialization

    @MainActor
    func testA1_InitialSingleLeafMatchesPrimaryAndFocused() {
        _ = NSApplication.shared
        let server = ServerDefinition(name: "a1-host", host: "203.0.113.10", username: "deploy")
        let primary = SSHTerminalSession(server: server, isDemo: true, appearanceStore: makeTestAppearanceStore())
        defer { primary.stop() }

        let container = primary.splitContainer
        XCTAssertEqual(container.splitTree, TerminalSplitTree(leaf: primary.id))
        XCTAssertEqual(container.rootNode, .leaf(primary.id))
        XCTAssertEqual(container.leafIDs, [primary.id])
        XCTAssertEqual(container.focusedSessionID, primary.id)
        XCTAssertTrue(container.focusedSession === primary)
        XCTAssertTrue(container.displaySession === primary)
        XCTAssertEqual(container.paneCount, 1)
        XCTAssertFalse(container.hasSplits)
        XCTAssertTrue(container.canSplit)
        XCTAssertTrue(container.contains(primary.id))
        XCTAssertFalse(container.contains(TerminalPaneID()))
    }

    // MARK: - A2: Horizontal & vertical splits

    @MainActor
    func testA2_HorizontalAndVerticalSplitsPreserveReadingOrderAxesAndFocus() throws {
        _ = NSApplication.shared
        let server = ServerDefinition(name: "a2-host", host: "203.0.113.11", username: "deploy")
        let primary = SSHTerminalSession(server: server, isDemo: true, appearanceStore: makeTestAppearanceStore())
        primary.showPreview()
        defer { primary.stop() }

        let container = primary.splitContainer
        let right = try XCTUnwrap(container.split(axis: .horizontal))
        XCTAssertEqual(container.leafIDs, [primary.id, right.id])
        XCTAssertEqual(container.panes.map(\.id), [primary.id, right.id])
        XCTAssertEqual(container.focusedSessionID, right.id)
        XCTAssertTrue(container.focusedSession === right)

        guard case .split(let rootID, let rootAxis, .leaf(let firstLeaf), .leaf(let secondLeaf), let rootRatio) = try XCTUnwrap(container.rootNode) else {
            return XCTFail("Expected horizontal split at root")
        }
        XCTAssertEqual(rootAxis, .horizontal)
        XCTAssertEqual(firstLeaf, primary.id)
        XCTAssertEqual(secondLeaf, right.id)
        XCTAssertEqual(rootRatio, 0.5, accuracy: 1e-9)

        let bottomRight = try XCTUnwrap(container.split(axis: .vertical, from: right.id))
        XCTAssertEqual(container.leafIDs, [primary.id, right.id, bottomRight.id])
        XCTAssertEqual(container.panes.map(\.id), [primary.id, right.id, bottomRight.id])
        XCTAssertEqual(container.focusedSessionID, bottomRight.id)

        guard case .split(
            let outerID,
            .horizontal,
            .leaf(let leftID),
            .split(_, .vertical, .leaf(let topRightID), .leaf(let botRightID), let childRatio),
            _
        ) = try XCTUnwrap(container.rootNode) else {
            return XCTFail("Expected horizontal -> vertical nested split tree")
        }
        XCTAssertEqual(outerID, rootID)
        XCTAssertEqual(leftID, primary.id)
        XCTAssertEqual(topRightID, right.id)
        XCTAssertEqual(botRightID, bottomRight.id)
        XCTAssertEqual(childRatio, 0.5, accuracy: 1e-9)
    }

    // MARK: - A3: Asymmetric nested geometric neighbor vs reading-order cycling

    @MainActor
    func testA3_AsymmetricNestedGeometricNeighborMatchesSharedTreeWhileNextPrevStayReadingOrder() throws {
        _ = NSApplication.shared
        let server = ServerDefinition(name: "a3-host", host: "203.0.113.12", username: "deploy")
        let paneA = SSHTerminalSession(server: server, isDemo: true, appearanceStore: makeTestAppearanceStore())
        paneA.showPreview()
        defer { paneA.stop() }

        let container = paneA.splitContainer
        let paneB = try XCTUnwrap(container.split(axis: .horizontal, from: paneA.id))
        let paneC = try XCTUnwrap(container.split(axis: .vertical, from: paneB.id))

        guard case .split(_, .horizontal, .leaf(paneA.id), .split(let childSplitID, .vertical, _, _, _), _) = try XCTUnwrap(container.rootNode) else {
            return XCTFail("Expected nested vertical split on right branch")
        }
        container.updateRatio(splitID: childSplitID, ratio: 0.2)
        let paneD = try XCTUnwrap(container.split(axis: .horizontal, from: paneC.id))

        let tree = container.splitTree
        let allIDs = [paneA.id, paneB.id, paneC.id, paneD.id]
        let allDirections: [TerminalSplitTree.Direction] = [.left, .right, .up, .down]
        for id in allIDs {
            for dir in allDirections {
                XCTAssertEqual(
                    container.neighbor(of: id, direction: dir),
                    tree.neighbor(of: id, dir),
                    "Container geometric neighbor must match TerminalSplitTree.neighbor for \(dir)"
                )
            }
        }

        // At ratio 0.2, C occupies 80% of the right height, so A -> right selects C.
        XCTAssertEqual(container.neighbor(of: paneA.id, direction: .right), paneC.id)
        XCTAssertEqual(container.neighbor(of: paneD.id, direction: .left), paneC.id)
        XCTAssertEqual(container.neighbor(of: paneC.id, direction: .up), paneB.id)
        XCTAssertEqual(container.neighbor(of: paneB.id, direction: .down), paneC.id)
        XCTAssertNil(container.neighbor(of: paneA.id, direction: .left))
        XCTAssertNil(container.neighbor(of: paneB.id, direction: .right))

        // Shift ratio to 0.8 -> B now occupies 80% of the right height, so A -> right selects B.
        container.updateRatio(splitID: childSplitID, ratio: 0.8)
        XCTAssertEqual(container.neighbor(of: paneA.id, direction: .right), paneB.id)

        container.focus(paneA.id, makeFirstResponder: false)
        XCTAssertEqual(container.neighbor(direction: .right), paneB.id)
        container.focus(paneB.id, makeFirstResponder: false)
        XCTAssertNil(container.neighbor(direction: .right))
        XCTAssertEqual(container.focusedSessionID, paneB.id)

        // Reading-order wrap-around (`focusNextPane` / `focusPreviousPane`) remains independent of geometry.
        XCTAssertEqual(container.leafIDs, [paneA.id, paneB.id, paneC.id, paneD.id])
        container.focus(paneD.id, makeFirstResponder: false)
        container.focusNextPane()
        XCTAssertEqual(container.focusedSessionID, paneA.id)
        container.focusPreviousPane()
        XCTAssertEqual(container.focusedSessionID, paneD.id)
        container.focusPreviousPane()
        XCTAssertEqual(container.focusedSessionID, paneC.id)
    }

    // MARK: - A4: 8-leaf cap, invalid target & duplicate UUID guard (zero orphans)

    @MainActor
    func testA4_EightLeafCapAndInvalidOrDuplicateSplitsCreateZeroOrphanCompanions() throws {
        _ = NSApplication.shared
        let server = ServerDefinition(name: "a4-host", host: "203.0.113.13", username: "deploy")
        let primary = SSHTerminalSession(server: server, isDemo: true, appearanceStore: makeTestAppearanceStore())
        primary.showPreview()
        defer { primary.stop() }

        let container = primary.splitContainer
        XCTAssertEqual(TerminalSplitTree.maxLeaves, 8)

        var factoryCalls = 0
        primary.crossServerSessionFactory = { resolvedServer, _, explicitID, _ in
            factoryCalls += 1
            return SSHTerminalSession(id: explicitID ?? TerminalPaneID(), server: resolvedServer, isDemo: true, appearanceStore: primary.appearanceStore)
        }

        // Invalid explicit target must be rejected BEFORE calling companion factory.
        XCTAssertNil(container.split(axis: .horizontal, from: TerminalPaneID()))
        XCTAssertEqual(factoryCalls, 0)
        XCTAssertEqual(container.paneCount, 1)
        XCTAssertTrue(container.companions.isEmpty)

        // Duplicate UUID matching primary must be rejected without wiring, starting, or storing.
        var duplicatePrimary: SSHTerminalSession?
        primary.crossServerSessionFactory = { resolvedServer, _, _, _ in
            factoryCalls += 1
            let dup = SSHTerminalSession(id: primary.id, server: resolvedServer, isDemo: true, appearanceStore: primary.appearanceStore)
            duplicatePrimary = dup
            return dup
        }
        XCTAssertNil(container.split(axis: .horizontal))
        XCTAssertEqual(container.paneCount, 1)
        XCTAssertTrue(container.companions.isEmpty)
        XCTAssertEqual(container.focusedSessionID, primary.id)
        XCTAssertNil(duplicatePrimary?.owningSplitContainer)
        XCTAssertFalse(duplicatePrimary?.hasStarted ?? true)

        // Restore normal factory and split up to 8 leaves (7 companions).
        factoryCalls = 0
        primary.crossServerSessionFactory = { resolvedServer, _, explicitID, _ in
            factoryCalls += 1
            return SSHTerminalSession(id: explicitID ?? TerminalPaneID(), server: resolvedServer, isDemo: true, appearanceStore: primary.appearanceStore)
        }

        var created: [SSHTerminalSession] = []
        for idx in 0..<7 {
            let pane = try XCTUnwrap(container.split(axis: idx.isMultiple(of: 2) ? .horizontal : .vertical))
            created.append(pane)
        }
        XCTAssertEqual(factoryCalls, 7)
        XCTAssertEqual(container.paneCount, 8)
        XCTAssertEqual(container.companions.count, 7)
        XCTAssertFalse(container.canSplit)

        // 9th pane request MUST be rejected BEFORE calling factory (counter remains 7, never 8).
        XCTAssertNil(container.split(axis: .horizontal))
        XCTAssertNil(container.split(axis: .vertical, from: primary.id))
        XCTAssertEqual(factoryCalls, 7, "9th pane must be rejected before creating a companion session")
        XCTAssertEqual(container.paneCount, 8)
        XCTAssertEqual(container.companions.count, 7)

        // Close one companion, then verify duplicate UUID matching an existing surviving companion is rejected.
        let survivor = created[0]
        primary.splitContainer.requestClosePane(created[6].id)
        XCTAssertEqual(container.paneCount, 7)

        var duplicateCompanion: SSHTerminalSession?
        primary.crossServerSessionFactory = { resolvedServer, _, _, _ in
            let dup = SSHTerminalSession(id: survivor.id, server: resolvedServer, isDemo: true, appearanceStore: primary.appearanceStore)
            duplicateCompanion = dup
            return dup
        }
        XCTAssertNil(container.split(axis: .horizontal))
        XCTAssertEqual(container.paneCount, 7)
        XCTAssertEqual(container.companions.count, 6)
        XCTAssertNil(duplicateCompanion?.owningSplitContainer)
        XCTAssertFalse(duplicateCompanion?.hasStarted ?? true)

        // A closed primary is no longer one of the tab's panes: its UUID can come back as a
        // new pane (the session list reopens an archive under its pane ID), and the tab then
        // answers with that new pane rather than the closed anchor.
        primary.splitContainer.requestClosePane(primary.id)
        XCTAssertEqual(container.paneCount, 6)
        XCTAssertNil(container.session(for: primary.id))
        primary.crossServerSessionFactory = { resolvedServer, _, _, _ in
            SSHTerminalSession(id: primary.id, server: resolvedServer, isDemo: true, appearanceStore: primary.appearanceStore)
        }
        let returned = try XCTUnwrap(container.split(axis: .horizontal))
        XCTAssertEqual(container.paneCount, 7)
        XCTAssertTrue(container.session(for: primary.id) === returned)
        XCTAssertFalse(container.panes.contains { $0 === primary })
    }

    // MARK: - A5: Ratio boundaries & single-divider reset

    @MainActor
    func testA5_RatioBoundariesAndSingleDividerReset() throws {
        _ = NSApplication.shared
        let server = ServerDefinition(name: "a5-host", host: "203.0.113.14", username: "deploy")
        let primary = SSHTerminalSession(server: server, isDemo: true, appearanceStore: makeTestAppearanceStore())
        defer { primary.stop() }

        let container = primary.splitContainer
        let pane2 = try XCTUnwrap(container.split(axis: .horizontal))
        _ = try XCTUnwrap(container.split(axis: .vertical, from: pane2.id))

        guard case .split(let rootID, _, _, .split(let childID, _, _, _, _), _) = try XCTUnwrap(container.rootNode) else {
            return XCTFail("Expected nested split")
        }

        func ratios() throws -> (Double, Double) {
            guard case .split(_, _, _, .split(_, _, _, _, let cRatio), let rRatio) = try XCTUnwrap(container.rootNode) else {
                XCTFail("Expected nested split")
                return (0, 0)
            }
            return (rRatio, cRatio)
        }

        // Clamp bounds: 0.1 and 0.9
        container.updateRatio(splitID: rootID, ratio: 0.01)
        container.updateRatio(splitID: childID, ratio: 0.99)
        var pair = try ratios()
        XCTAssertEqual(pair.0, 0.1, accuracy: 1e-9)
        XCTAssertEqual(pair.1, 0.9, accuracy: 1e-9)

        // Non-finite inputs reset that split to 0.5
        for nonFinite in [Double.nan, Double.infinity, -Double.infinity] {
            container.updateRatio(splitID: rootID, ratio: 0.32)
            container.updateRatio(splitID: rootID, ratio: nonFinite)
            pair = try ratios()
            XCTAssertEqual(pair.0, 0.5, accuracy: 1e-9)
            XCTAssertEqual(pair.1, 0.9, accuracy: 1e-9, "Non-finite root ratio must not alter child ratio")
        }

        // Single-divider double-click reset MUST reset ONLY the target divider, NOT equalize the tree.
        container.updateRatio(splitID: rootID, ratio: 0.25)
        container.updateRatio(splitID: childID, ratio: 0.78)
        container.focus(pane2.id, makeFirstResponder: false)
        container.resetRatio(splitID: rootID)
        pair = try ratios()
        XCTAssertEqual(pair.0, 0.5, accuracy: 1e-9)
        XCTAssertEqual(pair.1, 0.78, accuracy: 1e-9, "resetRatio(splitID:) must NOT call equalize() on sibling/nested dividers")
        XCTAssertEqual(container.focusedSessionID, pane2.id)

        // Resetting only childID restores childID to 0.5 while leaving rootID untouched.
        container.updateRatio(splitID: rootID, ratio: 0.22)
        container.resetRatio(splitID: childID)
        pair = try ratios()
        XCTAssertEqual(pair.0, 0.22, accuracy: 1e-9, "resetRatio(childID) must NOT alter root ratio")
        XCTAssertEqual(pair.1, 0.5, accuracy: 1e-9)
        XCTAssertEqual(container.focusedSessionID, pane2.id)
    }

    // MARK: - A6: Same-host split CWD inheritance

    @MainActor
    func testA6_SameHostSplitInheritsCurrentlyFocusedPaneWorkingDirectory() throws {
        _ = NSApplication.shared
        let server = ServerDefinition(name: "a6-host", host: "203.0.113.15", username: "deploy")
        let primary = SSHTerminalSession(server: server, isDemo: true, appearanceStore: makeTestAppearanceStore())
        primary.showPreview()
        defer { primary.stop() }

        primary.publishVerifiedDirectory("/srv/app")
        let pane2 = try XCTUnwrap(primary.splitRight())
        XCTAssertEqual(pane2.ownWorkingDirectoryForNewTab, "/srv/app")

        pane2.publishVerifiedDirectory("/var/log/api")
        XCTAssertEqual(primary.currentWorkingDirectoryForNewTab, "/var/log/api")

        // Splitting with pane2 focused inherits pane2's CWD, not primary's.
        let pane3 = try XCTUnwrap(primary.splitDown())
        XCTAssertEqual(pane3.ownWorkingDirectoryForNewTab, "/var/log/api")

        // Focusing back to primary and splitting inherits primary's CWD.
        primary.splitContainer.focus(primary.id, makeFirstResponder: false)
        let pane4 = try XCTUnwrap(primary.splitDown())
        XCTAssertEqual(pane4.ownWorkingDirectoryForNewTab, "/srv/app")
    }

    // MARK: - A7: Cross-host split isolation

    @MainActor
    func testA7_CrossHostSplitIsolatesDirectoryJumpHostAndSessionCallbacks() throws {
        _ = NSApplication.shared
        let jump = SSHJumpChannel(name: "bastion-a", host: "203.0.113.2", username: "jump")
        let serverA = ServerDefinition(name: "host-a", host: "203.0.113.16", username: "deploy", jumpChannelID: jump.id)
        let serverB = ServerDefinition(name: "host-b", host: "203.0.113.17", username: "postgres")
        let primary = SSHTerminalSession(server: serverA, isDemo: true, jumpHost: jump, appearanceStore: makeTestAppearanceStore())
        primary.showPreview()
        defer { primary.stop() }

        var remoteDirsForA: [String] = []
        primary.shouldLiveSyncDirectory = { true }
        primary.onRemoteDirectoryChanged = { remoteDirsForA.append($0) }
        primary.sftpSessionProvider = { nil }
        primary.existingBoundLocalPortProvider = { _ in 9999 }
        primary.publishVerifiedDirectory("/srv/secret-a")
        XCTAssertEqual(remoteDirsForA, ["/srv/secret-a"])
        remoteDirsForA.removeAll()

        let crossPane = try XCTUnwrap(primary.splitRight(server: serverB))
        XCTAssertEqual(crossPane.server.id, serverB.id)
        XCTAssertNil(crossPane.storedJumpHost, "Cross-host split must not inherit source host's jumpHost")
        XCTAssertNotEqual(crossPane.ownWorkingDirectoryForNewTab, "/srv/secret-a")
        XCTAssertNil(crossPane.sftpSessionProvider)
        XCTAssertNil(crossPane.existingBoundLocalPortProvider)

        // Cross-host companion's CWD must NOT bleed into primary.currentWorkingDirectoryForNewTab or A's SFTP sync.
        crossPane.publishVerifiedDirectory("/var/lib/postgresql")
        XCTAssertEqual(crossPane.ownWorkingDirectoryForNewTab, "/var/lib/postgresql")
        XCTAssertEqual(
            primary.currentWorkingDirectoryForNewTab,
            "/srv/secret-a",
            "Cross-server focused pane CWD must not leak into primary host's new-tab CWD"
        )
        XCTAssertTrue(remoteDirsForA.isEmpty, "Cross-server pane must not forward remote CWD into host-a SFTP sync")
    }
}
