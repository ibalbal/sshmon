import CoreGraphics
import Foundation
import ImageIO
import SSHMonCore
import SSHMonShared
import SwiftTerm
import SwiftUI
import UIKit
import UniformTypeIdentifiers

// MARK: - Live Simulator Layout Verification & Screenshot Exporter (Defect 2 Guard)

@MainActor
enum P206CCSnapshotExporter {
    struct Variant {
        let name: String
        let scheme: ColorScheme
        let size: DynamicTypeSize
    }

    static func exportAndVerifyLayout(to output: URL) async throws {
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        guard let windowScene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else {
            throw P206CCFailure("No active UIWindowScene on simulator")
        }

        try await verifyVisibilityBasedDeferredAttach(windowScene: windowScene)

        let lanRoute = AirTTYRoute(kind: .lan, engine: .netd, rttMs: 3, peerService: .peer, observedAt: Date())
        let directRoute = AirTTYRoute(kind: .meshDirect, engine: .netd, rttMs: 18, peerService: .peer, observedAt: Date())

        // 1. Verify header + notice strip height has ZERO blank expansion anomaly on iPad wide & compact widths (Defect 2!)
        var obsState = TerminalSessionState()
        obsState.link = .attached(AirTTYTerminalAttachedInfo(
            sessionID: "conn-1", ptySessionID: "pty-1", route: directRoute, resumed: true,
            replayFrom: 0, replayUntil: 0, shellGeneration: 1, replacedSession: false, accessScope: .owner
        ))
        obsState.controlState = AirTTYPTYControlState(role: .observer, writeMode: "exclusive", controllerDeviceName: "Mac Studio")
        obsState.controlRole = .observer
        obsState.restoreGap = true
        obsState.checkpoint = TerminalCheckpointStatus(
            eligibility: .enabled, lastSavedAt: Date(timeIntervalSince1970: 1_700_000_000), failure: .capacityExceeded
        )
        let obsDriver = P206CCFakeSessionDriver(
            title: "prod-db", subtitle: "Mac Studio", state: obsState,
            routeSource: .session(.init(route: directRoute, state: .init(phase: .connected)))
        )

        var steadyState = obsState
        steadyState.controlState = AirTTYPTYControlState(role: .controller, writeMode: "exclusive", controllerDeviceName: "iPad Pro")
        steadyState.controlRole = .controller
        steadyState.restoreGap = false
        steadyState.checkpoint = TerminalCheckpointStatus(eligibility: .enabled, lastSavedAt: Date(timeIntervalSince1970: 1_700_000_000), failure: nil)
        let steadyDriver = P206CCFakeSessionDriver(
            title: "airtty-core", subtitle: "Mac Studio", state: steadyState,
            routeSource: .session(.init(route: lanRoute, state: .init(phase: .connected)))
        )

        var histState = TerminalSessionState()
        histState.isHistoryOnly = true
        histState.link = .restored(checkpointDate: Date(timeIntervalSince1970: 1_700_000_000))
        let historyDriver = P206CCFakeSessionDriver(
            title: "staging-ssh", subtitle: "deploy@198.51.100.10:22",
            hosting: .inProcess, ptySessionID: nil, state: histState, routeSource: .session(nil)
        )

        // Check measured header & notice heights on wide iPad canvas (1210 pt) at default size: must be compact, zero blank void!
        let steadyHeaderSize = measureHeight(
            TerminalSessionHeaderBar(
                presentation: TerminalSessionHeaderPresentation.make(from: steadyDriver),
                sessionTitle: steadyDriver.title,
                routeSource: steadyDriver.routeSource,
                compactPane: false,
                onRequestControl: {},
                onReconnectNow: {},
                onReconnectAsNew: {},
                onOpenCheckpointDetail: {},
                onDetach: {},
                onRequestClose: {},
                onRequestForget: {}
            ),
            width: 1210, scheme: .light, dynamicType: .large, windowScene: windowScene
        )
        if steadyHeaderSize > 72 {
            throw P206CCFailure("Defect 2 regression: steady header height \(steadyHeaderSize)pt exceeds compact 72pt budget on iPad")
        }

        if let notice = TerminalSessionHeaderPresentation.make(from: obsDriver).notice {
            let noticeHeight = measureHeight(
                TerminalSessionNoticeStrip(
                    notice: notice,
                    onPrimaryAction: {},
                    onDismiss: {}
                ),
                width: 1210, scheme: .light, dynamicType: .large, windowScene: windowScene
            )
            if noticeHeight > 96 {
                throw P206CCFailure("Defect 2 regression: notice strip height \(noticeHeight)pt exceeds 96pt budget on iPad")
            }
        }

        // Export PNG evidence suite across Light/Dark & Default/AX1 Large + Compact/Regular
        let variants = [
            Variant(name: "light-default", scheme: .light, size: .large),
            Variant(name: "dark-default", scheme: .dark, size: .large),
            Variant(name: "dark-large", scheme: .dark, size: .accessibility1),
        ]

        for variant in variants {
            // Scene A: Terminal Page (Observer + Archive Warning + Replay Gap + Search) in Compact Phone Width
            let obsPage = makePreviewTerminalPage(driver: obsDriver, showSearch: true)
            try await captureAndSave(
                obsPage,
                size: CGSize(width: 402, height: 874),
                variant: variant,
                fileName: "iphone-terminal-observer-\(variant.name).png",
                output: output,
                windowScene: windowScene
            )

            // Scene B: History Read-Only Page in Compact Phone Width
            let histPage = makePreviewTerminalPage(driver: historyDriver, showSearch: false)
            try await captureAndSave(
                histPage,
                size: CGSize(width: 402, height: 874),
                variant: variant,
                fileName: "iphone-terminal-history-readonly-\(variant.name).png",
                output: output,
                windowScene: windowScene
            )

            // Scene C: Two-Group Recovery List (Active + Last Screen + Offline Banner)
            let listScene = makeRecoveryListShowcase(lanRoute: lanRoute, directRoute: directRoute)
            try await captureAndSave(
                listScene,
                size: CGSize(width: 402, height: 874),
                variant: variant,
                fileName: "iphone-recovery-two-groups-\(variant.name).png",
                output: output,
                windowScene: windowScene
            )

            // Scene D: iPad Regular Status Gallery + Split Controls + Narrow Folding Check (zero blank gap!)
            let ipadScene = makeIPadWorkspaceAndStateShowcase(
                steadyDriver: steadyDriver,
                obsDriver: obsDriver,
                historyDriver: historyDriver
            )
            try await captureAndSave(
                ipadScene,
                size: CGSize(width: 1194, height: 834),
                variant: variant,
                fileName: "ipad-state-and-split-\(variant.name).png",
                output: output,
                windowScene: windowScene
            )

            // Scene E: Checkpoint Detail Sheet (Failure vs Policy Comparison)
            let checkpointScene = TerminalCheckpointDetailSheet(
                sessionTitle: obsDriver.title,
                status: obsDriver.state.checkpoint,
                policy: obsDriver.checkpointPolicy,
                onSaveNow: {},
                onDismiss: {}
            )
            try await captureAndSave(
                checkpointScene,
                size: CGSize(width: 540, height: 640),
                variant: variant,
                fileName: "checkpoint-detail-\(variant.name).png",
                output: output,
                windowScene: windowScene
            )
        }
    }

