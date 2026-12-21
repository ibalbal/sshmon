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
        guard let defaults = UserDefaults(suiteName: suite) else {
            throw TestFailure("Unable to create isolated UserDefaults suite \(suite)")
        }
        defaults.removePersistentDomain(forName: suite)
        return (suite, defaults)
    }

    private static func snapshotDirectoryURL() -> URL {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("p2-06b-ui-snapshots", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static func saveSnapshot(of view: UIView, size: CGSize, named fileName: String) {
        view.frame = CGRect(origin: .zero, size: size)
        view.setNeedsLayout()
        view.layoutIfNeeded()
        let renderer = UIGraphicsImageRenderer(size: size)
        let image = renderer.image { _ in
            view.drawHierarchy(in: CGRect(origin: .zero, size: size), afterScreenUpdates: true)
        }
        if let data = image.pngData() {
            try? data.write(to: snapshotDirectoryURL().appendingPathComponent(fileName), options: .atomic)
        }
    }

    private static func luminance(of color: UIColor) -> CGFloat {
        var white: CGFloat = 0
        color.getWhite(&white, alpha: nil)
        return white
    }

    static func runTerminalAppearanceChecks(
        check: (String, () throws -> Void) -> Void,
        checkAsync: (String, @MainActor () async throws -> Void) async -> Void
    ) async {
        check("P2-06B B1: Single shared Store assembly & zero extra preference keys") {
            let (suite, defaults) = try makeIsolatedDefaults(tag: "b1")
            defer { defaults.removePersistentDomain(forName: suite) }

            let shared = TerminalAppearanceStore(defaults: defaults)
            let model = MobileAppModel(autoBootstrap: false, terminalAppearanceStore: shared)
            guard model.terminalAppearanceStore === shared,
                  model.terminalStore.terminalAppearanceStore === shared else {
                throw TestFailure("MobileAppModel and TerminalStore must share the same TerminalAppearanceStore")
            }

            let target = makeTestTarget(host: "10.0.0.1")
            let s1 = MobileTerminalSessionController(title: "b1-1", subtitle: "ops@10.0.0.1", target: target)
            let s2 = MobileTerminalSessionController(title: "b1-2", subtitle: "ops@10.0.0.1", target: target)
            model.terminalStore.sessions = [s1, s2]
            model.terminalStore.bindTerminalAppearance(to: s1)
            model.terminalStore.bindTerminalAppearance(to: s2)
            guard s1.appearanceStore === shared, s2.appearanceStore === shared else {
                throw TestFailure("Bound sessions must reference the exact shared Store")
            }

            // Production assembly returns a single shared @MainActor store instance.
            let prodA = MobileTerminalAppearanceAssembly.productionStore
            let prodB = MobileTerminalAppearanceAssembly.productionStore
            let prodResolution = MobileTerminalAppearanceAssembly.resolveStore(explicit: nil, autoBootstrap: true)
            guard prodA === prodB, prodResolution.store === prodA, prodResolution.isolatedHandle == nil else {
                throw TestFailure("Production assembly must yield one singleton store")
            }

            // Binding and local zoom must persist zero keys; setting base size writes strictly the Store's single key.
            s1.adjustTerminalFontSize(by: 1.5)
            s1.resetTerminalFontSize()
            guard (defaults.persistentDomain(forName: suite) ?? [:]).isEmpty else {
                throw TestFailure("Init, bind, zoom, and reset must not write any keys to defaults")
            }
            MobileTerminalAppearancePolicy.setBaseFontSize(16.0, in: shared)
            let writtenKeys = Array((defaults.persistentDomain(forName: suite) ?? [:]).keys)
            guard writtenKeys.count == 1,
                  TerminalAppearanceStore(defaults: defaults).fontSize == 16.0 else {
                throw TestFailure("Expected strictly one Store-owned key written, got \(writtenKeys)")
            }
        }

        check("P2-06B B2: iOS base font size defaults to 13pt, enforces 11...22pt, clamps Store 10pt & non-finite inputs") {
            let (suite, defaults) = try makeIsolatedDefaults(tag: "b2")
            defer { defaults.removePersistentDomain(forName: suite) }

            let store = TerminalAppearanceStore(defaults: defaults)
            let terminalStore = TerminalStore()
            terminalStore.attachTerminalAppearanceStore(store)
            let session = MobileTerminalSessionController(title: "b2", subtitle: "ops@10.0.0.2", target: makeTestTarget(host: "10.0.0.2"))
            terminalStore.sessions = [session]
            terminalStore.bindTerminalAppearance(to: session)

            guard abs(MobileTerminalAppearancePolicy.resolvedBaseFontSize(from: store) - 13.0) < 0.01,
                  abs(session.fontSize - 13.0) < 0.01,
                  abs(session.terminalView.fontSize - 13.0) < 0.01 else {
                throw TestFailure("Expected default base font size 13pt, got \(session.fontSize)")
            }

            // Store's legal 10pt must present on iOS as 11pt (never 10pt).
            store.fontSize = 10.0
            guard store.fontSize == 10.0,
                  abs(MobileTerminalAppearancePolicy.resolvedBaseFontSize(from: store) - 11.0) < 0.01,
                  abs(session.fontSize - 11.0) < 0.01,
                  abs(session.terminalView.fontSize - 11.0) < 0.01 else {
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
            let terminalStore = TerminalStore()
            terminalStore.attachTerminalAppearanceStore(store)

            let target = makeTestTarget(host: "10.0.0.3")
            let s1 = MobileTerminalSessionController(title: "tab-1", subtitle: "ops@10.0.0.3", target: target)
            let s2 = MobileTerminalSessionController(title: "tab-2", subtitle: "ops@10.0.0.3", target: target)
            let splitDup = MobileTerminalSessionController(title: "tab-1 #2", subtitle: "ops@10.0.0.3", target: target)
            terminalStore.sessions = [s1, s2, splitDup]
            [s1, s2, splitDup].forEach { terminalStore.bindTerminalAppearance(to: $0) }

            for step in [15.0, 18.0, 12.0, 16.0] {
                MobileTerminalAppearancePolicy.setBaseFontSize(CGFloat(step), in: store)
                for item in [s1, s2, splitDup] {
                    guard abs(item.fontSize - CGFloat(step)) < 0.01,
                          abs(item.terminalView.fontSize - CGFloat(step)) < 0.01 else {
                        throw TestFailure("Session \(item.title) failed live sync to \(step)pt")
                    }
                }
            }

            let newlyOpened = MobileTerminalSessionController(title: "tab-new", subtitle: "ops@10.0.0.3", target: target)
            terminalStore.sessions.append(newlyOpened)
            terminalStore.bindTerminalAppearance(to: newlyOpened)
            guard abs(newlyOpened.fontSize - 16.0) < 0.01,
                  abs(newlyOpened.terminalView.fontSize - 16.0) < 0.01 else {
                throw TestFailure("Newly bound session expected 16pt, got \(newlyOpened.fontSize)")
            }

            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 640))
            let host = UIHostingController(rootView: TerminalSessionPage(session: s1, isActive: true))
            window.rootViewController = host
            window.makeKeyAndVisible()
            host.view.layoutIfNeeded()
            try? await Task.sleep(for: .milliseconds(40))

            window.rootViewController = UIViewController()
            MobileTerminalAppearancePolicy.setBaseFontSize(19.0, in: store)

            let reshow = UIHostingController(rootView: TerminalSessionPage(session: s1, isActive: true))
            window.rootViewController = reshow
            reshow.view.layoutIfNeeded()
            try? await Task.sleep(for: .milliseconds(40))
            window.isHidden = true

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

            let terminalStore = TerminalStore()
            terminalStore.attachTerminalAppearanceStore(store)
            let target = makeTestTarget(host: "10.0.0.4")
            let s1 = MobileTerminalSessionController(title: "zoom-1", subtitle: "ops@10.0.0.4", target: target)
            let s2 = MobileTerminalSessionController(title: "zoom-2", subtitle: "ops@10.0.0.4", target: target)
            terminalStore.sessions = [s1, s2]
            terminalStore.bindTerminalAppearance(to: s1)
            terminalStore.bindTerminalAppearance(to: s2)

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
            let terminalStore = TerminalStore()
            terminalStore.attachTerminalAppearanceStore(store)
            let target = makeTestTarget(host: "10.0.0.5")
            let zoomed = MobileTerminalSessionController(title: "zoomed", subtitle: "ops@10.0.0.5", target: target)
            let follower = MobileTerminalSessionController(title: "follower", subtitle: "ops@10.0.0.5", target: target)
            terminalStore.sessions = [zoomed, follower]
            terminalStore.bindTerminalAppearance(to: zoomed)
            terminalStore.bindTerminalAppearance(to: follower)

            zoomed.adjustTerminalFontSize(by: 2.0)
            MobileTerminalAppearancePolicy.setBaseFontSize(15.0, in: store)
            guard abs(zoomed.fontSize - 17.0) < 0.01,
                  abs(zoomed.temporaryFontSizeOffset - 2.0) < 0.01,
                  abs(follower.fontSize - 15.0) < 0.01 else {
                throw TestFailure("Global 13->15 failed relative offset check")
            }

            MobileTerminalAppearancePolicy.setBaseFontSize(22.0, in: store)
            guard abs(zoomed.fontSize - 24.0) < 0.01,
                  abs(zoomed.temporaryFontSizeOffset - 2.0) < 0.01,
                  abs(follower.fontSize - 22.0) < 0.01 else {
                throw TestFailure("Global 15->22 clamp failed")
            }

            MobileTerminalAppearancePolicy.setBaseFontSize(13.0, in: store)
            guard abs(zoomed.fontSize - 15.0) < 0.01,
                  abs(zoomed.temporaryFontSizeOffset - 2.0) < 0.01,
                  abs(follower.fontSize - 13.0) < 0.01 else {
                throw TestFailure("Global 22->13 round-trip drifted")
            }

            let hudBefore = follower.fontHUDRevision
            for _ in 0..<6 { follower.terminalView.stepFontSize(delta: 0.5) }
            for _ in 0..<6 { follower.terminalView.stepFontSize(delta: -0.5) }
            guard abs(follower.fontSize - 13.0) < 0.01,
                  abs(follower.temporaryFontSizeOffset) < 0.01,
                  follower.fontHUDRevision == hudBefore + 12 else {
                throw TestFailure("Half-point pinch round-trip drifted")
            }
        }

        await checkAsync("P2-06B B6: Dynamic Type default->AX5->default scales cleanly without polluting Store/offset & renders Settings/HUD") {
            let (suite, defaults) = try makeIsolatedDefaults(tag: "b6")
            defer { defaults.removePersistentDomain(forName: suite) }

            let store = TerminalAppearanceStore(defaults: defaults)
            let model = MobileAppModel(autoBootstrap: false, terminalAppearanceStore: store)
            let versionBefore = store.version

            let session = MobileTerminalSessionController(title: "dt-session", subtitle: "ops@10.0.0.6", target: makeTestTarget(host: "10.0.0.6"))
            session.terminalView.feedText("\u{001B}[32mdeploy@prod-01\u{001B}[0m:~$ uptime\r\n 19:40 up 12 days, load: 0.42\r\n")
            model.terminalStore.sessions = [session]
            model.terminalStore.bindTerminalAppearance(to: session)
            session.adjustTerminalFontSize(by: 2.0)
            let hudAfterZoom = session.fontHUDRevision

            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 640))
            let host = UIHostingController(
                rootView: TerminalSessionPage(session: session, isActive: true, previewShowFontHUD: true)
                    .environment(\.colorScheme, .dark).environment(\.dynamicTypeSize, .large)
            )
            host.overrideUserInterfaceStyle = .dark
            window.rootViewController = host
            window.makeKeyAndVisible()
            host.view.layoutIfNeeded()
            try? await Task.sleep(for: .milliseconds(60))
            saveSnapshot(of: host.view, size: CGSize(width: 390, height: 640), named: "terminal-zoom-hud-dark.png")

            host.rootView = TerminalSessionPage(session: session, isActive: true, previewShowFontHUD: true)
                .environment(\.colorScheme, .dark).environment(\.dynamicTypeSize, .accessibility5)
            host.view.layoutIfNeeded()
            try? await Task.sleep(for: .milliseconds(80))
            guard abs(session.terminalView.fontSize - 24.0) < 0.01, abs(session.fontSize - 24.0) < 0.01,
                  store.fontSize == 13.0, store.version == versionBefore,
                  abs(session.temporaryFontSizeOffset - 2.0) < 0.01, session.fontHUDRevision == hudAfterZoom else {
                throw TestFailure("AX5 scaling polluted Store/offset or missed 24pt cap")
            }
            saveSnapshot(of: host.view, size: CGSize(width: 390, height: 640), named: "terminal-zoom-hud-ax5.png")

            host.rootView = TerminalSessionPage(session: session, isActive: true, previewShowFontHUD: false)
                .environment(\.colorScheme, .dark).environment(\.dynamicTypeSize, .large)
            host.view.layoutIfNeeded()
            try? await Task.sleep(for: .milliseconds(80))
            guard abs(session.terminalView.fontSize - 15.0) < 0.01, abs(session.fontSize - 15.0) < 0.01,
                  store.fontSize == 13.0, store.version == versionBefore,
                  abs(session.temporaryFontSizeOffset - 2.0) < 0.01 else {
                throw TestFailure("Dynamic Type restore failed: font=\(session.fontSize)")
            }

            session.resetTerminalFontSize()
            host.rootView = TerminalSessionPage(session: session, isActive: true, previewShowFontHUD: true)
                .environment(\.colorScheme, .dark).environment(\.dynamicTypeSize, .large)
            host.view.layoutIfNeeded()
            try? await Task.sleep(for: .milliseconds(60))
            saveSnapshot(of: host.view, size: CGSize(width: 390, height: 640), named: "terminal-reset-hud-dark.png")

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
                        .padding(16)
                        .frame(width: 390, alignment: .topLeading)
                        .background(MobilePalette.background)
                        .environment(model)
                        .environment(\.colorScheme, scheme)
                        .environment(\.dynamicTypeSize, dt)
                )
                cardHost.overrideUserInterfaceStyle = (scheme == .dark) ? .dark : .light
                window.rootViewController = cardHost
                cardHost.view.layoutIfNeeded()
                try? await Task.sleep(for: .milliseconds(50))
                let fitted = cardHost.sizeThatFits(in: CGSize(width: 390, height: UIView.layoutFittingExpandedSize.height))
                guard fitted.height >= 140, fitted.height < 900 else {
                    throw TestFailure("Settings card height out of bounds for \(name): \(fitted.height)")
                }
                saveSnapshot(of: cardHost.view, size: CGSize(width: 390, height: ceil(fitted.height)), named: name)
            }
            window.isHidden = true
        }

        await checkAsync("P2-06B B7: Light/Dark & Store themeIDLight/Dark switch cleanly without altering fontSize") {
            let (suite, defaults) = try makeIsolatedDefaults(tag: "b7")
            defer { defaults.removePersistentDomain(forName: suite) }

            let store = TerminalAppearanceStore(defaults: defaults)
            let terminalStore = TerminalStore()
            terminalStore.attachTerminalAppearanceStore(store)
            let session = MobileTerminalSessionController(title: "theme", subtitle: "ops@10.0.0.7", target: makeTestTarget(host: "10.0.0.7"))
            terminalStore.sessions = [session]
            terminalStore.bindTerminalAppearance(to: session)
            session.adjustTerminalFontSize(by: 1.5)

            let fontBefore = session.fontSize
            let offsetBefore = session.temporaryFontSizeOffset
            let hudBefore = session.fontHUDRevision

            session.syncPresentation(isDark: true, dynamicTypeSize: .large)
            guard luminance(of: session.terminalView.defaultBackgroundColor) < 0.2 else {
                throw TestFailure("Adaptive dark appearance must use dark background")
            }
            session.syncPresentation(isDark: false, dynamicTypeSize: .large)
            guard luminance(of: session.terminalView.defaultBackgroundColor) > 0.8 else {
                throw TestFailure("Adaptive light appearance must use light background")
            }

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
            guard session.terminalView.terminal.options.cursorStyle == .steadyUnderline else {
                throw TestFailure("Store cursorStyle did not apply to terminal")
            }

            guard abs(session.fontSize - fontBefore) < 0.01,
                  abs(session.temporaryFontSizeOffset - offsetBefore) < 0.01,
                  session.fontHUDRevision == hudBefore else {
                throw TestFailure("Pure theme/cursor updates must not mutate font state")
            }

            // Rapid light->dark host transition must never let a stale light sync overwrite dark.
            store.themeIDLight = "adaptive"
            store.themeIDDark = "adaptive"
            let flipWindow = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 640))
            let flipHost = UIHostingController(
                rootView: MobileTerminalRepresentable(session: session, isFocusedSession: false)
                    .environment(\.colorScheme, .light)
            )
            flipWindow.rootViewController = flipHost
            flipWindow.makeKeyAndVisible()
            flipHost.view.layoutIfNeeded()
            flipHost.rootView = MobileTerminalRepresentable(session: session, isFocusedSession: false)
                .environment(\.colorScheme, .dark)
            flipHost.view.layoutIfNeeded()
            try? await Task.sleep(for: .milliseconds(80))
            flipWindow.isHidden = true
            guard luminance(of: session.terminalView.defaultBackgroundColor) < 0.2 else {
                throw TestFailure("Stale light sync overwrote dark appearance on rapid transition")
            }
        }

        check("P2-06B B8: Demo/Preview isolation never writes UserDefaults.standard; released sessions leak zero observations") {
            let standard = UserDefaults.standard
            let beforeStandard = NSDictionary(dictionary: standard.dictionaryRepresentation())

            let demoModel = MobileAppModel(autoBootstrap: false)
            guard demoModel.terminalAppearanceStore !== MobileTerminalAppearanceAssembly.productionStore else {
                throw TestFailure("Demo MobileAppModel must use isolated store")
            }
            MobileTerminalAppearancePolicy.setBaseFontSize(20.0, in: demoModel.terminalAppearanceStore)
            demoModel.terminalAppearanceStore.themeIDDark = "dracula"

            let preview = MobileTerminalSessionController.makePreviewSession(title: "preview-isolated")
            guard let previewStore = preview.appearanceStore,
                  previewStore !== MobileTerminalAppearanceAssembly.productionStore else {
                throw TestFailure("Preview session must use isolated store")
            }
            preview.adjustTerminalFontSize(by: 3.0)
            MobileTerminalAppearancePolicy.setBaseFontSize(18.0, in: previewStore)

            guard beforeStandard.isEqual(to: standard.dictionaryRepresentation()) else {
                throw TestFailure("Demo/Preview mutated production UserDefaults.standard")
            }

            let (suite, defaults) = try makeIsolatedDefaults(tag: "b8-lifecycle")
            defer { defaults.removePersistentDomain(forName: suite) }
            let store = TerminalAppearanceStore(defaults: defaults)
            let terminalStore = TerminalStore()
            terminalStore.attachTerminalAppearanceStore(store)

            let survivor = MobileTerminalSessionController(title: "survivor", subtitle: "ops@10.0.0.8", target: makeTestTarget(host: "10.0.0.8"))
            terminalStore.bindTerminalAppearance(to: survivor)
            terminalStore.bindTerminalAppearance(to: survivor)

            weak var weakReleased: MobileTerminalSessionController?
            do {
                let transient = MobileTerminalSessionController(title: "transient", subtitle: "ops@10.0.0.8", target: makeTestTarget(host: "10.0.0.8"))
                weakReleased = transient
                terminalStore.bindTerminalAppearance(to: transient)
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
            guard abs(survivor.fontSize - 18.0) < 0.01,
                  survivor.fontHUDRevision == hudBefore + 2 else {
                throw TestFailure("Expected strictly 2 HUD revisions for 2 global updates")
            }
        }
    }
}
#endif
