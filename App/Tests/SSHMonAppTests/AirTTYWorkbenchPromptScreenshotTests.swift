import AppKit
@testable import SSHMonCore
import SSHMonShared
import SSHMonTestSupport
import SwiftUI
import XCTest
@testable import SSHMonApp

/// Captures production Workbench, dialog and feature views in the App test host
/// when an explicit evidence directory is supplied. The states are fixture values.
final class AirTTYWorkbenchPromptScreenshotTests: XCTestCase {
    @MainActor
    func testLightDefaultOpenFailuresWhenRequested() async throws {
        guard let directory = try evidenceDirectory() else { return }
        let workspace = try makeWorkbench()
        let previousLanguage = L10n.currentLanguage
        L10n.currentLanguage = .en
        defer { L10n.currentLanguage = previousLanguage }

        let detail = AirTTYConnectionPromptFixture.denialDetail
        let failures = AirTTYDenyReason.allCases.map { reason in
            ("open-\(reason.rawValue)", AirTTYConnError(code: .policyDenied, message: "", reason: reason, detail: detail))
        } + [
            ("host-key-revoked", AirTTYConnError(code: .hostKeyRevoked, message: "")),
            ("auth-failed", AirTTYConnError(code: .authFailed, message: "")),
            ("auth-required", AirTTYConnError(code: .authRequired, message: ""))
        ]
        let presenter = AirTTYConnectionPresentation.shared
        let surfaceID = UUID()
        presenter.activateSurface(surfaceID, owner: nil)
        defer { presenter.deactivateSurface(surfaceID) }
        for (name, error) in failures {
            presenter.reportOpenFailure(error, host: workspace.server.host, username: workspace.server.username)
            let sheet = try XCTUnwrap(presenter.sheet(on: surfaceID), name)
            defer { presenter.dismiss(sheet) }
            try capture(
                workspace: workspace, overlay: AirTTYConnectionPromptSheet(sheet: sheet),
                to: directory.appendingPathComponent("\(name).png")
            )
        }
        await workspace.model.shutdown()
    }

    @MainActor
    func testLightDefaultQueueAndPromptFormsWhenRequested() async throws {
        guard let directory = try evidenceDirectory() else { return }
        let workspace = try makeWorkbench()
        let previousLanguage = L10n.currentLanguage
        L10n.currentLanguage = .en
        defer { L10n.currentLanguage = previousLanguage }
        let presenter = AirTTYConnectionPresentation.shared
        let client = ConnectionClient(transport: ScreenshotTransport())
        presenter.observe(client)
        let store = client.events
        let target = AirTTYConnectionTarget(serverID: workspace.server.id.uuidString, host: workspace.server.host, username: workspace.server.username)
        let surfaceID = UUID()
        presenter.activateSurface(surfaceID, owner: nil)
        defer { presenter.deactivateSurface(surfaceID) }

        try capture(
            workspace: workspace,
            overlay: AirTTYConnectionStatusView(state: .loading, host: ""),
            to: directory.appendingPathComponent("loading.png")
        )
        await store.updateLink(.up(epoch: "screenshot"))
        try await waitForAirTTYTerminalState("Connection requests empty") { presenter.availability == .empty }
        try captureRequests("empty", workspace: workspace, surface: surfaceID, directory: directory)
        await store.disconnected()
        try await waitForAirTTYTerminalState("Connection requests offline") { presenter.availability == .offline }
        try captureRequests("offline", workspace: workspace, surface: surfaceID, directory: directory)
        await store.updateLink(.up(epoch: "screenshot"))

        let queue: [(String, AirTTYPromptKind, String, String)] = [
            ("01-prod", .password, workspace.server.host, workspace.server.username),
            ("02-build", .hostKeyUnknown, "build-4", "ci"),
            ("03-edge", .oneTimeCode, "edge-3", "ops")
        ]
        let prompts = Dictionary(uniqueKeysWithValues: queue.map { id, kind, host, user in
            (id, AirTTYPrompt(promptID: id, sessionID: id, kind: kind, host: host, port: 22,
                              username: user, title: "", serverID: id == "01-prod" ? workspace.server.id.uuidString : nil))
        })
        await store.replace(with: .init(prompts: prompts, link: .up(epoch: "screenshot")))
        try await waitForAirTTYTerminalState("Three background prompts") {
            presenter.presentation.current == nil && presenter.presentation.waiting.count == 3
        }
        try capture(workspace.root, to: directory.appendingPathComponent("background.png"), width: 1120)
        try captureRequests("hosts", workspace: workspace, surface: surfaceID, directory: directory)
        presenter.review()
        var item = try XCTUnwrap(presenter.sheet(on: surfaceID))
        try capture(workspace: workspace, overlay: AirTTYConnectionPromptSheet(sheet: item), to: directory.appendingPathComponent("review.png"))

        var replacement = prompts
        let reviewed = try XCTUnwrap(presenter.presentation.current?.prompt.id)
        replacement.removeValue(forKey: reviewed)
        await store.replace(with: .init(prompts: replacement, link: .up(epoch: "screenshot")))
        try await waitForAirTTYTerminalState("Snapshot removed the prompt under review") {
            presenter.presentation.current == nil && presenter.presentation.waiting.count == 2
        }
        try capture(workspace.root, to: directory.appendingPathComponent("snapshot-dismissed.png"), width: 1120)

        await store.registerPromptRequest("01-prod", target: target, context: .init(source: .foreground))
        await store.replace(with: .init(prompts: prompts, link: .up(epoch: "screenshot")))
        try await waitForAirTTYTerminalState("Foreground prompt") { presenter.presentation.current?.id.promptID == "01-prod" }
        item = try XCTUnwrap(presenter.sheet(on: surfaceID))
        try capture(workspace: workspace, overlay: AirTTYConnectionPromptSheet(sheet: item), to: directory.appendingPathComponent("foreground.png"))

        let formScenes: [AirTTYConnectionPromptScene] = [
            .authentication(.hostKeyUnknown, .jump),
            .authentication(.hostKeyChanged),
            .authentication(.hostKeyChanged, .replace),
            .authentication(.password, .noKeychain),
            .authentication(.passphrase),
            .authentication(.oneTimeCode),
            .authentication(.challenge),
            .authentication(.externalSign)
        ]
        for scene in formScenes {
            let fixture = AirTTYConnectionPromptFixture(scene: scene, language: .english)
            let prompt = try XCTUnwrap(fixture.presenter.presentation.current?.prompt)
            let filename = String(try XCTUnwrap(scene.snapshotPath.split(separator: "/").last))
            try capture(
                workspace: workspace,
                overlay: AirTTYAuthenticationPromptView(
                    content: .prompt(prompt),
                    rememberPasswordSupported: false,
                    destination: prompt.jumpHop == nil ? nil : AirTTYConnectionPromptFixture.destination,
                    externalSignInstruction: prompt.kind == .externalSign ? prompt.instruction : nil,
                    startsAtReplacementConfirmation: filename == "hostKeyChanged-confirm",
                    onAnswer: { _ in }
                ),
                to: directory.appendingPathComponent("\(filename).png")
            )
        }
        await store.replace(with: .init(link: .up(epoch: "screenshot")))
        try await waitForAirTTYTerminalState("Foreground fixture cleared") {
            presenter.presentation.needsAttentionCount == 0
        }
        await workspace.model.shutdown()
    }

