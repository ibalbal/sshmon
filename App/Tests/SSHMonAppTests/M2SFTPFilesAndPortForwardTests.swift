import Darwin
import Foundation
import XCTest
@testable import SSHMonApp
@testable import SSHMonCore
@testable import SSHMonSSHMac

final class M2SFTPFilesAndPortForwardTests: XCTestCase {
    @MainActor
    func testExternalEditDefaultStagingRootLivesInsideTemporaryDirectoryWith0700AndRejectsSymlink() throws {
        let sessionID = UUID()
        let manager = SFTPExternalEditManager(sessionID: sessionID)
        let tempRoot = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path
        let resolvedRoot = manager.rootBaseDirectoryURL.resolvingSymlinksInPath().path

        XCTAssertEqual(manager.rootBaseDirectoryURL.lastPathComponent, "airtty-edit-\(getuid())")
        XCTAssertFalse(manager.rootBaseDirectoryURL.path.hasPrefix("/tmp/sm-edit-"))
        XCTAssertTrue(
            LocalWorkspaceFileProvider.isPath(resolvedRoot, insideCanonicalRoot: tempRoot),
            "Staging root \(resolvedRoot) must remain inside temporaryDirectory \(tempRoot)"
        )

        let prepared = try manager.prepareSessionStagingDirectory()
        defer { manager.stopAll() }
        var st = Darwin.stat()
        XCTAssertEqual(Darwin.lstat(manager.rootBaseDirectoryURL.path, &st), 0)
        XCTAssertEqual(st.st_mode & S_IFMT, S_IFDIR)
        XCTAssertEqual(st.st_mode & 0o777, 0o700)
        XCTAssertEqual(Darwin.lstat(prepared.path, &st), 0)
        XCTAssertEqual(st.st_mode & 0o777, 0o700)

        // Verify symlink planted at staging root is rejected.
        let sandbox = FileManager.default.temporaryDirectory
            .appendingPathComponent("airtty-symlink-stage-\(UUID().uuidString)", isDirectory: true)
        let decoy = sandbox.appendingPathComponent("decoy", isDirectory: true)
        try FileManager.default.createDirectory(at: decoy, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: sandbox) }

