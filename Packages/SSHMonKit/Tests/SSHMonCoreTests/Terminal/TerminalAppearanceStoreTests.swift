import XCTest
import SSHMonCore

@MainActor
final class TerminalAppearanceStoreTests: XCTestCase {
    // Preference assertions from TerminalArchitectureUpgradeTests, with the §7 scrollback minimum.
    func testDefaultsIgnoreLegacyPreferences() throws {
        let suite = "TerminalAppearanceTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(18, forKey: "terminal.fontSize.v1")
        defaults.set(false, forKey: "terminal.fontLigatures.v1")
        defaults.set(50_000, forKey: "terminal.scrollbackLimit.v1")
        defaults.set("block", forKey: "terminal.osc52Policy.v1")
        let store = TerminalAppearanceStore(defaults: defaults)
        XCTAssertEqual(store.fontFamily, "auto")
        XCTAssertEqual(store.fontSize, 13)
        XCTAssertEqual(store.lineHeightMultiplier, 1.12)
        XCTAssertEqual(store.themeIDLight, "adaptive")
        XCTAssertEqual(store.themeIDDark, "adaptive")
        XCTAssertTrue(store.ligaturesEnabled)
        XCTAssertEqual(store.cursorStyle, .blinkBar)
        XCTAssertTrue(store.visualBell)
        XCTAssertEqual(store.osc52Policy, .allow)
        XCTAssertEqual(store.scrollbackLines, 10_000)
        XCTAssertEqual(store.version, 0)
        XCTAssertNil(defaults.object(forKey: "airtty.terminal.fontSize"))
        store.osc52Policy = .confirmToast
        XCTAssertEqual(defaults.string(forKey: "terminal.osc52Policy.v1"), "block")
    }

    func testClampOnReadAndWriteAndOnlyVersionEffectiveChanges() throws {
        let suite = "TerminalAppearanceTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(500, forKey: "airtty.terminal.scrollbackLines")
        defaults.set(3, forKey: "airtty.terminal.fontSize")
        defaults.set(9, forKey: "airtty.terminal.lineHeightMultiplier")
        let store = TerminalAppearanceStore(defaults: defaults)
        XCTAssertEqual(store.scrollbackLines, 1_000)
        XCTAssertEqual(store.fontSize, 10)
        XCTAssertEqual(store.lineHeightMultiplier, 1.5)
        store.scrollbackLines = -1
        store.fontSize = 9
        store.lineHeightMultiplier = 2
        store.themeIDDark = "adaptive"
        XCTAssertEqual(store.version, 0)
        store.scrollbackLines = 250_000
        store.fontSize = 30
        store.lineHeightMultiplier = 0
        XCTAssertEqual(store.version, 3)
        XCTAssertEqual(store.scrollbackLines, 100_000)
        XCTAssertEqual(store.fontSize, 22)
        XCTAssertEqual(store.lineHeightMultiplier, 1)
        store.fontSize = .nan
        store.lineHeightMultiplier = .infinity
        XCTAssertEqual(store.fontSize, 13)
        XCTAssertEqual(store.lineHeightMultiplier, 1.12)
        XCTAssertEqual(store.version, 5)
        XCTAssertEqual(defaults.integer(forKey: "airtty.terminal.scrollbackLines"), 100_000)
    }

    func testEveryFieldIncrementsVersionAndPersists() throws {
        let suite = "TerminalAppearanceTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = TerminalAppearanceStore(defaults: defaults)
        store.fontFamily = "Menlo"
        XCTAssertEqual(store.version, 1)
        store.fontSize = 16.5
        XCTAssertEqual(store.version, 2)
        store.lineHeightMultiplier = 1.25
        XCTAssertEqual(store.version, 3)
        store.themeIDLight = "solarizedLight"
        XCTAssertEqual(store.version, 4)
        store.themeIDDark = "dracula"
        XCTAssertEqual(store.version, 5)
        store.ligaturesEnabled = false
        XCTAssertEqual(store.version, 6)
        store.cursorStyle = .steadyBar
        XCTAssertEqual(store.version, 7)
        store.visualBell = false
        XCTAssertEqual(store.version, 8)
        store.osc52Policy = .block
        XCTAssertEqual(store.version, 9)
        XCTAssertEqual(TerminalAppearanceStore(defaults: defaults).osc52Policy, .block)
        store.osc52Policy = .confirmToast
        XCTAssertEqual(store.version, 10)
        store.scrollbackLines = 50_000
        XCTAssertEqual(store.version, 11)
        let keys = try XCTUnwrap(defaults.persistentDomain(forName: suite)).keys
        XCTAssertEqual(keys.count, 10)
        XCTAssertTrue(keys.allSatisfy { $0.hasPrefix("airtty.terminal.") })
        let fresh = TerminalAppearanceStore(defaults: defaults)
        XCTAssertEqual(fresh.fontFamily, "Menlo")
        XCTAssertEqual(fresh.fontSize, 16.5)
        XCTAssertEqual(fresh.lineHeightMultiplier, 1.25)
        XCTAssertEqual(fresh.themeIDLight, "solarizedLight")
        XCTAssertEqual(fresh.themeIDDark, "dracula")
        XCTAssertFalse(fresh.ligaturesEnabled)
        XCTAssertEqual(fresh.cursorStyle, .steadyBar)
        XCTAssertFalse(fresh.visualBell)
        XCTAssertEqual(fresh.osc52Policy, .confirmToast)
        XCTAssertEqual(fresh.scrollbackLines, 50_000)
        XCTAssertEqual(fresh.version, 0)
    }
}
