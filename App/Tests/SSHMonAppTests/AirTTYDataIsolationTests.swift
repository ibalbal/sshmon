import Foundation
import SSHMonCore
import SSHMonShared
import XCTest
@testable import SSHMonApp

@MainActor
final class AirTTYDataIsolationTests: XCTestCase {
    private struct Footprint: Equatable {
        let dates: [Date?]
        let keys: Set<String>

        init() throws {
            // Foundation's home is redirected by the runner. HOME still names the login home.
            let home = try XCTUnwrap(ProcessInfo.processInfo.environment["HOME"])
            XCTAssertNotEqual(home, AirTTYDataRoot.process.paths.directory.path)
            let library = URL(fileURLWithPath: home).appendingPathComponent("Library")
            let app = library.appendingPathComponent("Application Support/AirTTY")
            let files = ["workbench_bots.json", "history.sqlite3", "history.sqlite3-wal",
                         "workspace.sqlite", "workspace.sqlite-wal", "Snapshots"]
            let urls = [app, library.appendingPathComponent("Preferences/com.airtty.mac.plist")]
                + files.map { app.appendingPathComponent($0) }
            dates = try urls.map { url in
                do {
                    let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
                    return try XCTUnwrap(attributes[.modificationDate] as? Date)
                } catch CocoaError.fileReadNoSuchFile {
                    return nil
                }
            }
            let names = CFPreferencesCopyKeyList("com.airtty.mac" as CFString, NSUserName() as CFString,
                                                 kCFPreferencesAnyHost)
            keys = Set((names as? [String]) ?? [])
        }
    }

    func testIndependentMaterialAndAppearanceStores() throws {
        let first = MacAppStorage.memory()
        let second = MacAppStorage.memory()
        let reference = "fixture"
        try first.materials.interactive.save("marker", reference: reference)
        XCTAssertEqual(try first.materials.silent.read(reference: reference), "marker")
        try second.materials.silent.delete(reference: reference)
        XCTAssertNil(try second.materials.interactive.read(reference: reference))
        XCTAssertEqual(try first.materials.silent.read(reference: reference), "marker")
        try first.materials.silent.delete(prefix: "fix")
        XCTAssertNil(try first.materials.interactive.read(reference: reference))

        first.appearance.inheritPanelAppearance(.system)
        XCTAssertEqual(first.appearance.value, .system)
        XCTAssertTrue(first.root.defaults.isolatedValues.isEmpty)
        first.appearance.set(.light)
        XCTAssertEqual(first.root.defaults.string(forKey: "strip.appearance.v1"), PanelAppearance.light.rawValue)
        XCTAssertEqual(AppAppearanceStore(defaults: first.root.defaults).value, .light)
        XCTAssertNil(second.root.defaults.string(forKey: "app.appearance.v1"))
    }

    func testLiveModelWritesStayInMemory() async throws {
        XCTAssertTrue(AirTTYDataRoot.process.paths.isOverridden)
        let before = try Footprint()
        let server = ServerDefinition(name: "isolation", host: "isolation.invalid")
        let model = AppModel(isDemo: false, autoLaunchMeshDaemon: false, initialServers: [server])
        let bot = model.workbenchBotStore.createBot(name: "isolated")
        XCTAssertTrue(model.workbenchBotStore.bots.contains { $0.id == bot.id })
        let appearance: PanelAppearance = model.appAppearance == .light ? .dark : .light
        model.updateAppAppearance(appearance)
        let sftp = try XCTUnwrap(model.prepareSharedSFTP(for: server.id))
        sftp.showHiddenFiles = true
        sftp.autoFollowTerminal = true
        XCTAssertEqual(model.defaults.string(forKey: "app.appearance.v1"), appearance.rawValue)
        XCTAssertTrue(model.defaults.bool(forKey: SSHSFTPSession.showHiddenKey))
        XCTAssertTrue(model.defaults.bool(forKey: SSHSFTPSession.autoFollowKey))
        await model.shutdown()
        XCTAssertNil(model.dataRoot.persistenceDirectory)
        XCTAssertNil(model.workspaceDatabaseURL)
        for file in ["workbench_bots.json", "history.sqlite3", "Snapshots", "workspace.sqlite"] {
            XCTAssertFalse(FileManager.default.fileExists(atPath: model.dataRoot.paths.file(file).path))
        }
        let next = AppModel(isDemo: false, autoLaunchMeshDaemon: false, initialServers: [server])
        XCTAssertTrue(next.workbenchBotStore.bots.isEmpty)
        XCTAssertNil(next.defaults.object(forKey: "app.appearance.v1"))
        let nextSFTP = try XCTUnwrap(next.prepareSharedSFTP(for: server.id))
        XCTAssertFalse(nextSFTP.showHiddenFiles)
        XCTAssertFalse(nextSFTP.autoFollowTerminal)
        await next.shutdown()
        let after = try Footprint()
        XCTAssertEqual(before.dates, after.dates)
        XCTAssertTrue(before.keys == after.keys)
    }
}
