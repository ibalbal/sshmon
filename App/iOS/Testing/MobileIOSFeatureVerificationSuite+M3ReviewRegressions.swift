#if DEBUG
import Foundation
import Observation
import SSHMonCore
import SSHMonShared
import SSHMonPersistence
import SwiftTerm

extension MobileIOSFeatureVerificationSuite {
    private struct MutationTransport: MobileSnippetSyncTransport {
        let remote: [SnippetSyncItem]
        let onFetch: @MainActor @Sendable () -> Void
        let onPush: @MainActor @Sendable () -> Void
        func fetchSnippets(sinceUnixMs: Int64?) async throws -> SnippetSyncResponse {
            await onFetch()
            return SnippetSyncResponse(items: remote, tombstones: [], serverTimeUnixMs: Int64(Date().timeIntervalSince1970 * 1_000))
        }
        func pushSnippets(_ request: SnippetSyncRequest) async throws -> SnippetSyncResponse {
            _ = try MobileServerAPIClient.encodeSnippetRequest(request)
            await onPush()
            return SnippetSyncResponse(items: request.items, tombstones: request.tombstones,
                                       serverTimeUnixMs: Int64(Date().timeIntervalSince1970 * 1_000))
        }
    }

    static func runM3ReviewRegressions() async throws {
        try snippetBudgetRegressions()
        try await accountMutationRegressions()
        try await reviewDeliveryRegressions()
        try await commentCapacityRegressions()
    }

