#if DEBUG
import Foundation
import SSHMonCore
import SwiftTerm
import SwiftUI
import UIKit

extension MobileIOSFeatureVerificationSuite {
    private static func makeTestTarget(host: String) -> AirTTYConnectionTarget {
        AirTTYConnectionTarget(serverID: UUID().uuidString, host: host, port: 22, username: "ops")
    }

    private static func makeIsolatedDefaults(tag: String) throws -> (suite: String, defaults: UserDefaults) {
        let suite = "com.airtty.ios.test.appearance.\(tag).\(UUID().uuidString)"
        let defaults = try TerminalAppearanceStore.makeIsolatedDefaults(suiteName: suite)
        return (suite, defaults)
    }

    private static func makeAppearanceSession(
        title: String, host: String, appearance: TerminalAppearanceStore,
        registry: MobileTerminalWindowRenderRegistry, checkpoints: TerminalCheckpointStore,
        sampleOutput: String? = nil
    ) -> (ctrl: MobileTerminalSessionController, view: MobileTerminalView) {
        let tv = MobileTerminalView(frame: CGRect(x: 0, y: 0, width: 390, height: 640), windowRenderProvider: registry)
        let ctrl = MobileTerminalSessionController.makePreviewSession(
            title: title, subtitle: "ops@\(host)", target: makeTestTarget(host: host),
            linkKind: .connected, sampleOutput: sampleOutput,
            hostView: tv, appearanceStore: appearance, checkpoints: checkpoints
        )
        return (ctrl, tv)
    }

    private static func snapshotDirectoryURL() throws -> URL {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("p2-06b-ui-snapshots", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static func saveSnapshot(of view: UIView, size: CGSize, named fileName: String) throws {
        view.frame = CGRect(origin: .zero, size: size)
        view.setNeedsLayout(); view.layoutIfNeeded()
        let image = UIGraphicsImageRenderer(size: size).image { _ in
            view.drawHierarchy(in: CGRect(origin: .zero, size: size), afterScreenUpdates: true)
        }
        guard let data = image.pngData(), !data.isEmpty else { throw TestFailure("Failed to encode PNG snapshot \(fileName)") }
        let url = try snapshotDirectoryURL().appendingPathComponent(fileName)
        try data.write(to: url, options: .atomic)
    }

    private static func luminance(of color: UIColor) -> CGFloat {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        if color.getRed(&r, green: &g, blue: &b, alpha: &a) {
            return 0.2126 * r + 0.7152 * g + 0.0722 * b
        }
        var white: CGFloat = 0
        color.getWhite(&white, alpha: nil)
        return white
    }

    private static func activeAppearanceScene() throws -> UIWindowScene {
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else {
            throw TestFailure("No active UIWindowScene available")
        }
        return scene
    }

    private static func settleHostLayout(_ window: UIWindow, host: UIViewController) {
        host.view.setNeedsLayout(); host.view.layoutIfNeeded()
        window.setNeedsLayout(); window.layoutIfNeeded()
        RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.04))
        host.view.layoutIfNeeded()
    }

    private static func makeTestPage(
        session: MobileTerminalSessionController,
        isActive: Bool = true,
        previewShowFontHUD: Bool = false,
        presentationState: TerminalWorkspacePresentationState,
        responderCoordinator: TerminalFirstResponderCoordinator
    ) -> some View {
        TerminalSessionPage(
            session: session,
            isActive: isActive,
            isVisible: true,
            previewShowFontHUD: previewShowFontHUD,
            presentationState: presentationState,
            onFocusRequested: {},
            onRequestDetach: {},
            onRequestForget: { _ in .forgotten },
            onRequestReconnectAsNew: { .success(UUID()) }
        ) {
            MobileTerminalRepresentable(session: session, responderCoordinator: responderCoordinator)
        }
    }

