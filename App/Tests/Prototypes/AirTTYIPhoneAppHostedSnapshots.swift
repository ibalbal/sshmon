import Observation
import SwiftUI
import UIKit
import XCTest
@testable import SSHMonCore
import SSHMonShared
@testable import SSHMonIOS

// Linked only into the standalone iPhone evidence XCTest bundle.
final class AirTTYIPhoneAppHostedSnapshots: XCTestCase {
    private struct DisconnectedTransport: ConnectionTransport {
        func connect() async throws -> FileDescriptorStream { throw AirTTYSocketError.unavailable }
    }

    @MainActor
    func testStructuredDenialScreens() async throws {
        let (window, oldWindow) = try makeWindow()
        defer { restore(window, oldWindow: oldWindow) }
        let detail = AirTTYConnectionPromptFixture.denialDetail
        let presenter = AirTTYConnectionPresentation.shared
        let activeSurface = UUID()
        presenter.activateSurface(activeSurface, owner: nil)
        defer { presenter.deactivateSurface(activeSurface) }

        for reason in AirTTYDenyReason.allCases {
            let error = AirTTYConnError(code: .policyDenied, message: "", reason: reason, detail: detail)
            presenter.reportOpenFailure(error, host: "prod-1", username: "deploy", owner: nil)
            let sheet = try XCTUnwrap(presenter.sheet(on: activeSurface))
            await captureSheet("open-\(reason.rawValue)", window: window, short: true) {
                AirTTYConnectionPromptSheet(sheet: sheet)
            }
            presenter.dismiss(sheet)

            for surface in AirTTYConnectionSurface.allCases {
                capture("\(surface.rawValue)-\(reason.rawValue)", window: window) {
                    AirTTYConnectionStatusView(
                        state: .streamDenied(reason, surface),
                        host: "prod-1", denialDetail: detail
                    )
                    .padding(16)
                }
            }
        }
    }

    @MainActor
    func testRemainingCredentialForms() async throws {
        let (window, oldWindow) = try makeWindow()
        defer { restore(window, oldWindow: oldWindow) }
        for kind in [AirTTYPromptKind.password, .passphrase, .externalSign] {
            let fixture = AirTTYConnectionPromptFixture(scene: .authentication(kind), language: .english)
            let prompt = try XCTUnwrap(fixture.presenter.presentation.current?.prompt)
            await captureSheet(kind.rawValue, window: window) {
                AirTTYAuthenticationPromptView(
                    content: .prompt(prompt),
                    rememberPasswordSupported: kind == .password,
                    destination: nil, onAnswer: { _ in }
                )
            }
        }
    }

    @MainActor
    func testRemainingQueueAndLoadingScreens() async throws {
        let (window, oldWindow) = try makeWindow()
        defer { restore(window, oldWindow: oldWindow) }
        let presenter = AirTTYConnectionPresentation.shared
        let client = ConnectionClient(transport: DisconnectedTransport())
        let pageOwner = UUID()
        let surface = UUID()
        presenter.activateSurface(surface, owner: pageOwner)
        defer { presenter.deactivateSurface(surface) }
        presenter.observe(client)
        await captureSheet("loading", window: window) {
            VStack(alignment: .leading) {
                Text(AirTTYConnectionText.string("attention.requests"))
                    .font(.title2.bold())
                AirTTYConnectionStatusView(state: .loading, host: "")
            }
            .padding(24)
        }

        let store = client.events
        let prod = AirTTYPrompt(promptID: "one", sessionID: "prod", kind: .password, host: "prod-1",
                                port: 22, username: "deploy", title: "")
        let builder = AirTTYPrompt(promptID: "two", sessionID: "builder", kind: .hostKeyUnknown, host: "build-4",
                                   port: 22, username: "ci", title: "")
        let edge = AirTTYPrompt(promptID: "three", sessionID: "edge", kind: .oneTimeCode, host: "edge-3",
                                port: 22, username: "ops", title: "")
        let epoch = AirTTYDaemonLink.up(epoch: "ios-screens")
        let prompts = [prod.id: prod, builder.id: builder, edge.id: edge]
        await store.replace(with: .init(prompts: prompts, link: epoch))
        await waitForDisplay {
            presenter.presentation.waiting.count == 3 && presenter.presentation.current == nil
        }
        capture("background", window: window) { terminalWorkspace() }

        let target = AirTTYConnectionTarget(serverID: UUID().uuidString, host: "prod-1", username: "deploy")
        await store.registerPromptRequest("prod", target: target, context: .init(source: .foreground, owner: pageOwner))
        await store.replace(with: .init(prompts: prompts, link: epoch))
        await waitForDisplay { presenter.presentation.current?.prompt.id == prod.id }
        let sheet = try XCTUnwrap(presenter.sheet(on: surface))
        await captureSheet("foreground", window: window) {
            AirTTYConnectionPromptSheet(sheet: sheet)
        }
        await store.replace(with: .init(prompts: [builder.id: builder, edge.id: edge], link: epoch))
        await waitForDisplay {
            presenter.presentation.current == nil && presenter.presentation.waiting.count == 2
        }
        capture("snapshot-dismissed", window: window) { terminalWorkspace() }
        await store.replace(with: .init(link: epoch))
        await waitForDisplay { presenter.presentation.needsAttentionCount == 0 }
    }

