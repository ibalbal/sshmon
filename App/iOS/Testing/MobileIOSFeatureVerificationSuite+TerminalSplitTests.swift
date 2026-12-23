import SSHMonShared
#if DEBUG
import Foundation
import Observation
import SSHMonCore
import SwiftTerm
import SwiftUI
import UIKit

extension MobileIOSFeatureVerificationSuite {
    private static func makeSplitAppearanceStore(tag: String) throws -> TerminalAppearanceStore {
        TerminalAppearanceStore(defaults: try TerminalAppearanceStore.makeIsolatedDefaults(suiteName: "com.airtty.ios.test.\(tag).\(UUID().uuidString)"))
    }

    private static func makeSplitTestStore(
        maxLeaves: Int = TerminalSplitTree.maxLeaves,
        deliverBroadcastInput: @escaping @MainActor (MobileTerminalSessionController, TerminalInput) -> Void = { $0.send($1) }
    ) throws -> (store: TerminalStore, cpDir: URL) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("airtty-split-\(UUID().uuidString)", isDirectory: true)
        let store = TerminalStore(
            appearanceStore: try makeSplitAppearanceStore(tag: "split"),
            windowRenderProvider: MobileTerminalWindowRenderRegistry(),
            checkpoints: TerminalCheckpointStore(directory: dir),
            layoutStore: TerminalWorkspaceLayoutStore(directoryURL: dir.appendingPathComponent("layout", isDirectory: true)),
            maxTerminalLeaves: maxLeaves,
            deliverBroadcastInput: deliverBroadcastInput
        )
        return (store, dir)
    }

    private static func makeSplitTestModel() throws -> (model: MobileAppModel, cpDir: URL) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("airtty-split-model-\(UUID().uuidString)", isDirectory: true)
        let model = MobileAppModel(
            autoBootstrap: false,
            terminalAppearanceStore: try makeSplitAppearanceStore(tag: "splitModel"),
            terminalCheckpointStore: TerminalCheckpointStore(directory: dir),
            terminalLayoutStore: TerminalWorkspaceLayoutStore(directoryURL: dir.appendingPathComponent("layout", isDirectory: true))
        )
        return (model, dir)
    }

    private static func makeSplitSession(
        title: String,
        target: AirTTYConnectionTarget? = nil,
        store: TerminalStore,
        linkKind: MobileTerminalSessionController.PreviewLinkKind = .connected
    ) -> (ctrl: MobileTerminalSessionController, view: MobileTerminalView) {
        let tv = MobileTerminalView(frame: .zero, windowRenderProvider: store.windowRenderProvider)
        let ctrl = MobileTerminalSessionController.makePreviewSession(
            title: title, target: target, linkKind: linkKind,
            hostView: tv, appearanceStore: store.appearanceStore, checkpoints: store.checkpoints
        )
        return (ctrl, tv)
    }

    private static func activeWindowScene() throws -> UIWindowScene {
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else {
            throw TestFailure("No UIWindowScene")
        }
        return scene
    }

    private static func makeHostedView<Content: View>(
        _ content: Content, model: MobileAppModel, forcedSize: CGSize? = nil, regularWidth: Bool = true
    ) throws -> UIWindow {
        let window = UIWindow(windowScene: try activeWindowScene())
        let rootView = content.environment(model.terminalStore).environment(model).environment(model.authStore)
            .environment(model.fleetStore).environment(model.alertStore).environment(model.cockpitStore)
            .environment(model.orchestrationStore).environment(model.ecosystemStore)
            .environment(\.horizontalSizeClass, regularWidth ? .regular : .compact).preferredColorScheme(.dark)
        window.rootViewController = forcedSize.map { UIHostingController(rootView: rootView.frame(width: $0.width, height: $0.height)) } ?? UIHostingController(rootView: rootView)
        window.makeKeyAndVisible(); pumpLayout(window); return window
    }

    private static func makeHostedWorkspace(model: MobileAppModel, forcedSize: CGSize? = nil, regularWidth: Bool = true) throws -> UIWindow {
        try makeHostedView(MobileFullScreenTerminalView(), model: model, forcedSize: forcedSize, regularWidth: regularWidth)
    }

    private static func pumpLayout(_ window: UIWindow, duration: TimeInterval = 0.08) {
        window.setNeedsLayout(); window.layoutIfNeeded()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: duration))
        window.setNeedsLayout(); window.layoutIfNeeded()
    }

    private static func activeFirstResponder(in view: UIView) -> UIView? {
        if view.isFirstResponder { return view }
        for sub in view.subviews { if let found = activeFirstResponder(in: sub) { return found } }
        return nil
    }

    private static func hasSubview<T: UIView>(of type: T.Type, in view: UIView) -> Bool {
        view is T || view.subviews.contains { hasSubview(of: type, in: $0) }
    }

    private static func navBarTitle(in view: UIView, within rect: CGRect, window: UIWindow) -> String? {
        if let bar = view as? UINavigationBar, view.convert(view.bounds, to: window).intersects(rect), let title = bar.topItem?.title { return title }
        for sub in view.subviews { if let found = navBarTitle(in: sub, within: rect, window: window) { return found } }
        return nil
    }

    private static func renderPNG(_ window: UIWindow, crop: CGRect) throws -> Data {
        let format = UIGraphicsImageRendererFormat(); format.scale = 1
        let image = UIGraphicsImageRenderer(bounds: crop, format: format).image { _ in window.drawHierarchy(in: window.bounds, afterScreenUpdates: true) }
        guard let png = image.pngData(), !png.isEmpty else { throw TestFailure("Failed to render companion snapshot") }
        return png
    }

    private static func presentStore(_ store: TerminalStore, size: CGSize = CGSize(width: 1024, height: 768), compact: Bool = false) {
        store.isPresentingWorkspace = true; store.updateWorkspaceViewport(size: size, isCompactWidth: compact)
    }

    static func runTerminalSplitChecks(checkAsync: (String, @MainActor () async throws -> Void) async -> Void) async {
        await checkAsync("P2-06A A1: Empty workspace, unified registration, dedup, invalid target, and last detach have no fake leaves") {
            let (store, dir) = try makeSplitTestStore(); defer { MobileTerminalSessionControllerTests.removeTempDirectory(dir) }
            let bogusID = UUID(); store.selectedSessionID = bogusID
            guard store.splitTree == nil, store.selectedSessionID == nil, store.activeSession == nil,
                  store.splitLeafIDs.isEmpty, store.visibleSessionIDs.isEmpty, store.splitMode == .single,
                  !store.selectSession(bogusID), !store.focusSession(id: bogusID),
                  !store.openSessionInSplit(bogusID), !store.openSessionInRightSplit(bogusID) else { throw TestFailure("Empty store created fake leaves") }
            let (s1, _) = makeSplitSession(title: "prod-01", store: store)
            guard store.registerSession(s1), !store.registerSession(s1), store.sessions.count == 1,
                  s1.workspaceDelegate === store,
                  store.splitTree == TerminalSplitTree(leaf: s1.id), store.selectedSessionID == s1.id, store.activeSession === s1 else {
                throw TestFailure("registerSession did not deduplicate, wire workspaceDelegate, and initialize splitTree")
            }
            store.selectedSessionID = UUID()
            guard !store.splitSession(s1.id, axis: .horizontal, inserting: s1.id), store.splitNewSession(from: s1.id, makeSession: { s1 }) == nil,
                  store.openSessionInSplit(s1.id), store.selectedSessionID == s1.id, store.splitLeafIDs == [s1.id], store.sessions.count == 1,
                  !store.splitSession(UUID(), inserting: s1.id), !store.splitSession(s1.id, inserting: UUID()) else { throw TestFailure("Duplicate or invalid split mutated store") }
            presentStore(store)
            _ = await store.detachSession(id: s1.id)
            guard store.sessions.isEmpty, store.splitTree == nil, store.selectedSessionID == nil,
                  !store.isPresentingWorkspace, !store.isBroadcastInputEnabled, store.visibleSessionIDs.isEmpty else {
                throw TestFailure("Detaching last session did not exit workspace and clear tree")
            }
        }

        await checkAsync("P2-06A A2: Dual-pane UI right-split hides already-visible leaves and caps at 2 while model supports multi-pane") {
            let (store, dir) = try makeSplitTestStore(); defer { MobileTerminalSessionControllerTests.removeTempDirectory(dir) }
            let hostA = UUID(), hostB = UUID()
            let (s1, _) = makeSplitSession(title: "prod-01", target: .init(serverID: hostA.uuidString, host: "198.51.100.10", port: 22, username: "deploy"), store: store)
            let (s2, _) = makeSplitSession(title: "mysql-01", target: .init(serverID: hostB.uuidString, host: "198.51.100.11", port: 22, username: "dba"), store: store)
            let (s3, _) = makeSplitSession(title: "staging", store: store)
            store.registerSessions([s1, s2, s3], selecting: s1.id)
            guard store.splitLeafIDs == [s1.id], !store.canOpenInRightSplit(s1.id),
                  store.openSessionInRightSplit(s2.id), store.splitLeafIDs == [s1.id, s2.id], store.selectedSessionID == s2.id,
                  !store.canOpenInRightSplit(s1.id), !store.canOpenInRightSplit(s2.id), store.canOpenInRightSplit(s3.id),
                  !store.openSessionInRightSplit(s1.id), store.splitLeafIDs == [s1.id, s2.id], store.selectedSessionID == s2.id,
                  case let .split(dualID, .horizontal, _, _, _) = store.splitTree?.root else {
                throw TestFailure("Dual-pane right split initialization or already-visible leaf guard failed")
            }
            store.setSplitRatio(0.38, splitID: dualID)
            guard store.openSessionInRightSplit(s3.id), store.splitLeafIDs == [s1.id, s3.id], store.selectedSessionID == s3.id,
                  case let .split(keptID, .horizontal, _, _, keptRatio) = store.splitTree?.root,
                  keptID == dualID, abs(keptRatio - 0.38) < 1e-9 else { throw TestFailure("Right split did not cap at 2 or preserve ratio") }
            let sameHost = store.splitNewSession(from: s1.id, axis: .vertical) {
                makeSplitSession(title: "prod-01 #2", target: .init(serverID: hostA.uuidString, host: "198.51.100.10", port: 22, username: "deploy"), store: store).ctrl
            }
            let crossHost = store.splitNewSession(from: s3.id, axis: .horizontal) {
                makeSplitSession(title: "worker-01", target: .init(serverID: UUID().uuidString, host: "198.51.100.12", port: 22, username: "ops"), store: store).ctrl
            }
            guard sameHost != nil, crossHost != nil, store.splitLeafIDs.count == 4, Set(store.splitLeafIDs).count == 4,
                  !store.splitLeafIDs.contains(s2.id), store.openSessionForHost(hostA, resolvedTarget: nil, presentImmediately: false),
                  store.selectedSessionID == s1.id, store.splitLeafIDs.count == 4 else { throw TestFailure("Multi-pane split or reuse failed") }
            for s in store.sessions { await s.detach() }
        }

        await checkAsync("P2-06A A2-LeftFocus: Right-split replacement from left-focused dual pane results in [A, C*] with focus on C") {
            let (store, dir) = try makeSplitTestStore(); defer { MobileTerminalSessionControllerTests.removeTempDirectory(dir) }
            let sA = makeSplitSession(title: "pane-a", store: store).ctrl
            let sB = makeSplitSession(title: "pane-b", store: store).ctrl
            let sC = makeSplitSession(title: "tab-c", store: store).ctrl
            var handoffs: [UUID?] = []; store.onActiveSessionHandoff = { _, next in handoffs.append(next?.id) }
            store.registerSessions([sA, sB, sC], selecting: sA.id)
            guard store.openSessionInRightSplit(sB.id), case let .split(dualID, .horizontal, _, _, _) = store.splitTree?.root else { throw TestFailure("Dual split setup failed") }
            store.setSplitRatio(0.42, splitID: dualID); guard store.focusSession(id: sA.id), store.selectedSessionID == sA.id else { throw TestFailure("Left focus setup failed") }
            handoffs.removeAll()
            guard store.openSessionInRightSplit(sC.id), store.splitLeafIDs == [sA.id, sC.id],
                  store.splitTree?.focused == sC.id, store.selectedSessionID == sC.id, store.activeSession === sC, handoffs == [sC.id],
                  case let .split(keptID, .horizontal, _, _, keptRatio) = store.splitTree?.root, keptID == dualID, abs(keptRatio - 0.42) < 1e-9 else {
                throw TestFailure("Left-focused right-split mismatch")
            }
            for s in store.sessions { await s.detach() }
        }

        await checkAsync("P2-06A A3: Device leaf caps reject without extra sessions and nested 8-leaf replacement preserves topology") {
            let expectedCap = UIDevice.current.userInterfaceIdiom == .pad ? TerminalSplitTree.maxLeaves : 2
            guard TerminalStore(
                appearanceStore: try makeSplitAppearanceStore(tag: "a3cap"),
                windowRenderProvider: MobileTerminalWindowRenderRegistry(),
                checkpoints: TerminalCheckpointStore(directory: AirTTYDataRoot.memory().paths.file("checkpoints")),
                layoutStore: TerminalWorkspaceLayoutStore(directoryURL: AirTTYDataRoot.memory().paths.file("layout"))
            ).maxTerminalLeaves == expectedCap else {
                throw TestFailure("Default maxTerminalLeaves mismatch")
            }
            let (ipadStore, d1) = try makeSplitTestStore(); defer { MobileTerminalSessionControllerTests.removeTempDirectory(d1) }
            let list = (1...9).map { makeSplitSession(title: "ipad-\($0)", store: ipadStore).ctrl }
            ipadStore.registerSessions(list, selecting: list[0].id)
            guard ipadStore.splitSession(list[0].id, axis: .horizontal, inserting: list[1].id), ipadStore.splitSession(list[1].id, axis: .vertical, inserting: list[2].id),
                  ipadStore.splitSession(list[2].id, axis: .horizontal, inserting: list[3].id), ipadStore.splitSession(list[3].id, axis: .vertical, inserting: list[4].id),
                  ipadStore.splitSession(list[1].id, axis: .horizontal, inserting: list[5].id), ipadStore.splitSession(list[5].id, axis: .vertical, inserting: list[6].id),
                  ipadStore.splitSession(list[4].id, axis: .horizontal, inserting: list[7].id), ipadStore.splitLeafIDs.count == 8, !ipadStore.canSplitTerminal,
                  case let .split(rootID, .horizontal, .leaf(rootFirst), .split(rightID, .vertical, .split(upperID, .horizontal, _, _, _), _, _), _) = ipadStore.splitTree?.root,
                  rootFirst == list[0].id else { throw TestFailure("Failed to construct nested 8-leaf iPad tree") }
            ipadStore.setSplitRatio(0.30, splitID: rootID); ipadStore.setSplitRatio(0.70, splitID: rightID); ipadStore.setSplitRatio(0.25, splitID: upperID)
            guard let beforeRoot = ipadStore.splitTree?.root else { throw TestFailure("Missing root before replace") }
            var factoryCalls = 0
            guard ipadStore.splitNewSession(makeSession: { factoryCalls += 1; return makeSplitSession(title: "ipad-10", store: ipadStore).ctrl }) == nil,
                  ipadStore.duplicateSessionIntoSplit(list[0]) == nil, !ipadStore.openSessionInSplit(list[8].id),
                  factoryCalls == 0, ipadStore.splitLeafIDs.count == 8, ipadStore.sessions.count == 9 else {
                throw TestFailure("iPad 9th split was not rejected before session creation")
            }
            guard ipadStore.focusSession(id: list[0].id), ipadStore.selectSession(list[8].id),
                  let afterRoot = ipadStore.splitTree?.root else { throw TestFailure("Full 8-leaf replace returned false") }
            func matchesReplaced(_ lhs: TerminalSplitTree.Node, _ rhs: TerminalSplitTree.Node) -> Bool {
                switch (lhs, rhs) {
                case let (.leaf(a), .leaf(b)): return (a == list[0].id ? list[8].id : a) == b
                case let (.split(idA, axA, fA, sA, rA), .split(idB, axB, fB, sB, rB)): return idA == idB && axA == axB && abs(rA - rB) < 1e-9 && matchesReplaced(fA, fB) && matchesReplaced(sA, sB)
                default: return false
                }
            }
            guard matchesReplaced(beforeRoot, afterRoot), ipadStore.selectedSessionID == list[8].id else {
                throw TestFailure("Nested full-tree replacement did not preserve exact topology and ratios")
            }
            let (iphoneStore, d2) = try makeSplitTestStore(maxLeaves: 2); defer { MobileTerminalSessionControllerTests.removeTempDirectory(d2) }
            let phone1 = makeSplitSession(title: "iphone-1", store: iphoneStore).ctrl, phoneExtra = makeSplitSession(title: "iphone-extra", store: iphoneStore).ctrl
            iphoneStore.registerSession(phone1)
            guard iphoneStore.splitNewSession(makeSession: { makeSplitSession(title: "iphone-2", store: iphoneStore).ctrl }) != nil,
                  iphoneStore.splitLeafIDs.count == 2, !iphoneStore.canSplitTerminal else { throw TestFailure("iPhone 2nd leaf failed") }
            var phoneFactory = 0; iphoneStore.registerSession(phoneExtra, select: false)
            guard iphoneStore.splitNewSession(makeSession: { phoneFactory += 1; return makeSplitSession(title: "iphone-3", store: iphoneStore).ctrl }) == nil,
                  iphoneStore.duplicateSessionIntoSplit(phone1) == nil, !iphoneStore.openSessionInSplit(phoneExtra.id),
                  phoneFactory == 0, iphoneStore.splitLeafIDs.count == 2, iphoneStore.sessions.count == 3 else {
                throw TestFailure("iPhone 3rd split was not rejected before session creation")
            }
            for s in ipadStore.sessions { await s.detach() }
            for s in iphoneStore.sessions { await s.detach() }
        }

        await checkAsync("P2-06A A4: Nested layout, single-divider ratio reset, equalize, and detach focus follow shared tree") {
            let (store, dir) = try makeSplitTestStore(); defer { MobileTerminalSessionControllerTests.removeTempDirectory(dir) }
            let s1 = makeSplitSession(title: "pane-a", store: store).ctrl, s2 = makeSplitSession(title: "pane-b", store: store).ctrl
            let s3 = makeSplitSession(title: "pane-c", store: store).ctrl, sBg = makeSplitSession(title: "bg-tab", store: store).ctrl
            store.registerSessions([s1, s2, s3, sBg], selecting: s1.id)
            guard store.splitSession(s1.id, axis: .horizontal, inserting: s2.id), store.splitSession(s2.id, axis: .vertical, inserting: s3.id),
                  case let .split(rootID, .horizontal, _, .split(childID, .vertical, _, _, _), _) = store.splitTree?.root else {
                throw TestFailure("Nested H+V tree structure mismatch")
            }
            store.setSplitRatio(0.02, splitID: rootID); store.setSplitRatio(0.98, splitID: childID)
            guard case let .split(_, _, _, .split(_, _, _, _, rCC), rRC) = store.splitTree?.root,
                  abs(rRC - 0.1) < 1e-9, abs(rCC - 0.9) < 1e-9 else { throw TestFailure("Ratio clamping failed") }
            store.resetSplitRatio(splitID: childID)
            guard case let .split(_, _, _, .split(_, _, _, _, rCR), rRK) = store.splitTree?.root,
                  abs(rCR - 0.5) < 1e-9, abs(rRK - 0.1) < 1e-9 else { throw TestFailure("Single-divider reset failed") }
            store.equalizeSplits()
            guard case let .split(_, _, _, .split(_, _, _, _, rCE), rRE) = store.splitTree?.root,
                  abs(rCE - 0.5) < 1e-9, abs(rRE - 0.5) < 1e-9,
                  store.neighborSessionID(of: s2.id, direction: .down) == s3.id,
                  store.neighborSessionID(of: s3.id, direction: .up) == s2.id,
                  store.neighborSessionID(of: s2.id, direction: .left) == s1.id else { throw TestFailure("Equalize or neighbor mismatch") }
            store.focusSession(id: s1.id); _ = await store.detachSession(id: s3.id)
            guard store.splitLeafIDs == [s1.id, s2.id], store.selectedSessionID == s2.id else { throw TestFailure("Non-focused detach focus mismatch") }
            store.focusSession(id: s1.id); _ = await store.detachSession(id: s1.id)
            guard store.splitLeafIDs == [s2.id], store.selectedSessionID == s2.id else { throw TestFailure("Primary detach failed") }
            _ = await store.detachSession(id: s2.id)
            guard store.splitLeafIDs == [sBg.id], store.selectedSessionID == sBg.id else { throw TestFailure("Last leaf detach did not recover background tab") }
            _ = await store.detachSession(id: sBg.id)
        }

        await checkAsync("P2-06A A5: Input target, focus switching, Cmd+W routing & first-responder handoff stay unified") {
            let (model, dir) = try makeSplitTestModel(); defer { MobileTerminalSessionControllerTests.removeTempDirectory(dir) }
            let store = model.terminalStore
            let (s1, tv1) = makeSplitSession(title: "one", store: store)
            let (s2, tv2) = makeSplitSession(title: "two", store: store)
            let (s3, tv3) = makeSplitSession(title: "three", store: store)
            store.registerSessions([s1, s2, s3], selecting: s1.id)
            guard store.openSessionInRightSplit(s2.id), case let .split(rootID, _, _, _, _) = store.splitTree?.root else { throw TestFailure("Dual split failed") }
            store.setSplitRatio(0.35, splitID: rootID); store.focusSession(id: s1.id); store.isPresentingWorkspace = true
            let window = try makeHostedWorkspace(model: model); defer { window.isHidden = true }

            guard activeFirstResponder(in: window) === tv1 else { throw TestFailure("Coordinator did not focus initial s1") }
            store.session(s1, didTriggerWorkspaceShortcut: .selectTab(2)); pumpLayout(window)
            guard store.selectedSessionID == s2.id, store.splitLeafIDs == [s1.id, s2.id],
                  activeFirstResponder(in: window) === tv2 else { throw TestFailure("Cmd+2 responder handoff failed") }

            store.selectedSessionID = s3.id; pumpLayout(window)
            guard store.splitLeafIDs == [s1.id, s3.id], store.selectedSessionID == s3.id,
                  case let .split(preservedID, _, _, _, preservedRatio) = store.splitTree?.root,
                  preservedID == rootID, abs(preservedRatio - 0.35) < 1e-9,
                  activeFirstResponder(in: window) === tv3 else { throw TestFailure("Tab replace s3 responder handoff failed") }

            // Cmd+W MUST route through onRequestCloseSession confirmation hook, NEVER bypassing confirmation!
            var requestedCloseIDs: [UUID] = []
            store.onRequestCloseSession = { requestedCloseIDs.append($0) }
            store.session(s3, didTriggerWorkspaceShortcut: .closeTab)
            guard requestedCloseIDs == [s3.id], store.sessions.contains(where: { $0.id == s3.id }) else {
                throw TestFailure("Cmd+W must invoke onRequestCloseSession without unguarded direct close")
            }
            _ = await store.detachSession(id: s3.id); pumpLayout(window)
            guard store.selectedSessionID == s1.id, activeFirstResponder(in: window) === tv1 else {
                throw TestFailure("Detach handoff to s1 failed")
            }
            for s in store.sessions { await s.detach() }
        }

        await checkAsync("P2-06A A6: Broadcast actual send counts exclude sender, read-only, zero-width, compact, companion, and dismissed") {
            var delivered: [(UUID, TerminalInput)] = []
            let (store, d1) = try makeSplitTestStore { target, input in delivered.append((target.id, input)); target.send(input) }
            defer { MobileTerminalSessionControllerTests.removeTempDirectory(d1) }
            let (s1, tv1) = makeSplitSession(title: "b-1", store: store)
            let (s2, tv2) = makeSplitSession(title: "b-2", store: store)
            let (s3, _) = makeSplitSession(title: "b-3", store: store)
            let (sHidden, _) = makeSplitSession(title: "b-hidden", store: store)
            store.registerSessions([s1, s2, s3, sHidden], selecting: s1.id)
            try await MobileTerminalSessionControllerTests.waitUntil(description: "broadcast sessions writable") {
                s1.state.canWrite && s2.state.canWrite && s3.state.canWrite
            }
            presentStore(store, size: CGSize(width: 1024, height: 768))

            store.setBroadcastInputEnabled(true); tv1.insertText("single\n")
            guard !store.isBroadcastInputEnabled, delivered.isEmpty else { throw TestFailure("Single pane allowed broadcast") }
            guard store.openSessionInSplit(s2.id), store.openSessionInSplit(s3.id) else { throw TestFailure("3-pane split failed") }
            tv1.insertText("off\n"); guard delivered.isEmpty else { throw TestFailure("Broadcast OFF performed sends") }

            store.toggleBroadcastInput(); tv1.insertText("hello\n")
            guard store.isBroadcastInputEnabled, delivered.count == 2,
                  delivered.map(\.0) == [s2.id, s3.id], delivered.allSatisfy({ $0.1 == .text("hello\n") }) else {
                throw TestFailure("Broadcast ON mismatch: \(delivered)")
            }
            delivered.removeAll()
            s2.shareCollabID = "ro-share"; s2.shareCollabPolicy = ShareCollabPolicy(shareId: "ro-share", mode: .readonlySpectate)
            tv1.insertText("w\n"); tv2.insertText("ro\n")
            guard delivered.count == 1, delivered[0].0 == s3.id else { throw TestFailure("Read-only exclusion mismatch") }

            delivered.removeAll(); store.setCompactWidth(true); tv1.insertText("c\n")
            store.setCompactWidth(false); tv1.insertText("r\n")
            guard !store.isBroadcastInputEnabled, delivered.isEmpty else { throw TestFailure("Compact->Regular auto-restored broadcast") }

            store.toggleBroadcastInput(); store.isPresentingWorkspace = false; tv1.insertText("d\n")
            guard !store.isBroadcastInputEnabled, store.visibleSessionIDs.isEmpty, delivered.isEmpty else { throw TestFailure("Dismissed kept broadcast") }
            presentStore(store, size: CGSize(width: 1024, height: 768)); tv1.insertText("re\n")
            guard !store.isBroadcastInputEnabled, delivered.isEmpty else { throw TestFailure("Re-presenting auto-restored broadcast") }

            store.toggleBroadcastInput(); store.setCompanionPane(.diff); tv1.insertText("comp\n")
            guard !store.isBroadcastInputEnabled, delivered.isEmpty else { throw TestFailure("Companion mode kept broadcast") }

            var zeroDelivered: [(UUID, TerminalInput)] = []
            let (narrowStore, d2) = try makeSplitTestStore { target, input in zeroDelivered.append((target.id, input)); target.send(input) }
            defer { MobileTerminalSessionControllerTests.removeTempDirectory(d2) }
            let chainPairs = (1...8).map { makeSplitSession(title: "z-\($0)", store: narrowStore) }
            let chain = chainPairs.map(\.ctrl)
            narrowStore.registerSessions(chain, selecting: chain[0].id)
            for idx in 1..<8 { guard narrowStore.splitSession(chain[idx - 1].id, axis: .horizontal, inserting: chain[idx].id) else { throw TestFailure("Chain split failed") } }
            try await MobileTerminalSessionControllerTests.waitUntil(description: "chain writable") { chain[0].state.canWrite && chain[1].state.canWrite && chain[2].state.canWrite }
            presentStore(narrowStore, size: CGSize(width: 768, height: 1024)); narrowStore.toggleBroadcastInput()
            chainPairs[0].view.insertText("vis\n"); chainPairs[7].view.insertText("col\n")
            guard narrowStore.visibleSessionIDs == [chain[0].id, chain[1].id, chain[2].id],
                  zeroDelivered.count == 2, zeroDelivered.map(\.0) == [chain[1].id, chain[2].id] else { throw TestFailure("Zero-width leaf received broadcast") }

            for s in store.sessions { await s.detach() }
            for s in narrowStore.sessions { await s.detach() }
        }

        await checkAsync("P2-06A A7 & A8: Companions, notification suppression, and session-isolated temporary zoom") {
            let (model, dir) = try makeSplitTestModel(); defer { MobileTerminalSessionControllerTests.removeTempDirectory(dir) }
            let store = model.terminalStore
            let servers = [
                ServerDefinition(id: FleetStore.demoIDs[0], name: "prod-01", host: "198.51.100.10", port: 22, username: "deploy", authentication: .password, privateKeyPath: "", usesSSHConfig: false, connectionTimeoutSeconds: 20),
                ServerDefinition(id: FleetStore.demoIDs[1], name: "mysql-01", host: "198.51.100.11", port: 22, username: "dba", authentication: .password, privateKeyPath: "", usesSSHConfig: false, connectionTimeoutSeconds: 20),
            ]
            model.fleetStore.configureForPreview(cloudHosts: FleetStore.demoFleetSnapshots(), localServers: servers, isDemoMode: false, hasCompletedInitialPoll: true, lastPollAt: Date())
            let (s1, tv1) = makeSplitSession(title: "prod-01", target: .init(serverID: FleetStore.demoIDs[0].uuidString, host: "sftp.example.invalid", port: 22, username: "deploy"), store: store)
            let (s2, _) = makeSplitSession(title: "mysql-01", target: .init(serverID: FleetStore.demoIDs[1].uuidString, host: "mysql.example.invalid", port: 22, username: "dba"), store: store)
            let (s3, _) = makeSplitSession(title: "staging", store: store)
            store.registerSessions([s1, s2, s3], selecting: s1.id)
            try await MobileTerminalSessionControllerTests.waitUntil(description: "a7 sessions connected") {
                s1.isConnectedAndControlConfirmed && s2.isConnectedAndControlConfirmed
            }
            guard store.openSessionInRightSplit(s2.id), store.focusSession(id: s1.id) else { throw TestFailure("Dual split failed") }
            store.isPresentingWorkspace = true
            let window = try makeHostedWorkspace(model: model); defer { window.isHidden = true }

            store.setWorkspaceMode(.telemetryAndTerminal); pumpLayout(window)
            let f50 = tv1.convert(tv1.bounds, to: window)
            let compArea = CGRect(x: 0, y: f50.minY, width: max(1, f50.minX - 10), height: f50.height)
            let teleS1PNG = try renderPNG(window, crop: compArea)
            guard store.companionPane == .telemetry, store.splitLeafIDs == [s1.id], f50.minX > 100 else { throw TestFailure("Telemetry companion failed layout") }
            _ = store.selectSession(s2.id); pumpLayout(window)
            let teleS2PNG = try renderPNG(window, crop: compArea)
            guard teleS1PNG != teleS2PNG else { throw TestFailure("Telemetry companion did not update for switched host") }

            _ = store.selectSession(s1.id); store.setWorkspaceMode(.sftpAndTerminal); pumpLayout(window)
            let fSftp = tv1.convert(tv1.bounds, to: window)
            let sftpArea = CGRect(x: 0, y: 0, width: max(1, fSftp.minX - 10), height: window.bounds.height)
            let sftpTitle1 = navBarTitle(in: window, within: sftpArea, window: window)
            guard store.companionPane == .sftp, sftpTitle1 == "SFTP · prod-01" else {
                throw TestFailure("SFTP companion title mismatch: \(String(describing: sftpTitle1))")
            }

            store.setWorkspaceMode(.sideBySideTerminals); store.setCompactWidth(false)
            presentStore(store, size: CGSize(width: 1024, height: 768))
            let coordinator = MobileLifecycleCoordinator(); coordinator.terminalStore = store; coordinator.handleSceneActiveChanged(true)
            guard coordinator.shouldSuppressNotification(for: s1.id), coordinator.shouldSuppressNotification(for: s2.id),
                  !coordinator.shouldSuppressNotification(for: s3.id) else { throw TestFailure("Split notification suppression mismatch") }

            let baseSize = s1.effectiveFontSize, versionBefore = store.appearanceStore.version
            s1.adjustFontSize(by: 1.5)
            guard abs(s1.effectiveFontSize - (baseSize + 1.5)) < 0.01, abs(s2.effectiveFontSize - baseSize) < 0.01,
                  store.appearanceStore.version == versionBefore else {
                throw TestFailure("Temporary zoom must stay isolated to s1 without mutating s2 or shared Store")
            }
            s1.resetFontSize()
            guard abs(s1.effectiveFontSize - baseSize) < 0.01 else { throw TestFailure("Reset s1 mismatch") }
            for s in store.sessions { await s.detach() }
        }
    }

    static func runTerminalSplitAsyncChecks(checkAsync: (String, @MainActor () async throws -> Void) async -> Void) async {
        await checkAsync("P2-06A A5-Host: Real terminal host never steals first responder asynchronously after focus moves") {
            let (store, dir) = try makeSplitTestStore(); defer { MobileTerminalSessionControllerTests.removeTempDirectory(dir) }
            let responderCoordinator = TerminalFirstResponderCoordinator(); responderCoordinator.store = store
            let (a, tvA) = makeSplitSession(title: "steal-a", store: store)
            let (b, tvB) = makeSplitSession(title: "steal-b", store: store)
            let stealWin = UIWindow(windowScene: try activeWindowScene()); defer { stealWin.isHidden = true }
            let hostA = UIHostingController(rootView: MobileTerminalRepresentable(session: a, responderCoordinator: responderCoordinator))
            let containerVC = UIViewController(); containerVC.addChild(hostA); containerVC.view.addSubview(hostA.view)
            hostA.view.frame = CGRect(x: 0, y: 0, width: 390, height: 300); hostA.didMove(toParent: containerVC)
            tvB.frame = CGRect(x: 0, y: 310, width: 390, height: 300); containerVC.view.addSubview(tvB)
            stealWin.rootViewController = containerVC; stealWin.makeKeyAndVisible()
            containerVC.view.layoutIfNeeded(); hostA.view.layoutIfNeeded()
            guard tvA.window === stealWin, tvB.becomeFirstResponder(), activeFirstResponder(in: stealWin) === tvB else {
                throw TestFailure("Failed to mount hostA and focus b")
            }
            await withCheckedContinuation { cont in DispatchQueue.main.async { cont.resume() } }
            guard activeFirstResponder(in: stealWin) === tvB else { throw TestFailure("Terminal host stole focus from b back to a") }
            await a.detach(); await b.detach()
        }

        await checkAsync("P2-06A A7-Ops: Diff companion review note delivers target-locked bracketed bytes strictly to designated terminal") {
            let fakeService = FakeConnectionService(); let appearance = try makeSplitAppearanceStore(tag: "a7ops")
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("airtty-a7ops-\(UUID().uuidString)", isDirectory: true)
            defer { MobileTerminalSessionControllerTests.removeTempDirectory(dir) }
            let cp = TerminalCheckpointStore(directory: dir); let registry = MobileTerminalWindowRenderRegistry()
            let t1 = AirTTYConnectionTarget(serverID: UUID().uuidString, host: "198.51.100.21", port: 22, username: "deploy")
            let t2 = AirTTYConnectionTarget(serverID: UUID().uuidString, host: "198.51.100.22", port: 22, username: "dba")
            let s1 = MobileTerminalSessionController(
                title: "prod-01", subtitle: "deploy@prod-01", serverID: nil, target: t1, credentialSource: nil,
                service: fakeService, requestSource: .foreground,
                hostView: MobileTerminalView(frame: .zero, windowRenderProvider: registry),
                appearanceStore: appearance, checkpoints: cp, checkpointing: nil
            )
            let s2 = MobileTerminalSessionController(
                title: "mysql-01", subtitle: "dba@mysql-01", serverID: nil, target: t2, credentialSource: nil,
                service: fakeService, requestSource: .foreground,
                hostView: MobileTerminalView(frame: .zero, windowRenderProvider: registry),
                appearanceStore: appearance, checkpoints: cp, checkpointing: nil
            )
            s1.start(); s2.start()
            try await MobileTerminalSessionControllerTests.waitUntil(description: "a7ops connected") {
                s1.isConnectedAndControlConfirmed && s2.isConnectedAndControlConfirmed && s1.writeTarget != nil
            }
            guard case .attached(let info1) = s1.state.link,
                  case .attached(let info2) = s2.state.link,
                  let h1 = fakeService.ptyHandles[info1.sessionID],
                  let h2 = fakeService.ptyHandles[info2.sessionID],
                  let capturedTarget = s1.writeTarget else {
                throw TestFailure("Missing handles or writeTarget")
            }
            h1.emitOutput(Data("\u{001B}[?2004h".utf8))
            try await MobileTerminalSessionControllerTests.waitUntil(description: "s1 bracketed paste enabled") {
                s1.state.modes.bracketedPasteMode
            }
            let reviewStore = MobileDiffReviewStore(workspaceID: "a7-ops", backend: .memory)
            _ = await reviewStore.load(patch: MobileDiffSampleData.sftpResumePatch)
            let path = reviewStore.document.files.first?.path ?? "file"
            guard let comment = reviewStore.addComment(filePath: path, side: .new, line: 1, body: "check line 12") else {
                throw TestFailure("Comment failed")
            }
            let sent = await reviewStore.sendOpenNotesToAgent { text in
                let res = await MobileDiffTerminalBridge.deliverResult(text, to: s1, target: capturedTarget)
                return MobileDiffTerminalBridge.agentDeliveryResult(for: res, currentLink: s1.state.link)
            }
            let written1 = String(decoding: h1.writtenData.flatMap { $0 }, as: UTF8.self)
            guard sent == 1, reviewStore.comment(id: comment.id)?.status == .sentToAgent,
                  written1.hasPrefix("\u{001B}[200~"), written1.hasSuffix("\u{001B}[201~"),
                  written1.contains("check line 12"), h2.writtenData.isEmpty else {
                throw TestFailure("Diff delivery mismatch: sent=\(sent) written1=\(written1.count)B written2=\(h2.writtenData.count)")
            }
            await s1.detach(); await s2.detach()
        }
    }
}
#endif