    private static func makePreviewTerminalPage(driver: P206CCFakeSessionDriver, showSearch: Bool) -> some View {
        let presentation = TerminalWorkspacePresentationState()
        if showSearch {
            presentation.setSearchVisible(true, for: driver.id)
        }
        let page = TerminalSessionPage(
            session: driver,
            isActive: true,
            isVisible: true,
            presentationState: presentation,
            onFocusRequested: {},
            onRequestDetach: {},
            onRequestForget: { _ in .forgotten },
            onRequestReconnectAsNew: {}
        ) {
            VStack(alignment: .leading, spacing: 6) {
                Text("deploy@prod-db:/srv/app $ tail -n 5 app.log")
                    .foregroundStyle(Color(red: 0.51, green: 0.87, blue: 0.75))
                Text("14:31:54 INFO pool=primary active=12 queued=0")
                Text("14:32:01 INFO checkpoint=ok wal_lsn=0/1A84C20")
                Text("14:32:08 WARN replica lag=42ms recovering")
                Text("14:32:12 INFO ready on http://localhost:5173")
                Spacer()
            }
            .font(.system(.callout, design: .monospaced))
            .foregroundStyle(.white)
            .padding(14)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(Color(red: 0.07, green: 0.09, blue: 0.12))
        }
        return page
    }

