#if DEBUG
import Foundation
import Observation
import SSHMonCore
import SwiftTerm
import SwiftUI
import UIKit

extension MobileIOSFeatureVerificationSuite {
    private final class ForwardingInputSpy: NSObject, MobileTerminalViewDelegate {
        weak var forwarded: MobileTerminalViewDelegate?
        var sentPayloads: [Data] = []
        var flattenedText: String { String(decoding: sentPayloads.flatMap { $0 }, as: UTF8.self) }
        @MainActor init(wrapping view: MobileTerminalView) { self.forwarded = view.mobileDelegate; super.init(); view.mobileDelegate = self }
        func mobileTerminalSend(source: MobileTerminalView, data: Data) { sentPayloads.append(data); forwarded?.mobileTerminalSend(source: source, data: data) }
        func mobileTerminalSizeChanged(source: MobileTerminalView, cols: Int, rows: Int) { forwarded?.mobileTerminalSizeChanged(source: source, cols: cols, rows: rows) }
        func mobileTerminalRequestMultilinePaste(source: MobileTerminalView, text: String, lineCount: Int) { forwarded?.mobileTerminalRequestMultilinePaste(source: source, text: text, lineCount: lineCount) }
        func mobileTerminalPerformShortcut(source: MobileTerminalView, action: MobileTerminalShortcutAction) { forwarded?.mobileTerminalPerformShortcut(source: source, action: action) }
        func mobileTerminalFontSizeChanged(source: MobileTerminalView, fontSize: CGFloat) { forwarded?.mobileTerminalFontSizeChanged(source: source, fontSize: fontSize) }
    }

    private static func makeSplitAppearanceStore(tag: String) throws -> TerminalAppearanceStore {
        TerminalAppearanceStore(defaults: try TerminalAppearanceStore.makeIsolatedDefaults(suiteName: "com.airtty.ios.test.\(tag).\(UUID().uuidString)"))
    }
    private static func makeSplitTestStore(
        maxLeaves: Int = TerminalSplitTree.maxLeaves,
        deliverInput: @escaping @MainActor (MobileTerminalSessionController, Data) -> Void = { $0.sendData($1) }
    ) throws -> TerminalStore {
        TerminalStore(appearanceStore: try makeSplitAppearanceStore(tag: "split"), maxTerminalLeaves: maxLeaves, deliverInput: deliverInput)
    }
    private static func makeSplitTestModel() throws -> MobileAppModel {
        MobileAppModel(autoBootstrap: false, terminalAppearanceStore: try makeSplitAppearanceStore(tag: "splitModel"))
    }
    private static func makeSplitSession(title: String, target: AirTTYConnectionTarget? = nil, store: TerminalStore) -> MobileTerminalSessionController {
        MobileTerminalSessionController.makePreviewSession(title: title, target: target, appearanceStore: store.appearanceStore)
    }
    private static func activeWindowScene() throws -> UIWindowScene {
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else { throw TestFailure("No UIWindowScene") }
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
        window.setNeedsLayout(); window.layoutIfNeeded(); RunLoop.main.run(until: Date(timeIntervalSinceNow: duration)); window.setNeedsLayout(); window.layoutIfNeeded()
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
    @MainActor
    private final class PhaseWaitGate {
        private var cont: CheckedContinuation<Void, Error>?
        private var timeoutWork: DispatchWorkItem?
        init(_ cont: CheckedContinuation<Void, Error>) { self.cont = cont }
        func armTimeout(seconds: Double, message: @escaping @MainActor () -> String) {
            let work = DispatchWorkItem { MainActor.assumeIsolated { self.finish(.failure(TestFailure(message()))) } }
            timeoutWork = work; DispatchQueue.main.asyncAfter(deadline: .now() + max(0.001, seconds), execute: work)
        }
        func finish(_ result: Result<Void, Error>) {
            guard let c = cont else { return }
            cont = nil; timeoutWork?.cancel(); timeoutWork = nil; c.resume(with: result)
        }
    }
    private static func waitUntilConnected(_ session: MobileTerminalSessionController, timeout: Duration = .seconds(5)) async throws {
        let clock = ContinuousClock(); let deadline = clock.now + timeout
        while true {
            switch session.phase {
            case .connected: return
            case .failed(let msg): throw TestFailure("Fixture session failed: \(msg)")
            case .exited(let code): throw TestFailure("Fixture session exited before connecting (code=\(code.map(String.init) ?? "nil"))")
            case .connecting, .reconnecting, .daemonRestarting:
                let rem = deadline - clock.now
                guard rem > .zero else { throw TestFailure("Timed out waiting for fixture session to connect (phase=\(session.phase))") }
                let secs = Double(rem.components.seconds) + Double(rem.components.attoseconds) / 1e18
                try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                    let gate = PhaseWaitGate(cont)
                    gate.armTimeout(seconds: secs) { "Timed out waiting for fixture session to connect (phase=\(session.phase))" }
                    withObservationTracking { _ = session.phase } onChange: { [weak gate] in Task { @MainActor in gate?.finish(.success(())) } }
                }
            }
        }
    }

