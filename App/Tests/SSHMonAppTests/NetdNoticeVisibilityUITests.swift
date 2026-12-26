#if !SSHMON_MAS
import AppKit
import Foundation
import QuartzCore
import SSHMonCore
import SSHMonShared
import SSHMonSSHMac
import SSHMonTestSupport
import SwiftUI
import XCTest
@testable import SSHMonApp

/// Deterministic SwiftUI view-state, accessibility, live zh-Hans/en localization,
/// real sheet-dismissal, and narrow 420pt descendant containment & wrapping tests
/// across Login, 2FA, and Workbench surfaces.
final class NetdNoticeVisibilityUITests: XCTestCase {
    @MainActor
    private func pinLanguage(_ language: AppLanguage) {
        let previous = AppLanguageStore.shared.value
        AppLanguageStore.shared.set(language)
        addTeardownBlock { @MainActor in
            AppLanguageStore.shared.set(previous)
        }
    }

    @MainActor
    func testSidebarAccountModalSheetShowsActionableNoticeAndRealDismissalPreservesLifecycleError() async throws {
        _ = NSApplication.shared
        pinLanguage(.zhHans)
        let netd = try AirTTYFakeNetd()
        addTeardownBlock { try netd.remove() }
        let agent = AirTTYMockLaunchAgentService(bundled: true, status: .enabled)
        let ipc = ControlledAuthIPCClient()
        ipc.setStatusResult(.success(MeshDaemonStatus(running: true, pid: 801)))
        let mesh = netd.controller(client: ipc, launchAgent: agent)
        let model = AppModel(
            isDemo: false,
            autoLaunchMeshDaemon: false,
            storage: .memory(),
            customMeshController: mesh,
            initialServers: []
        )
        addTeardownBlock { @MainActor in
            await mesh.shutdown()
            await model.shutdown()
        }

        var didClose = false
        let (window, hosting) = mountOffscreen(
            SidebarAccountModalSheet(model: model, mesh: mesh, onClose: { didClose = true })
                .withAppLanguageEnvironment(),
            size: NSSize(width: 460, height: 560)
        )
        defer { window.close() }

        let healthy = NetdAccessibilitySnapshot.collect(from: hosting)
        XCTAssertTrue(healthy.texts.contains(where: { $0.contains("登录") }), "AX sentinel missing: \(healthy.texts)")
        XCTAssertFalse(healthy.identifiers.contains(where: { $0.hasPrefix("airtty.netdNotice.") }))

        let upgradeLocal = NetdNoticeTestFixtures.upgradeRequired(.localNetd)
        ipc.setCachedUpgradeError(upgradeLocal)
        ipc.setRenegotiationResult(.failure(upgradeLocal))
        await mesh.authenticate(
            isRegister: false,
            username: "ops",
            password: "ValidPassword123",
            totpCode: "",
            deviceName: "MacBook Pro",
            origin: .sidebarAccountSheet
        )
        refreshLayout(hosting)

        let expectedNotice = NetdNotice.restartPending(sessions: nil, featuresLimited: true)
        let blocked = NetdAccessibilitySnapshot.collect(from: hosting)
        XCTAssertTrue(blocked.identifiers.contains(NetdNoticeCallout.accessibilityIdentifier(for: expectedNotice)))
        XCTAssertTrue(blocked.texts.contains(where: { $0.contains(expectedNotice.message) }))
        let restartButton = try XCTUnwrap(blocked.buttons.first { $0.title == "立即重启…" })
        XCTAssertTrue(restartButton.enabled)

        // Populate both an operation banner and daemonLifecycleFeedback, then press the real "取消" dismissal button.
        mesh.setOperationBanner("请输入登录密码。", isError: true)
        mesh.setDaemonLifecycleFeedback(.daemonError, content: .unableToStartService(.launchctlExitCode(1)))
        refreshLayout(hosting)
        let withBoth = NetdAccessibilitySnapshot.collect(from: hosting)
        let cancelButton = try XCTUnwrap(withBoth.buttons.first { $0.title == "取消" })
        let axCancel = try XCTUnwrap(cancelButton.element as? NSAccessibilityProtocol)
        XCTAssertTrue(axCancel.accessibilityPerformPress(), "Sheet Cancel button must trigger real closeSheet()")
        XCTAssertTrue(didClose, "Real sheet dismissal callback must execute")
        XCTAssertEqual(mesh.operationBannerMessage, "", "closeSheet() must clear operation banner")
        XCTAssertEqual(mesh.daemonLifecycleFeedback?.kind, .daemonError, "closeSheet() must preserve live daemon lifecycle feedback")

        // Recovery clears both lifecycleNotice and daemonLifecycleFeedback from the sheet.
        ipc.setStatusResult(.success(MeshDaemonStatus(running: true, pid: 802)))
        ipc.setRenegotiationResult(.success(()))
        let recovered = await mesh.ensureDaemonRunningIfNeeded()
        XCTAssertTrue(recovered)
        refreshLayout(hosting)

        let afterRecovery = NetdAccessibilitySnapshot.collect(from: hosting)
        XCTAssertTrue(afterRecovery.texts.contains(where: { $0.contains("登录") }), "AX sentinel must remain present")
        XCTAssertFalse(afterRecovery.identifiers.contains(NetdNoticeCallout.accessibilityIdentifier(for: expectedNotice)))
        XCTAssertFalse(afterRecovery.identifiers.contains(NetdNoticeCallout.lifecycleFeedbackAccessibilityIdentifier))
    }

