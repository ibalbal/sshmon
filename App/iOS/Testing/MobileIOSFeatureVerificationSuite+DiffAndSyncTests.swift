#if DEBUG
import Darwin
import Foundation
import os
import SSHMonCore

extension MobileIOSFeatureVerificationSuite {
    private final class MockSnippetSyncTransport: MobileSnippetSyncTransport {
        private struct State: Sendable {
            var remoteItems: [SnippetSyncItem]
            var remoteTombstones: [SnippetSyncTombstone]
            var serverTimeUnixMs: Int64
            var lastSinceUnixMs: Int64?
            var pushedCount: Int = 0
        }
        private let lock: OSAllocatedUnfairLock<State>

        init(items: [SnippetSyncItem], tombstones: [SnippetSyncTombstone], serverTimeUnixMs: Int64) {
            self.lock = OSAllocatedUnfairLock(initialState: State(
                remoteItems: items, remoteTombstones: tombstones, serverTimeUnixMs: serverTimeUnixMs
            ))
        }

        func fetchSnippets(sinceUnixMs: Int64?) async throws -> SnippetSyncResponse {
            lock.withLock { s in
                s.lastSinceUnixMs = sinceUnixMs
                return SnippetSyncResponse(items: s.remoteItems, tombstones: s.remoteTombstones, serverTimeUnixMs: s.serverTimeUnixMs)
            }
        }

        func pushSnippets(_ request: SnippetSyncRequest) async throws -> SnippetSyncResponse {
            _ = try MobileServerAPIClient.encodeSnippetRequest(request)
            return lock.withLock { s in
                s.pushedCount += 1
                let merged = SnippetSyncEngine.merge(
                    local: s.remoteItems, localTombstones: s.remoteTombstones,
                    remote: request.items, remoteTombstones: request.tombstones,
                    nowUnixMs: s.serverTimeUnixMs
                )
                s.remoteItems = merged.items
                s.remoteTombstones = merged.tombstones
                s.serverTimeUnixMs += 500
                return SnippetSyncResponse(
                    items: merged.items, tombstones: merged.tombstones, serverTimeUnixMs: s.serverTimeUnixMs,
                    acceptedCount: request.items.count + request.tombstones.count, conflictCount: merged.conflictCount
                )
            }
        }
    }

