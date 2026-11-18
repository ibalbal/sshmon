import XCTest
@testable import ServerMonitorCore

final class PanelPreferencesStoreTests: XCTestCase {
    @MainActor
    func testNewHostsInheritCurrentDefaultsAndFutureChanges() {
        let store = PanelPreferencesStore(defaults: nil)
        let first = UUID(), second = UUID()
        store.register(hostID: first, existing: false)
        store.updateDefaults {
            $0.appearance = .light; $0.width = 400; $0.opacity = 0.8
            $0.alwaysOnTop = false; $0.allSpaces = false; $0.compact = true
            $0.moduleOrder.reverse(); $0.hiddenModules = [.containers, .processes]
        }
        store.register(hostID: second, existing: false)
        XCTAssertTrue(store.usesDefaults(hostID: first))
        XCTAssertEqual(store.preferences(hostID: first), store.defaultPreferences)
        XCTAssertEqual(store.preferences(hostID: second), store.defaultPreferences)
        XCTAssertEqual(store.preferences(hostID: second).moduleOrder.first, .processes)
    }

    @MainActor
    func testCustomHostIsUnaffectedAndReturningToDefaultsDiscardsOverride() {
        let store = PanelPreferencesStore(defaults: nil), id = UUID()
        store.register(hostID: id, existing: false)
        var custom = store.preferences(hostID: id)
        custom.width = 430; custom.compact = true
        store.setOverride(custom, hostID: id)
        store.updateDefaults { $0.width = 280; $0.hiddenModules.insert(.disks) }
        XCTAssertFalse(store.usesDefaults(hostID: id))
        XCTAssertEqual(store.preferences(hostID: id), custom)
        store.useDefaults(hostID: id)
        XCTAssertTrue(store.usesDefaults(hostID: id))
        XCTAssertEqual(store.preferences(hostID: id), store.defaultPreferences)
        store.updateDefaults { $0.width = 360 }
        XCTAssertEqual(store.preferences(hostID: id).width, 360)
    }

    @MainActor
    func testLegacyOnlyMigratesExistingHostsAndDoesNotReturnAfterReset() throws {
        let name = "PanelPreferencesStoreTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        var legacy = PanelPreferences(); legacy.width = 390; legacy.appearance = .light
        defaults.set(try JSONEncoder().encode(legacy), forKey: "panel.v1")
        let existing = UUID(), new = UUID()
        let store = PanelPreferencesStore(defaults: defaults)
        store.register(hostID: existing, existing: true)
        store.register(hostID: new, existing: false)
        XCTAssertFalse(store.usesDefaults(hostID: existing))
        XCTAssertEqual(store.preferences(hostID: existing), legacy)
        XCTAssertTrue(store.usesDefaults(hostID: new))
        XCTAssertEqual(store.preferences(hostID: new).width, 320)
        store.useDefaults(hostID: existing)
        let relaunched = PanelPreferencesStore(defaults: defaults)
        relaunched.register(hostID: existing, existing: true)
        relaunched.register(hostID: new, existing: true)
        XCTAssertTrue(relaunched.usesDefaults(hostID: existing))
        XCTAssertTrue(relaunched.usesDefaults(hostID: new))
    }

    @MainActor
    func testHostConfigurationTakesPrecedenceAndPersistsAcrossLaunch() throws {
        let name = "PanelPreferencesStoreTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let host = UUID()
        var legacy = PanelPreferences(); legacy.width = 400
        var custom = PanelPreferences(); custom.width = 290; custom.hiddenModules = [.network]
        defaults.set(try JSONEncoder().encode(legacy), forKey: "panel.v1")
        defaults.set(try JSONEncoder().encode(custom), forKey: "panel.host.\(host).v1")
        let store = PanelPreferencesStore(defaults: defaults)
        store.register(hostID: host, existing: true)
        XCTAssertEqual(store.preferences(hostID: host), custom)
        store.updateDefaults { $0.width = 350; $0.appearance = .system }
        let relaunched = PanelPreferencesStore(defaults: defaults)
        relaunched.register(hostID: host, existing: true)
        XCTAssertEqual(relaunched.preferences(hostID: host), custom)
        XCTAssertEqual(relaunched.defaultPreferences.width, 350)
        XCTAssertEqual(relaunched.defaultPreferences.appearance, .system)
    }

    @MainActor
    func testDirectPanelEditCopiesInheritedTemplateWithoutChangingDefault() {
        let store = PanelPreferencesStore(defaults: nil), host = UUID(), other = UUID()
        store.register(hostID: host, existing: false); store.register(hostID: other, existing: false)
        store.updateDefaults { $0.opacity = 0.85; $0.moduleOrder.reverse() }
        let template = store.defaultPreferences
        var resized = store.preferences(hostID: host); resized.width = 440
        store.setOverride(resized, hostID: host)
        XCTAssertEqual(store.defaultPreferences, template)
        XCTAssertEqual(store.preferences(hostID: other), template)
        XCTAssertEqual(store.preferences(hostID: host).opacity, 0.85)
        XCTAssertEqual(store.preferences(hostID: host).moduleOrder, template.moduleOrder)
        XCTAssertFalse(store.usesDefaults(hostID: host))
    }

    @MainActor
    func testTemplateCannotEnableClickThrough() {
        let store = PanelPreferencesStore(defaults: nil)
        store.updateDefaults { $0.clickThrough = true }
        XCTAssertFalse(store.defaultPreferences.clickThrough)
    }
}