    static func runTerminalSplitChecks(check: (String, () throws -> Void) -> Void) {
        check("P2-06A A1: Empty workspace, unified registration, dedup, invalid target, and last close have no fake leaves") {
            let store = try makeSplitTestStore(); let bogusID = UUID(); store.selectedSessionID = bogusID
            guard store.splitTree == nil, store.selectedSessionID == nil, store.activeSession == nil,
                  store.splitLeafIDs.isEmpty, store.visibleSessionIDs.isEmpty, store.splitMode == .single,
                  !store.selectSession(bogusID), !store.focusSession(id: bogusID),
                  !store.openSessionInSplit(bogusID), !store.openSessionInRightSplit(bogusID) else { throw TestFailure("Empty store created fake leaves") }
            let s1 = makeSplitSession(title: "prod-01", store: store)
            guard store.registerSession(s1), !store.registerSession(s1), store.sessions.count == 1,
                  s1.onShortcutAction != nil, s1.onBroadcastInputData != nil,
                  store.splitTree == TerminalSplitTree(leaf: s1.id), store.selectedSessionID == s1.id, store.activeSession === s1 else { throw TestFailure("registerSession did not deduplicate, wire, and initialize splitTree") }
            store.selectedSessionID = UUID()
            guard !store.splitSession(s1.id, axis: .horizontal, inserting: s1.id), store.splitNewSession(from: s1.id, makeSession: { s1 }) == nil,
                  store.openSessionInSplit(s1.id), store.selectedSessionID == s1.id, store.splitLeafIDs == [s1.id], store.sessions.count == 1,
                  !store.splitSession(UUID(), inserting: s1.id), !store.splitSession(s1.id, inserting: UUID()) else { throw TestFailure("Duplicate or invalid split mutated store") }
            presentStore(store); store.closeSession(id: s1.id)
            guard store.sessions.isEmpty, store.splitTree == nil, store.selectedSessionID == nil,
                  !store.isPresentingWorkspace, !store.isBroadcastInputEnabled, store.visibleSessionIDs.isEmpty else { throw TestFailure("Closing last session did not exit workspace and clear tree") }
        }

        check("P2-06A A2: Dual-pane UI right-split hides already-visible leaves and caps at 2 while model supports multi-pane") {
            let store = try makeSplitTestStore(); let hostA = UUID(), hostB = UUID()
            let s1 = makeSplitSession(title: "prod-01", target: .init(serverID: hostA.uuidString, host: "198.51.100.10", port: 22, username: "deploy"), store: store)
            let s2 = makeSplitSession(title: "mysql-01", target: .init(serverID: hostB.uuidString, host: "198.51.100.11", port: 22, username: "dba"), store: store)
            let s3 = makeSplitSession(title: "staging", store: store)
            store.registerSessions([s1, s2, s3], selecting: s1.id)
            guard store.splitLeafIDs == [s1.id], !store.canOpenInRightSplit(s1.id),
                  store.openSessionInRightSplit(s2.id), store.splitLeafIDs == [s1.id, s2.id], store.selectedSessionID == s2.id,
                  !store.canOpenInRightSplit(s1.id), !store.canOpenInRightSplit(s2.id), store.canOpenInRightSplit(s3.id),
                  !store.openSessionInRightSplit(s1.id), store.splitLeafIDs == [s1.id, s2.id], store.selectedSessionID == s2.id,
                  case let .split(dualID, .horizontal, _, _, _) = store.splitTree?.root else { throw TestFailure("Dual-pane right split initialization or already-visible leaf guard failed") }
            store.setSplitRatio(0.38, splitID: dualID)
            guard store.openSessionInRightSplit(s3.id), store.splitLeafIDs == [s1.id, s3.id], store.selectedSessionID == s3.id,
                  case let .split(keptID, .horizontal, _, _, keptRatio) = store.splitTree?.root,
                  keptID == dualID, abs(keptRatio - 0.38) < 1e-9 else { throw TestFailure("Right split did not cap at 2 or preserve ratio") }
            let sameHost = store.splitNewSession(from: s1.id, axis: .vertical) { makeSplitSession(title: "prod-01 #2", target: .init(serverID: hostA.uuidString, host: "198.51.100.10", port: 22, username: "deploy"), store: store) }
            let crossHost = store.splitNewSession(from: s3.id, axis: .horizontal) { makeSplitSession(title: "worker-01", target: .init(serverID: UUID().uuidString, host: "198.51.100.12", port: 22, username: "ops"), store: store) }
            guard sameHost != nil, crossHost != nil, store.splitLeafIDs.count == 4, Set(store.splitLeafIDs).count == 4,
                  !store.splitLeafIDs.contains(s2.id), store.openSessionForHost(hostA, resolvedTarget: nil, presentImmediately: false),
                  store.selectedSessionID == s1.id, store.splitLeafIDs.count == 4 else { throw TestFailure("Multi-pane split or reuse failed") }
            let peerSess = makeSplitSession(title: "mac-mini", target: AirTTYConnectionTarget(serverID: hostA.uuidString, peerNodeID: "peer-1", peerService: .peer), store: store)
            peerSess.ptySessionID = "pty-peer-1"; store.registerSession(peerSess, select: false)
            let record = PersistentPTYSessionRecord(sessionID: peerSess.id, ptySessionID: "pty-peer-1", hostID: hostA, nodeID: "peer-1", title: "mac-mini")
            guard store.reattachPersistedPTY(record, resolvedTarget: nil, presentImmediately: false),
                  store.selectedSessionID == peerSess.id, store.splitLeafIDs.count == 4 else { throw TestFailure("Reattach did not select via tree") }
        }

        check("P2-06A A2-LeftFocus: Right-split replacement from left-focused dual pane results in [A, C*] with focus on C") {
            let store = try makeSplitTestStore()
            let (sA, sB, sC) = (makeSplitSession(title: "pane-a", store: store), makeSplitSession(title: "pane-b", store: store), makeSplitSession(title: "tab-c", store: store))
            var handoffs: [UUID?] = []; store.onActiveSessionHandoff = { _, next in handoffs.append(next?.id) }
            store.registerSessions([sA, sB, sC], selecting: sA.id)
            guard store.openSessionInRightSplit(sB.id), case let .split(dualID, .horizontal, _, _, _) = store.splitTree?.root else { throw TestFailure("Dual split setup failed") }
            store.setSplitRatio(0.42, splitID: dualID); guard store.focusSession(id: sA.id), store.selectedSessionID == sA.id else { throw TestFailure("Left focus setup failed") }
            handoffs.removeAll()
            guard store.openSessionInRightSplit(sC.id), store.splitLeafIDs == [sA.id, sC.id],
                  store.splitTree?.focused == sC.id, store.selectedSessionID == sC.id, store.activeSession === sC, handoffs == [sC.id],
                  case let .split(keptID, .horizontal, _, _, keptRatio) = store.splitTree?.root, keptID == dualID, abs(keptRatio - 0.42) < 1e-9 else {
                throw TestFailure("Left-focused right-split mismatch: leaves=\(store.splitLeafIDs) focused=\(String(describing: store.splitTree?.focused)) handoffs=\(handoffs)")
            }
        }

        check("P2-06A A3: Device leaf caps reject without extra sessions and nested 8-leaf replacement preserves topology") {
            let expectedCap = UIDevice.current.userInterfaceIdiom == .pad ? TerminalSplitTree.maxLeaves : 2
            guard TerminalStore(appearanceStore: try makeSplitAppearanceStore(tag: "a3cap")).maxTerminalLeaves == expectedCap else { throw TestFailure("Default maxTerminalLeaves mismatch") }
            let ipadStore = try makeSplitTestStore()
            let list = (1...9).map { makeSplitSession(title: "ipad-\($0)", store: ipadStore) }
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
            guard ipadStore.splitNewSession(makeSession: { factoryCalls += 1; return makeSplitSession(title: "ipad-10", store: ipadStore) }) == nil,
                  ipadStore.duplicateSessionIntoSplit(list[0]) == nil, !ipadStore.openSessionInSplit(list[8].id),
                  factoryCalls == 0, ipadStore.splitLeafIDs.count == 8, ipadStore.sessions.count == 9 else { throw TestFailure("iPad 9th split was not rejected before session creation") }
            guard ipadStore.focusSession(id: list[0].id), ipadStore.selectSession(list[8].id),
                  let afterRoot = ipadStore.splitTree?.root else { throw TestFailure("Full 8-leaf replace returned false") }
            func matchesReplaced(_ lhs: TerminalSplitTree.Node, _ rhs: TerminalSplitTree.Node) -> Bool {
                switch (lhs, rhs) {
                case let (.leaf(a), .leaf(b)): return (a == list[0].id ? list[8].id : a) == b
                case let (.split(idA, axA, fA, sA, rA), .split(idB, axB, fB, sB, rB)): return idA == idB && axA == axB && abs(rA - rB) < 1e-9 && matchesReplaced(fA, fB) && matchesReplaced(sA, sB)
                default: return false
                }
            }
            guard matchesReplaced(beforeRoot, afterRoot), ipadStore.selectedSessionID == list[8].id else { throw TestFailure("Nested full-tree replacement did not preserve exact topology and ratios") }
            let iphoneStore = try makeSplitTestStore(maxLeaves: 2)
            let phone1 = makeSplitSession(title: "iphone-1", store: iphoneStore), phoneExtra = makeSplitSession(title: "iphone-extra", store: iphoneStore)
            iphoneStore.registerSession(phone1)
            guard iphoneStore.splitNewSession(makeSession: { makeSplitSession(title: "iphone-2", store: iphoneStore) }) != nil,
                  iphoneStore.splitLeafIDs.count == 2, !iphoneStore.canSplitTerminal else { throw TestFailure("iPhone 2nd leaf failed") }
            var phoneFactory = 0; iphoneStore.registerSession(phoneExtra, select: false)
            guard iphoneStore.splitNewSession(makeSession: { phoneFactory += 1; return makeSplitSession(title: "iphone-3", store: iphoneStore) }) == nil,
                  iphoneStore.duplicateSessionIntoSplit(phone1) == nil, !iphoneStore.openSessionInSplit(phoneExtra.id),
                  phoneFactory == 0, iphoneStore.splitLeafIDs.count == 2, iphoneStore.sessions.count == 3 else { throw TestFailure("iPhone 3rd split was not rejected before session creation") }
        }

        check("P2-06A A4: Nested layout, single-divider ratio reset, equalize, and primary/non-focused close follow shared tree") {
            let store = try makeSplitTestStore()
            let (s1, s2, s3, sBg) = (makeSplitSession(title: "pane-a", store: store), makeSplitSession(title: "pane-b", store: store),
                                     makeSplitSession(title: "pane-c", store: store), makeSplitSession(title: "bg-tab", store: store))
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
            store.focusSession(id: s1.id); store.closeSession(id: s3.id)
            guard store.splitLeafIDs == [s1.id, s2.id], store.selectedSessionID == s2.id else { throw TestFailure("Non-focused close focus mismatch") }
            store.focusSession(id: s1.id); store.closeSession(id: s1.id)
            guard store.splitLeafIDs == [s2.id], store.selectedSessionID == s2.id else { throw TestFailure("Primary close failed") }
            store.closeSession(id: s2.id)
            guard store.splitLeafIDs == [sBg.id], store.selectedSessionID == sBg.id else { throw TestFailure("Last leaf close did not recover background tab") }
        }

        check("P2-06A A5: Input target, focus switching, explicit close, and Cmd+W first-responder handoff stay unified") {
            let model = try makeSplitTestModel(); let store = model.terminalStore
            let (s1, s2, s3, s4) = (makeSplitSession(title: "one", store: store), makeSplitSession(title: "two", store: store),
                                    makeSplitSession(title: "three", store: store), makeSplitSession(title: "four", store: store))
            store.registerSessions([s1, s2, s3, s4], selecting: s1.id)
            guard store.openSessionInRightSplit(s2.id), case let .split(rootID, _, _, _, _) = store.splitTree?.root else { throw TestFailure("Dual split failed") }
            store.setSplitRatio(0.35, splitID: rootID); store.focusSession(id: s1.id); store.isPresentingWorkspace = true
            let spy1 = ForwardingInputSpy(wrapping: s1.terminalView), spy2 = ForwardingInputSpy(wrapping: s2.terminalView)
            let spy3 = ForwardingInputSpy(wrapping: s3.terminalView), spy4 = ForwardingInputSpy(wrapping: s4.terminalView)
            let window = try makeHostedWorkspace(model: model); defer { window.isHidden = true }

            guard activeFirstResponder(in: window) === s1.terminalView else { throw TestFailure("Coordinator did not focus initial s1") }
            (activeFirstResponder(in: window) as? MobileTerminalView)?.insertText("echo A\n")
            guard spy1.flattenedText == "echo A\n", spy2.sentPayloads.isEmpty, spy3.sentPayloads.isEmpty else { throw TestFailure("Input did not route to s1") }
            s1.onShortcutAction?(.selectTab(2))
            guard store.selectedSessionID == s2.id, store.splitLeafIDs == [s1.id, s2.id],
                  activeFirstResponder(in: window) === s2.terminalView else { throw TestFailure("Cmd+2 responder handoff failed") }
            (activeFirstResponder(in: window) as? MobileTerminalView)?.insertText("echo B\n")
            guard spy2.flattenedText == "echo B\n", spy1.sentPayloads.count == 1 else { throw TestFailure("Post-Cmd+2 input drifted") }

            store.selectedSessionID = s3.id; pumpLayout(window)
            guard store.splitLeafIDs == [s1.id, s3.id], store.selectedSessionID == s3.id,
                  case let .split(preservedID, _, _, _, preservedRatio) = store.splitTree?.root,
                  preservedID == rootID, abs(preservedRatio - 0.35) < 1e-9,
                  activeFirstResponder(in: window) === s3.terminalView else { throw TestFailure("Tab replace s3 responder handoff failed") }
            s1.sendCommandText("explicit_s1", executeImmediately: true)
            guard spy1.flattenedText.hasSuffix("explicit_s1\r"), spy3.sentPayloads.isEmpty else { throw TestFailure("Explicit write drifted to s3") }
            s3.onShortcutAction?(.closeTab); pumpLayout(window)
            guard !store.sessions.contains(where: { $0.id == s3.id }), store.selectedSessionID == s1.id,
                  activeFirstResponder(in: window) === s1.terminalView else { throw TestFailure("Cmd+W close s3 handoff to s1 failed") }
            (activeFirstResponder(in: window) as? MobileTerminalView)?.insertText("after_close\n")
            guard spy1.flattenedText.hasSuffix("after_close\n") else { throw TestFailure("Post-Cmd+W input missed s1") }

            s1.onShortcutAction?(.closeTab); pumpLayout(window)
            guard store.selectedSessionID == s4.id, activeFirstResponder(in: window) === s4.terminalView else { throw TestFailure("Cmd+W fallback s4 failed") }
            (activeFirstResponder(in: window) as? MobileTerminalView)?.insertText("fallback\n")
            guard spy4.flattenedText == "fallback\n" else { throw TestFailure("Recovered tab s4 missed input") }
        }

        check("P2-06A A5-SearchClose: Closing inactive pane search bar & toggling keyboard keep focus and input unified") {
            let model = try makeSplitTestModel(); let store = model.terminalStore
            let coordinator = TerminalFirstResponderCoordinator(); coordinator.store = store
            store.onActiveSessionHandoff = { coordinator.handleHandoff(previousHadFirstResponder: $0, nextSession: $1) }
            let s1 = makeSplitSession(title: "pane-a", store: store), s2 = makeSplitSession(title: "pane-b", store: store)
            store.registerSessions([s1, s2], selecting: s1.id); guard store.openSessionInRightSplit(s2.id) else { throw TestFailure("Dual split failed") }
            store.focusSession(id: s1.id); store.isPresentingWorkspace = true
            let spy1 = ForwardingInputSpy(wrapping: s1.terminalView), spy2 = ForwardingInputSpy(wrapping: s2.terminalView)
            let window = try makeHostedView(TerminalSplitWorkspaceView(responderCoordinator: coordinator), model: model); defer { window.isHidden = true }
            coordinator.requestFocus(for: store.activeSession); pumpLayout(window)
            s1.isSearchBarVisible = true; pumpLayout(window)
            guard hasSubview(of: UITextField.self, in: window), store.focusSession(id: s2.id) else { throw TestFailure("Search mount or focus switch failed") }
            coordinator.requestFocus(for: s2); pumpLayout(window)
            guard store.activeSession === s2, activeFirstResponder(in: window) === s2.terminalView, s1.isSearchBarVisible else { throw TestFailure("Pre-close state mismatch") }
            TerminalSessionPage.closeSearch(for: s1, responderCoordinator: coordinator); pumpLayout(window)
            let fr = activeFirstResponder(in: window); (fr as? MobileTerminalView)?.insertText("after_search_close\n")
            guard !s1.isSearchBarVisible, store.activeSession === s1, fr === s1.terminalView,
                  spy1.flattenedText == "after_search_close\n", spy2.sentPayloads.isEmpty else {
                throw TestFailure("Search close diverged: active=\(store.activeSession?.title ?? "nil") frIsS1=\(fr === s1.terminalView) frIsS2=\(fr === s2.terminalView)")
            }
            coordinator.toggleKeyboard(); pumpLayout(window)
            guard store.activeSession === s1, activeFirstResponder(in: window) == nil else { throw TestFailure("toggleKeyboard did not hide active keyboard") }
            coordinator.toggleKeyboard(); pumpLayout(window)
            let fr2 = activeFirstResponder(in: window); (fr2 as? MobileTerminalView)?.insertText("kb_ok\n")
            guard store.activeSession === s1, fr2 === s1.terminalView, spy1.flattenedText.hasSuffix("kb_ok\n"), spy2.sentPayloads.isEmpty else {
                throw TestFailure("toggleKeyboard did not restore activeSession responder")
            }
        }

        check("P2-06A A6: Broadcast actual send counts exclude sender, read-only, zero-width, compact, companion, and dismissed") {
            var delivered: [(UUID, Data)] = []
            let store = try makeSplitTestStore { target, data in delivered.append((target.id, data)); target.sendData(data) }
            let (s1, s2, s3, sHidden) = (makeSplitSession(title: "b-1", store: store), makeSplitSession(title: "b-2", store: store),
                                         makeSplitSession(title: "b-3", store: store), makeSplitSession(title: "b-hidden", store: store))
            store.registerSessions([s1, s2, s3, sHidden], selecting: s1.id); presentStore(store, size: CGSize(width: 1024, height: 768))

            store.setBroadcastInputEnabled(true); s1.terminalView.insertText("single\n")
            guard !store.isBroadcastInputEnabled, delivered.isEmpty else { throw TestFailure("Single pane allowed broadcast") }
            guard store.openSessionInSplit(s2.id), store.openSessionInSplit(s3.id) else { throw TestFailure("3-pane split failed") }
            s1.terminalView.insertText("off\n"); guard delivered.isEmpty else { throw TestFailure("Broadcast OFF performed sends") }

            store.toggleBroadcastInput(); s1.terminalView.insertText("hello\n")
            guard store.isBroadcastInputEnabled, delivered.count == 2,
                  delivered.map(\.0) == [s2.id, s3.id], delivered.allSatisfy({ $0.1 == Data("hello\n".utf8) }) else { throw TestFailure("Broadcast ON mismatch") }
            delivered.removeAll()
            s2.shareCollabID = "ro-share"; s2.shareCollabPolicy = ShareCollabPolicy(shareId: "ro-share", mode: .readonlySpectate)
            s1.terminalView.insertText("w\n"); s2.terminalView.insertText("ro\n")
            guard delivered.count == 1, delivered[0].0 == s3.id else { throw TestFailure("Read-only exclusion mismatch") }

            delivered.removeAll(); store.setCompactWidth(true); s1.terminalView.insertText("c\n")
            store.setCompactWidth(false); s1.terminalView.insertText("r\n")
            guard !store.isBroadcastInputEnabled, delivered.isEmpty else { throw TestFailure("Compact->Regular auto-restored broadcast") }

            store.toggleBroadcastInput(); store.isPresentingWorkspace = false; s1.terminalView.insertText("d\n")
            guard !store.isBroadcastInputEnabled, store.visibleSessionIDs.isEmpty, delivered.isEmpty else { throw TestFailure("Dismissed kept broadcast") }
            presentStore(store, size: CGSize(width: 1024, height: 768)); s1.terminalView.insertText("re\n")
            guard !store.isBroadcastInputEnabled, delivered.isEmpty else { throw TestFailure("Re-presenting auto-restored broadcast") }

            store.toggleBroadcastInput(); store.setCompanionPane(.diff); s1.terminalView.insertText("comp\n")
            guard !store.isBroadcastInputEnabled, delivered.isEmpty else { throw TestFailure("Companion mode kept broadcast") }

            var zeroDelivered: [(UUID, Data)] = []
            let narrowStore = try makeSplitTestStore { target, data in zeroDelivered.append((target.id, data)); target.sendData(data) }
            let chain = (1...8).map { makeSplitSession(title: "z-\($0)", store: narrowStore) }
            narrowStore.registerSessions(chain, selecting: chain[0].id)
            for idx in 1..<8 { guard narrowStore.splitSession(chain[idx - 1].id, axis: .horizontal, inserting: chain[idx].id) else { throw TestFailure("Chain split failed") } }
            presentStore(narrowStore, size: CGSize(width: 768, height: 1024)); narrowStore.toggleBroadcastInput()
            chain[0].terminalView.insertText("vis\n"); chain[7].terminalView.insertText("col\n")
            guard narrowStore.visibleSessionIDs == [chain[0].id, chain[1].id, chain[2].id],
                  zeroDelivered.count == 2, zeroDelivered.map(\.0) == [chain[1].id, chain[2].id] else { throw TestFailure("Zero-width leaf received broadcast") }

            let hostModel = try makeSplitTestModel()
            let liveChain = (1...8).map { makeSplitSession(title: "lz-\($0)", store: hostModel.terminalStore) }
            hostModel.terminalStore.registerSessions(liveChain, selecting: liveChain[0].id)
            for idx in 1..<8 { _ = hostModel.terminalStore.splitSession(liveChain[idx - 1].id, axis: .horizontal, inserting: liveChain[idx].id) }
            hostModel.terminalStore.isPresentingWorkspace = true
            let narrowWindow = try makeHostedWorkspace(model: hostModel, forcedSize: CGSize(width: 768, height: 1024))
            defer { narrowWindow.isHidden = true }
            guard liveChain[0].terminalView.window === narrowWindow, liveChain[7].terminalView.window == nil,
                  !hostModel.terminalStore.visibleSessionIDs.contains(liveChain[7].id) else { throw TestFailure("Collapsed 8th leaf mounted in 768pt host") }
        }

        check("P2-06A A7: Telemetry, Diff, and SFTP companions render live host content with 0 tree leaves & keep sessions") {
            let model = try makeSplitTestModel(); let store = model.terminalStore
            let servers = [
                ServerDefinition(id: FleetStore.demoIDs[0], name: "prod-01", host: "198.51.100.10", port: 22, username: "deploy", authentication: .password, privateKeyPath: "", usesSSHConfig: false, connectionTimeoutSeconds: 20),
                ServerDefinition(id: FleetStore.demoIDs[1], name: "mysql-01", host: "198.51.100.11", port: 22, username: "dba", authentication: .password, privateKeyPath: "", usesSSHConfig: false, connectionTimeoutSeconds: 20),
            ]
            model.fleetStore.configureForPreview(cloudHosts: FleetStore.demoFleetSnapshots(), localServers: servers, isDemoMode: false, hasCompletedInitialPoll: true, lastPollAt: Date())
            let s1 = makeSplitSession(title: "prod-01", target: .init(serverID: FleetStore.demoIDs[0].uuidString, host: "sftp-companion.example.invalid", port: 22, username: "deploy"), store: store)
            let s2 = makeSplitSession(title: "mysql-01", target: .init(serverID: FleetStore.demoIDs[1].uuidString, host: "mysql-companion.example.invalid", port: 22, username: "dba"), store: store)
            model.cockpitStore.autopilotSummaries = [
                CockpitAutopilotSummary(id: "sum-a7", goal: "Fix SFTP resume", sessionID: s1.id.uuidString, branch: "feat/sftp-resume", subtasksPassed: 1, subtasksTotal: 1, diffPatch: MobileDiffSampleData.sftpResumePatch)
            ]
            store.registerSessions([s1, s2], selecting: s1.id); guard store.openSessionInRightSplit(s2.id) else { throw TestFailure("Dual split failed") }
            store.focusSession(id: s1.id); store.isPresentingWorkspace = true
            let window = try makeHostedWorkspace(model: model); defer { window.isHidden = true }

            store.setWorkspaceMode(.telemetryAndTerminal); pumpLayout(window)
            let f50 = s1.terminalView.convert(s1.terminalView.bounds, to: window)
            let compArea = CGRect(x: 0, y: f50.minY, width: max(1, f50.minX - 10), height: f50.height)
            let compHit = window.hitTest(CGPoint(x: compArea.midX, y: f50.midY), with: nil), termHit = window.hitTest(CGPoint(x: f50.midX, y: f50.midY), with: nil)
            let teleS1PNG = try renderPNG(window, crop: compArea)
            guard store.companionPane == .telemetry, store.splitLeafIDs == [s1.id], store.visibleSessionIDs == [s1.id],
                  f50.minX > 100, compHit != nil, compHit !== s1.terminalView, termHit === s1.terminalView,
                  model.fleetStore.mergedHosts.first(where: { $0.hostID == s1.serverID })?.name == "prod-01" else { throw TestFailure("Telemetry companion failed layout or host match for prod-01") }
            _ = store.selectSession(s2.id); pumpLayout(window)
            let teleS2PNG = try renderPNG(window, crop: compArea)
            guard teleS1PNG != teleS2PNG, model.fleetStore.mergedHosts.first(where: { $0.hostID == s2.serverID })?.name == "mysql-01" else { throw TestFailure("Telemetry companion did not re-render for switched host mysql-01") }
            _ = store.selectSession(s1.id); store.setCompanionFraction(0.64); pumpLayout(window)
            let f64 = s1.terminalView.convert(s1.terminalView.bounds, to: window)
            guard f64.minX > f50.minX + 20, f64.width < f50.width - 20 else { throw TestFailure("Companion divider resize failed") }
            store.resetCompanionFraction(); pumpLayout(window)
            store.setWorkspaceMode(.diffAndTerminal); pumpLayout(window)
            let fDiff = s1.terminalView.convert(s1.terminalView.bounds, to: window)
            let diffArea = CGRect(x: 0, y: fDiff.minY, width: max(1, fDiff.minX - 10), height: fDiff.height)
            let diffS1PNG = try renderPNG(window, crop: diffArea)
            _ = store.selectSession(s2.id); pumpLayout(window)
            let diffS2PNG = try renderPNG(window, crop: diffArea)
            guard store.companionPane == .diff, diffS1PNG != diffS2PNG else { throw TestFailure("Diff companion did not update across bound/unbound sessions") }
            _ = store.selectSession(s1.id); pumpLayout(window)
            store.setWorkspaceMode(.sftpAndTerminal); pumpLayout(window)
            let fSftp = s1.terminalView.convert(s1.terminalView.bounds, to: window)
            let sftpArea = CGRect(x: 0, y: 0, width: max(1, fSftp.minX - 10), height: window.bounds.height)
            let sftpTitle1 = navBarTitle(in: window, within: sftpArea, window: window)
            _ = store.selectSession(s2.id); pumpLayout(window)
            let sftpTitle2 = navBarTitle(in: window, within: sftpArea, window: window)
            guard store.companionPane == .sftp, sftpTitle1 == "SFTP · prod-01", sftpTitle2 == "SFTP · mysql-01" else { throw TestFailure("SFTP companion title mismatch: s1=\(String(describing: sftpTitle1)) s2=\(String(describing: sftpTitle2))") }
            _ = store.selectSession(s1.id); s1.phase = .connecting; pumpLayout(window)
            guard s1.terminalView.window === window, store.splitLeafIDs == [s1.id] else { throw TestFailure("SFTP phase switch detached terminal") }
            s1.phase = .connected
            store.setWorkspaceMode(.sideBySideTerminals); store.setCompactWidth(true)
            guard store.visibleSessionIDs == [store.selectedSessionID!], store.sessions.count == 2, store.splitLeafIDs == [s1.id, s2.id] else { throw TestFailure("Compact width did not preserve sessions and tree") }
            store.setCompactWidth(false)
            guard store.visibleSessionIDs == [s1.id, s2.id] else { throw TestFailure("Returning to regular width did not restore split visibility") }
        }

        check("P2-06A A8: Notification suppression follows displayed set and temporary zoom is session-isolated") {
            let store = try makeSplitTestStore()
            let (s1, s2, s3) = (makeSplitSession(title: "prod-01", store: store), makeSplitSession(title: "mysql-01", store: store), makeSplitSession(title: "staging", store: store))
            store.registerSessions([s1, s2, s3], selecting: s1.id)
            guard store.openSessionInRightSplit(s2.id), store.focusSession(id: s1.id) else { throw TestFailure("Demo split init failed") }
            presentStore(store, size: CGSize(width: 1024, height: 768))
            let coordinator = MobileLifecycleCoordinator(); coordinator.terminalStore = store; coordinator.handleSceneActiveChanged(true)
            guard coordinator.shouldSuppressNotification(for: s1.id), coordinator.shouldSuppressNotification(for: s2.id),
                  !coordinator.shouldSuppressNotification(for: s3.id) else { throw TestFailure("Foreground split suppression mismatch") }
            store.setCompactWidth(true)
            guard coordinator.shouldSuppressNotification(for: s1.id), !coordinator.shouldSuppressNotification(for: s2.id) else { throw TestFailure("Compact suppression mismatch") }
            store.setCompactWidth(false); store.setCompanionPane(.telemetry)
            guard coordinator.shouldSuppressNotification(for: s1.id), !coordinator.shouldSuppressNotification(for: s2.id) else { throw TestFailure("Companion suppression mismatch") }
            coordinator.handleSceneActiveChanged(false); guard !coordinator.shouldSuppressNotification(for: s1.id) else { throw TestFailure("Background suppressed notification") }
            coordinator.handleSceneActiveChanged(true); store.isPresentingWorkspace = false
            guard !coordinator.shouldSuppressNotification(for: s1.id) else { throw TestFailure("Dismissed suppressed notification") }
            let narrow = try makeSplitTestStore(); let chain = (1...8).map { makeSplitSession(title: "n-\($0)", store: narrow) }
            narrow.registerSessions(chain, selecting: chain[0].id)
            for idx in 1..<8 { _ = narrow.splitSession(chain[idx - 1].id, axis: .horizontal, inserting: chain[idx].id) }
            presentStore(narrow, size: CGSize(width: 768, height: 1024)); coordinator.terminalStore = narrow
            guard coordinator.shouldSuppressNotification(for: chain[0].id), !coordinator.shouldSuppressNotification(for: chain[7].id) else { throw TestFailure("Collapsed zero-width leaf suppressed notification") }
            let baseSize = s1.fontSize, versionBefore = store.appearanceStore.version
            s1.adjustTerminalFontSize(by: 1.5)
            guard abs(s1.fontSize - (baseSize + 1.5)) < 0.01, abs(s2.fontSize - baseSize) < 0.01, store.appearanceStore.version == versionBefore else { throw TestFailure("Temporary zoom must stay isolated to s1 without mutating s2 or shared Store") }
            MobileTerminalAppearancePolicy.setBaseFontSize(baseSize + 2.0, in: store.appearanceStore)
            guard abs(s2.fontSize - (baseSize + 2.0)) < 0.01, abs(s1.fontSize - (baseSize + 3.5)) < 0.01 else { throw TestFailure("Global preference update must sync s2 and preserve s1 temporary offset") }
            s1.resetTerminalFontSize()
            guard abs(s1.fontSize - (baseSize + 2.0)) < 0.01, abs(s2.fontSize - (baseSize + 2.0)) < 0.01 else { throw TestFailure("Reset s1 mismatch") }
        }
    }

