import AppKit
import Foundation
import SwiftUI
import XCTest
@testable import SSHMonApp
@testable import SSHMonCore

@MainActor
final class ServerSpritePersistenceTests: XCTestCase {
    func testNormalizedSpriteIDTrimsAndMapsBlankToNil() {
        XCTAssertNil(ServerEditorSheet.normalizedSpriteID(nil))
        XCTAssertNil(ServerEditorSheet.normalizedSpriteID(""))
        XCTAssertNil(ServerEditorSheet.normalizedSpriteID("   \t\n  "))
        XCTAssertEqual(ServerEditorSheet.normalizedSpriteID("cat"), "cat")
        XCTAssertEqual(ServerEditorSheet.normalizedSpriteID("  mechanic \n"), "mechanic")
        XCTAssertEqual(ServerEditorSheet.normalizedSpriteID(" custom-wizard "), "custom-wizard")
    }

    func testInitialAndPreparedDraftRoundTripAndNormalizeSpriteID() async throws {
        var existing = ServerDefinition(
            name: "api-01",
            host: "198.51.100.10",
            username: "deploy",
            authentication: .agent,
            usesSSHConfig: false,
            spriteID: "courier"
        )
        let (model, _, cleanup) = try makeIsolatedModel(initialServers: [existing])
        defer { cleanup() }

        model.selectedID = existing.id
        let loaded = ServerEditorSheet.makeInitialDraft(for: model)
        XCTAssertEqual(loaded.spriteID, "courier")

        // Mutating draft directly with padded whitespace normalizes cleanly on prepareDraft.
        var edited = loaded
        edited.spriteID = "  smith\t "
        let prepared = ServerEditorSheet.prepareDraft(edited, for: model)
        XCTAssertEqual(prepared.spriteID, "smith")

        // Whitespace-only input resets to nil (Auto).
        edited.spriteID = "   \n  "
        let cleared = ServerEditorSheet.prepareDraft(edited, for: model)
        XCTAssertNil(cleared.spriteID)

        // Fresh add-server draft defaults to Auto (`nil`).
        model.selectedID = nil
        let fresh = ServerEditorSheet.makeInitialDraft(for: model)
        XCTAssertNil(fresh.spriteID)

        // Pre-existing padded in-memory spriteID is normalized on load as well.
        existing.spriteID = "   "
        model.servers[0] = existing
        model.selectedID = existing.id
        XCTAssertNil(ServerEditorSheet.makeInitialDraft(for: model).spriteID)

        await model.shutdown()
    }

    func testChangingOnlySpriteIDDoesNotTriggerConnectionParameterChange() {
        let base = ServerDefinition(
            name: "db-primary",
            host: "203.0.113.20",
            port: 22,
            username: "postgres",
            authentication: .agent,
            usesSSHConfig: false,
            spriteID: nil
        )

        var withExplicit = base
        withExplicit.spriteID = "archivist"
        XCTAssertFalse(AppModel.connectionParametersChanged(from: base, to: withExplicit))

        var switched = withExplicit
        switched.spriteID = "cat"
        XCTAssertFalse(AppModel.connectionParametersChanged(from: withExplicit, to: switched))

        var backToAuto = switched
        backToAuto.spriteID = nil
        XCTAssertFalse(AppModel.connectionParametersChanged(from: switched, to: backToAuto))

        var withTransportChange = withExplicit
        withTransportChange.port = 2222
        XCTAssertTrue(AppModel.connectionParametersChanged(from: base, to: withTransportChange))
    }

    func testSavingSpriteIDPersistsToDefaultsAndPreservesLiveSessions() async throws {
        _ = NSApplication.shared
        let initial = ServerDefinition(
            name: "worker-01",
            host: "198.51.100.42",
            username: "ubuntu",
            authentication: .agent,
            usesSSHConfig: false,
            spriteID: nil
        )
        let (model, defaults, cleanup) = try makeIsolatedModel(initialServers: [initial])
        defer { cleanup() }

        let terminal = try XCTUnwrap(model.terminalSession(for: initial.id))
        let sftp = try XCTUnwrap(model.prepareSharedSFTP(for: initial.id))
        let originalTerminalID = terminal.id
        let originalSFTPID = ObjectIdentifier(sftp)

        var updated = initial
        updated.spriteID = "  bot  "
        model.save(server: updated, connect: false, reveal: false)
        try await waitUntilIdle(model)

        XCTAssertEqual(model.servers.first?.spriteID, "bot")
        XCTAssertEqual(model.states[initial.id]?.server.spriteID, "bot")
        let persistedData = try XCTUnwrap(defaults.data(forKey: "servers.v1"))
        let decoded = try JSONDecoder().decode([ServerDefinition].self, from: persistedData)
        XCTAssertEqual(decoded.first?.spriteID, "bot")
        XCTAssertEqual(
            model.terminalSessions.first(where: { $0.server.id == initial.id })?.id,
            originalTerminalID,
            "Updating spriteID must not discard active terminal sessions"
        )
        let currentSFTP = try XCTUnwrap(model.prepareSharedSFTP(for: initial.id))
        XCTAssertEqual(
            ObjectIdentifier(currentSFTP),
            originalSFTPID,
            "Updating spriteID must not discard active SFTP sessions"
        )
        XCTAssertFalse(model.stripVisible)

        // Saving whitespace-only spriteID normalizes back to nil (`Auto`) without dropping sessions.
        var resetToAuto = updated
        resetToAuto.spriteID = "   \n "
        model.save(server: resetToAuto, connect: false, reveal: false)
        try await waitUntilIdle(model)

        XCTAssertNil(model.servers.first?.spriteID)
        XCTAssertNil(model.states[initial.id]?.server.spriteID)
        let reloadedData = try XCTUnwrap(defaults.data(forKey: "servers.v1"))
        let reloaded = try JSONDecoder().decode([ServerDefinition].self, from: reloadedData)
        XCTAssertNil(reloaded.first?.spriteID)
        XCTAssertEqual(
            model.terminalSessions.first(where: { $0.server.id == initial.id })?.id,
            originalTerminalID
        )

        await model.shutdown()
    }