    @MainActor
    func testRemainingRecoveryScreens() async throws {
        let (window, oldWindow) = try makeWindow()
        defer { restore(window, oldWindow: oldWindow) }
        let states: [(String, AirTTYConnectionStatus)] = [
            ("queue-full", .reconnecting(queuedBytes: 65_536, queueFull: true, elapsedSeconds: 22)),
            ("service-restarting", .serviceRestarting(queuedBytes: 216)),
            ("new-session", .sessionReplaced)
        ]
        for (name, state) in states {
            capture(name, window: window) {
                AirTTYConnectionStatusView(state: state, host: "prod-1")
                    .padding(.horizontal, 16)
            }
        }
        let presenter = AirTTYConnectionPresentation.shared
        let surface = UUID()
        presenter.activateSurface(surface, owner: nil)
        defer { presenter.deactivateSurface(surface) }
        presenter.reportOpenFailure(AirTTYConnError(code: .authRequired, message: ""), host: "prod-1", username: "deploy", owner: nil)
        let auth = try XCTUnwrap(presenter.sheet(on: surface))
        await captureSheet("auth-required", window: window, short: true) {
            AirTTYConnectionPromptSheet(sheet: auth)
        }
        presenter.dismiss(auth)
    }

    @MainActor
    private func waitForDisplay(_ condition: @escaping @MainActor () -> Bool) async {
        let (events, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        defer { continuation.finish() }
        func observe() -> Bool {
            withObservationTracking(condition, onChange: { continuation.yield(()) })
        }
        if observe() { return }
        for await _ in events where observe() { return }
    }

    @MainActor
    private func makeWindow() throws -> (UIWindow, UIWindow?) {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let oldWindow = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.overrideUserInterfaceStyle = .light
        L10n.currentLanguage = .en
        return (window, oldWindow)
    }

    @MainActor
    private func restore(_ window: UIWindow, oldWindow: UIWindow?) {
        window.isHidden = true
        oldWindow?.makeKeyAndVisible()
    }

    @MainActor
    private func terminalWorkspace() -> some View {
        VStack(alignment: .leading, spacing: 4) {
            AirTTYConnectionAttention()
            Text("Terminal")
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
        }
        .padding(16)
    }

    @MainActor
    private func shell<Content: View>(_ content: Content) -> some View {
        let terminal = MobileTerminalSessionController.makePreviewSession(
            title: "prod-1", phase: .connected, cols: 80, rows: 24,
            sampleOutput: "deploy@prod-1:~$ uptime\r\n 12:20 up 1 day\r\ndeploy@prod-1:~$ "
        )
        return VStack(alignment: .leading, spacing: 0) {
            content
            MobileTerminalRepresentable(session: terminal, isFocusedSession: false)
        }
        .environment(\.colorScheme, .light)
        .environment(\.dynamicTypeSize, .large)
        .environment(\.locale, Locale(identifier: "en_US"))
        .background(Color(uiColor: .systemBackground))
    }

    @MainActor
    private func captureSheet(
        _ name: String, window: UIWindow, short: Bool = false, @ViewBuilder content: () -> some View
    ) async {
        let base = UIHostingController(rootView: shell(terminalWorkspace()))
        window.rootViewController = base
        window.makeKeyAndVisible()
        base.view.layoutIfNeeded()
        let form = UIHostingController(rootView: content()
            .environment(\.colorScheme, .light)
            .environment(\.dynamicTypeSize, .large)
            .environment(\.locale, Locale(identifier: "en_US")))
        form.modalPresentationStyle = .pageSheet
        form.sheetPresentationController?.prefersGrabberVisible = true
        form.sheetPresentationController?.detents = short ? [.medium(), .large()] : [.large()]
        await withCheckedContinuation { continuation in
            base.present(form, animated: false) { continuation.resume() }
        }
        snapshot(name, window: window)
        await withCheckedContinuation { continuation in
            base.dismiss(animated: false) { continuation.resume() }
        }
    }

    @MainActor
    private func capture(_ name: String, window: UIWindow, @ViewBuilder content: () -> some View) {
        let controller = UIHostingController(rootView: shell(content()))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        controller.view.layoutIfNeeded()
        snapshot(name, window: window)
    }

    @MainActor
    private func snapshot(_ name: String, window: UIWindow) {
        let screen = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
            XCTAssertTrue(window.drawHierarchy(in: window.bounds, afterScreenUpdates: true), name)
        }
        let attachment = XCTAttachment(image: screen)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