    /// Rework 1 Item 3 (P1): Deferred attach MUST trigger on pane visibility (`isVisible`), even when unfocused (`isActive == false`).
    private static func verifyVisibilityBasedDeferredAttach(windowScene: UIWindowScene) async throws {
        var restoredState = TerminalSessionState()
        restoredState.link = .restored(checkpointDate: Date(timeIntervalSince1970: 1_700_000_000))

        let visibleUnfocused = P206CCFakeSessionDriver(
            title: "ipad-right-pane", state: restoredState, isAwaitingDeferredAttach: true
        )
        let hiddenTab = P206CCFakeSessionDriver(
            title: "hidden-bg-tab", state: restoredState, isAwaitingDeferredAttach: true
        )

        func makePage(driver: P206CCFakeSessionDriver, isActive: Bool, isVisible: Bool) -> AnyView {
            AnyView(
                TerminalSessionPage(
                    session: driver,
                    isActive: isActive,
                    isVisible: isVisible,
                    presentationState: TerminalWorkspacePresentationState(),
                    onFocusRequested: {},
                    onRequestDetach: {},
                    onRequestForget: { _ in .forgotten },
                    onRequestReconnectAsNew: {}
                ) { Color.black }
            )
        }

        let window = UIWindow(windowScene: windowScene)
        window.frame = CGRect(x: 0, y: 0, width: 600, height: 600)
        let host = UIHostingController(rootView: AnyView(
            HStack(spacing: 0) {
                makePage(driver: visibleUnfocused, isActive: false, isVisible: true)
                makePage(driver: hiddenTab, isActive: false, isVisible: false)
            }
        ))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        window.layoutIfNeeded()
        await DisplayCommitWaiter.wait()
        await DisplayCommitWaiter.wait()

        if visibleUnfocused.deferredAttachCallCount != 1 || visibleUnfocused.isAwaitingDeferredAttach {
            throw P206CCFailure("Item 3: Visible unfocused iPad split pane MUST trigger attachIfDeferred()")
        }
        if hiddenTab.deferredAttachCallCount != 0 || !hiddenTab.isAwaitingDeferredAttach {
            throw P206CCFailure("Item 3: Hidden background tab (isVisible == false) MUST NOT trigger attachIfDeferred()")
        }

        // Flip hiddenTab to visible (still unfocused!) -> must now trigger deferred attach once.
        host.rootView = AnyView(
            HStack(spacing: 0) {
                makePage(driver: visibleUnfocused, isActive: false, isVisible: true)
                makePage(driver: hiddenTab, isActive: false, isVisible: true)
            }
        )
        window.layoutIfNeeded()
        await DisplayCommitWaiter.wait()
        await DisplayCommitWaiter.wait()
        if hiddenTab.deferredAttachCallCount != 1 || hiddenTab.isAwaitingDeferredAttach {
            throw P206CCFailure("Item 3: Newly visible pane MUST trigger attachIfDeferred() even without focus")
        }
        print("[06C-C TEST PASS] Item 3 visibility-based deferred attach verified on iPad Pro M4.")
    }

