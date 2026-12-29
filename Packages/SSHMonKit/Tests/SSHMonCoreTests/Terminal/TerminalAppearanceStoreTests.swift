import SSHMonShared
import XCTest
import SSHMonCore

@MainActor
final class TerminalAppearanceStoreTests: XCTestCase {
    // Preference assertions from TerminalArchitectureUpgradeTests, with the §7 scrollback minimum
    // and HARD-P1-1 fail-closed OSC 52 default (`.confirmToast`).
    func testDefaultsIgnoreLegacyPreferences() throws {
        let defaults = AirTTYPreferences()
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
        XCTAssertEqual(store.osc52Policy, .confirmToast)
        XCTAssertEqual(store.scrollbackLines, 10_000)
        XCTAssertEqual(store.version, 0)
        XCTAssertNil(defaults.object(forKey: "airtty.terminal.fontSize"))
        XCTAssertNil(defaults.object(forKey: "airtty.terminal.osc52Policy"))
        XCTAssertNil(defaults.object(forKey: TerminalAppearanceStore.osc52PolicyRecordKey))
        store.osc52Policy = .allow
        XCTAssertEqual(defaults.string(forKey: "terminal.osc52Policy.v1"), "block")
    }

    func testClampOnReadAndWriteAndOnlyVersionEffectiveChanges() throws {
        let defaults = AirTTYPreferences()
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
        let defaults = AirTTYPreferences()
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
        store.osc52Policy = .allow
        XCTAssertEqual(store.version, 10)
        store.scrollbackLines = 50_000
        XCTAssertEqual(store.version, 11)
        let keys = defaults.isolatedValues.keys
        XCTAssertEqual(keys.count, 10)
        XCTAssertTrue(keys.allSatisfy { $0.hasPrefix("airtty.terminal.") })
        XCTAssertNotNil(defaults.data(forKey: TerminalAppearanceStore.osc52PolicyRecordKey))
        XCTAssertNil(defaults.object(forKey: "airtty.terminal.osc52Policy"))
        let fresh = TerminalAppearanceStore(defaults: defaults)
        XCTAssertEqual(fresh.fontFamily, "Menlo")
        XCTAssertEqual(fresh.fontSize, 16.5)
        XCTAssertEqual(fresh.lineHeightMultiplier, 1.25)
        XCTAssertEqual(fresh.themeIDLight, "solarizedLight")
        XCTAssertEqual(fresh.themeIDDark, "dracula")
        XCTAssertFalse(fresh.ligaturesEnabled)
        XCTAssertEqual(fresh.cursorStyle, .steadyBar)
        XCTAssertFalse(fresh.visualBell)
        XCTAssertEqual(fresh.osc52Policy, .allow)
        XCTAssertEqual(fresh.scrollbackLines, 50_000)
        XCTAssertEqual(fresh.version, 0)
    }

    // MARK: - HARD-P1-1: Atomic Versioned OSC 52 Record, Migration & Future-Schema Protection

    private func decodeOSC52RecordJSON(from defaults: AirTTYPreferences) throws -> [String: Any] {
        let data = try XCTUnwrap(defaults.data(forKey: TerminalAppearanceStore.osc52PolicyRecordKey))
        let obj = try JSONSerialization.jsonObject(with: data, options: [])
        return try XCTUnwrap(obj as? [String: Any])
    }