    private struct ScreenshotTransport: ConnectionTransport {
        func connect() async throws -> FileDescriptorStream { throw AirTTYSocketError.unavailable }
    }

    private struct WorkbenchCapture {
        let model: AppModel
        let server: ServerDefinition
        let root: WorkbenchRootView
    }

    @MainActor
    private func makeWorkbench() throws -> WorkbenchCapture {
        let server = ServerDefinition(name: "prod-1", host: "prod-1", username: "deploy")
        let model = AppModel(isDemo: true, autoLaunchMeshDaemon: false, initialServers: [server])
        model.appAppearance = .light
        let state = model.workbenchState
        state.selectedNodeID = server.id
        state.sidebarVisible = true
        state.companionVisible = false
        let session = try XCTUnwrap(model.createAdditionalTerminalSession(for: server.id))
        session.showPreview()
        state.selectedSessionID = session.id
        return WorkbenchCapture(model: model, server: server, root: WorkbenchRootView(model: model, state: state))
    }

    @MainActor
    private func captureRequests(_ name: String, workspace: WorkbenchCapture, surface: UUID, directory: URL) throws {
        let presenter = AirTTYConnectionPresentation.shared
        presenter.openRequests()
        let sheet = try XCTUnwrap(presenter.sheet(on: surface))
        defer { presenter.dismiss(sheet) }
        try capture(workspace: workspace, overlay: AirTTYConnectionPromptSheet(sheet: sheet), to: directory.appendingPathComponent("\(name).png"))
    }