    static func runDiffAndSnippetSyncChecks(
        check: (String, () throws -> Void) -> Void,
        checkAsync: (String, @MainActor () async throws -> Void) async -> Void
    ) async {
        await checkAsync("19. MobileDiffReviewStore Parse, Large-File Collapse, Inline Comments & Sanitized Agent Injection") {
            let tmpDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("SSHMonDiffTest-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: tmpDir) }
            let jsonURL = tmpDir.appendingPathComponent("review.json")

            var bigLines = ["diff --git a/Big.swift b/Big.swift", "--- a/Big.swift", "+++ b/Big.swift", "@@ -0,0 +1,805 @@"]
            bigLines.append(contentsOf: (1...805).map { "+let line\($0) = \($0)" })
            let combinedPatch = MobileDiffSampleData.sftpResumePatch + "\n" + bigLines.joined(separator: "\n") + "\n"

            let store = MobileDiffReviewStore(workspaceID: "ws-diff-test", backend: .jsonFile(jsonURL))
            do {
                await store.loadPersistedComments()
                await store.load(patch: combinedPatch)
                guard store.document.files.count == 4 else {
                    throw TestFailure("Expected 4 parsed files, got \(store.document.files.count)")
                }
                guard let bigFile = store.document.files.first(where: { $0.path == "Big.swift" }), store.isCollapsed(bigFile), bigFile.linesOmittedDueToCollapse, bigFile.hunks.isEmpty else {
                    throw TestFailure("Expected >800-line file to collapse by default")
                }
                await store.toggleExpanded(bigFile.id)
                guard !store.isCollapsed(bigFile), store.document.files.first(where: { $0.id == bigFile.id })?.hunks.isEmpty == false else { throw TestFailure("Expected toggleExpanded to reveal large file") }
                guard let binaryFile = store.document.files.first(where: { $0.isBinary }), store.isCollapsed(binaryFile) else {
                    throw TestFailure("Expected binary file to be flagged & collapsed")
                }
                guard let uploadFile = store.document.files.first(where: { $0.path.hasSuffix("Upload.swift") }),
                      !store.sideBySideRows(for: uploadFile).isEmpty else {
                    throw TestFailure("Expected non-empty side-by-side rows for modified Swift file")
                }

                let malicious = "Fix retry\u{001B}[31m\u{001B}[201~rm -rf /\u{009B}201~\0"
                guard let c1 = store.addComment(
                    filePath: uploadFile.path, side: .new, line: 44, anchorText: "let stagingPath = ...", body: malicious
                ), let c2 = store.addComment(
                    filePath: uploadFile.path, side: .new, line: 52, body: "Already checked"
                ) else {
                    throw TestFailure("Failed to create inline diff comments")
                }
                guard store.reply(to: c1.id, body: "Keep 4 KiB tail probe") else { throw TestFailure("Failed to append reply") }
                store.resolve(id: c2.id)
                guard store.openCount == 1, store.comment(id: c2.id)?.status == .resolved else {
                    throw TestFailure("Expected 1 open comment and c2 resolved")
                }

                var captured: [String] = []
                store.deliverToAgent = { text in captured.append(text); return false }
                guard await store.sendOpenNotesToAgent() == 0,
                      store.comment(id: c1.id)?.status == .open,
                      store.lastDeliveryOutcome == .failed else {
                    throw TestFailure("Failed delivery must retain .open status")
                }

                store.deliverToAgent = { text in captured.append(text); return true }
                guard await store.sendOpenNotesToAgent() == 1,
                      store.comment(id: c1.id)?.status == .sentToAgent,
                      let sent = captured.last,
                      !sent.contains("\u{001B}"), !sent.contains("\u{009B}"), !sent.contains("\0"),
                      !sent.contains("[201~"), sent.contains("Fix retry") else {
                    throw TestFailure("Sanitized agent note delivery check failed")
                }

                await store.flushPersistence()
                var st = stat()
                guard Darwin.lstat(jsonURL.path, &st) == 0,
                      (st.st_mode & S_IFMT) == S_IFREG,
                      (st.st_mode & 0o777) == 0o600 else {
                    throw TestFailure("Expected regular 0o600 permissions on diff review JSON fallback")
                }
                let reloaded = MobileDiffReviewStore(workspaceID: "ws-diff-test", backend: .jsonFile(jsonURL))
                await reloaded.loadPersistedComments()
                guard reloaded.comments.count == 2,
                      reloaded.comment(id: c1.id)?.status == .sentToAgent,
                      reloaded.comment(id: c1.id)?.replies.count == 1 else {
                    throw TestFailure("Persisted diff comments round-trip mismatch")
                }

                let renderer = MobileDiffSyntaxRenderer(capacity: 20)
                for idx in 0..<40 { _ = renderer.render("let x\(idx) = \"ok\"", language: .swift, isDark: true) }
                guard renderer.count <= 20 else { throw TestFailure("Syntax renderer cache exceeded capacity: \(renderer.count)") }
            } catch {
                await store.flushPersistence()
                throw error
            }
            await store.flushPersistence()
        }

        await checkAsync("M3 review regressions: budgets, account ownership, concurrent edits and terminal acknowledgement") {
            try await runM3ReviewRegressions()
        }

        await checkAsync("20. MobileSnippetSyncService LWW/Tombstone Merge, Wire Parity & AgentQuotaSnapshot Pill") {
            let suiteName = "com.airtty.test.snippets.\(UUID().uuidString)"
            guard let defaults = UserDefaults(suiteName: suiteName) else {
                throw TestFailure("Unable to open isolated UserDefaults suite")
            }
            let stateDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("SSHMonSnippetSyncTest-\(UUID().uuidString)", isDirectory: true)
            defer {
                defaults.removePersistentDomain(forName: suiteName)
                try? FileManager.default.removeItem(at: stateDir)
            }

            let key = "test.snippets.v1"
            let store = TerminalSnippetStore(defaults: defaults, storageKey: key, seedDefaultsIfEmpty: false)
            let localID = UUID(uuidString: "10000000-0000-0000-0000-0000000000a1")!
            let doomedID = UUID(uuidString: "10000000-0000-0000-0000-0000000000a2")!
            let remoteID = UUID(uuidString: "10000000-0000-0000-0000-0000000000a3")!
            let tieMs: Int64 = 1_770_000_000_000
            let tieDate = Date(timeIntervalSince1970: TimeInterval(tieMs) / 1000.0)
            let seed: [TerminalSnippet] = [
                TerminalSnippet(id: localID, title: "Local Keep", commandTemplate: "uptime", createdAt: tieDate, updatedAt: tieDate),
                TerminalSnippet(id: doomedID, title: "Zombie Candidate", commandTemplate: "df -h", createdAt: tieDate, updatedAt: tieDate),
            ]
            defaults.set(try SnippetSyncEngine.encodeLegacySnippets(seed), forKey: key)
            store.reload()

            let remoteItem = SnippetSyncItem(
                id: remoteID.uuidString.lowercased(), title: "Remote Logs", commandTemplate: "journalctl -n 50",
                serverScopeIds: ["20000000-0000-0000-0000-000000000001"],
                version: 3, createdAtUnixMs: tieMs - 10_000, updatedAtUnixMs: tieMs + 5_000
            )
            let equalTieTombstone = SnippetSyncTombstone(id: doomedID.uuidString.lowercased(), version: 2, deletedAtUnixMs: tieMs)
            let encodedReq = try MobileServerAPIClient.encodeSnippetRequest(
                SnippetSyncRequest(items: [remoteItem], tombstones: [equalTieTombstone], sinceUnixMs: 1234)
            )
            let jsonText = String(decoding: encodedReq, as: UTF8.self)
            guard jsonText.contains("\"serverScopeIds\""), jsonText.contains("\"tombstones\""),
                  jsonText.contains("\"sinceUnixMs\":1234") else {
                throw TestFailure("Snippet sync wire JSON missing expected camelCase fields")
            }

            let transport = MockSnippetSyncTransport(
                items: [remoteItem], tombstones: [equalTieTombstone], serverTimeUnixMs: tieMs + 10_000
            )
            let service = MobileSnippetSyncService(store: store, defaults: defaults, storageKey: key, stateDirectory: stateDir)
            service.activateAccount("https://example.invalid|u1", importLocalSnippets: true)
            let summary = await service.sync(accountKey: "https://example.invalid|u1", transport: transport) { tieMs + 10_000 }
            guard let summary, summary.localCount == 2,
                  store.snippet(for: localID) != nil,
                  store.snippet(for: remoteID) != nil,
                  store.snippet(for: doomedID) == nil else {
                throw TestFailure("LWW merge or equal-timestamp tombstone tiebreak failed")
            }
            let persisted = service.loadState(accountKey: "https://example.invalid|u1")
            guard persisted.lastServerCursorUnixMs == tieMs + 10_500,
                  persisted.tombstones.contains(where: { $0.id == doomedID.uuidString.lowercased() }),
                  persisted.versions[remoteID.uuidString.lowercased()] == 3 else {
                throw TestFailure("Snippet sync cursor/tombstone/version state not persisted")
            }

            service.clearForLogout()
            guard service.loadState(accountKey: "https://example.invalid|u1").lastServerCursorUnixMs == persisted.lastServerCursorUnixMs,
                  store.snippet(for: remoteID) == nil else {
                throw TestFailure("Logout must preserve account tombstones and detach account content")
            }

            guard AgentQuotaPillFormatter.content(for: nil, nowUnixMs: tieMs) == nil else {
                throw TestFailure("Nil AgentQuotaSnapshot must hide pill")
            }
            let lowQuota = AgentQuotaSnapshot(
                agentKind: .claude, contextUsedTokens: 170_000, contextLimitTokens: 200_000,
                rateLimitResetAtUnixMs: tieMs + 90 * 60_000, updatedAtUnixMs: tieMs
            )
            guard let formatted = AgentQuotaPillFormatter.content(for: lowQuota, nowUnixMs: tieMs),
                  formatted.isLow, formatted.primary.contains("15%"),
                  let reset = formatted.resetLabel, reset.contains("1h 30m") else {
                throw TestFailure("AgentQuotaPillFormatter mismatch for low quota snapshot")
            }
        }
    }
}
#endif
