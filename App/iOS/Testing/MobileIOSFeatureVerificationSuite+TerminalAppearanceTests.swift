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

    private static func snapshotDirectoryURL() throws -> URL {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("p2-06b-ui-snapshots", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static func saveSnapshot(of view: UIView, size: CGSize, named fileName: String) throws {
        view.frame = CGRect(origin: .zero, size: size)
        view.setNeedsLayout()
        view.layoutIfNeeded()
        let renderer = UIGraphicsImageRenderer(size: size)
        let image = renderer.image { _ in
            view.drawHierarchy(in: CGRect(origin: .zero, size: size), afterScreenUpdates: true)
        }
        guard let data = image.pngData(), !data.isEmpty else {
            throw TestFailure("Failed to encode PNG snapshot \(fileName)")
        }
        let url = try snapshotDirectoryURL().appendingPathComponent(fileName)
        try data.write(to: url, options: .atomic)
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        let bytes = (attrs[.size] as? NSNumber)?.intValue ?? 0
        guard bytes > 0 else { throw TestFailure("Snapshot file \(fileName) was written with 0 bytes") }
    }

    private static func luminance(of color: UIColor) -> CGFloat {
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
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()
        window.setNeedsLayout()
        window.layoutIfNeeded()
        RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.04))
        host.view.layoutIfNeeded()
    }

    static func runTerminalAppearanceChecks(
        check: (String, () throws -> Void) -> Void,
        checkAsync: (String, @MainActor () async throws -> Void) async -> Void
    ) async {
        check("P2-06B B1: Single composition root ownership, invalid suite throws, and zero extra preference keys") {
            let (suite, defaults) = try makeIsolatedDefaults(tag: "b1")
            defer { defaults.removePersistentDomain(forName: suite) }

            let shared = TerminalAppearanceStore(defaults: defaults)
            let model = MobileAppModel(autoBootstrap: false, terminalAppearanceStore: shared)
            guard model.terminalAppearanceStore === shared,
                  model.terminalStore.appearanceStore === shared else {
                throw TestFailure("MobileAppModel and TerminalStore must share the injected TerminalAppearanceStore")
            }

            let target = makeTestTarget(host: "198.51.100.1")
            let s1 = MobileTerminalSessionController(title: "b1-1", subtitle: "ops@198.51.100.1", target: target, appearanceStore: shared)
            let s2 = MobileTerminalSessionController(title: "b1-2", subtitle: "ops@198.51.100.1", target: target, appearanceStore: shared)
            model.terminalStore.registerSessions([s1, s2], selecting: s1.id)
            guard s1.appearanceStore === shared, s2.appearanceStore === shared else {
                throw TestFailure("Registered sessions must share the exact injected Store")
            }

            // Invalid suite names must throw instead of silently falling back to UserDefaults().
            do {
                _ = try TerminalAppearanceStore.makeIsolatedDefaults(suiteName: UserDefaults.globalDomain)
                throw TestFailure("Expected makeIsolatedDefaults(suiteName: globalDomain) to throw")
            } catch IsolatedTerminalAppearanceDefaultsError.invalidSuiteName {}

            s1.adjustTerminalFontSize(by: 1.5)
            s1.resetTerminalFontSize()
            guard (defaults.persistentDomain(forName: suite) ?? [:]).isEmpty else {
                throw TestFailure("Init, zoom, and reset must not write any keys to defaults")
            }
            MobileTerminalAppearancePolicy.setBaseFontSize(16.0, in: shared)
            let writtenKeys = Array((defaults.persistentDomain(forName: suite) ?? [:]).keys)
            guard writtenKeys.count == 1, TerminalAppearanceStore(defaults: defaults).fontSize == 16.0 else {
                throw TestFailure("Expected strictly one Store-owned key written, got \(writtenKeys)")
            }
        }

        check("P2-06B B2: iOS base font size defaults to 13pt, enforces 11...22pt, clamps Store 10pt & non-finite inputs") {
            let (suite, defaults) = try makeIsolatedDefaults(tag: "b2")
            defer { defaults.removePersistentDomain(forName: suite) }

            let store = TerminalAppearanceStore(defaults: defaults)
            let terminalStore = TerminalStore(appearanceStore: store)
            let session = MobileTerminalSessionController(
                title: "b2", subtitle: "ops@198.51.100.2", target: makeTestTarget(host: "198.51.100.2"), appearanceStore: store
            )
            terminalStore.registerSession(session)

            guard abs(MobileTerminalAppearancePolicy.resolvedBaseFontSize(from: store) - 13.0) < 0.01,
                  abs(session.fontSize - 13.0) < 0.01, abs(session.terminalView.fontSize - 13.0) < 0.01 else {
                throw TestFailure("Expected default base font size 13pt, got \(session.fontSize)")
            }

            store.fontSize = 10.0
            guard store.fontSize == 10.0,
                  abs(MobileTerminalAppearancePolicy.resolvedBaseFontSize(from: store) - 11.0) < 0.01,
                  abs(session.fontSize - 11.0) < 0.01, abs(session.terminalView.fontSize - 11.0) < 0.01 else {
                throw TestFailure("Store 10pt must resolve to iOS floor 11pt, got session=\(session.fontSize)")
            }

            MobileTerminalAppearancePolicy.setBaseFontSize(5.0, in: store)
            guard store.fontSize == 11.0, abs(session.fontSize - 11.0) < 0.01 else {
                throw TestFailure("Lower clamp failed: \(store.fontSize)")
            }
            MobileTerminalAppearancePolicy.setBaseFontSize(30.0, in: store)
            guard store.fontSize == 22.0, abs(session.fontSize - 22.0) < 0.01 else {
                throw TestFailure("Upper clamp failed: \(store.fontSize)")
            }
            for invalid in [CGFloat.nan, CGFloat.infinity, -CGFloat.infinity] {
                MobileTerminalAppearancePolicy.setBaseFontSize(invalid, in: store)
                guard store.fontSize == 13.0, abs(session.fontSize - 13.0) < 0.01 else {
                    throw TestFailure("Non-finite input \(invalid) did not fall back to 13pt")
                }
            }
        }

        await checkAsync("P2-06B B3: Two sessions, split duplicate, new session, and hide/reshow sync live with Store") {
            let (suite, defaults) = try makeIsolatedDefaults(tag: "b3")
            defer { defaults.removePersistentDomain(forName: suite) }

            let store = TerminalAppearanceStore(defaults: defaults)
            let terminalStore = TerminalStore(appearanceStore: store)
            let target = makeTestTarget(host: "198.51.100.3")
            let s1 = MobileTerminalSessionController(title: "tab-1", subtitle: "ops@198.51.100.3", target: target, appearanceStore: store)
            let s2 = MobileTerminalSessionController(title: "tab-2", subtitle: "ops@198.51.100.3", target: target, appearanceStore: store)
            let splitDup = MobileTerminalSessionController(title: "tab-1 #2", subtitle: "ops@198.51.100.3", target: target, appearanceStore: store)
            terminalStore.registerSessions([s1, s2, splitDup], selecting: s1.id)

            for step in [15.0, 18.0, 12.0, 16.0] {
                MobileTerminalAppearancePolicy.setBaseFontSize(CGFloat(step), in: store)
                for item in [s1, s2, splitDup] {
                    guard abs(item.fontSize - CGFloat(step)) < 0.01,
                          abs(item.terminalView.fontSize - CGFloat(step)) < 0.01 else {
                        throw TestFailure("Session \(item.title) failed live sync to \(step)pt")
                    }
                }
            }

            let newlyOpened = MobileTerminalSessionController(title: "tab-new", subtitle: "ops@198.51.100.3", target: target, appearanceStore: store)
            terminalStore.registerSession(newlyOpened, select: false)
            guard abs(newlyOpened.fontSize - 16.0) < 0.01, abs(newlyOpened.terminalView.fontSize - 16.0) < 0.01 else {
                throw TestFailure("Newly created session expected 16pt, got \(newlyOpened.fontSize)")
            }

            let responderCoordinator = TerminalFirstResponderCoordinator(); responderCoordinator.store = terminalStore
            let window = UIWindow(windowScene: try activeAppearanceScene())
            defer { window.isHidden = true }
            let host = UIHostingController(rootView: TerminalSessionPage(session: s1, isActive: true, responderCoordinator: responderCoordinator))
            window.rootViewController = host; window.makeKeyAndVisible()
            settleHostLayout(window, host: host)

            window.rootViewController = UIViewController()
            MobileTerminalAppearancePolicy.setBaseFontSize(19.0, in: store)

            let reshow = UIHostingController(rootView: TerminalSessionPage(session: s1, isActive: true, responderCoordinator: responderCoordinator))
            window.rootViewController = reshow
            settleHostLayout(window, host: reshow)

            guard abs(s1.fontSize - 19.0) < 0.01, abs(s1.terminalView.fontSize - 19.0) < 0.01 else {
                throw TestFailure("Hidden then reshown session expected 19pt, got \(s1.fontSize)")
            }
        }

        check("P2-06B B4: Pinch & menu zoom affect active session only; reset returns to current shared base") {
            let (suite, defaults) = try makeIsolatedDefaults(tag: "b4")
            defer { defaults.removePersistentDomain(forName: suite) }

            let store = TerminalAppearanceStore(defaults: defaults)
            MobileTerminalAppearancePolicy.setBaseFontSize(15.0, in: store)
            let initialVersion = store.version

            let terminalStore = TerminalStore(appearanceStore: store)
            let target = makeTestTarget(host: "198.51.100.4")
            let s1 = MobileTerminalSessionController(title: "zoom-1", subtitle: "ops@198.51.100.4", target: target, appearanceStore: store)
            let s2 = MobileTerminalSessionController(title: "zoom-2", subtitle: "ops@198.51.100.4", target: target, appearanceStore: store)
            terminalStore.registerSessions([s1, s2], selecting: s1.id)

            s1.adjustTerminalFontSize(by: 1.5)
            guard abs(s1.fontSize - 16.5) < 0.01, abs(s1.temporaryFontSizeOffset - 1.5) < 0.01,
                  abs(s2.fontSize - 15.0) < 0.01, store.fontSize == 15.0, store.version == initialVersion else {
                throw TestFailure("Menu zoom mutated Store or sibling session")
            }
            s1.terminalView.stepFontSize(delta: 2.0)
            guard abs(s1.fontSize - 18.5) < 0.01, abs(s1.temporaryFontSizeOffset - 3.5) < 0.01,
                  abs(s2.fontSize - 15.0) < 0.01, store.fontSize == 15.0, store.version == initialVersion else {
                throw TestFailure("Pinch zoom mutated Store or sibling session")
            }
            let boundaryBefore = s1.fontBoundaryHitCount
            for _ in 0..<6 { s1.adjustTerminalFontSize(by: 1.5) }
            guard abs(s1.fontSize - 24.0) < 0.01, s1.fontBoundaryHitCount > boundaryBefore else {
                throw TestFailure("Expected upper boundary 24pt and boundary haptic hit")
            }
            s1.adjustTerminalFontSize(by: -1.5)
            guard abs(s1.fontSize - 22.5) < 0.01 else {
                throw TestFailure("Expected immediate shrink from 24pt to 22.5pt, got \(s1.fontSize)")
            }
            s1.resetTerminalFontSize()
            guard abs(s1.fontSize - 15.0) < 0.01, abs(s1.terminalView.fontSize - 15.0) < 0.01,
                  abs(s1.temporaryFontSizeOffset) < 0.01, abs(s2.fontSize - 15.0) < 0.01,
                  store.version == initialVersion else {
                throw TestFailure("Reset failed to return to current base 15pt: \(s1.fontSize)")
            }
        }

        check("P2-06B B5: Global 13->15->22->13 preserves +2 offset with zero round-trip drift") {
            let (suite, defaults) = try makeIsolatedDefaults(tag: "b5")
            defer { defaults.removePersistentDomain(forName: suite) }

            let store = TerminalAppearanceStore(defaults: defaults)
            let terminalStore = TerminalStore(appearanceStore: store)
            let target = makeTestTarget(host: "198.51.100.5")
            let zoomed = MobileTerminalSessionController(title: "zoomed", subtitle: "ops@198.51.100.5", target: target, appearanceStore: store)
            let follower = MobileTerminalSessionController(title: "follower", subtitle: "ops@198.51.100.5", target: target, appearanceStore: store)
            terminalStore.registerSessions([zoomed, follower], selecting: zoomed.id)

            zoomed.adjustTerminalFontSize(by: 2.0)
            MobileTerminalAppearancePolicy.setBaseFontSize(15.0, in: store)
            guard abs(zoomed.fontSize - 17.0) < 0.01, abs(zoomed.temporaryFontSizeOffset - 2.0) < 0.01,
                  abs(follower.fontSize - 15.0) < 0.01 else {
                throw TestFailure("Global 13->15 failed relative offset check")
            }
            MobileTerminalAppearancePolicy.setBaseFontSize(22.0, in: store)
            guard abs(zoomed.fontSize - 24.0) < 0.01, abs(zoomed.temporaryFontSizeOffset - 2.0) < 0.01,
                  abs(follower.fontSize - 22.0) < 0.01 else {
                throw TestFailure("Global 15->22 clamp failed")
            }
            MobileTerminalAppearancePolicy.setBaseFontSize(13.0, in: store)
            guard abs(zoomed.fontSize - 15.0) < 0.01, abs(zoomed.temporaryFontSizeOffset - 2.0) < 0.01,
                  abs(follower.fontSize - 13.0) < 0.01 else {
                throw TestFailure("Global 22->13 round-trip drifted")
            }

            let hudBefore = follower.fontHUDRevision
            for _ in 0..<6 { follower.terminalView.stepFontSize(delta: 0.5) }
            for _ in 0..<6 { follower.terminalView.stepFontSize(delta: -0.5) }
            guard abs(follower.fontSize - 13.0) < 0.01, abs(follower.temporaryFontSizeOffset) < 0.01,
                  follower.fontHUDRevision == hudBefore + 12 else {
                throw TestFailure("Half-point pinch round-trip drifted")
            }
        }

        await checkAsync("P2-06B B6: Dynamic Type cap preserves temporary offset across zoom attempts & verifies Settings/HUD snapshots") {
            let (suite, defaults) = try makeIsolatedDefaults(tag: "b6")
            defer { defaults.removePersistentDomain(forName: suite) }

            let store = TerminalAppearanceStore(defaults: defaults)
            let model = MobileAppModel(autoBootstrap: false, terminalAppearanceStore: store)
            let versionBefore = store.version

            let session = MobileTerminalSessionController(
                title: "dt-session", subtitle: "ops@198.51.100.6", target: makeTestTarget(host: "198.51.100.6"), appearanceStore: store
            )
            session.terminalView.feedText("\u{001B}[32mdeploy@prod-01\u{001B}[0m:~$ uptime\r\n 19:40 up 12 days, load: 0.42\r\n")
            model.terminalStore.registerSession(session)
            session.adjustTerminalFontSize(by: 2.0)
            let hudAfterZoom = session.fontHUDRevision

            let responderCoordinator = TerminalFirstResponderCoordinator(); responderCoordinator.store = model.terminalStore
            let window = UIWindow(windowScene: try activeAppearanceScene())
            defer { window.isHidden = true }
            let host = UIHostingController(
                rootView: TerminalSessionPage(session: session, isActive: true, previewShowFontHUD: true, responderCoordinator: responderCoordinator)
                    .environment(\.colorScheme, .dark).environment(\.dynamicTypeSize, .large)
            )
            host.overrideUserInterfaceStyle = .dark
            window.rootViewController = host; window.makeKeyAndVisible()
            settleHostLayout(window, host: host)
            try saveSnapshot(of: host.view, size: CGSize(width: 390, height: 640), named: "terminal-zoom-hud-dark.png")

            host.rootView = TerminalSessionPage(session: session, isActive: true, previewShowFontHUD: true, responderCoordinator: responderCoordinator)
                .environment(\.colorScheme, .dark).environment(\.dynamicTypeSize, .accessibility5)
            settleHostLayout(window, host: host)
            guard abs(session.terminalView.fontSize - 24.0) < 0.01, abs(session.fontSize - 24.0) < 0.01,
                  store.fontSize == 13.0, store.version == versionBefore,
                  abs(session.temporaryFontSizeOffset - 2.0) < 0.01, session.fontHUDRevision == hudAfterZoom else {
                throw TestFailure("AX5 scaling polluted Store/offset or missed 24pt cap")
            }

            // B4-B6 cross: zooming larger while AX5-capped at 24pt preserves +2.0 offset & fires boundary haptic.
            let boundaryBeforeCap = session.fontBoundaryHitCount
            session.adjustTerminalFontSize(by: 1.5)
            guard abs(session.fontSize - 24.0) < 0.01,
                  session.fontBoundaryHitCount == boundaryBeforeCap + 1,
                  abs(session.temporaryFontSizeOffset - 2.0) < 0.01 else {
                throw TestFailure("Zooming at AX5 cap lost offset (\(session.temporaryFontSizeOffset)) or missed boundary feedback")
            }
            try saveSnapshot(of: host.view, size: CGSize(width: 390, height: 640), named: "terminal-zoom-hud-ax5.png")

            host.rootView = TerminalSessionPage(session: session, isActive: true, previewShowFontHUD: false, responderCoordinator: responderCoordinator)
                .environment(\.colorScheme, .dark).environment(\.dynamicTypeSize, .large)
            settleHostLayout(window, host: host)
            guard abs(session.terminalView.fontSize - 15.0) < 0.01, abs(session.fontSize - 15.0) < 0.01,
                  store.fontSize == 13.0, store.version == versionBefore,
                  abs(session.temporaryFontSizeOffset - 2.0) < 0.01 else {
                throw TestFailure("Dynamic Type restore failed after capped zoom: font=\(session.fontSize) offset=\(session.temporaryFontSizeOffset)")
            }

            // Lower-cap cross: negative offset preserved when zooming smaller at 9pt floor.
            session.resetTerminalFontSize()
            MobileTerminalAppearancePolicy.setBaseFontSize(11.0, in: store)
            session.adjustTerminalFontSize(by: -2.0) // 9pt floor, offset -2
            let lowerBoundaryBefore = session.fontBoundaryHitCount
            session.adjustTerminalFontSize(by: -1.5)
            guard abs(session.fontSize - 9.0) < 0.01,
                  session.fontBoundaryHitCount == lowerBoundaryBefore + 1,
                  abs(session.temporaryFontSizeOffset + 2.0) < 0.01 else {
                throw TestFailure("Lower-cap zoom lost negative offset or boundary feedback")
            }
            MobileTerminalAppearancePolicy.setBaseFontSize(13.0, in: store)
            guard abs(session.fontSize - 11.0) < 0.01 else {
                throw TestFailure("Expected 13pt - 2pt = 11pt after raising base from lower cap")
            }

            session.resetTerminalFontSize()
            host.rootView = TerminalSessionPage(session: session, isActive: true, previewShowFontHUD: true, responderCoordinator: responderCoordinator)
                .environment(\.colorScheme, .dark).environment(\.dynamicTypeSize, .large)
            settleHostLayout(window, host: host)
            try saveSnapshot(of: host.view, size: CGSize(width: 390, height: 640), named: "terminal-reset-hud-dark.png")

            let cardCases: [(String, ColorScheme, DynamicTypeSize, Double)] = [
                ("settings-card-dark-13pt.png", .dark, .large, 13.0),
                ("settings-card-light-13pt.png", .light, .large, 13.0),
                ("settings-card-ax5-13pt.png", .dark, .accessibility5, 13.0),
                ("settings-card-min-10to11pt.png", .dark, .large, 10.0),
                ("settings-card-max-22pt.png", .dark, .large, 22.0),
            ]
            for (name, scheme, dt, rawSize) in cardCases {
                store.fontSize = rawSize
                let cardHost = UIHostingController(
                    rootView: MobileSettingsDisplayTerminalCard(appearanceStore: store)
                        .padding(16).frame(width: 390, alignment: .topLeading).background(MobilePalette.background)
                        .environment(model).environment(\.colorScheme, scheme).environment(\.dynamicTypeSize, dt)
                )
                cardHost.overrideUserInterfaceStyle = (scheme == .dark) ? .dark : .light
                window.rootViewController = cardHost
                settleHostLayout(window, host: cardHost)
                let fitted = cardHost.sizeThatFits(in: CGSize(width: 390, height: UIView.layoutFittingExpandedSize.height))
                guard fitted.height >= 140, fitted.height < 900 else {
                    throw TestFailure("Settings card height out of bounds for \(name): \(fitted.height)")
                }
                try saveSnapshot(of: cardHost.view, size: CGSize(width: 390, height: ceil(fitted.height)), named: name)
            }
        }

        await checkAsync("P2-06B B7: Single environment sync owner handles Light/Dark, AX5, themeID & rapid flip without stale overwrites") {
            let (suite, defaults) = try makeIsolatedDefaults(tag: "b7")
            defer { defaults.removePersistentDomain(forName: suite) }

            let store = TerminalAppearanceStore(defaults: defaults)
            let terminalStore = TerminalStore(appearanceStore: store)
            let session = MobileTerminalSessionController(
                title: "theme", subtitle: "ops@198.51.100.7", target: makeTestTarget(host: "198.51.100.7"), appearanceStore: store
            )
            terminalStore.registerSession(session)
            session.adjustTerminalFontSize(by: 1.5)

            let fontBefore = session.fontSize, offsetBefore = session.temporaryFontSizeOffset, hudBefore = session.fontHUDRevision
            session.syncPresentation(isDark: true, dynamicTypeSize: .large)
            guard luminance(of: session.terminalView.defaultBackgroundColor) < 0.2 else { throw TestFailure("Adaptive dark failed") }
            session.syncPresentation(isDark: false, dynamicTypeSize: .large)
            guard luminance(of: session.terminalView.defaultBackgroundColor) > 0.8 else { throw TestFailure("Adaptive light failed") }

            store.themeIDLight = "obsidian_dark"
            guard session.resolvedTerminalThemeID == "obsidian_dark",
                  luminance(of: session.terminalView.defaultBackgroundColor) < 0.2 else {
                throw TestFailure("Store themeIDLight='obsidian_dark' did not resolve dark")
            }
            store.themeIDDark = "catppuccin_latte"
            session.syncPresentation(isDark: true, dynamicTypeSize: .large)
            guard session.resolvedTerminalThemeID == "catppuccin_latte",
                  luminance(of: session.terminalView.defaultBackgroundColor) > 0.8 else {
                throw TestFailure("Store themeIDDark='catppuccin_latte' did not resolve light")
            }
            store.cursorStyle = .steadyUnderline
            guard session.terminalView.terminal.options.cursorStyle == .steadyUnderline,
                  abs(session.fontSize - fontBefore) < 0.01,
                  abs(session.temporaryFontSizeOffset - offsetBefore) < 0.01,
                  session.fontHUDRevision == hudBefore else {
                throw TestFailure("Pure theme/cursor updates must not mutate font state")
            }

            // Rapid light->dark flip + single owner syncing both theme and AX5 together without split deferred task.
            store.themeIDLight = "adaptive"; store.themeIDDark = "adaptive"
            let responderCoordinator = TerminalFirstResponderCoordinator(); responderCoordinator.store = terminalStore
            let flipWindow = UIWindow(windowScene: try activeAppearanceScene())
            defer { flipWindow.isHidden = true }
            let flipHost = UIHostingController(
                rootView: MobileTerminalRepresentable(session: session, responderCoordinator: responderCoordinator)
                    .environment(\.colorScheme, .light).environment(\.dynamicTypeSize, .accessibility5)
            )
            flipWindow.rootViewController = flipHost; flipWindow.makeKeyAndVisible()
            settleHostLayout(flipWindow, host: flipHost)
            guard luminance(of: session.terminalView.defaultBackgroundColor) > 0.8,
                  session.dynamicTypeSize == .accessibility5, abs(session.fontSize - 24.0) < 0.01 else {
                throw TestFailure("Single owner did not sync theme + AX5 together: dt=\(session.dynamicTypeSize) font=\(session.fontSize)")
            }
            flipHost.rootView = MobileTerminalRepresentable(session: session, responderCoordinator: responderCoordinator)
                .environment(\.colorScheme, .dark).environment(\.dynamicTypeSize, .large)
            settleHostLayout(flipWindow, host: flipHost)
            guard luminance(of: session.terminalView.defaultBackgroundColor) < 0.2,
                  session.dynamicTypeSize == .large, abs(session.fontSize - fontBefore) < 0.01 else {
                throw TestFailure("Rapid light/AX5 -> dark/.large flip left stale state: dt=\(session.dynamicTypeSize) font=\(session.fontSize)")
            }
        }

        check("P2-06B B8: Demo workspace shares one isolated Store, never writes UserDefaults.standard, zero observation leaks") {
            let standard = UserDefaults.standard
            let beforeStandard = NSDictionary(dictionary: standard.dictionaryRepresentation())

            let demoSuite = "com.airtty.ios.test.demoIsolation.\(UUID().uuidString)"
            let demoDefaults = try TerminalAppearanceStore.makeIsolatedDefaults(suiteName: demoSuite)
            defer { demoDefaults.removePersistentDomain(forName: demoSuite) }
            let demoStore = TerminalAppearanceStore(defaults: demoDefaults)
            let demoModel = MobileAppModel(autoBootstrap: false, terminalAppearanceStore: demoStore)
            let p1 = MobileTerminalSessionController.makePreviewSession(title: "demo-1", appearanceStore: demoStore)
            let p2 = MobileTerminalSessionController.makePreviewSession(title: "demo-2", appearanceStore: demoStore)
            demoModel.terminalStore.registerSessions([p1, p2], selecting: p1.id)
            MobileTerminalAppearancePolicy.setBaseFontSize(20.0, in: demoModel.terminalAppearanceStore)
            demoModel.terminalAppearanceStore.themeIDDark = "dracula"
            guard p1.appearanceStore === demoStore, p2.appearanceStore === demoStore,
                  abs(p1.fontSize - 20.0) < 0.01, abs(p2.fontSize - 20.0) < 0.01,
                  beforeStandard.isEqual(to: standard.dictionaryRepresentation()) else {
                throw TestFailure("Demo workspace failed shared isolated Store or touched UserDefaults.standard")
            }

            let (suite, defaults) = try makeIsolatedDefaults(tag: "b8-lifecycle")
            defer { defaults.removePersistentDomain(forName: suite) }
            let store = TerminalAppearanceStore(defaults: defaults)
            let survivor = MobileTerminalSessionController(
                title: "survivor", subtitle: "ops@198.51.100.8", target: makeTestTarget(host: "198.51.100.8"), appearanceStore: store
            )
            weak var weakReleased: MobileTerminalSessionController?
            do {
                let transient = MobileTerminalSessionController(
                    title: "transient", subtitle: "ops@198.51.100.8", target: makeTestTarget(host: "198.51.100.8"), appearanceStore: store
                )
                weakReleased = transient
                MobileTerminalAppearancePolicy.setBaseFontSize(16.0, in: store)
                guard abs(transient.fontSize - 16.0) < 0.01 else {
                    throw TestFailure("Transient session missed Store update before release")
                }
            }
            guard weakReleased == nil else {
                throw TestFailure("Released session retained by appearance observation")
            }

            let hudBefore = survivor.fontHUDRevision
            MobileTerminalAppearancePolicy.setBaseFontSize(17.0, in: store)
            MobileTerminalAppearancePolicy.setBaseFontSize(18.0, in: store)
            guard abs(survivor.fontSize - 18.0) < 0.01, survivor.fontHUDRevision == hudBefore + 2 else {
                throw TestFailure("Expected strictly 2 HUD revisions for 2 global updates")
            }
        }
    }
}
#endif