    private static func snippetBudgetRegressions() throws {
        let small = SnippetSyncItem(from: TerminalSnippet(title: "test", commandTemplate: "true"))
        let items = (0..<500).map { _ -> SnippetSyncItem in
            var item = small; item.id = UUID().uuidString; return item
        }
        do {
            _ = try MobileServerAPIClient.encodeSnippetRequest(.init(items: items + [small], tombstones: []))
            throw TestFailure("Request encoder accepted 501 entries")
        } catch is MobileAPIError { }
        let tomb = SnippetSyncTombstone(id: UUID().uuidString, deletedAtUnixMs: 1)
        let batches = try MobileSnippetSyncBatcher.requests(items: items, tombstones: [tomb], cursor: nil)
        guard batches.count == 2, batches.reduce(0, { $0 + $1.items.count + $1.tombstones.count }) == 501 else {
            throw TestFailure("Combined item/tombstone count budget failed")
        }
        var large = small
        large.commandTemplate = String(repeating: "x", count: 32_000)
        let byteBatches = try MobileSnippetSyncBatcher.requests(items: Array(repeating: large, count: 200), tombstones: [], cursor: nil)
        guard byteBatches.count >= 2 else { throw TestFailure("Encoded byte budget did not split request") }
        for batch in byteBatches { _ = try MobileServerAPIClient.encodeSnippetRequest(batch) }
        large.commandTemplate = String(repeating: "x", count: 33_000)
        do {
            _ = try MobileServerAPIClient.encodeSnippetRequest(.init(items: [large], tombstones: []))
            throw TestFailure("Oversized item was accepted")
        } catch is MobileAPIError { }
        let responseItems = Array(repeating: items[0], count: 2_000).map { item -> SnippetSyncItem in
            var copy = item; copy.commandTemplate = String(repeating: "x", count: 5_000); return copy
        }
        let response = SnippetSyncResponse(items: responseItems, tombstones: [], serverTimeUnixMs: 1)
        let data = try JSONEncoder().encode(response)
        let http = HTTPURLResponse(url: URL(string: "https://example.invalid")!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        guard data.count > 8 * 1024 * 1024,
              try MobileServerAPIClient.decodeSnippetResponse(data: data, http: http).items.count == 2_000 else {
            throw TestFailure("Valid aggregate response over 8 MiB was rejected")
        }
    }

    private static func accountMutationRegressions() async throws {
        let suite = "com.airtty.m3.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: directory) }
        let store = TerminalSnippetStore(defaults: defaults, storageKey: suite, seedDefaultsIfEmpty: false)
        let service = MobileSnippetSyncService(store: store, defaults: defaults, storageKey: suite, stateDirectory: directory)
        let local = store.add(title: "guest", commandTemplate: "guest-secret")
        service.activateAccount("A")
        guard store.snippet(for: local.id) == nil else { throw TestFailure("Guest snippets migrated without opt-in") }
        let doomed = store.add(title: "delete", commandTemplate: "old")
        let edited = store.add(title: "edit", commandTemplate: "old")
        let duringPush = store.add(title: "push", commandTemplate: "old")
        let remote = [SnippetSyncItem(from: doomed), SnippetSyncItem(from: edited)]
        let transport = MutationTransport(remote: remote, onFetch: {
            store.delete(id: doomed.id)
            var next = edited; next.commandTemplate = "fetch-edit"; store.upsert(next)
            _ = store.add(title: "created-during-fetch", commandTemplate: "new")
        }, onPush: {
            var next = duringPush; next.commandTemplate = "push-edit"; store.upsert(next)
        })
        guard await service.sync(accountKey: "A", transport: transport) != nil,
              store.snippet(for: doomed.id) == nil,
              store.snippet(for: edited.id)?.commandTemplate == "fetch-edit",
              store.snippet(for: duringPush.id)?.commandTemplate == "push-edit",
              store.snippets.contains(where: { $0.title == "created-during-fetch" }) else {
            throw TestFailure("Await-time create/edit/delete journal was overwritten")
        }
        let deletedAt = service.loadState(accountKey: "A").tombstones.first { $0.id == doomed.id.uuidString.lowercased() }?.deletedAtUnixMs
        guard deletedAt != nil else { throw TestFailure("Deletion timestamp not durably recorded") }
        service.clearForLogout()
        service.activateAccount("B")
        let empty = MutationTransport(remote: [], onFetch: {}, onPush: {})
        guard await service.sync(accountKey: "B", transport: empty) != nil,
              store.snippet(for: edited.id) == nil, store.snippet(for: local.id) == nil else {
            throw TestFailure("Account A or guest content leaked to B")
        }
        service.activateAccount("A")
        guard store.snippet(for: edited.id)?.commandTemplate == "fetch-edit",
              service.loadState(accountKey: "A").tombstones.first(where: { $0.id == doomed.id.uuidString.lowercased() })?.deletedAtUnixMs == deletedAt else {
            throw TestFailure("Account vault/tombstone lost across logout")
        }
        let builtIn = TerminalSnippetStore.builtInSnippets()[0]
        store.upsert(builtIn)
        store.delete(id: builtIn.id)
        let beforeFirstPull = service.loadState(accountKey: "A").tombstones
        guard beforeFirstPull.contains(where: { $0.id == builtIn.id.uuidString.lowercased() }) else {
            throw TestFailure("Deleting stock snippet did not immediately persist a tombstone")
        }
        let interruptedContent = TerminalSnippet(title: "other-account", commandTemplate: "private")
        defaults.set(try SnippetSyncEngine.encodeLegacySnippets([interruptedContent]), forKey: suite)
        let reopened = TerminalSnippetStore(defaults: defaults, storageKey: suite, seedDefaultsIfEmpty: false)
        let journal = MobileSnippetAccountJournal(store: reopened, defaults: defaults, storageKey: suite, directory: directory)
        guard reopened.snippet(for: interruptedContent.id) == nil, reopened.snippet(for: edited.id) != nil else {
            throw TestFailure("Interrupted account switch relabeled another vault's content")
        }
        try journal.importGuestSnippets()
        guard reopened.snippet(for: local.id) != nil else { throw TestFailure("Explicit guest import failed") }
    }

    private static func reviewDeliveryRegressions() async throws {
        let suite = "m3-review-\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else { throw TestFailure("Missing UserDefaults suite") }
        let cpDir = FileManager.default.temporaryDirectory.appendingPathComponent("airtty-m3-\(UUID().uuidString)", isDirectory: true)
        defer { defaults.removePersistentDomain(forName: suite); MobileTerminalSessionControllerTests.removeTempDirectory(cpDir) }
        let appearance = TerminalAppearanceStore(defaults: defaults)
        let registry = MobileTerminalWindowRenderRegistry()
        let checkpoints = TerminalCheckpointStore(directory: cpDir)

        let a = MobileTerminalSessionController.makePreviewSession(
            title: "same-title", linkKind: .connecting,
            hostView: MobileTerminalView(frame: .zero, windowRenderProvider: registry),
            appearanceStore: appearance, checkpoints: checkpoints
        )
        let b = MobileTerminalSessionController.makePreviewSession(
            title: "same-title", linkKind: .connecting,
            hostView: MobileTerminalView(frame: .zero, windowRenderProvider: registry),
            appearanceStore: appearance, checkpoints: checkpoints
        )
        let summary = CockpitAutopilotSummary(id: "run-A", goal: "test", sessionID: a.id.uuidString,
                                             subtasksPassed: 1, subtasksTotal: 1, diffPatch: MobileDiffSampleData.sftpResumePatch)
        guard MobileDiffTerminalBridge.matches(summary, sessionID: a.id, ptySessionID: ""),
              !MobileDiffTerminalBridge.matches(summary, sessionID: b.id, ptySessionID: "") else {
            throw TestFailure("Review session match failed")
        }
        let aBinding = MobileDiffTerminalBridge.BindingIdentity(sessionID: a.id, ptySessionID: "", workspaceID: "run-A", patch: summary.diffPatch)
        let bBinding = MobileDiffTerminalBridge.BindingIdentity(sessionID: b.id, ptySessionID: "", workspaceID: "run-A", patch: summary.diffPatch)
        let nextRun = MobileDiffTerminalBridge.BindingIdentity(sessionID: a.id, ptySessionID: "", workspaceID: "run-B", patch: summary.diffPatch)
        guard aBinding != bBinding, aBinding != nextRun else { throw TestFailure("Identical patches masked session/run changes") }
        let store = MobileDiffReviewStore(workspaceID: "test")
        let comment = store.addComment(filePath: "file", side: .new, line: 1, body: "note")!
        store.deliverToAgent = { [weak a] text in await MobileDiffTerminalBridge.deliver(text, to: a) }
        guard await store.sendOpenNotesToAgent() == 0, store.comment(id: comment.id)?.status == .open else {
            throw TestFailure("Disconnected transport marked review note sent")
        }
        await store.load(patch: summary.diffPatch!)
        store.deliverToAgent = { [weak b] text in await MobileDiffTerminalBridge.deliver(text, to: b) }
        await store.load(patch: summary.diffPatch!)
        guard await store.sendOpenNotesToAgent() == 0, store.openCount == 1 else {
            throw TestFailure("Identical patch retained delivery to previous session")
        }
        await a.detach(); await b.detach()

        // Observer connects read-only (rejected by admission); controller rejects multiline without bracketed paste,
        // rejects during reconnect, and recovers after reconnect.
        let service = FakeConnectionService()
        service.scriptPTYMetadata([
            .init(ptySessionID: "m3-obs-pty", control: .init(role: .observer, writeMode: "exclusive")),
            .init(ptySessionID: "m3-ctrl-pty", control: .init(role: .controller, writeMode: "exclusive")),
        ])
        let target = AirTTYConnectionTarget(serverID: UUID().uuidString, host: "198.51.100.31", port: 22, username: "ops")
        let obs = MobileTerminalSessionController(
            title: "obs", subtitle: "ops@obs", serverID: nil, target: target, credentialSource: nil,
            service: service, requestSource: .foreground,
            hostView: MobileTerminalView(frame: .zero, windowRenderProvider: registry),
            appearanceStore: appearance, checkpoints: checkpoints, checkpointing: nil
        )
        let ctrl = MobileTerminalSessionController(
            title: "ctrl", subtitle: "ops@ctrl", serverID: nil, target: target, credentialSource: nil,
            service: service, requestSource: .foreground,
            hostView: MobileTerminalView(frame: .zero, windowRenderProvider: registry),
            appearanceStore: appearance, checkpoints: checkpoints, checkpointing: nil
        )
        obs.start()
        try await MobileTerminalSessionControllerTests.waitUntil(description: "obs connected") { obs.isConnectedAndControlConfirmed }
        ctrl.start()
        try await MobileTerminalSessionControllerTests.waitUntil(description: "ctrl connected") {
            ctrl.isConnectedAndControlConfirmed && ctrl.writeTarget != nil
        }

        // Multiline paste without bracketed paste mode MUST reject per §13.6.2 / Q4.
        let multiNoBP = await MobileDiffTerminalBridge.deliverResult("x; id; #\nsecond note", to: ctrl)
        guard multiNoBP == .rejected(.bracketedPasteRequired) else {
            throw TestFailure("Multiline delivery without bracketed paste expected .bracketedPasteRequired, got \(multiNoBP)")
        }
        guard case .attached(let obsInfo) = obs.state.link,
              let obsHandle = service.ptyHandles[obsInfo.sessionID] else {
            throw TestFailure("Missing observer PTY handle")
        }
        let obsDelivered = await MobileDiffTerminalBridge.deliver("observer blocked", to: obs)
        guard !obsDelivered, obsHandle.writtenData.isEmpty else {
            throw TestFailure("Exclusive observer admitted review delivery")
        }

        guard case .attached(let ctrlInfo) = ctrl.state.link,
              let ctrlHandle = service.ptyHandles[ctrlInfo.sessionID] else {
            throw TestFailure("Missing controller PTY handle")
        }
        ctrlHandle.emitOutput(Data("\u{001B}[?2004h".utf8))
        try await MobileTerminalSessionControllerTests.waitUntil(description: "ctrl bracketed paste mode enabled") {
            ctrl.state.modes.bracketedPasteMode
        }
        let immediateDelivered = await MobileDiffTerminalBridge.deliver("immediate-on-connect", to: ctrl)
        guard immediateDelivered, ctrlHandle.writtenData.count == 1 else {
            throw TestFailure("Immediate review delivery failed: ok=\(immediateDelivered) count=\(ctrlHandle.writtenData.count)")
        }

        await service.emitStateUpdate(.reconnecting(attempt: 1), forSession: ctrlHandle.sessionID)
        try await MobileTerminalSessionControllerTests.waitUntil(description: "ctrl reconnecting") {
            if case .reconnecting = ctrl.state.link { return true }
            return false
        }
        let offlineDelivered = await MobileDiffTerminalBridge.deliver("offline blocked", to: ctrl)
        guard !offlineDelivered, ctrlHandle.writtenData.count == 1 else {
            throw TestFailure("Reconnecting session admitted review delivery")
        }
        await service.emitStateUpdate(.connected, forSession: ctrlHandle.sessionID)
        try await MobileTerminalSessionControllerTests.waitUntil(description: "ctrl reconnected") {
            ctrl.isConnectedAndControlConfirmed && ctrl.writeTarget != nil
        }
        let onlineDelivered = await MobileDiffTerminalBridge.deliver("recovered note", to: ctrl)
        let written = String(decoding: ctrlHandle.writtenData.flatMap { $0 }, as: UTF8.self)
        guard onlineDelivered, written.contains("immediate-on-connect"),
              written.contains("recovered note"), !written.contains("offline blocked") else {
            throw TestFailure("Post-reconnect review delivery failed: ok=\(onlineDelivered) written=\(written.count)B")
        }
        await obs.detach(); await ctrl.detach()
    }

    private static func commentCapacityRegressions() async throws {
        let store = MobileDiffReviewStore(workspaceID: "capacity")
        let comment = store.addComment(filePath: "file", side: .old, line: 1, body: "context-old")!
        let emoji = String(repeating: "😀", count: 8_000)
        var accepted = 0
        while store.reply(to: comment.id, body: emoji) { accepted += 1 }
        guard accepted > 0, accepted < 70, store.persistenceError != nil,
              store.comments(path: "file", side: .old, line: 1).count == 1 else {
            throw TestFailure("Encoded comment capacity or old-context lookup failed")
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("review-load-\(UUID())")
        let url = directory.appendingPathComponent("comments.json")
        let persistent = MobileDiffReviewStore(workspaceID: "loading", backend: .jsonFile(url))
        do {
            guard !persistent.canEditComments,
                  persistent.addComment(filePath: "file", side: .new, line: 1, body: "too early") == nil else {
                throw TestFailure("Comment mutations enabled before initial load")
            }
            await persistent.loadPersistedComments()
            let oversized = String(repeating: "x", count: MobileDiffReviewStore.maxPatchBytes + 1)
            guard !(await persistent.load(patch: oversized)), persistent.document.isEmpty else {
                throw TestFailure("Patch byte limit failed")
            }
            let saved = persistent.addComment(filePath: "file", side: .new, line: 1, body: "after load")!
            await persistent.loadPersistedComments()
            guard persistent.comment(id: saved.id) != nil else { throw TestFailure("Reload erased local comment") }
            await persistent.flushPersistence()
            let link = directory.appendingPathComponent("alias")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: directory)
            guard MobileSecureJSONFile.read(link.appendingPathComponent("comments.json")) == nil else {
                throw TestFailure("Secure read followed a symlink parent")
            }
        } catch {
            await persistent.flushPersistence()
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
        try? FileManager.default.removeItem(at: directory)
    }
}
#endif