        let symlinkRoot = SFTPExternalEditManager.defaultRootBaseDirectoryURL(temporaryDirectory: sandbox)
        try FileManager.default.createSymbolicLink(at: symlinkRoot, withDestinationURL: decoy)
        let attackerManager = SFTPExternalEditManager(sessionID: UUID(), rootBaseDirectoryURL: symlinkRoot)
        XCTAssertThrowsError(try attackerManager.prepareSessionStagingDirectory())
    }

    func testOrphanSweeperCleansDeadAirttyEditStagingDirectories() throws {
        let sandbox = FileManager.default.temporaryDirectory
            .appendingPathComponent("airtty-sweep-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: sandbox, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: sandbox) }

        let editParent = sandbox.appendingPathComponent("airtty-edit-\(getuid())", isDirectory: true)
        let deadSession = try SFTPSecureStaging.ensureSecureDirectoryChain(root: editParent, components: [UUID().uuidString])
        SSHOrphanSweeper.writeOwnerRecord(in: deadSession, appPID: 999_999)
        let liveSession = try SFTPSecureStaging.ensureSecureDirectoryChain(root: editParent, components: [UUID().uuidString])
        SSHOrphanSweeper.writeOwnerRecord(in: liveSession, appPID: getpid())

        SSHOrphanSweeper.sweepStagingDirectories(in: sandbox, currentPID: getpid())
        XCTAssertFalse(FileManager.default.fileExists(atPath: deadSession.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: liveSession.path))

        // Verify additionalStagingRoots sweeps extra roots only when explicitly requested (MAS hygiene).
        let extraRoot = sandbox.appendingPathComponent("extra-legacy", isDirectory: true)
        try FileManager.default.createDirectory(at: extraRoot, withIntermediateDirectories: true)
        let extraParent = extraRoot.appendingPathComponent("sm-edit-\(getuid())", isDirectory: true)
        let extraDead = try SFTPSecureStaging.ensureSecureDirectoryChain(root: extraParent, components: [UUID().uuidString])
        SSHOrphanSweeper.writeOwnerRecord(in: extraDead, appPID: 999_999)
        let isolatedTemp = sandbox.appendingPathComponent("isolated-temp", isDirectory: true)
        try FileManager.default.createDirectory(at: isolatedTemp, withIntermediateDirectories: true)
        SSHOrphanSweeper.sweep(in: isolatedTemp, currentPID: getpid())
        XCTAssertTrue(FileManager.default.fileExists(atPath: extraDead.path), "Extra root must not be swept unless passed")
        SSHOrphanSweeper.sweep(in: isolatedTemp, currentPID: getpid(), additionalStagingRoots: [extraRoot])
        XCTAssertFalse(FileManager.default.fileExists(atPath: extraDead.path))
    }

    @MainActor
    func testSFTPSessionsKeyedByWorkspaceWhilePreservingHostSingletonForwarding() async throws {
        let model = AppModel(isDemo: true)
        let hostID = try XCTUnwrap(model.servers.first?.id)
        let wsA = UUID()
        let wsB = UUID()

        let defaultSession = try XCTUnwrap(model.sftpSession(for: hostID))
        XCTAssertTrue(defaultSession === model.sftpSession(for: .host(hostID)))
        XCTAssertEqual(defaultSession.sessionKey, .host(hostID))

        let sessionA = try XCTUnwrap(
            model.sftpSession(for: hostID, workspaceID: wsA, rootAnchorPath: "/home/deploy/app", isLockedToRoot: true)
        )
        let sessionB = try XCTUnwrap(
            model.sftpSession(for: hostID, workspaceID: wsB, rootAnchorPath: "/var/log", isLockedToRoot: false)
        )
        XCTAssertFalse(sessionA === defaultSession)
        XCTAssertFalse(sessionA === sessionB)
        XCTAssertEqual(model.existingSFTPSessions(forHost: hostID).count, 3)

        // Independent paths & root-lock enforcement
        sessionA.activate()
        sessionA.navigate(to: "/home/deploy/app")
        XCTAssertEqual(sessionA.currentPath, "/home/deploy/app")
        XCTAssertFalse(sessionA.canGoUp, "Locked workspace session cannot go above its rootAnchorPath")
        sessionA.navigate(to: "/etc")
        XCTAssertEqual(sessionA.currentPath, "/home/deploy/app", "Locked workspace session must block navigation outside rootAnchorPath")

        sessionB.activate()
        sessionB.navigate(to: "/var/log")
        XCTAssertEqual(sessionB.currentPath, "/var/log")
        XCTAssertTrue(sessionB.canGoUp)

        XCTAssertEqual(sessionA.initialDirectoryCandidate(explicit: nil, detectedHome: "/home/deploy"), "/home/deploy/app")
        XCTAssertEqual(sessionA.initialDirectoryCandidate(explicit: "/etc", detectedHome: "/home/deploy"), "/home/deploy/app")

        // Per-tab `.workspace(hostID:, workspaceID:, sessionID:)` is cleaned up when tab is removed.
        let tab = try XCTUnwrap(model.createAdditionalTerminalSession(for: hostID))
        let tabKey = SFTPSessionKey.workspace(hostID: hostID, workspaceID: wsA, sessionID: tab.id)
        _ = try XCTUnwrap(model.sftpSession(for: tabKey))
        XCTAssertNotNil(model.existingSFTPSession(for: tabKey))
        model.removeIdleDuplicateSessionIfUnused(tab.id)
        XCTAssertNil(model.existingSFTPSession(for: tabKey), "Closing a terminal tab must release its scoped SFTP session")

        // Discarding one workspace leaves sibling & host default alive.
        model.discardSFTPSession(for: .workspace(hostID: hostID, workspaceID: wsA))
        XCTAssertNil(model.existingSFTPSession(for: hostID, workspaceID: wsA))
        XCTAssertNotNil(model.existingSFTPSession(for: hostID, workspaceID: wsB))
        XCTAssertNotNil(model.existingSFTPSession(for: hostID))

        // Discarding host removes all remaining SFTP sessions for that host.
        model.discardTerminal(for: hostID)
        XCTAssertTrue(model.existingSFTPSessions(forHost: hostID).isEmpty)
        await model.shutdown()
    }

    @MainActor
    func testTerminalForwardUsesConnectionServiceAndClearsOwnedRules() async throws {
        let defaultsName = "airtty.test.ephemeral-forward.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsName))
        defer { defaults.removePersistentDomain(forName: defaultsName) }
        let service = FakeConnectionService()
        let server = ServerDefinition(host: "host.example", username: "alice", usesSSHConfig: false)
        let model = AppModel(
            isDemo: false, autoLaunchMeshDaemon: false, customDefaults: defaults,
            initialServers: [server], connectionService: service
        )
        let owner = UUID()
        do {
            _ = try await model.establishEphemeralLocalPortForward(for: server.id, ownerSessionID: owner, remotePort: 0)
            XCTFail("Expected invalid port to be rejected before syncing")
        } catch SSHError.invalidConfiguration {}
        XCTAssertTrue(service.recordedForwardSyncs.isEmpty)

        let port = try await model.establishEphemeralLocalPortForward(for: server.id, ownerSessionID: owner, remotePort: 8080)
        let reused = try await model.establishEphemeralLocalPortForward(for: server.id, ownerSessionID: owner, remotePort: 8080)
        XCTAssertEqual(port, reused)
        XCTAssertTrue((1...65_535).contains(port))
        XCTAssertEqual(service.recordedForwardSyncs.count, 1)
        let start = try XCTUnwrap(service.recordedForwardSyncs.first)
        XCTAssertEqual(start.target?.host, server.host)
        XCTAssertEqual(start.rules.first?.bindPort, 0)
        XCTAssertEqual(start.rules.first?.targetPort, 8080)

        await model.cleanupEphemeralLocalPortForwards(for: server.id, ownerSessionID: owner)?.value
        XCTAssertEqual(service.recordedForwardSyncs.count, 2)
        let cleanup = try XCTUnwrap(service.recordedForwardSyncs.last)
        XCTAssertNil(cleanup.target)
        XCTAssertTrue(cleanup.rules.isEmpty)
        XCTAssertNil(model.existingActiveBoundLocalPort(for: server.id, remotePort: 8080))

        service.scriptErrors([AirTTYConnError(code: .daemonUnavailable, message: "offline")], for: .syncForwards)
        do {
            _ = try await model.establishEphemeralLocalPortForward(for: server.id, ownerSessionID: owner, remotePort: 9090)
            XCTFail("Expected the service error")
        } catch let error as AirTTYConnError {
            XCTAssertEqual(error.code, .daemonUnavailable)
        }
        XCTAssertTrue(model.portForwards.ephemeralRules(for: server.id).isEmpty)
        await model.shutdown()
    }
}