    @MainActor
    func testTwoFactorModalSheetShowsNetdNoticeAndLifecycleFeedbackWithoutPollutingTOTPError() async throws {
        _ = NSApplication.shared
        pinLanguage(.zhHans)
        let netd = try AirTTYFakeNetd()
        addTeardownBlock { try netd.remove() }
        let agent = AirTTYMockLaunchAgentService(bundled: true, status: .enabled)
        let ipc = ControlledAuthIPCClient()
        ipc.setStatusResult(.success(MeshDaemonStatus(running: true, pid: 810)))
        ipc.setLoginResult(.failure(MeshTOTPChallengeError(statusCode: 401, message: "请输入两步验证码")))
        let mesh = netd.controller(client: ipc, launchAgent: agent)
        let model = AppModel(
            isDemo: false,
            autoLaunchMeshDaemon: false,
            storage: .memory(),
            customMeshController: mesh,
            initialServers: []
        )
        addTeardownBlock { @MainActor in
            await mesh.shutdown()
            await model.shutdown()
        }

        let (window, hosting) = mountOffscreen(
            SidebarAccountModalSheet(model: model, mesh: mesh, onClose: {})
                .withAppLanguageEnvironment(),
            size: NSSize(width: 460, height: 560)
        )
        defer { window.close() }

        await mesh.authenticate(
            isRegister: false,
            username: "secops",
            password: "ValidPassword123",
            totpCode: "",
            deviceName: "Mac mini",
            origin: .sidebarAccountSheet
        )
        XCTAssertTrue(mesh.isTOTPModalPresented)

        let upgradeLocal = NetdNoticeTestFixtures.upgradeRequired(.localNetd)
        ipc.setCachedUpgradeError(upgradeLocal)
        ipc.setRenegotiationResult(.failure(upgradeLocal))
        await mesh.submitTOTPChallenge(code: "654321")
        refreshLayout(hosting)

        XCTAssertNotNil(
            findSubview(ofType: MeshOTPPinInput.OTPCaptureField.self, in: hosting),
            "SidebarAccountModalSheet must be presenting MeshTwoFactorModalSheet"
        )
        let expectedNotice = NetdNotice.restartPending(sessions: nil, featuresLimited: true)
        let blocked = NetdAccessibilitySnapshot.collect(from: hosting)
        XCTAssertTrue(blocked.identifiers.contains(NetdNoticeCallout.accessibilityIdentifier(for: expectedNotice)))
        XCTAssertTrue(blocked.buttons.contains(where: { $0.title == "立即重启…" && $0.enabled }))
        XCTAssertEqual(mesh.totpModalError, "")

        guard case .ready(let target) = await mesh.prepareRestartConfirmation(for: expectedNotice) else {
            return XCTFail("Expected ready target for 2FA-visible incompatible managed netd")
        }
        _ = await mesh.restartNetd(confirmed: target)
        refreshLayout(hosting)
        let staleRestart = NetdAccessibilitySnapshot.collect(from: hosting)
        XCTAssertTrue(staleRestart.identifiers.contains(NetdNoticeCallout.lifecycleFeedbackAccessibilityIdentifier))
        XCTAssertTrue(staleRestart.texts.contains(where: { $0.contains("旧版本") }))

        ipc.setStatusResult(.success(MeshDaemonStatus(running: true, pid: 811)))
        ipc.setRenegotiationResult(.success(()))
        let recovered = await mesh.refreshStatusSilently()
        XCTAssertTrue(recovered)
        refreshLayout(hosting)

        let afterRecovery = NetdAccessibilitySnapshot.collect(from: hosting)
        XCTAssertTrue(afterRecovery.texts.contains(where: { $0.contains("两步验证") }), "AX sentinel must remain present")
        XCTAssertFalse(afterRecovery.identifiers.contains(NetdNoticeCallout.accessibilityIdentifier(for: expectedNotice)))
        XCTAssertFalse(afterRecovery.identifiers.contains(NetdNoticeCallout.lifecycleFeedbackAccessibilityIdentifier))
    }