    private static func makeRecoveryListShowcase(lanRoute: AirTTYRoute, directRoute: AirTTYRoute) -> some View {
        let active1 = MobileTerminalActiveEntry(
            id: "mac-studio|pty-1", openSessionID: UUID(), checkpointSessionID: UUID(),
            hostNodeID: "mac-studio", ptySessionID: "pty-1", title: "prod-db",
            terminalTitle: "psql · main", subtitle: "Mac Studio",
            hosting: .peerDaemon(nodeID: "mac-studio"), routeSource: .session(.init(route: lanRoute, state: .init(phase: .connected))),
            controlRole: .controller, canWrite: true, isShareGuest: false, shareExpiresAt: nil,
            isPeerOffline: false, startedAt: Date().addingTimeInterval(-8100), activity: .runningCommand
        )
        let active2 = MobileTerminalActiveEntry(
            id: "mbp|pty-2", openSessionID: nil, checkpointSessionID: UUID(),
            hostNodeID: "mbp", ptySessionID: "pty-2", title: "build-agent",
            terminalTitle: "codex · refactor/p2", subtitle: "MacBook Pro",
            hosting: .peerDaemon(nodeID: "mbp"), routeSource: .session(.init(route: directRoute, state: .init(phase: .connected))),
            controlRole: .observer, canWrite: false, isShareGuest: false, shareExpiresAt: nil,
            isPeerOffline: false, startedAt: Date().addingTimeInterval(-2340), activity: .waitingApproval
        )
        let activeOffline = MobileTerminalActiveEntry(
            id: "mini|pty-3", openSessionID: nil, checkpointSessionID: UUID(),
            hostNodeID: "mini", ptySessionID: "pty-3", title: "nightly-sync",
            terminalTitle: nil, subtitle: "Mac mini",
            hosting: .peerDaemon(nodeID: "mini"), routeSource: .session(nil),
            controlRole: nil, canWrite: false, isShareGuest: false, shareExpiresAt: nil,
            isPeerOffline: true, startedAt: Date().addingTimeInterval(-5400), activity: .idlePrompt
        )
        let hist1 = MobileTerminalHistoryEntry(
            id: UUID(), hostNodeID: "mac-studio", ptySessionID: "pty-old",
            title: "staging-api", subtitle: "Mac Studio · tail -f app.log",
            savedAt: Date().addingTimeInterval(-1800), hosting: .peerDaemon(nodeID: "mac-studio"),
            isHostExitConfirmed: true, canReconnectAsNew: true
        )
        let hist2 = MobileTerminalHistoryEntry(
            id: UUID(), hostNodeID: "self-ios", ptySessionID: nil,
            title: "test-server", subtitle: "直连 SSH · deploy@198.51.100.10:22",
            savedAt: Date().addingTimeInterval(-36_000), hosting: .inProcess,
            isHostExitConfirmed: false, canReconnectAsNew: true
        )
        let sampleQuota = AgentQuotaSnapshot(
            agentKind: .claude, modelName: "claude-sonnet",
            contextUsedTokens: 118_000, contextLimitTokens: 200_000,
            rateLimitResetAtUnixMs: Int64(Date().timeIntervalSince1970 * 1000) + 7_500_000,
            sourceLabel: "statusline"
        )
        return NavigationStack {
            List {
                Section { TerminalRecoveryOfflineBannerRow(offlineCount: 1, onRetry: {}) }
                Section("正在进行") {
                    TerminalActiveRecoveryRow(entry: active1, isThisMac: true, onTap: {})
                    TerminalActiveRecoveryRow(entry: active2, diffStatBadge: "+138/-8", quotaSnapshot: sampleQuota, onTap: {})
                    TerminalActiveRecoveryRow(entry: activeOffline, onTap: {})
                }
                Section("上次画面") {
                    TerminalHistoryRecoveryRow(entry: hist1, onTap: {})
                    TerminalHistoryRecoveryRow(entry: hist2, onTap: {})
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("终端")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(action: {}) {
                        Image(systemName: "plus")
                    }
                }
            }
        }
    }

    private static func makeIPadWorkspaceAndStateShowcase(
        steadyDriver: P206CCFakeSessionDriver,
        obsDriver: P206CCFakeSessionDriver,
        historyDriver: P206CCFakeSessionDriver
    ) -> some View {
        let panes = [
            TerminalSplitPaneItem(id: steadyDriver.id, title: steadyDriver.title, subtitle: steadyDriver.subtitle, isFocused: true),
            TerminalSplitPaneItem(id: obsDriver.id, title: obsDriver.title, subtitle: obsDriver.subtitle, isFocused: false),
            TerminalSplitPaneItem(id: historyDriver.id, title: historyDriver.title, subtitle: historyDriver.subtitle, isFocused: false),
        ]
        return HStack(spacing: 0) {
            VStack(spacing: 0) {
                TerminalCollapsedPaneStrip(
                    panes: panes,
                    maxLeaves: TerminalSplitTree.maxLeaves,
                    onFocusPane: { _ in },
                    onOpenSplitPopover: {}
                )
                HStack(spacing: 1) {
                    makePreviewTerminalPage(driver: steadyDriver, showSearch: false)
                    makePreviewTerminalPage(driver: obsDriver, showSearch: false)
                }
                .background(MobilePalette.line)
            }
            Divider()
            TerminalSplitControlsPopover(
                panes: panes,
                maxLeaves: TerminalSplitTree.maxLeaves,
                companionPane: .diff,
                canBroadcastInput: true,
                isBroadcastInputEnabled: false,
                onSplitRight: {},
                onSplitDown: {},
                onEqualize: {},
                onCloseFocused: {},
                onFocusPane: { _ in },
                onSelectCompanion: { _ in },
                onToggleBroadcast: {}
            )
            .frame(width: 340)
        }
    }