    func testOSC52UnversionedLegacyAllowMigratesAtomicallyToConfirmToastThenPreservesExplicitOptIn() throws {
        let defaults = AirTTYPreferences()
        defaults.set("allow", forKey: "airtty.terminal.osc52Policy")

        // First load migrates unversioned "allow" -> single atomic v2 record ("confirmToast") and removes legacy key.
        let migrated = TerminalAppearanceStore(defaults: defaults)
        XCTAssertEqual(migrated.osc52Policy, .confirmToast)
        XCTAssertEqual(migrated.version, 0)
        XCTAssertNil(defaults.object(forKey: "airtty.terminal.osc52Policy"))
        let migratedJSON = try decodeOSC52RecordJSON(from: defaults)
        XCTAssertEqual(migratedJSON["schemaVersion"] as? Int, 2)
        XCTAssertEqual(migratedJSON["policy"] as? String, "confirmToast")

        // Subsequent explicit user opt-in to .allow writes a single atomic v2 record and persists across reloads.
        migrated.osc52Policy = .allow
        XCTAssertEqual(migrated.version, 1)
        XCTAssertNil(defaults.object(forKey: "airtty.terminal.osc52Policy"))
        let optInJSON = try decodeOSC52RecordJSON(from: defaults)
        XCTAssertEqual(optInJSON["schemaVersion"] as? Int, 2)
        XCTAssertEqual(optInJSON["policy"] as? String, "allow")

        let reloaded = TerminalAppearanceStore(defaults: defaults)
        XCTAssertEqual(reloaded.osc52Policy, .allow)
    }