    @MainActor
    func testWorkbenchSurfacesNoticesLifecycleActionFailuresNarrow420ptWrappingAndZeroHealthyHeight() async throws {
        _ = NSApplication.shared
        pinLanguage(.zhHans)
        let netd = try AirTTYFakeNetd()
        addTeardownBlock { try netd.remove() }
        let agent = AirTTYMockLaunchAgentService(bundled: true, status: .requiresApproval)
        let ipc = netd.client(launchdStartsNetdFor: agent)
        let mesh = netd.controller(client: ipc, launchAgent: agent)
        let model = AppModel(
            isDemo: false,
            autoLaunchMeshDaemon: false,
            storage: .memory(),
            customMeshController: mesh,
            initialServers: []
        )
        addTeardownBlock { @MainActor in
            await mesh.shutdown(stopBackgroundDaemon: true)
            await model.shutdown()
        }

        let stripHost = NSHostingView(rootView: NetdNoticeCallout(mesh: mesh, presentation: .workbenchStrip).withAppLanguageEnvironment())
        stripHost.layoutSubtreeIfNeeded()
        XCTAssertEqual(stripHost.fittingSize.height, 0, accuracy: 0.5)

        let state = WorkbenchState(app: model.workbenchApp)
        let (window, hosting) = mountOffscreen(
            WorkbenchRootView(model: model, state: state).withAppLanguageEnvironment(),
            size: NSSize(width: 1080, height: 700)
        )
        defer { window.close() }

        let healthy = NetdAccessibilitySnapshot.collect(from: hosting)
        XCTAssertFalse(healthy.texts.isEmpty, "Workbench AX tree must be populated before asserting negatives")
        XCTAssertFalse(healthy.identifiers.contains(where: { $0.hasPrefix("airtty.netdNotice.") }))
        XCTAssertFalse(healthy.identifiers.contains(NetdNoticeCallout.lifecycleFeedbackAccessibilityIdentifier))

        netd.report(MeshDaemonStatus(running: true, activePTYCount: 1, pendingRestart: MeshPendingRestart(sessions: ["s1"])))
        let initialEnsured = await mesh.ensureDaemonRunningIfNeeded()
        XCTAssertTrue(initialEnsured)
        await mesh.refreshStatusSilently()
        refreshLayout(hosting)

        let restartNotice = NetdNotice.restartPending(sessions: ["s1"], featuresLimited: false)
        let active = NetdAccessibilitySnapshot.collect(from: hosting)
        XCTAssertTrue(active.identifiers.contains(NetdNoticeCallout.accessibilityIdentifier(for: restartNotice)))
        XCTAssertTrue(active.identifiers.contains(NetdNoticeCallout.accessibilityIdentifier(for: .needsBackgroundApproval)))
        let loginItemsButton = try XCTUnwrap(active.buttons.first { $0.title == "打开登录项设置" })
        XCTAssertTrue(loginItemsButton.enabled)
        XCTAssertTrue(active.buttons.contains(where: { $0.title == "立即重启…" && $0.enabled }))

        let axLoginItems = try XCTUnwrap(loginItemsButton.element as? NSAccessibilityProtocol)
        XCTAssertTrue(axLoginItems.accessibilityPerformPress(), "Login Items button must respond to accessibility press")
        XCTAssertEqual(agent.loginItemSettingsOpens, 1)

        guard case .ready(let targetForS1) = await mesh.prepareRestartConfirmation(for: restartNotice) else {
            return XCTFail("Expected ready target for session-list restart")
        }
        netd.report(MeshDaemonStatus(running: true, activePTYCount: 1, pendingRestart: MeshPendingRestart(sessions: ["s2"])))
        let refusedRestart = await mesh.restartNetd(confirmed: targetForS1)
        XCTAssertFalse(refusedRestart)
        refreshLayout(hosting)
        let refused = NetdAccessibilitySnapshot.collect(from: hosting)
        XCTAssertTrue(refused.identifiers.contains(NetdNoticeCallout.lifecycleFeedbackAccessibilityIdentifier))
        XCTAssertTrue(refused.texts.contains(where: { $0.contains("本机会话已变化") }))
        let dismissButton = try XCTUnwrap(refused.buttons.first { $0.title == "关闭" })
        XCTAssertTrue(dismissButton.enabled)

        let axDismiss = try XCTUnwrap(dismissButton.element as? NSAccessibilityProtocol)
        XCTAssertTrue(axDismiss.accessibilityPerformPress(), "Dismiss button must respond to accessibility press")
        refreshLayout(hosting)
        XCTAssertFalse(
            NetdAccessibilitySnapshot.collect(from: hosting)
                .identifiers.contains(NetdNoticeCallout.lifecycleFeedbackAccessibilityIdentifier)
        )

        // P2-1 / P2-2: Contractual 420pt containment & wrapping check (excluding root frame):
        // Assert explicit contractual widths (900pt vs 420pt), finite non-empty frames on both
        // named buttons, and taller wrapped text at 420pt than at 900pt.
        let contractualNarrowWidth: CGFloat = 420
        let wideComparisonWidth: CGFloat = 900
        XCTAssertEqual(WorkbenchLayoutMetrics.minimumTerminalWidth, contractualNarrowWidth)

        let (wideWindow, wideHost) = mountOffscreen(
            NetdNoticeCallout(mesh: mesh, presentation: .workbenchStrip).withAppLanguageEnvironment(),
            size: NSSize(width: wideComparisonWidth, height: 180)
        )
        defer { wideWindow.close() }
        let (narrowWindow, narrowHost) = mountOffscreen(
            NetdNoticeCallout(mesh: mesh, presentation: .workbenchStrip).withAppLanguageEnvironment(),
            size: NSSize(width: contractualNarrowWidth, height: 180)
        )
        defer { narrowWindow.close() }

        let wideBounds = wideHost.accessibilityFrame()
        let narrowBounds = narrowHost.accessibilityFrame()
        XCTAssertEqual(wideBounds.width, wideComparisonWidth, accuracy: 1.5, "Wide comparison host must measure 900pt")
        XCTAssertEqual(narrowBounds.width, contractualNarrowWidth, accuracy: 1.5, "Narrow host must measure 420pt")

        let wideSnap = try collectSynchronizedSnapshot(from: wideHost) { snap in
            snap.textEntries.contains(where: { $0.text == restartNotice.message })
        }
        let narrowSnap = try collectSynchronizedSnapshot(from: narrowHost) { snap in
            snap.textEntries.contains(where: { $0.text == restartNotice.message })
                && snap.buttons.contains(where: { $0.title == "立即重启…" })
                && snap.buttons.contains(where: { $0.title == "打开登录项设置" })
        }
        let wideRestartText = try XCTUnwrap(wideSnap.textEntries.first { $0.text == restartNotice.message })
        let narrowRestartText = try XCTUnwrap(narrowSnap.textEntries.first { $0.text == restartNotice.message })
        XCTAssertGreaterThan(narrowRestartText.frame.height, wideRestartText.frame.height, "Long notice text must wrap vertically at 420pt")

        for requiredTitle in ["立即重启…", "打开登录项设置"] {
            let btn = try XCTUnwrap(narrowSnap.buttons.first { $0.title == requiredTitle }, "Missing button \(requiredTitle)")
            XCTAssertTrue(btn.enabled)
            XCTAssertTrue(btn.frame.width.isFinite && btn.frame.height.isFinite, "Button frame must be finite")
            XCTAssertGreaterThan(btn.frame.width, 0, "Button \(requiredTitle) must have positive width")
            XCTAssertGreaterThan(btn.frame.height, 0, "Button \(requiredTitle) must have positive height")
        }
        XCTAssertFalse(narrowSnap.descendantFrames.isEmpty, "Non-root descendants must expose concrete AX frames")
        for childFrame in narrowSnap.descendantFrames {
            XCTAssertGreaterThanOrEqual(childFrame.minX, narrowBounds.minX - 1.5, "Descendant overflows left edge of 420pt strip")
            XCTAssertLessThanOrEqual(childFrame.maxX, narrowBounds.maxX + 1.5, "Descendant overflows right edge of 420pt strip")
        }

        // Recovery returns Workbench to zero notices.
        netd.report(MeshDaemonStatus(running: true, activePTYCount: 0, pendingRestart: nil))
        agent.setStatus(.enabled)
        let recoveredEnsured = await mesh.ensureDaemonRunningIfNeeded()
        XCTAssertTrue(recoveredEnsured)
        refreshLayout(hosting)
        let recovered = NetdAccessibilitySnapshot.collect(from: hosting)
        XCTAssertFalse(recovered.identifiers.contains(where: { $0.hasPrefix("airtty.netdNotice.") }))
        XCTAssertFalse(recovered.identifiers.contains(NetdNoticeCallout.lifecycleFeedbackAccessibilityIdentifier))
    }

