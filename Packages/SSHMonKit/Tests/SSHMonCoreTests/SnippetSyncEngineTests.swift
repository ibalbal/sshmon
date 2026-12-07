import CryptoKit
import Foundation
import XCTest
@testable import SSHMonCore

final class SnippetSyncEngineTests: XCTestCase {
    private func makeItem(
        id: String,
        title: String = "Title",
        cmd: String = "echo ok",
        tags: [String] = [],
        scopes: [String] = [],
        version: Int64 = 1,
        created: Int64 = 1_000,
        updated: Int64 = 2_000
    ) -> SnippetSyncItem {
        SnippetSyncItem(
            id: id,
            title: title,
            commandTemplate: cmd,
            category: "Ops",
            tags: tags,
            autoExecute: true,
            serverScopeIds: scopes,
            isBuiltIn: false,
            version: version,
            createdAtUnixMs: created,
            updatedAtUnixMs: updated
        )
    }

    func testLWWMergeConvergenceTombstoneAndVersionTiebreaks() {
        let localLive = makeItem(id: "s-tomb-tie", title: "Live", version: 5, updated: 5_000)
        let remoteTombTie = SnippetSyncTombstone(id: "s-tomb-tie", version: 1, deletedAtUnixMs: 5_000)

        let olderTomb = SnippetSyncTombstone(id: "s-resurrect", version: 2, deletedAtUnixMs: 4_000)
        let newerLive = makeItem(id: "s-resurrect", title: "Recreated", version: 3, updated: 4_001)

        let lowVer = makeItem(id: "s-ver", title: "v1", version: 1, updated: 3_000)
        let highVer = makeItem(id: "s-ver", title: "v2", version: 2, updated: 3_000)

        let hashA = makeItem(id: "s-hash", title: "Alpha", version: 2, updated: 3_000)
        let hashB = makeItem(id: "s-hash", title: "Beta", version: 2, updated: 3_000)
        let expectedHashWinner = hashA.canonicalSHA256() > hashB.canonicalSHA256() ? hashA : hashB

        let invalid = makeItem(id: "bad\nid", title: "Reject", updated: 9_999)

        let ab = SnippetSyncEngine.merge(
            local: [localLive, lowVer, hashA, invalid],
            localTombstones: [olderTomb],
            remote: [newerLive, highVer, hashB],
            remoteTombstones: [remoteTombTie]
        )
        let ba = SnippetSyncEngine.merge(
            local: [newerLive, highVer, hashB],
            localTombstones: [remoteTombTie],
            remote: [localLive, lowVer, hashA, invalid],
            remoteTombstones: [olderTomb]
        )

        // Commutative convergence
        XCTAssertEqual(ab, ba)
        // Idempotence
        let idem = SnippetSyncEngine.merge(
            local: ab.items, localTombstones: ab.tombstones,
            remote: ab.items, remoteTombstones: ab.tombstones
        )
        XCTAssertEqual(idem.items, ab.items)
        XCTAssertEqual(idem.tombstones, ab.tombstones)
        XCTAssertEqual(idem.conflictCount, 0)

        // Tombstone wins on equal timestamp (no zombie resurrection)
        XCTAssertEqual(ab.tombstones, [remoteTombTie])
        XCTAssertFalse(ab.items.contains(where: { $0.id == "s-tomb-tie" }))
        // Newer live overrides older tombstone
        XCTAssertEqual(ab.items.first(where: { $0.id == "s-resurrect" })?.title, "Recreated")
        // Higher version wins on equal updatedAtUnixMs
        XCTAssertEqual(ab.items.first(where: { $0.id == "s-ver" })?.title, "v2")
        // Canonical SHA-256 breaks equal (updatedAtUnixMs, version) tie deterministically
        XCTAssertEqual(ab.items.first(where: { $0.id == "s-hash" }), expectedHashWinner)
        // Control char IDs ignored
        XCTAssertFalse(ab.items.contains(where: { $0.id == "bad\nid" }))
        XCTAssertEqual(ab.conflictCount, 4)
    }

    func testCanonicalSHA256MatchesLockedGoWireSpecification() {
        let item = makeItem(
            id: "snip-1",
            title: "Logs",
            cmd: "tail -f /var/log/syslog",
            tags: ["z", "a", "中文"],
            scopes: ["n2", "n1"],
            version: 7,
            created: 1_700_000_000_123,
            updated: 1_700_000_009_999
        )
        let expectedRaw = "snip-1\0Logs\0tail -f /var/log/syslog\0Ops\0a\u{1F}z\u{1F}中文\01\0n1\u{1F}n2\00\01700000000123"
        let expectedHex = SHA256.hash(data: Data(expectedRaw.utf8)).map { String(format: "%02x", $0) }.joined()
        XCTAssertEqual(item.canonicalSHA256(), expectedHex)
    }