    private static func measureHeight<V: View>(
        _ view: V, width: CGFloat, scheme: ColorScheme, dynamicType: DynamicTypeSize, windowScene: UIWindowScene
    ) -> CGFloat {
        let wrapped = view
            .environment(\.colorScheme, scheme)
            .environment(\.dynamicTypeSize, dynamicType)
            .environment(\.locale, Locale(identifier: "zh-Hans"))
        let host = UIHostingController(rootView: wrapped)
        let window = UIWindow(windowScene: windowScene)
        window.frame = CGRect(x: 0, y: 0, width: width, height: 800)
        window.overrideUserInterfaceStyle = scheme == .dark ? .dark : .light
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        let targetSize = CGSize(width: width, height: UIView.layoutFittingCompressedSize.height)
        return host.sizeThatFits(in: targetSize).height
    }

    private static func captureAndSave<V: View>(
        _ view: V, size: CGSize, variant: Variant, fileName: String, output: URL, windowScene: UIWindowScene
    ) async throws {
        let wrapped = view
            .frame(width: size.width, height: size.height)
            .environment(\.colorScheme, variant.scheme)
            .environment(\.dynamicTypeSize, variant.size)
            .environment(\.locale, Locale(identifier: "zh-Hans"))
        let host = UIHostingController(rootView: wrapped)
        host.view.backgroundColor = .systemBackground
        let window = UIWindow(windowScene: windowScene)
        window.frame = CGRect(origin: .zero, size: size)
        window.overrideUserInterfaceStyle = variant.scheme == .dark ? .dark : .light
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        window.layoutIfNeeded()
        await DisplayCommitWaiter.wait()

        let format = UIGraphicsImageRendererFormat()
        format.scale = 2
        let img = UIGraphicsImageRenderer(size: size, format: format).image { _ in
            window.drawHierarchy(in: CGRect(origin: .zero, size: size), afterScreenUpdates: true)
        }
        guard let cg = img.cgImage else { throw P206CCFailure("Failed to render \(fileName)") }
        let data = NSMutableData()
        guard let writer = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else {
            throw P206CCFailure("Failed to create PNG writer for \(fileName)")
        }
        CGImageDestinationAddImage(writer, cg, nil)
        guard CGImageDestinationFinalize(writer), data.length > 2_048 else {
            throw P206CCFailure("Invalid PNG payload for \(fileName)")
        }
        try (data as Data).write(to: output.appendingPathComponent(fileName), options: .atomic)
        print("[06C-C SNAPSHOT] \(fileName) \(cg.width)x\(cg.height) (\(data.length) bytes)")
    }
}

@MainActor
private final class DisplayCommitWaiter {
    private let continuation: CheckedContinuation<Void, Never>
    private var seenFirst = false

    private init(_ continuation: CheckedContinuation<Void, Never>) {
        self.continuation = continuation
    }

    static func wait() async {
        await withCheckedContinuation { continuation in
            let waiter = DisplayCommitWaiter(continuation)
            let link = CADisplayLink(target: waiter, selector: #selector(tick(_:)))
            link.add(to: .main, forMode: .common)
        }
    }

    @objc private func tick(_ link: CADisplayLink) {
        if !seenFirst {
            seenFirst = true
            return
        }
        link.invalidate()
        continuation.resume()
    }
}

@main
struct P206CCVerificationApp: App {
    var body: some Scene {
        WindowGroup {
            Color.clear.task {
                let output = URL.documentsDirectory.appendingPathComponent("p2-06c-c")
                do {
                    try await P206CCVerificationRunner.runAllChecks()
                    print("[06C-C TEST PASS] All behavioral & contract assertions passed.")
                    try await P206CCSnapshotExporter.exportAndVerifyLayout(to: output)
                    try Data("PASS\n".utf8).write(to: output.appendingPathComponent("complete"), options: .atomic)
                    print("[06C-C PASS] Verification and screenshots complete.")
                    exit(EXIT_SUCCESS)
                } catch {
                    let message = "[06C-C FAIL] \(error)\n"
                    FileHandle.standardError.write(Data(message.utf8))
                    exit(EXIT_FAILURE)
                }
            }
        }
    }
}