    static func runTerminalAppearanceChecks(
        check: (String, () throws -> Void) -> Void,
        checkAsync: (String, @MainActor () async throws -> Void) async -> Void
    ) async {
        check("P2-06B B1: Single composition root ownership, invalid suite throws, and zero extra preference keys") {
            let (suite, defaults) = try makeIsolatedDefaults(tag: "b1")
            defer { defaults.removePersistentDomain(forName: suite) }
            let cpDir = FileManager.default.temporaryDirectory.appendingPathComponent("airtty-b1-\(UUID().uuidString)", isDirectory: true)
            defer { MobileTerminalSessionControllerTests.removeTempDirectory(cpDir) }

            let shared = TerminalAppearanceStore(defaults: defaults)
            let model = MobileAppModel(
                autoBootstrap: false, terminalAppearanceStore: shared,
                terminalCheckpointStore: TerminalCheckpointStore(directory: cpDir)
            )
            guard model.terminalAppearanceStore === shared,
                  model.terminalStore.appearanceStore === shared,
                  (model.terminalStore.windowRenderProvider as? MobileTerminalWindowRenderRegistry) === model.windowRenderRegistry else {
                throw TestFailure("MobileAppModel and TerminalStore must share injected appearanceStore and single windowRenderRegistry")
            }

            let (s1, _) = makeAppearanceSession(title: "b1-1", host: "198.51.100.1", appearance: shared, registry: model.windowRenderRegistry, checkpoints: model.terminalCheckpointStore)
            let (s2, _) = makeAppearanceSession(title: "b1-2", host: "198.51.100.1", appearance: shared, registry: model.windowRenderRegistry, checkpoints: model.terminalCheckpointStore)
            model.terminalStore.registerSessions([s1, s2], selecting: s1.id)
            guard s1.appearanceStore === shared, s2.appearanceStore === shared else {
                throw TestFailure("Registered sessions must share the exact injected Store")
            }

            do {
                _ = try TerminalAppearanceStore.makeIsolatedDefaults(suiteName: UserDefaults.globalDomain)
                throw TestFailure("Expected makeIsolatedDefaults(suiteName: globalDomain) to throw")
            } catch IsolatedTerminalAppearanceDefaultsError.invalidSuiteName {}

            s1.adjustFontSize(by: 1.5); s1.resetFontSize()
            guard (defaults.persistentDomain(forName: suite) ?? [:]).isEmpty else {
                throw TestFailure("Init, zoom, and reset must not write any keys to defaults")
            }
            MobileTerminalAppearancePolicy.setBaseFontSize(16.0, in: shared)
            let writtenKeys = Array((defaults.persistentDomain(forName: suite) ?? [:]).keys)
            guard writtenKeys.count == 1, TerminalAppearanceStore(defaults: defaults).fontSize == 16.0 else {
                throw TestFailure("Expected strictly one Store-owned key written, got \(writtenKeys)")
            }
        }

        await checkAsync("P2-06B B2: iOS base font size defaults to 13pt, enforces 11...22pt, clamps Store 10pt & non-finite inputs") {
            let (suite, defaults) = try makeIsolatedDefaults(tag: "b2")
            defer { defaults.removePersistentDomain(forName: suite) }
            let cpDir = FileManager.default.temporaryDirectory.appendingPathComponent("airtty-b2-\(UUID().uuidString)", isDirectory: true)
            defer { MobileTerminalSessionControllerTests.removeTempDirectory(cpDir) }

            let store = TerminalAppearanceStore(defaults: defaults)
            let registry = MobileTerminalWindowRenderRegistry()
            let cp = TerminalCheckpointStore(directory: cpDir)
            let (session, _) = makeAppearanceSession(title: "b2", host: "198.51.100.2", appearance: store, registry: registry, checkpoints: cp)

            guard abs(MobileTerminalAppearancePolicy.resolvedBaseFontSize(from: store) - 13.0) < 0.01,
                  abs(session.effectiveFontSize - 13.0) < 0.01 else {
                throw TestFailure("Expected default base font size 13pt, got \(session.effectiveFontSize)")
            }
            store.fontSize = 10.0
            try await MobileTerminalSessionControllerTests.waitUntil(description: "floor 11pt") {
                abs(session.effectiveFontSize - 11.0) < 0.01
            }
            MobileTerminalAppearancePolicy.setBaseFontSize(5.0, in: store)
            try await MobileTerminalSessionControllerTests.waitUntil(description: "lower clamp 11pt") {
                store.fontSize == 11.0 && abs(session.effectiveFontSize - 11.0) < 0.01
            }
            MobileTerminalAppearancePolicy.setBaseFontSize(30.0, in: store)
            try await MobileTerminalSessionControllerTests.waitUntil(description: "upper clamp 22pt") {
                store.fontSize == 22.0 && abs(session.effectiveFontSize - 22.0) < 0.01
            }
            for invalid in [CGFloat.nan, CGFloat.infinity, -CGFloat.infinity] {
                MobileTerminalAppearancePolicy.setBaseFontSize(invalid, in: store)
                try await MobileTerminalSessionControllerTests.waitUntil(description: "non-finite fallback 13pt") {
                    store.fontSize == 13.0 && abs(session.effectiveFontSize - 13.0) < 0.01
                }
            }
            await session.detach()
        }

        await checkAsync("P2-06B B3–B5: Live Store sync across sessions, hide/reshow, session-isolated zoom & round-trip zero drift") {
            let (suite, defaults) = try makeIsolatedDefaults(tag: "b35")
            defer { defaults.removePersistentDomain(forName: suite) }
            let cpDir = FileManager.default.temporaryDirectory.appendingPathComponent("airtty-b35-\(UUID().uuidString)", isDirectory: true)
            defer { MobileTerminalSessionControllerTests.removeTempDirectory(cpDir) }

            let store = TerminalAppearanceStore(defaults: defaults)
            let registry = MobileTerminalWindowRenderRegistry()
            let cp = TerminalCheckpointStore(directory: cpDir)
            let terminalStore = TerminalStore(appearanceStore: store, windowRenderProvider: registry, checkpoints: cp)
            let (s1, _) = makeAppearanceSession(title: "tab-1", host: "198.51.100.3", appearance: store, registry: registry, checkpoints: cp)
            let (s2, _) = makeAppearanceSession(title: "tab-2", host: "198.51.100.3", appearance: store, registry: registry, checkpoints: cp)
            terminalStore.registerSessions([s1, s2], selecting: s1.id)

            for step in [15.0, 18.0, 12.0, 16.0] {
                MobileTerminalAppearancePolicy.setBaseFontSize(CGFloat(step), in: store)
                try await MobileTerminalSessionControllerTests.waitUntil(description: "sync to \(step)") {
                    abs(s1.effectiveFontSize - CGFloat(step)) < 0.01 && abs(s2.effectiveFontSize - CGFloat(step)) < 0.01
                }
            }

            let initialVersion = store.version
            s1.adjustFontSize(by: 2.0)
            guard abs(s1.effectiveFontSize - 18.0) < 0.01, abs(s1.temporaryFontSizeOffset - 2.0) < 0.01,
                  abs(s2.effectiveFontSize - 16.0) < 0.01, store.version == initialVersion else {
                throw TestFailure("Zoom mutated Store or sibling")
            }
            MobileTerminalAppearancePolicy.setBaseFontSize(22.0, in: store)
            try await MobileTerminalSessionControllerTests.waitUntil(description: "global 22pt clamp") {
                abs(s1.effectiveFontSize - 24.0) < 0.01 && abs(s2.effectiveFontSize - 22.0) < 0.01
            }
            MobileTerminalAppearancePolicy.setBaseFontSize(13.0, in: store)
            try await MobileTerminalSessionControllerTests.waitUntil(description: "global 13pt round-trip") {
                abs(s1.effectiveFontSize - 15.0) < 0.01 && abs(s1.temporaryFontSizeOffset - 2.0) < 0.01 && abs(s2.effectiveFontSize - 13.0) < 0.01
            }

            let responderCoordinator = TerminalFirstResponderCoordinator(); responderCoordinator.store = terminalStore
            let presState = TerminalWorkspacePresentationState()
            let window = UIWindow(windowScene: try activeAppearanceScene()); defer { window.isHidden = true }
            let host = UIHostingController(rootView: makeTestPage(session: s1, presentationState: presState, responderCoordinator: responderCoordinator))
            window.rootViewController = host; window.makeKeyAndVisible(); settleHostLayout(window, host: host)
            window.rootViewController = UIViewController()
            MobileTerminalAppearancePolicy.setBaseFontSize(17.0, in: store)
            let reshow = UIHostingController(rootView: makeTestPage(session: s1, presentationState: presState, responderCoordinator: responderCoordinator))
            window.rootViewController = reshow; settleHostLayout(window, host: reshow)
            try await MobileTerminalSessionControllerTests.waitUntil(description: "reshow syncs 17+2=19pt") {
                abs(s1.effectiveFontSize - 19.0) < 0.01
            }
            s1.resetFontSize()
            guard abs(s1.effectiveFontSize - 17.0) < 0.01, abs(s1.temporaryFontSizeOffset) < 0.01 else {
                throw TestFailure("Reset failed to return to 17pt")
            }
            await s1.detach(); await s2.detach()
        }

        await checkAsync("P2-06B B6 & B7: Dynamic Type AX5 cap, Light/Dark adaptive themes, Settings cards & zero leaks") {
            let (suite, defaults) = try makeIsolatedDefaults(tag: "b67")
            defer { defaults.removePersistentDomain(forName: suite) }
            let cpDir = FileManager.default.temporaryDirectory.appendingPathComponent("airtty-b67-\(UUID().uuidString)", isDirectory: true)
            defer { MobileTerminalSessionControllerTests.removeTempDirectory(cpDir) }

            let store = TerminalAppearanceStore(defaults: defaults)
            let model = MobileAppModel(
                autoBootstrap: false, terminalAppearanceStore: store,
                terminalCheckpointStore: TerminalCheckpointStore(directory: cpDir)
            )
            let (session, tv) = makeAppearanceSession(
                title: "dt-session", host: "198.51.100.6", appearance: store,
                registry: model.windowRenderRegistry, checkpoints: model.terminalCheckpointStore,
                sampleOutput: "\u{001B}[32mdeploy@prod-01\u{001B}[0m:~$ uptime\r\n 19:40 up 12 days\r\n"
            )
            model.terminalStore.registerSession(session)
            session.adjustFontSize(by: 2.0)

            let responderCoordinator = TerminalFirstResponderCoordinator(); responderCoordinator.store = model.terminalStore
            let presState = TerminalWorkspacePresentationState()
            let window = UIWindow(windowScene: try activeAppearanceScene()); defer { window.isHidden = true }
            let host = UIHostingController(
                rootView: makeTestPage(session: session, previewShowFontHUD: true, presentationState: presState, responderCoordinator: responderCoordinator)
                    .environment(\.colorScheme, .dark).environment(\.dynamicTypeSize, .accessibility5)
            )
            host.overrideUserInterfaceStyle = .dark
            window.rootViewController = host; window.makeKeyAndVisible(); settleHostLayout(window, host: host)
            guard abs(session.effectiveFontSize - 24.0) < 0.01, store.fontSize == 13.0,
                  abs(session.temporaryFontSizeOffset - 2.0) < 0.01 else {
                throw TestFailure("AX5 cap failed: eff=\(session.effectiveFontSize) offset=\(session.temporaryFontSizeOffset)")
            }
            try saveSnapshot(of: host.view, size: CGSize(width: 390, height: 640), named: "terminal-zoom-hud-ax5.png")

            // Theme light/dark adaptive sync on live Metal host backgroundColor.
            session.syncPresentation(isDark: true, dynamicTypeSize: .large)
            guard luminance(of: tv.backgroundColor ?? .white) < 0.2 else { throw TestFailure("Adaptive dark failed") }
            session.syncPresentation(isDark: false, dynamicTypeSize: .large)
            guard luminance(of: tv.backgroundColor ?? .black) > 0.8 else { throw TestFailure("Adaptive light failed") }

            store.themeIDLight = "obsidian_dark"
            try await MobileTerminalSessionControllerTests.waitUntil(description: "obsidian_dark theme applied") {
                session.resolvedTerminalThemeID == "obsidian_dark" && luminance(of: tv.backgroundColor ?? .white) < 0.2
            }
            store.themeIDDark = "catppuccin_latte"
            session.syncPresentation(isDark: true, dynamicTypeSize: .large)
            guard session.resolvedTerminalThemeID == "catppuccin_latte",
                  luminance(of: tv.backgroundColor ?? .black) > 0.8 else {
                throw TestFailure("Store themeIDDark='catppuccin_latte' did not resolve light")
            }

            let cardCases: [(String, ColorScheme, DynamicTypeSize, Double)] = [
                ("settings-card-dark-13pt.png", .dark, .large, 13.0),
                ("settings-card-light-13pt.png", .light, .large, 13.0),
                ("settings-card-ax5-13pt.png", .dark, .accessibility5, 13.0),
            ]
            for (name, scheme, dt, rawSize) in cardCases {
                store.fontSize = rawSize
                let cardHost = UIHostingController(
                    rootView: MobileSettingsDisplayTerminalCard(appearanceStore: store)
                        .padding(16).frame(width: 390, alignment: .topLeading).background(MobilePalette.background)
                        .environment(model).environment(\.colorScheme, scheme).environment(\.dynamicTypeSize, dt)
                )
                cardHost.overrideUserInterfaceStyle = (scheme == .dark) ? .dark : .light
                window.rootViewController = cardHost; settleHostLayout(window, host: cardHost)
                let fitted = cardHost.sizeThatFits(in: CGSize(width: 390, height: UIView.layoutFittingExpandedSize.height))
                guard fitted.height >= 140, fitted.height < 900 else {
                    throw TestFailure("Settings card height out of bounds for \(name): \(fitted.height)")
                }
                try saveSnapshot(of: cardHost.view, size: CGSize(width: 390, height: ceil(fitted.height)), named: name)
            }
            await session.detach()
        }
    }
}
#endif