    func testTombstoneRetentionPruning() {
        let now: Int64 = 100 * 24 * 60 * 60 * 1000
        let stale = SnippetSyncTombstone(id: "old", deletedAtUnixMs: now - SnippetSyncEngine.defaultTombstoneRetentionMs - 1)
        let fresh = SnippetSyncTombstone(id: "fresh", deletedAtUnixMs: now - SnippetSyncEngine.defaultTombstoneRetentionMs)

        let raw = SnippetSyncTombstone(id: "min-ts", deletedAtUnixMs: Int64.min)
        let future = SnippetSyncTombstone(id: "future", deletedAtUnixMs: now + 60_000)
        let res = SnippetSyncEngine.merge(
            local: [],
            localTombstones: [stale, fresh, raw, future],
            remote: [],
            remoteTombstones: [],
            nowUnixMs: now
        )
        XCTAssertEqual(res.tombstones, [future, fresh])
        XCTAssertEqual(res.prunedTombstoneCount, 2)
    }

    func testWireJSONKeysAndLegacyTerminalSnippetRoundTrip() throws {
        let snippetID = UUID()
        let scopeID = UUID()
        let legacyJSON = Data("""
        [{
          "id": "\(snippetID.uuidString)",
          "title": "Restart Nginx",
          "commandTemplate": "systemctl restart nginx",
          "category": "常用运维",
          "tags": ["nginx"],
          "autoExecute": false,
          "serverScopeIDs": ["\(scopeID.uuidString)"],
          "isBuiltIn": false,
          "createdAt": 1000.5,
          "updatedAt": 2000.25
        }]
        """.utf8)

        let decodedLegacy = try SnippetSyncEngine.decodeLegacySnippets(from: legacyJSON)
        XCTAssertEqual(decodedLegacy.count, 1)

        let syncItem = SnippetSyncItem(from: decodedLegacy[0], version: 3)
        let wireData = try JSONEncoder().encode(syncItem)
        let wireText = String(decoding: wireData, as: UTF8.self)
        XCTAssertTrue(wireText.contains("\"serverScopeIds\""))
        XCTAssertFalse(wireText.contains("\"serverScopeIDs\""))

        let roundTripped = try XCTUnwrap(syncItem.toTerminalSnippet())
        XCTAssertEqual(roundTripped.id, snippetID)
        XCTAssertEqual(roundTripped.serverScopeIDs, [scopeID])
        XCTAssertEqual(roundTripped.title, "Restart Nginx")
        XCTAssertFalse(roundTripped.autoExecute)
        XCTAssertEqual(roundTripped.updatedAt.timeIntervalSince1970, decodedLegacy[0].updatedAt.timeIntervalSince1970, accuracy: 0.002)

        // Re-encoding legacy format stays readable by JSONDecoder([TerminalSnippet]).
        let reencoded = try SnippetSyncEngine.encodeLegacySnippets([roundTripped])
        XCTAssertEqual(try SnippetSyncEngine.decodeLegacySnippets(from: reencoded).first?.id, snippetID)

        // Response tolerates Go `null` slices.
        let nullResp = Data(#"{"items":null,"tombstones":null,"serverTimeUnixMs":123456,"acceptedCount":2,"conflictCount":1}"#.utf8)
        let decodedResp = try JSONDecoder().decode(SnippetSyncResponse.self, from: nullResp)
        XCTAssertTrue(decodedResp.items.isEmpty)
        XCTAssertTrue(decodedResp.tombstones.isEmpty)
        XCTAssertEqual(decodedResp.acceptedCount, 2)
        XCTAssertEqual(decodedResp.conflictCount, 1)
    }

    func testVersionZeroPreservedAndWhitespaceIDsRejected() throws {
        XCTAssertFalse(SnippetSyncEngine.isValidID("foo bar"))
        XCTAssertFalse(SnippetSyncEngine.isValidID("foo\tbar"))
        XCTAssertFalse(SnippetSyncEngine.isValidID("foo\u{0085}bar"))
        XCTAssertTrue(SnippetSyncEngine.isValidID("snip-ok_1.2:3"))

        let v0JSON = Data(#"{"id":"s0","title":"Zero","commandTemplate":"ls","category":"Ops","tags":[],"autoExecute":true,"serverScopeIds":[],"isBuiltIn":false,"version":0,"createdAtUnixMs":10,"updatedAtUnixMs":20}"#.utf8)
        let v0 = try JSONDecoder().decode(SnippetSyncItem.self, from: v0JSON)
        XCTAssertEqual(v0.version, 0)
        let v1 = makeItem(id: "s0", title: "One", version: 1, created: 10, updated: 20)
        let merged = SnippetSyncEngine.merge(local: [v0], localTombstones: [], remote: [v1], remoteTombstones: [])
        XCTAssertEqual(merged.items.first?.version, 1)

        let t0JSON = Data(#"{"id":"t0","version":0,"deletedAtUnixMs":50}"#.utf8)
        let t0 = try JSONDecoder().decode(SnippetSyncTombstone.self, from: t0JSON)
        XCTAssertEqual(t0.version, 0)
    }
}
