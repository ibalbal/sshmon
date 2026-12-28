import Darwin
import Foundation
import SSHMonTestSupport
import XCTest
@testable import SSHMonApp
@testable import SSHMonCore
@testable import SSHMonPersistence
@testable import SSHMonSSHMac

extension M3DiffAndSourceControlAppTests {
    @MainActor
    func testDiffDeliveryWritesStrictlyToDesignatedTerminalSession() async throws {
        let route = AirTTYRoute(kind: .direct, engine: .sshcore, rttMs: 6, observedAt: Date())
        let service = FakeConnectionService(defaultRoute: route)
        let appearance = makeTestAppearanceStore()
        let doc = UnifiedDiffParser.parse(Self.samplePatch)
        func makeSession(host: String, username: String = "deploy") -> SSHTerminalSession {
            SSHTerminalSession(
                server: ServerDefinition(host: host, username: username, usesSSHConfig: false),
                isDemo: false, useSavedCredentials: { false }, connectionService: service, appearanceStore: appearance
            )
        }
        func makeReviewStore(workspaceID: String, body: String, for target: SSHTerminalSession) async -> DiffReviewPanelState {
            let store = DiffReviewStore(diffLoader: { _ in DiffReviewLoadResult(document: doc, truncated: false) }).makePanel()
            store.configure(repoPath: "/tmp/repo", workspaceID: workspaceID)
            await store.reload()
            store.beginComment(at: DiffCommentAnchor(filePath: "Sources/App.swift", side: .new, line: 2, anchorText: "let newVal = 3"))
            let added = await store.submitComment(body: body)
            XCTAssertTrue(added)
            store.captureActiveWriteTarget = { [weak target] in
                guard let target,
                      target.status == .connected,
                      target.terminal.acceptsShellInput else { return nil }
                return target.core?.writeTarget
            }
            store.sendToBoundTarget = { [weak target] text, writeTarget in
                guard let target, let driver = target.core else { return .rejected(.closed) }
                return await WorkbenchReviewPaste.deliver(text, to: driver, target: writeTarget)
            }
            return store
        }

        let s1 = makeSession(host: "prod-01.invalid")
        let s2 = makeSession(host: "mysql-01.invalid", username: "dba")
        s1.shellIntegrationAutoInject = false
        s2.shellIntegrationAutoInject = false
        defer { s1.stop(); s2.stop() }
        // Even with split broadcast active, Diff review delivery must write strictly to s1.
        s1.terminal.broadcastTargetsProvider = { [weak s2] in s2.map { [$0.terminal] } ?? [] }
        s1.start()
        let h1 = try await nextAirTTYTestEvent(service.openedPTYHandles, "s1 PTY open")
        s2.start()
        let h2 = try await nextAirTTYTestEvent(service.openedPTYHandles, "s2 PTY open")
        try await waitForAirTTYTerminalState("s1 and s2 connected") { s1.status == .connected && s2.status == .connected }
        h1.emitOutput("\u{1b}[?2004h")
        h2.emitOutput("\u{1b}[?2004h")
        try await waitForAirTTYTerminalState("s1 and s2 bracketed paste enabled") {
            s1.core?.state.modes.bracketedPasteMode == true && s2.core?.state.modes.bracketedPasteMode == true
        }

        let (writes1, receipt1) = AsyncStream<Data>.makeStream()
        h1.setWriteAction { receipt1.yield($0) }
        let reviewStore = await makeReviewStore(workspaceID: "ws-designated", body: "check designated delivery", for: s1)

        let target1 = try XCTUnwrap(reviewStore.captureActiveWriteTarget?())
        let delivered = await reviewStore.sendOpenNotesToAgent(boundTarget: target1)
        XCTAssertTrue(delivered)
        XCTAssertEqual(reviewStore.comments.first?.status, .sentToAgent)
        let data1 = try await nextAirTTYTestEvent(writes1, "designated s1 diff write")
        let text1 = String(decoding: data1, as: UTF8.self)
        XCTAssertTrue(text1.hasPrefix("\u{1b}[200~"))
        XCTAssertTrue(text1.hasSuffix("\u{1b}[201~"))
        XCTAssertTrue(text1.contains("check designated delivery"))
        XCTAssertTrue(h2.writtenData.isEmpty, "Diff delivery must not write to non-designated session s2")

        // Writing immediately on didConnect must already pass admission and return true.
        let immediate = makeSession(host: "imm.invalid")
        immediate.shellIntegrationAutoInject = false
        defer { immediate.stop() }
        let (immWrites, immReceipt) = AsyncStream<Data>.makeStream()
        var immediateTask: Task<TerminalDeliveryResult, Never>?
        immediate.didConnect = { [weak immediate] in
            guard let immediate, immediateTask == nil,
                  let driver = immediate.core,
                  let writeTarget = driver.writeTarget else { return }
            immediateTask = Task { @MainActor in
                await WorkbenchReviewPaste.deliver("immediate-on-connect", to: driver, target: writeTarget)
            }
        }
        immediate.start()
        let hImm = try await nextAirTTYTestEvent(service.openedPTYHandles, "immediate PTY open")
        hImm.setWriteAction { immReceipt.yield($0) }
        let immData: Data
        if let alreadyWritten = hImm.writtenData.first {
            immData = alreadyWritten
        } else {
            immData = try await nextAirTTYTestEvent(immWrites, "immediate diff write on didConnect")
        }
        let immediateResult = try await XCTUnwrap(immediateTask).value
        guard case .written = immediateResult else {
            return XCTFail("Expected immediate .written, got \(immediateResult)")
        }
        XCTAssertTrue(String(decoding: immData, as: UTF8.self).contains("immediate-on-connect"))

        // Exclusive observer connects cleanly, rejects Diff writes while read-only (keeping comment open),
        // surfaces write errors as false, and accepts once promoted to controller.
        service.scriptPTYMetadata([.init(control: .init(role: .observer, writeMode: "exclusive"))])
        let obs = makeSession(host: "obs.invalid", username: "viewer")
        obs.shellIntegrationAutoInject = false
        defer { obs.stop() }
        obs.start()
        let hObs = try await nextAirTTYTestEvent(service.openedPTYHandles, "observer PTY open")
        try await waitForAirTTYTerminalState("observer connected") { obs.status == .connected }
        hObs.emitOutput("\u{1b}[?2004h")
        try await waitForAirTTYTerminalState("observer bracketed paste enabled") {
            obs.core?.state.modes.bracketedPasteMode == true
        }
        let (obsWrites, obsReceipt) = AsyncStream<Data>.makeStream()
        hObs.setWriteAction { obsReceipt.yield($0) }
        let obsStore = await makeReviewStore(workspaceID: "ws-observer", body: "observer-note-must-stay-open", for: obs)
        XCTAssertNil(obs.core?.writeTarget, "Read-only observer must not expose a writable target")
        XCTAssertNil(obsStore.captureActiveWriteTarget?(), "Observer session must not provide a writable target")
        let obsView = DiffReviewView(store: obsStore)
        XCTAssertTrue(obsView.canSendOpenNotes)
        obsView.sendOpenNotesFromButton()
        XCTAssertEqual(obsStore.lastError, "没有可投递的终端。")
        XCTAssertEqual(obsStore.comments.first?.status, .open, "Rejected observer comment must remain open")
        XCTAssertTrue(hObs.writtenData.isEmpty)

        hObs.emitEvent(.controlChanged(.init(role: .controller, writeMode: "exclusive")))
        hObs.emitOutput("promoted-fence")
        _ = try await waitForAirTTYTerminalOutput(obs, containing: "promoted-fence")
        try await waitForAirTTYTerminalState("observer promoted to writable controller") {
            obs.core?.writeTarget != nil
        }
        let obsTarget = try XCTUnwrap(obsStore.captureActiveWriteTarget?())
        hObs.scriptWriteError(AirTTYConnError(code: .policyDenied, message: "write denied"))
        let failedOnError = await obsStore.sendOpenNotesToAgent(boundTarget: obsTarget)
        XCTAssertFalse(failedOnError, "Thrown write error must return false rather than swallowing")
        XCTAssertEqual(obsStore.comments.first?.status, .open, "Comment must remain open when write throws")
        let grantedSent = await obsStore.sendOpenNotesToAgent(boundTarget: obsTarget)
        XCTAssertTrue(grantedSent, "Promoted controller delivery must return true")
        XCTAssertEqual(obsStore.comments.first?.status, .sentToAgent)
        let grantedData = try await nextAirTTYTestEvent(obsWrites, "post-promotion write")
        let grantedText = String(decoding: grantedData, as: UTF8.self)
        XCTAssertTrue(grantedText.contains("observer-note-must-stay-open"))
        XCTAssertFalse(grantedText.contains("must-not-write"))
        XCTAssertEqual(hObs.writtenData.count, 2)
    }
}