    static func runTerminalSplitAsyncChecks(checkAsync: (String, @MainActor () async throws -> Void) async -> Void) async {
        await checkAsync("P2-06A A5-Host: Real terminal host never steals first responder asynchronously after focus moves") {
            let store = try makeSplitTestStore()
            let responderCoordinator = TerminalFirstResponderCoordinator(); responderCoordinator.store = store
            let a = makeSplitSession(title: "steal-a", store: store), b = makeSplitSession(title: "steal-b", store: store)
            let stealWin = UIWindow(windowScene: try activeWindowScene()); defer { stealWin.isHidden = true }
            let hostA = UIHostingController(rootView: MobileTerminalRepresentable(session: a, responderCoordinator: responderCoordinator))
            let containerVC = UIViewController(); containerVC.addChild(hostA); containerVC.view.addSubview(hostA.view)
            hostA.view.frame = CGRect(x: 0, y: 0, width: 390, height: 300); hostA.didMove(toParent: containerVC)
            b.terminalView.frame = CGRect(x: 0, y: 310, width: 390, height: 300); containerVC.view.addSubview(b.terminalView)
            stealWin.rootViewController = containerVC; stealWin.makeKeyAndVisible()
            containerVC.view.layoutIfNeeded(); hostA.view.layoutIfNeeded()
            guard a.terminalView.window === stealWin, b.terminalView.becomeFirstResponder(), activeFirstResponder(in: stealWin) === b.terminalView else { throw TestFailure("Failed to mount hostA and focus b before draining main queue") }
            await withCheckedContinuation { cont in DispatchQueue.main.async { cont.resume() } }
            guard activeFirstResponder(in: stealWin) === b.terminalView else { throw TestFailure("Terminal host stole focus from b back to a") }
        }

        await checkAsync("P2-06A A7-Ops: Diff companion review note delivers bracketed bytes strictly to designated terminal transport") {
            let fakeService = FakeConnectionService(); let appearance = try makeSplitAppearanceStore(tag: "a7ops")
            let t1 = AirTTYConnectionTarget(serverID: UUID().uuidString, host: "198.51.100.21", port: 22, username: "deploy")
            let t2 = AirTTYConnectionTarget(serverID: UUID().uuidString, host: "198.51.100.22", port: 22, username: "dba")
            let s1 = MobileTerminalSessionController(title: "prod-01", subtitle: "deploy@prod-01", target: t1, appearanceStore: appearance)
            let s2 = MobileTerminalSessionController(title: "mysql-01", subtitle: "dba@mysql-01", target: t2, appearanceStore: appearance)
            defer { s1.stop(); s2.stop() }
            s1.start(using: fakeService, resuming: nil, source: .foreground); s2.start(using: fakeService, resuming: nil, source: .foreground)
            try await waitUntilConnected(s1); try await waitUntilConnected(s2)
            s1.terminalView.feedText("\u{001B}[?2004h"); s2.terminalView.feedText("\u{001B}[?2004h")
            let reviewStore = MobileDiffReviewStore(workspaceID: "a7-ops", backend: .memory)
            _ = await reviewStore.load(patch: MobileDiffSampleData.sftpResumePatch)
            let path = reviewStore.document.files.first?.path ?? "file"
            guard let comment = reviewStore.addComment(filePath: path, side: .new, line: 1, body: "check line 12") else { throw TestFailure("Comment failed") }
            reviewStore.deliverToAgent = { [weak s1] text in await MobileDiffTerminalBridge.deliver(text, to: s1) }
            let sent = await reviewStore.sendOpenNotesToAgent()
            let h1 = fakeService.ptyHandles.values.first(where: { $0.ptySessionID == s1.ptySessionID })
            let h2 = fakeService.ptyHandles.values.first(where: { $0.ptySessionID == s2.ptySessionID })
            let written1 = String(decoding: (h1?.writtenData ?? []).flatMap { $0 }, as: UTF8.self)
            guard sent == 1, reviewStore.comment(id: comment.id)?.status == .sentToAgent, h1 != nil, h2 != nil,
                  written1.hasPrefix("\u{001B}[200~"), written1.hasSuffix("\u{001B}[201~"),
                  written1.contains("check line 12"), (h2?.writtenData ?? []).isEmpty else { throw TestFailure("Diff delivery mismatch: sent=\(sent) written1=\(written1.count)B written2=\(h2?.writtenData.count ?? -1)") }
            let stuck = MobileTerminalSessionController(title: "stuck", subtitle: "ops@stuck", target: t1, appearanceStore: appearance)
            stuck.phase = .exited(1)
            do { try await waitUntilConnected(stuck, timeout: .milliseconds(50)); throw TestFailure("Missing exited error") }
            catch let err as TestFailure where err.description.contains("exited") {}
            stuck.phase = .connecting
            do { try await waitUntilConnected(stuck, timeout: .milliseconds(50)); throw TestFailure("Missing timeout error") }
            catch let err as TestFailure where err.description.contains("Timed out") {}
        }
    }
}
#endif