    private func evidenceDirectory() throws -> URL? {
        guard let path = ProcessInfo.processInfo.environment["AIRTTY_WORKBENCH_PROMPT_SHOTS"] else { return nil }
        let directory = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    @MainActor
    private func capture(workspace: WorkbenchCapture, overlay: some View, to path: URL) throws {
        // The App-hosted views are rendered together without requiring a desktop
        // foreground activation from XCTest.
        try capture(ZStack(alignment: .top) {
            workspace.root
            Color.black.opacity(0.24)
            overlay
                .fixedSize(horizontal: false, vertical: true)
                .frame(width: 540)
                .background(Color(nsColor: .windowBackgroundColor), in: RoundedRectangle(cornerRadius: 16))
                .padding(.top, 30)
        }, to: path, width: 1120)
    }

    @MainActor
    func testLightDefaultStreamFailuresAndRecoveryWhenRequested() async throws {
        guard let path = ProcessInfo.processInfo.environment["AIRTTY_WORKBENCH_PROMPT_SHOTS"] else { return }
        let directory = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let server = ServerDefinition(name: "prod-1", host: "prod-1", username: "deploy")
        let model = AppModel(isDemo: true, autoLaunchMeshDaemon: false, initialServers: [server])
        let host = try XCTUnwrap(model.states[server.id])
        let session = try XCTUnwrap(model.createAdditionalTerminalSession(for: server.id))
        session.showPreview()
        let files = SSHSFTPSession(server: server, isDemo: true)
        files.status = .failed
        files.currentPath = "/home/deploy"
        files.entries = [
            .init(name: "release", path: "/home/deploy/release", kind: .directory),
            .init(name: "build.tar.gz", path: "/home/deploy/build.tar.gz", kind: .regularFile, size: 100_000)
        ]
        let previousLanguage = L10n.currentLanguage
        L10n.currentLanguage = .en
        defer { L10n.currentLanguage = previousLanguage }

        let date = Date(timeIntervalSince1970: 1_797_008_400)
        for reason in AirTTYDenyReason.allCases {
            let error = AirTTYConnError(
                code: .policyDenied, message: "", reason: reason,
                detail: AirTTYDenyDetail(expiresAt: date, revokedAt: date)
            )
            session.streamDenial = error
            try capture(
                TerminalStageView(session: session, hostState: host, connect: {}),
                to: directory.appendingPathComponent("terminal-\(reason.rawValue).png")
            )
            files.streamDenial = error
            files.transfers = [.init(
                id: UUID(), name: "build.tar.gz", direction: .download, remotePath: "/home/deploy/build.tar.gz",
                localURL: nil, transferredBytes: 39_000, totalBytes: 100_000, speedBytesPerSecond: 0,
                state: .failed(AirTTYConnectionText.denialMessage(reason, detail: error.detail)), startedAt: date
            )]
            try capture(SSHSFTPPane(session: files, hostState: host, collapse: {}), to: directory
                .appendingPathComponent("sftp-\(reason.rawValue).png"), width: 520)
            host.streamDenial = error
            try capture(PanelView(model: host, isStandardWindow: true), to: directory
                .appendingPathComponent("fleet-\(reason.rawValue).png"), width: 520)
        }

        session.streamDenial = nil
        host.streamDenial = nil
        session.status = .connecting
        session.overlayState.reconnectStartedAt = .now - .seconds(8)
        session.applyInputNotice(.queued(totalBytes: 216))
        try capture(TerminalStageView(session: session, hostState: host, connect: {}), to: directory
            .appendingPathComponent("reconnecting.png"))
        session.applyInputNotice(.queued(totalBytes: 65_536))
        session.applyInputNotice(.queueFull(rejectedBytes: 1))
        try capture(TerminalStageView(session: session, hostState: host, connect: {}), to: directory
            .appendingPathComponent("queue-full.png"))
        session.status = .daemonRestarting
        session.applyInputNotice(.queued(totalBytes: 216))
        try capture(TerminalStageView(session: session, hostState: host, connect: {}), to: directory
            .appendingPathComponent("service-restarting.png"))
        session.overlayState.reconnectStartedAt = nil
        session.status = .connected
        session.applyInputNotice(.discarded(bytes: 216))
        try capture(TerminalStageView(session: session, hostState: host, connect: {}), to: directory
            .appendingPathComponent("new-session.png"))
        await model.shutdown()
    }

    @MainActor
    private func capture(_ view: some View, to path: URL, width: CGFloat = 920) throws {
        let content = NSHostingView(rootView: view
            .environment(\.colorScheme, .light)
            .environment(\.dynamicTypeSize, .large)
            .environment(\.locale, Locale(identifier: "en_US")))
        let size = NSSize(width: width, height: 620)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: .aqua)
        window.contentView = content
        defer { window.contentView = nil }
        content.setFrameSize(size)
        content.layoutSubtreeIfNeeded()
        let image = try bitmap(content)
        let raster = try XCTUnwrap(image.representations.first as? NSBitmapImageRep)
        let png = try XCTUnwrap(raster.representation(using: .png, properties: [:]))
        try png.write(to: path, options: .atomic)
    }

    @MainActor
    private func bitmap(_ view: NSView) throws -> NSImage {
        let raster = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: raster)
        let image = NSImage(size: view.bounds.size)
        image.addRepresentation(raster)
        return image
    }
}