    /// P1-5 / P1-7: Live `zh-Hans -> en` switching re-localizes retained notices,
    /// transport feedback (`MeshIPCError.daemonUnavailable`), confirmation text,
    /// and action buttons with zero Chinese strings remaining.
    @MainActor
    func testLiveLanguageSwitchToEnglishTranslatesNoticesTransportFeedbackAndConfirmations() async throws {
        _ = NSApplication.shared
        pinLanguage(.zhHans)
        let netd = try AirTTYFakeNetd()
        addTeardownBlock { try netd.remove() }
        let agent = AirTTYMockLaunchAgentService(bundled: true, status: .requiresApproval)
        let ipc = netd.client(launchdStartsNetdFor: agent)
        let mesh = netd.controller(client: ipc, launchAgent: agent)
        let model = AppModel(
            isDemo: false,
            autoLaunchMeshDaemon: false,
            storage: .memory(),
            customMeshController: mesh,
            initialServers: []
        )
        addTeardownBlock { @MainActor in
            await mesh.shutdown(stopBackgroundDaemon: true)
            await model.shutdown()
        }

        netd.report(MeshDaemonStatus(running: true, activePTYCount: 1, pendingRestart: MeshPendingRestart(sessions: ["s1"])))
        let ensured = await mesh.ensureDaemonRunningIfNeeded()
        XCTAssertTrue(ensured)
        await mesh.refreshStatusSilently()

        // Record a real daemon transport error and capture a confirmation target while in Chinese!
        let restartNotice = NetdNotice.restartPending(sessions: ["s1"], featuresLimited: false)
        guard case .ready(let target) = await mesh.prepareRestartConfirmation(for: restartNotice) else {
            return XCTFail("Expected ready target")
        }
        mesh.setDaemonLifecycleFeedback(.daemonError, content: .daemonFailure(.ipcError(.daemonUnavailable)))
        XCTAssertTrue(mesh.daemonLifecycleFeedback?.message.contains("尚未就绪") == true)
        XCTAssertEqual(target.confirmation, "将结束 1 个本机会话。")

        // Also capture retained semantic diagnostics while in Chinese to verify live zh-Hans -> en translation:
        let childExitFeedback = NetdLifecycleFeedback(
            kind: .daemonError,
            content: .childDaemonStartFailed(cause: .processExitCode(23), logSnippet: "bind: address already in use")
        )
        let decodingReadinessFeedback = NetdLifecycleFeedback(
            kind: .daemonError,
            content: .serviceStartFailed(.ipcError(.decodingFailed("unexpected EOF")))
        )
        let fallbackExitNotice = NetdNotice.backgroundUnavailable(reason: .launchctlExitCode(113))
        let stoppedTarget = NetdRestartConfirmationTarget(notice: .unresponsive, identity: .managedStopped(epoch: 1))
        XCTAssertTrue(childExitFeedback.message.contains("进程退出码 23"))
        XCTAssertTrue(decodingReadinessFeedback.message.contains("无法解析组网数据"))
        XCTAssertTrue(fallbackExitNotice.message.contains("launchctl 退出码 113"))

        let (window, hosting) = mountOffscreen(
            NetdNoticeCallout(mesh: mesh, presentation: .workbenchStrip).withAppLanguageEnvironment(),
            size: NSSize(width: 720, height: 180)
        )
        defer { window.close() }

        // Switch live to English while notices, feedback, and targets are already retained!
        AppLanguageStore.shared.set(.en)
        refreshLayout(hosting)

        XCTAssertEqual(target.confirmation, "This will end 1 local session.")
        XCTAssertEqual(stoppedTarget.dialogTitle, "Start AirTTY Background Service Now?")
        XCTAssertEqual(stoppedTarget.confirmButtonTitle, "Start Now")
        XCTAssertEqual(stoppedTarget.confirmation, "This will start the AirTTY background service without interrupting local sessions.")
        XCTAssertEqual(
            childExitFeedback.message,
            "Local mesh daemon failed to start (Process exit code 23 · bind: address already in use)"
        )
        XCTAssertEqual(
            decodingReadinessFeedback.message,
            "Background service failed to start (Unable to decode Mesh data: unexpected EOF)"
        )
        XCTAssertEqual(
            fallbackExitNotice.message,
            "Unable to enable background running: launchctl exit code 113"
        )
        XCTAssertEqual(
            mesh.daemonLifecycleFeedback?.message,
            "Local Mesh daemon (sshmon-netd) is not ready yet."
        )
        XCTAssertEqual(
            NetdNotice.restartPending(sessions: ["s1", "s2"], featuresLimited: true).message,
            "AirTTY background service has been updated and will restart automatically after 2 local sessions end. Some features are unavailable until then."
        )
        XCTAssertEqual(
            NetdNotice.unresponsive.action(in: .managed, ownsChild: false),
            .restartNetd(title: "Restart Background Service…")
        )

        let snapshot = try collectSynchronizedSnapshot(from: hosting) { snap in
            snap.buttons.contains(where: { $0.title == "Restart Now…" })
                && snap.buttons.contains(where: { $0.title == "Open Login Items" })
                && snap.buttons.contains(where: { $0.title == "Close" })
        }
        XCTAssertTrue(snapshot.buttons.contains(where: { $0.title == "Restart Now…" && $0.enabled }))
        XCTAssertTrue(snapshot.buttons.contains(where: { $0.title == "Open Login Items" && $0.enabled }))
        XCTAssertTrue(snapshot.buttons.contains(where: { $0.title == "Close" && $0.enabled }))
        XCTAssertTrue(snapshot.texts.contains(where: { $0.contains("Local Mesh daemon (sshmon-netd) is not ready yet.") }))
        for rendered in snapshot.texts + [childExitFeedback.message, decodingReadinessFeedback.message, fallbackExitNotice.message, stoppedTarget.dialogTitle, stoppedTarget.confirmation] {
            XCTAssertFalse(
                rendered.unicodeScalars.contains(where: { $0.value >= 0x4E00 && $0.value <= 0x9FFF }),
                "English output must contain zero CJK characters: \(rendered)"
            )
        }
    }

