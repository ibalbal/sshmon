import AppKit
import Foundation
import SwiftUI
import XCTest
@testable import SSHMonApp
@testable import SSHMonCore

/// Verifies that retired `ServerDefinition.spriteID` JSON keys decode harmlessly while
/// host rows render calm SF Symbols without disrupting live SSH/SFTP sessions on metadata save.
@MainActor
final class ServerSpritePersistenceTests: XCTestCase {
    func testLegacyServerJSONContainingSpriteIDDecodesHarmlesslyAndOmitsKeyOnSave() throws {
        let id = UUID()
        let legacyJSON = """
        [
          {
            "id": "\(id.uuidString)",
            "name": "api-01",
            "host": "198.51.100.10",
            "port": 22,
            "username": "deploy",
            "authentication": "agent",
            "usesSSHConfig": false,
            "spriteID": "courier"
          },
          {
            "id": "\(UUID().uuidString)",
            "name": "legacy-cat",
            "host": "203.0.113.14",
            "spriteID": "cat"
          }
        ]
        """
        let decoded = try JSONDecoder().decode([ServerDefinition].self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(decoded.count, 2)
        XCTAssertEqual(decoded[0].id, id)
        XCTAssertEqual(decoded[0].name, "api-01")
        XCTAssertEqual(decoded[0].host, "198.51.100.10")
        XCTAssertEqual(decoded[1].name, "legacy-cat")

        let encoded = try JSONEncoder().encode(decoded)
        let jsonText = try XCTUnwrap(String(data: encoded, encoding: .utf8))
        XCTAssertFalse(jsonText.contains("spriteID"), "Re-encoded ServerDefinition must not persist retired spriteID")
    }

    func testSavingDisplayNamePreservesLiveSSHAndSFTPSessions() async throws {
        _ = NSApplication.shared
        let initial = ServerDefinition(
            name: "worker-01",
            host: "198.51.100.42",
            username: "ubuntu",
            authentication: .agent,
            usesSSHConfig: false
        )
        let (model, defaults, cleanup) = try makeIsolatedModel(initialServers: [initial])
        defer { cleanup() }

        let terminal = try XCTUnwrap(model.terminalSession(for: initial.id))
        let sftp = try XCTUnwrap(model.prepareSharedSFTP(for: initial.id))
        let originalTerminalID = terminal.id
        let originalSFTPID = ObjectIdentifier(sftp)

        var renamed = initial
        renamed.name = "worker-prod-01"
        XCTAssertFalse(AppModel.connectionParametersChanged(from: initial, to: renamed))
        model.save(server: renamed, connect: false, reveal: false)
        try await waitUntilIdle(model)

        XCTAssertEqual(model.servers.first?.name, "worker-prod-01")
        let persistedData = try XCTUnwrap(defaults.data(forKey: "servers.v1"))
        let decoded = try JSONDecoder().decode([ServerDefinition].self, from: persistedData)
        XCTAssertEqual(decoded.first?.name, "worker-prod-01")
        XCTAssertEqual(
            model.terminalSessions.first(where: { $0.server.id == initial.id })?.id,
            originalTerminalID,
            "Metadata-only server save must preserve live terminal sessions"
        )
        let currentSFTP = try XCTUnwrap(model.prepareSharedSFTP(for: initial.id))
        XCTAssertEqual(ObjectIdentifier(currentSFTP), originalSFTPID)
        await model.shutdown()
    }

    func testFleetRowUsesCalmSFSymbolsAndLayoutsWithoutCollapse() async throws {
        _ = NSApplication.shared
        let sshServer = ServerDefinition(name: "gpu-cluster", host: "203.0.113.88", username: "root")
        let peerServer = ServerDefinition(
            name: "mac-studio", host: "peer.local", username: "",
            peerNodeID: "peer-1", isPeerSelfHost: true
        )
        let jumpServer = ServerDefinition(
            name: "db-private", host: "198.51.100.5", username: "dba",
            jumpChannelID: UUID()
        )
        XCTAssertEqual(FleetServerRowView.symbolName(for: sshServer), "server.rack")
        XCTAssertEqual(FleetServerRowView.symbolName(for: peerServer), "point.3.connected.trianglepath.dotted")
        XCTAssertEqual(FleetServerRowView.symbolName(for: jumpServer), "network")

        let (model, _, cleanup) = try makeIsolatedModel(initialServers: [sshServer])
        defer { cleanup() }
        let state = try XCTUnwrap(model.states[sshServer.id])
        let rowHost = NSHostingView(
            rootView: FleetServerRowView(
                model: model, state: state, server: sshServer,
                onEdit: {}, onRequestResetTrust: {}, onRequestForgetCredentials: {}, onRequestDelete: {}
            )
            .frame(width: 680)
            .fixedSize(horizontal: true, vertical: true)
        )
        rowHost.layoutSubtreeIfNeeded()
        XCTAssertEqual(rowHost.fittingSize.width, 680, accuracy: 1)
        XCTAssertGreaterThanOrEqual(rowHost.fittingSize.height, 54)
        await model.shutdown()
    }

    private func makeIsolatedModel(initialServers: [ServerDefinition]) throws -> (AppModel, UserDefaults, () -> Void) {
        let suiteName = "com.airtty.tests.sprite.legacy.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("at-srv-legacy-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let mesh = MeshDaemonController(
            isDemo: false, autoLaunchDaemon: false,
            customSocketPath: tempDir.appendingPathComponent("ctrl.sock").path,
            customStateDirectory: tempDir.appendingPathComponent("mesh-state", isDirectory: true),
            defaults: defaults
        )
        let model = AppModel(
            isDemo: false, sharedDirectory: tempDir, autoLaunchMeshDaemon: false,
            customDefaults: defaults, customMeshController: mesh, initialServers: initialServers
        )
        return (model, defaults, {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: tempDir)
        })
    }

    private func waitUntilIdle(_ model: AppModel) async throws {
        for _ in 0..<100 {
            if !model.isUpdatingServers { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Timed out waiting for model.isUpdatingServers to clear")
    }
}