    func testOSC52LegacySchemaAndInterruptedStatesFailClosedSafely() throws {
        // Legacy "block" migrates atomically to v2 "block" (never weakened).
        let blockDefaults = AirTTYPreferences()
        blockDefaults.set("block", forKey: "airtty.terminal.osc52Policy")
        let blockStore = TerminalAppearanceStore(defaults: blockDefaults)
        XCTAssertEqual(blockStore.osc52Policy, .block, "Migration must never weaken an explicit .block policy")
        XCTAssertNil(blockDefaults.object(forKey: "airtty.terminal.osc52Policy"))
        let blockJSON = try decodeOSC52RecordJSON(from: blockDefaults)
        XCTAssertEqual(blockJSON["schemaVersion"] as? Int, 2)
        XCTAssertEqual(blockJSON["policy"] as? String, "block")

        // Legacy v1 atomic record with "allow" migrates to v2 "confirmToast".
        let v1Defaults = AirTTYPreferences()
        v1Defaults.set(Data(#"{"schemaVersion":1,"policy":"allow"}"#.utf8), forKey: TerminalAppearanceStore.osc52PolicyRecordKey)
        let v1Store = TerminalAppearanceStore(defaults: v1Defaults)
        XCTAssertEqual(v1Store.osc52Policy, .confirmToast)
        let v1JSON = try decodeOSC52RecordJSON(from: v1Defaults)
        XCTAssertEqual(v1JSON["schemaVersion"] as? Int, 2)
        XCTAssertEqual(v1JSON["policy"] as? String, "confirmToast")

        // Simulated crash AFTER atomic v2 record write BEFORE legacy key removal: atomic record wins over stale legacy "allow".
        let crashedAfterWrite = AirTTYPreferences()
        crashedAfterWrite.set("allow", forKey: "airtty.terminal.osc52Policy")
        crashedAfterWrite.set(Data(#"{"schemaVersion":2,"policy":"confirmToast"}"#.utf8), forKey: TerminalAppearanceStore.osc52PolicyRecordKey)
        XCTAssertEqual(TerminalAppearanceStore(defaults: crashedAfterWrite).osc52Policy, .confirmToast)

        // Simulated legacy split-key leftovers ("allow" + separate schemaVersion=2, no atomic record) MUST still migrate safely.
        let splitLegacy = AirTTYPreferences()
        splitLegacy.set("allow", forKey: "airtty.terminal.osc52Policy")
        splitLegacy.set(2, forKey: "airtty.terminal.osc52PolicySchemaVersion")
        XCTAssertEqual(TerminalAppearanceStore(defaults: splitLegacy).osc52Policy, .confirmToast)

        // Corrupt/truncated atomic record alongside legacy "allow" fails closed to .confirmToast; alongside legacy "block" keeps .block.
        let corruptAllow = AirTTYPreferences()
        corruptAllow.set("allow", forKey: "airtty.terminal.osc52Policy")
        corruptAllow.set(Data("{\"schemaVersion\":".utf8), forKey: TerminalAppearanceStore.osc52PolicyRecordKey)
        XCTAssertEqual(TerminalAppearanceStore(defaults: corruptAllow).osc52Policy, .confirmToast)
        XCTAssertNil(corruptAllow.object(forKey: "airtty.terminal.osc52Policy"))

        let corruptBlock = AirTTYPreferences()
        corruptBlock.set("block", forKey: "airtty.terminal.osc52Policy")
        corruptBlock.set("not-data", forKey: TerminalAppearanceStore.osc52PolicyRecordKey)
        XCTAssertEqual(TerminalAppearanceStore(defaults: corruptBlock).osc52Policy, .block)
    }

    func testOSC52FutureSchemaPreservesDiskBytesAcrossInitAndUserMutations() throws {
        // Unknown future schema (99) with "allow" + extra fields fails closed in memory without touching disk.
        let futureAllowPayload = Data(#"{"schemaVersion":99,"policy":"allow","futurePerHost":{"prod":"block"}}"#.utf8)
        let futureAllow = AirTTYPreferences()
        futureAllow.set(futureAllowPayload, forKey: TerminalAppearanceStore.osc52PolicyRecordKey)

        let futureStore = TerminalAppearanceStore(defaults: futureAllow)
        XCTAssertEqual(futureStore.osc52Policy, .confirmToast)
        XCTAssertEqual(futureAllow.data(forKey: TerminalAppearanceStore.osc52PolicyRecordKey), futureAllowPayload)

        // Mutating osc52Policy in-process honors the live change and bumps version WITHOUT downgrading or overwriting schema 99 on disk.
        futureStore.osc52Policy = .block
        XCTAssertEqual(futureStore.osc52Policy, .block)
        XCTAssertEqual(futureStore.version, 1)
        XCTAssertEqual(futureAllow.data(forKey: TerminalAppearanceStore.osc52PolicyRecordKey), futureAllowPayload)

        // Reloading still sees the intact schema 99 record and fails closed to .confirmToast.
        let reloadedFuture = TerminalAppearanceStore(defaults: futureAllow)
        XCTAssertEqual(reloadedFuture.osc52Policy, .confirmToast)
        XCTAssertEqual(futureAllow.data(forKey: TerminalAppearanceStore.osc52PolicyRecordKey), futureAllowPayload)

        // Unknown future schema with "block" stays .block and does not overwrite disk even if mutated in-memory.
        let futureBlockPayload = Data(#"{"schemaVersion":99,"policy":"block"}"#.utf8)
        let futureBlock = AirTTYPreferences()
        futureBlock.set(futureBlockPayload, forKey: TerminalAppearanceStore.osc52PolicyRecordKey)
        let blockStore = TerminalAppearanceStore(defaults: futureBlock)
        XCTAssertEqual(blockStore.osc52Policy, .block)
        blockStore.osc52Policy = .allow
        XCTAssertEqual(blockStore.osc52Policy, .allow)
        XCTAssertEqual(futureBlock.data(forKey: TerminalAppearanceStore.osc52PolicyRecordKey), futureBlockPayload)
        XCTAssertEqual(TerminalAppearanceStore(defaults: futureBlock).osc52Policy, .block)

        // Non-integer / boolean schema versions inside the JSON record fail closed to .confirmToast.
        for badJSON in [
            #"{"schemaVersion":true,"policy":"allow"}"#,
            #"{"schemaVersion":"2","policy":"allow"}"#,
            #"{"schemaVersion":2.5,"policy":"allow"}"#
        ] {
            let corrupt = AirTTYPreferences()
            corrupt.set(Data(badJSON.utf8), forKey: TerminalAppearanceStore.osc52PolicyRecordKey)
            XCTAssertEqual(TerminalAppearanceStore(defaults: corrupt).osc52Policy, .confirmToast)
        }
    }
}