    func testFleetRowSpritePoseMapping() {
        XCTAssertEqual(
            FleetServerRowView.spritePose(online: false, connecting: false, upgrading: false, hasRunningTerminal: false),
            .offline
        )
        XCTAssertEqual(
            FleetServerRowView.spritePose(online: true, connecting: false, upgrading: false, hasRunningTerminal: false),
            .idle
        )
        XCTAssertEqual(
            FleetServerRowView.spritePose(online: false, connecting: true, upgrading: false, hasRunningTerminal: false),
            .working
        )
        XCTAssertEqual(
            FleetServerRowView.spritePose(online: true, connecting: false, upgrading: true, hasRunningTerminal: false),
            .working
        )
        XCTAssertEqual(
            FleetServerRowView.spritePose(online: false, connecting: false, upgrading: false, hasRunningTerminal: true),
            .working
        )
    }

    func testSpriteSectionFleetRowAndCompactDockViewsLayoutWithoutCollapse() async throws {
        _ = NSApplication.shared
        let server = ServerDefinition(
            name: "gpu-cluster",
            host: "203.0.113.88",
            username: "root",
            authentication: .agent,
            usesSSHConfig: false,
            spriteID: "cat"
        )
        let (model, _, cleanup) = try makeIsolatedModel(initialServers: [server])
        defer { cleanup() }

        let expandedPickerHost = NSHostingView(
            rootView: ServerInspectorSpriteSection(
                draft: .constant(server),
                isExpanded: .constant(true)
            )
            .frame(width: 500)
            .fixedSize(horizontal: true, vertical: true)
        )
        expandedPickerHost.layoutSubtreeIfNeeded()
        XCTAssertEqual(expandedPickerHost.fittingSize.width, 500, accuracy: 1)
        XCTAssertGreaterThan(expandedPickerHost.fittingSize.height, 220)

        let state = try XCTUnwrap(model.states[server.id])
        let rowHost = NSHostingView(
            rootView: FleetServerRowView(
                model: model,
                state: state,
                server: server,
                onEdit: {},
                onRequestResetTrust: {},
                onRequestForgetCredentials: {},
                onRequestDelete: {}
            )
            .frame(width: 680)
            .fixedSize(horizontal: true, vertical: true)
        )
        rowHost.layoutSubtreeIfNeeded()
        XCTAssertEqual(rowHost.fittingSize.width, 680, accuracy: 1)
        XCTAssertGreaterThanOrEqual(rowHost.fittingSize.height, 54)

        let chartHost = NSHostingView(
            rootView: StoredHistoryChart(points: [], metric: .cpu, period: .hour)
                .frame(width: 240, height: 100)
        )
        chartHost.layoutSubtreeIfNeeded()
        XCTAssertEqual(chartHost.fittingSize.height, 100, accuracy: 1)

        await model.shutdown()
    }

    // MARK: - Helpers

    private func makeIsolatedModel(initialServers: [ServerDefinition]) throws -> (AppModel, UserDefaults, () -> Void) {
        let suiteName = "com.airtty.tests.sprite.persistence.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("at-sprite-persist-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let mesh = MeshDaemonController(
            isDemo: false,
            autoLaunchDaemon: false,
            customSocketPath: tempDir.appendingPathComponent("ctrl.sock").path,
            customStateDirectory: tempDir.appendingPathComponent("mesh-state", isDirectory: true),
            defaults: defaults
        )
        let model = AppModel(
            isDemo: false,
            sharedDirectory: tempDir,
            autoLaunchMeshDaemon: false,
            customDefaults: defaults,
            customMeshController: mesh,
            initialServers: initialServers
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