    // MARK: - Helpers

    @MainActor
    private func mountOffscreen<Content: View>(
        _ rootView: Content,
        size: NSSize
    ) -> (NSWindow, NSHostingView<Content>) {
        let rect = NSRect(origin: .zero, size: size)
        let window = NSWindow(
            contentRect: rect,
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        let hosting = NSHostingView(rootView: rootView)
        hosting.frame = rect
        window.contentView = hosting
        hosting.layoutSubtreeIfNeeded()
        return (window, hosting)
    }

    @MainActor
    private func collectSynchronizedSnapshot(
        from hosting: NSView,
        predicate: @MainActor (NetdAccessibilitySnapshot) -> Bool
    ) throws -> NetdAccessibilitySnapshot {
        for _ in 0..<8 {
            refreshLayout(hosting)
            CATransaction.flush()
            let snapshot = NetdAccessibilitySnapshot.collect(from: hosting)
            if predicate(snapshot) { return snapshot }
            RunLoop.main.run(mode: .default, before: Date())
        }
        refreshLayout(hosting)
        CATransaction.flush()
        let final = NetdAccessibilitySnapshot.collect(from: hosting)
        XCTAssertTrue(predicate(final), "Expected accessibility elements did not converge after layout flushes: \(final.texts)")
        return final
    }

    @MainActor
    private func refreshLayout(_ hosting: NSView) {
        hosting.needsLayout = true
        hosting.layoutSubtreeIfNeeded()
    }

    @MainActor
    private func findSubview<T: NSView>(ofType type: T.Type, in root: NSView) -> T? {
        if let match = root as? T { return match }
        for child in root.subviews {
            if let found = findSubview(ofType: type, in: child) { return found }
        }
        return nil
    }
}
#endif
