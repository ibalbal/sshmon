#if DEBUG
import Foundation
import SSHMonCore
import SwiftTerm
import SwiftUI
import UIKit

extension MobileIOSFeatureVerificationSuite {
    private final class ForwardingInputSpy: NSObject, MobileTerminalViewDelegate {
        weak var forwarded: MobileTerminalViewDelegate?
        var sentPayloads: [Data] = []
        var flattenedText: String { String(decoding: sentPayloads.flatMap { $0 }, as: UTF8.self) }

        @MainActor
        init(wrapping view: MobileTerminalView) {
            self.forwarded = view.mobileDelegate; super.init(); view.mobileDelegate = self
        }
        func mobileTerminalSend(source: MobileTerminalView, data: Data) {
            sentPayloads.append(data); forwarded?.mobileTerminalSend(source: source, data: data)
        }
        func mobileTerminalSizeChanged(source: MobileTerminalView, cols: Int, rows: Int) {
            forwarded?.mobileTerminalSizeChanged(source: source, cols: cols, rows: rows)
        }
        func mobileTerminalRequestMultilinePaste(source: MobileTerminalView, text: String, lineCount: Int) {
            forwarded?.mobileTerminalRequestMultilinePaste(source: source, text: text, lineCount: lineCount)
        }
        func mobileTerminalPerformShortcut(source: MobileTerminalView, action: MobileTerminalShortcutAction) {
            forwarded?.mobileTerminalPerformShortcut(source: source, action: action)
        }
        func mobileTerminalFontSizeChanged(source: MobileTerminalView, fontSize: CGFloat) {
            forwarded?.mobileTerminalFontSizeChanged(source: source, fontSize: fontSize)
        }
    }

    private static func makeHostedWorkspace(model: MobileAppModel, forcedSize: CGSize? = nil, regularWidth: Bool = true) throws -> UIWindow {
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else {
            throw TestFailure("No active UIWindowScene available")
        }
        let window = UIWindow(windowScene: scene)
        let rootView = MobileFullScreenTerminalView()
            .environment(model.terminalStore).environment(model).environment(model.authStore)
            .environment(model.fleetStore).environment(model.alertStore)
            .environment(model.cockpitStore).environment(model.orchestrationStore)
            .environment(model.ecosystemStore).environment(\.horizontalSizeClass, regularWidth ? .regular : .compact)
            .preferredColorScheme(.dark)
        window.rootViewController = forcedSize.map { UIHostingController(rootView: rootView.frame(width: $0.width, height: $0.height)) }
            ?? UIHostingController(rootView: rootView)
        window.makeKeyAndVisible()
        pumpLayout(window)
        return window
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

    private static func containsView<T: UIView>(ofType _: T.Type, in view: UIView, within rect: CGRect, window: UIWindow) -> Bool {
        if view is T {
            let frame = view.convert(view.bounds, to: window)
            if frame.intersects(rect), frame.width > 10, frame.height > 10 { return true }
        }
        return view.subviews.contains { containsView(ofType: T.self, in: $0, within: rect, window: window) }
    }

    private static func presentStore(_ store: TerminalStore, size: CGSize = CGSize(width: 1024, height: 768), compact: Bool = false) {
        store.isPresentingWorkspace = true
        store.updateWorkspaceViewport(size: size, isCompactWidth: compact)
    }

    static func runTerminalSplitChecks(check: (String, () throws -> Void) -> Void) {
        check("P2-06A A1: Empty workspace, unified registration, dedup, invalid target, and last close have no fake leaves") {
            let store = TerminalStore(maxTerminalLeaves: TerminalSplitTree.maxLeaves)
            let bogusID = UUID(); store.selectedSessionID = bogusID
            guard store.splitTree == nil, store.selectedSessionID == nil, store.activeSession == nil,
                  store.splitLeafIDs.isEmpty, store.visibleSessionIDs.isEmpty, store.splitMode == .single,
                  !store.selectSession(bogusID), !store.focusSession(id: bogusID),
                  !store.openSessionInSplit(bogusID), !store.openSessionInRightSplit(bogusID) else {
                throw TestFailure("Empty store or invalid target created fake leaves")
            }
            let s1 = MobileTerminalSessionController.makePreviewSession(title: "prod-01")
            guard store.registerSession(s1), !store.registerSession(s1), store.sessions.count == 1,
                  s1.onShortcutAction != nil, s1.onBroadcastInputData != nil,
                  store.splitTree == TerminalSplitTree(leaf: s1.id),
                  store.selectedSessionID == s1.id, store.activeSession === s1 else {
                throw TestFailure("registerSession did not deduplicate, wire, and initialize splitTree")
            }
            store.selectedSessionID = UUID()
            guard !store.splitSession(s1.id, axis: .horizontal, inserting: s1.id),
                  store.splitNewSession(from: s1.id, makeSession: { s1 }) == nil,
                  store.openSessionInSplit(s1.id), store.selectedSessionID == s1.id,
                  store.splitLeafIDs == [s1.id], store.sessions.count == 1,
                  !store.splitSession(UUID(), inserting: s1.id), !store.splitSession(s1.id, inserting: UUID()) else {
                throw TestFailure("Duplicate or invalid split mutated store")
            }
            presentStore(store); store.closeSession(id: s1.id)
            guard store.sessions.isEmpty, store.splitTree == nil, store.selectedSessionID == nil,
                  !store.isPresentingWorkspace, !store.isBroadcastInputEnabled, store.visibleSessionIDs.isEmpty else {
                throw TestFailure("Closing last session did not exit workspace and clear tree")
            }
        }

        check("P2-06A A2: Dual-pane UI entry caps at 2 leaves while model APIs support unique multi-pane UUIDs") {
            let store = TerminalStore(maxTerminalLeaves: TerminalSplitTree.maxLeaves)
            let hostA = UUID(), hostB = UUID()
            let s1 = MobileTerminalSessionController.makePreviewSession(
                title: "prod-01", target: .init(serverID: hostA.uuidString, host: "198.51.100.10", port: 22, username: "deploy")
            )
            let s2 = MobileTerminalSessionController.makePreviewSession(
                title: "mysql-01", target: .init(serverID: hostB.uuidString, host: "198.51.100.11", port: 22, username: "dba")
            )
            let s3 = MobileTerminalSessionController.makePreviewSession(title: "staging")
            store.registerSessions([s1, s2, s3], selecting: s1.id)
            guard store.splitLeafIDs == [s1.id],
                  store.openSessionInRightSplit(s2.id), store.splitLeafIDs == [s1.id, s2.id],
                  store.selectedSessionID == s2.id, !store.canOpenInRightSplit(s2.id), store.canOpenInRightSplit(s3.id),
                  case let .split(dualID, .horizontal, _, _, _) = store.splitTree?.root else {
                throw TestFailure("Dual-pane right split initialization failed")
            }
            store.setSplitRatio(0.38, splitID: dualID)
            guard store.openSessionInRightSplit(s3.id), store.splitLeafIDs == [s1.id, s3.id], store.selectedSessionID == s3.id,
                  case let .split(keptID, .horizontal, _, _, keptRatio) = store.splitTree?.root,
                  keptID == dualID, abs(keptRatio - 0.38) < 1e-9 else {
                throw TestFailure("UI openSessionInRightSplit must cap at 2 leaves and preserve split ratio")
            }
            let sameHost = store.splitNewSession(from: s1.id, axis: .vertical) {
                MobileTerminalSessionController.makePreviewSession(
                    title: "prod-01 #2", target: .init(serverID: hostA.uuidString, host: "198.51.100.10", port: 22, username: "deploy")
                )
            }
            let crossHost = store.splitNewSession(from: s3.id, axis: .horizontal) {
                MobileTerminalSessionController.makePreviewSession(
                    title: "worker-01", target: .init(serverID: UUID().uuidString, host: "198.51.100.12", port: 22, username: "ops")
                )
            }
            guard sameHost != nil, crossHost != nil, store.splitLeafIDs.count == 4, Set(store.splitLeafIDs).count == 4,
                  !store.splitLeafIDs.contains(s2.id),
                  store.openSessionForHost(hostA, resolvedTarget: nil, presentImmediately: false),
                  store.selectedSessionID == s1.id, store.splitLeafIDs.count == 4 else {
                throw TestFailure("Multi-pane model split or existing-host reuse failed")
            }
            let peerSess = MobileTerminalSessionController.makePreviewSession(
                title: "mac-mini", target: AirTTYConnectionTarget(serverID: hostA.uuidString, peerNodeID: "peer-1", peerService: .peer)
            )
            peerSess.ptySessionID = "pty-peer-1"; store.registerSession(peerSess, select: false)
            let record = PersistentPTYSessionRecord(sessionID: peerSess.id, ptySessionID: "pty-peer-1", hostID: hostA, nodeID: "peer-1", title: "mac-mini")
            guard store.reattachPersistedPTY(record, resolvedTarget: nil, presentImmediately: false),
                  store.selectedSessionID == peerSess.id, store.splitLeafIDs.count == 4 else {
                throw TestFailure("Reattaching an existing PTY must select it via the unified tree")
            }
        }

        check("P2-06A A3: Device leaf caps reject without extra sessions and nested 8-leaf replacement preserves topology") {
            let expectedCap = UIDevice.current.userInterfaceIdiom == .pad ? TerminalSplitTree.maxLeaves : 2
            guard TerminalStore().maxTerminalLeaves == expectedCap else { throw TestFailure("Default maxTerminalLeaves mismatch") }

            let ipadStore = TerminalStore(maxTerminalLeaves: TerminalSplitTree.maxLeaves)
            let list = (1...9).map { MobileTerminalSessionController.makePreviewSession(title: "ipad-\($0)") }
            ipadStore.registerSessions(list, selecting: list[0].id)
            guard ipadStore.splitSession(list[0].id, axis: .horizontal, inserting: list[1].id),
                  ipadStore.splitSession(list[1].id, axis: .vertical, inserting: list[2].id),
                  ipadStore.splitSession(list[2].id, axis: .horizontal, inserting: list[3].id),
                  ipadStore.splitSession(list[3].id, axis: .vertical, inserting: list[4].id),
                  ipadStore.splitSession(list[1].id, axis: .horizontal, inserting: list[5].id),
                  ipadStore.splitSession(list[5].id, axis: .vertical, inserting: list[6].id),
                  ipadStore.splitSession(list[4].id, axis: .horizontal, inserting: list[7].id),
                  ipadStore.splitLeafIDs.count == 8, !ipadStore.canSplitTerminal,
                  case let .split(rootID, .horizontal, .leaf(rootFirst), .split(rightID, .vertical, .split(upperID, .horizontal, _, _, _), _, _), _) = ipadStore.splitTree?.root,
                  rootFirst == list[0].id else {
                throw TestFailure("Failed to construct nested 8-leaf iPad tree")
            }
            ipadStore.setSplitRatio(0.30, splitID: rootID); ipadStore.setSplitRatio(0.70, splitID: rightID); ipadStore.setSplitRatio(0.25, splitID: upperID)
            guard let beforeRoot = ipadStore.splitTree?.root else { throw TestFailure("Missing root before replace") }

            var factoryCalls = 0
            guard ipadStore.splitNewSession(makeSession: { factoryCalls += 1; return MobileTerminalSessionController.makePreviewSession(title: "ipad-10") }) == nil,
                  ipadStore.duplicateSessionIntoSplit(list[0]) == nil, !ipadStore.openSessionInSplit(list[8].id),
                  factoryCalls == 0, ipadStore.splitLeafIDs.count == 8, ipadStore.sessions.count == 9 else {
                throw TestFailure("iPad 9th split was not rejected before session creation")
            }
            guard ipadStore.focusSession(id: list[0].id), ipadStore.selectSession(list[8].id),
                  let afterRoot = ipadStore.splitTree?.root else { throw TestFailure("Full 8-leaf replace returned false") }
            func matchesReplaced(_ lhs: TerminalSplitTree.Node, _ rhs: TerminalSplitTree.Node) -> Bool {
                switch (lhs, rhs) {
                case let (.leaf(a), .leaf(b)): return (a == list[0].id ? list[8].id : a) == b
                case let (.split(_, axA, fA, sA, rA), .split(_, axB, fB, sB, rB)):
                    return axA == axB && abs(rA - rB) < 1e-9 && matchesReplaced(fA, fB) && matchesReplaced(sA, sB)
                default: return false
                }
            }
            guard matchesReplaced(beforeRoot, afterRoot), ipadStore.selectedSessionID == list[8].id else {
                throw TestFailure("Nested full-tree replacement did not preserve exact topology and ratios")
            }

            let iphoneStore = TerminalStore(maxTerminalLeaves: 2)
            let phone1 = MobileTerminalSessionController.makePreviewSession(title: "iphone-1")
            let phoneExtra = MobileTerminalSessionController.makePreviewSession(title: "iphone-extra")
            iphoneStore.registerSession(phone1)
            guard iphoneStore.splitNewSession(makeSession: { MobileTerminalSessionController.makePreviewSession(title: "iphone-2") }) != nil,
                  iphoneStore.splitLeafIDs.count == 2, !iphoneStore.canSplitTerminal else { throw TestFailure("iPhone 2nd leaf failed") }
            var phoneFactory = 0
            iphoneStore.registerSession(phoneExtra, select: false)
            guard iphoneStore.splitNewSession(makeSession: { phoneFactory += 1; return MobileTerminalSessionController.makePreviewSession(title: "iphone-3") }) == nil,
                  iphoneStore.duplicateSessionIntoSplit(phone1) == nil, !iphoneStore.openSessionInSplit(phoneExtra.id),
                  phoneFactory == 0, iphoneStore.splitLeafIDs.count == 2, iphoneStore.sessions.count == 3 else {
                throw TestFailure("iPhone 3rd split was not rejected before session creation")
            }
        }

        check("P2-06A A4: Nested layout, single-divider ratio reset, equalize, and primary/non-focused close follow shared tree") {
            let store = TerminalStore(maxTerminalLeaves: TerminalSplitTree.maxLeaves)
            let (s1, s2, s3, sBg) = (
                MobileTerminalSessionController.makePreviewSession(title: "pane-a"),
                MobileTerminalSessionController.makePreviewSession(title: "pane-b"),
                MobileTerminalSessionController.makePreviewSession(title: "pane-c"),
                MobileTerminalSessionController.makePreviewSession(title: "bg-tab")
            )
            store.registerSessions([s1, s2, s3, sBg], selecting: s1.id)
            guard store.splitSession(s1.id, axis: .horizontal, inserting: s2.id),
                  store.splitSession(s2.id, axis: .vertical, inserting: s3.id),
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
            let model = MobileAppModel(autoBootstrap: false); let store = model.terminalStore
            let (s1, s2, s3, s4) = (
                MobileTerminalSessionController.makePreviewSession(title: "one"),
                MobileTerminalSessionController.makePreviewSession(title: "two"),
                MobileTerminalSessionController.makePreviewSession(title: "three"),
                MobileTerminalSessionController.makePreviewSession(title: "four")
            )
            store.registerSessions([s1, s2, s3, s4], selecting: s1.id)
            guard store.openSessionInRightSplit(s2.id), case let .split(rootID, _, _, _, _) = store.splitTree?.root else {
                throw TestFailure("Failed to open dual split for A5")
            }
            store.setSplitRatio(0.35, splitID: rootID); store.focusSession(id: s1.id); store.isPresentingWorkspace = true
            let spy1 = ForwardingInputSpy(wrapping: s1.terminalView), spy2 = ForwardingInputSpy(wrapping: s2.terminalView)
            let spy3 = ForwardingInputSpy(wrapping: s3.terminalView), spy4 = ForwardingInputSpy(wrapping: s4.terminalView)
            let window = try makeHostedWorkspace(model: model); defer { window.isHidden = true }

            guard s1.terminalView.becomeFirstResponder(), activeFirstResponder(in: window) === s1.terminalView else {
                throw TestFailure("Failed to establish initial first responder on s1")
            }
            (activeFirstResponder(in: window) as? MobileTerminalView)?.insertText("echo A\n")
            guard spy1.flattenedText == "echo A\n", spy2.sentPayloads.isEmpty, spy3.sentPayloads.isEmpty else {
                throw TestFailure("Keyboard input did not route strictly to s1")
            }
            s1.onShortcutAction?(.selectTab(2))
            guard store.selectedSessionID == s2.id, store.splitLeafIDs == [s1.id, s2.id],
                  activeFirstResponder(in: window) === s2.terminalView else { throw TestFailure("Cmd+2 responder handoff failed") }
            (activeFirstResponder(in: window) as? MobileTerminalView)?.insertText("echo B\n")
            guard spy2.flattenedText == "echo B\n", spy1.sentPayloads.count == 1 else { throw TestFailure("Post-Cmd+2 input target drifted") }

            store.selectedSessionID = s3.id; pumpLayout(window)
            let frAfterS3 = activeFirstResponder(in: window)
            guard store.splitLeafIDs == [s1.id, s3.id], store.selectedSessionID == s3.id,
                  case let .split(preservedID, _, _, _, preservedRatio) = store.splitTree?.root,
                  preservedID == rootID, abs(preservedRatio - 0.35) < 1e-9,
                  frAfterS3 === s3.terminalView else {
                throw TestFailure("s3 switch failed: leaves=\(store.splitLeafIDs == [s1.id, s3.id]) sel=\(store.selectedSessionID == s3.id) win=\(s3.terminalView.window === window) s3FR=\(s3.terminalView.isFirstResponder) fr=\(String(describing: frAfterS3))")
            }
            s1.sendCommandText("explicit_s1", executeImmediately: true)
            guard spy1.flattenedText.hasSuffix("explicit_s1\r"), spy3.sentPayloads.isEmpty else {
                throw TestFailure("Explicit-ID input write drifted to focused s3")
            }
            s3.onShortcutAction?(.closeTab); pumpLayout(window)
            guard !store.sessions.contains(where: { $0.id == s3.id }), store.selectedSessionID == s1.id,
                  activeFirstResponder(in: window) === s1.terminalView else {
                throw TestFailure("Cmd+W closing focused s3 did not hand off first responder to surviving s1")
            }
            (activeFirstResponder(in: window) as? MobileTerminalView)?.insertText("after_close\n")
            guard spy1.flattenedText.hasSuffix("after_close\n") else { throw TestFailure("Post-Cmd+W input did not reach s1") }

            s1.onShortcutAction?(.closeTab); pumpLayout(window)
            let frAfterS4 = activeFirstResponder(in: window)
            guard store.selectedSessionID == s4.id, frAfterS4 === s4.terminalView else {
                throw TestFailure("s4 fallback failed: sel=\(store.selectedSessionID == s4.id) win=\(s4.terminalView.window === window) s4FR=\(s4.terminalView.isFirstResponder) fr=\(String(describing: frAfterS4)) s1FR=\(s1.terminalView.isFirstResponder) leaves=\(store.splitLeafIDs.count)")
            }
            (activeFirstResponder(in: window) as? MobileTerminalView)?.insertText("fallback\n")
            guard spy4.flattenedText == "fallback\n" else { throw TestFailure("Recovered tab s4 did not receive input") }
        }

        check("P2-06A A6: Broadcast actual send counts exclude sender, read-only, zero-width, compact, companion, and dismissed") {
            var delivered: [(UUID, Data)] = []
            let store = TerminalStore(maxTerminalLeaves: TerminalSplitTree.maxLeaves) { target, data in
                delivered.append((target.id, data)); target.sendData(data)
            }
            let (s1, s2, s3, sHidden) = (
                MobileTerminalSessionController.makePreviewSession(title: "b-1"),
                MobileTerminalSessionController.makePreviewSession(title: "b-2"),
                MobileTerminalSessionController.makePreviewSession(title: "b-3"),
                MobileTerminalSessionController.makePreviewSession(title: "b-hidden")
            )
            store.registerSessions([s1, s2, s3, sHidden], selecting: s1.id)
            presentStore(store, size: CGSize(width: 1024, height: 768))

            store.setBroadcastInputEnabled(true); s1.terminalView.insertText("single\n")
            guard !store.isBroadcastInputEnabled, delivered.isEmpty else { throw TestFailure("Single pane allowed broadcast") }
            guard store.openSessionInSplit(s2.id), store.openSessionInSplit(s3.id) else { throw TestFailure("3-pane split failed") }
            s1.terminalView.insertText("off\n")
            guard delivered.isEmpty else { throw TestFailure("Broadcast OFF performed sends") }

            store.toggleBroadcastInput(); s1.terminalView.insertText("hello\n")
            guard store.isBroadcastInputEnabled, delivered.count == 2,
                  delivered.map(\.0) == [s2.id, s3.id], delivered.allSatisfy({ $0.1 == Data("hello\n".utf8) }) else {
                throw TestFailure("Broadcast ON expected 2 sends to [s2, s3], got \(delivered.count)")
            }
            delivered.removeAll()
            s2.shareCollabID = "ro-share"; s2.shareCollabPolicy = ShareCollabPolicy(shareId: "ro-share", mode: .readonlySpectate)
            s1.terminalView.insertText("w\n"); s2.terminalView.insertText("ro\n")
            guard delivered.count == 1, delivered[0].0 == s3.id else { throw TestFailure("Read-only exclusion send count mismatch") }

            delivered.removeAll(); store.setCompactWidth(true); s1.terminalView.insertText("c\n")
            store.setCompactWidth(false); s1.terminalView.insertText("r\n")
            guard !store.isBroadcastInputEnabled, delivered.isEmpty else { throw TestFailure("Compact->Regular auto-restored broadcast") }

            store.toggleBroadcastInput(); store.isPresentingWorkspace = false; s1.terminalView.insertText("d\n")
            guard !store.isBroadcastInputEnabled, store.visibleSessionIDs.isEmpty, delivered.isEmpty else {
                throw TestFailure("Dismissed workspace did not clear broadcast with 0 sends")
            }
            presentStore(store, size: CGSize(width: 1024, height: 768)); s1.terminalView.insertText("re\n")
            guard !store.isBroadcastInputEnabled, delivered.isEmpty else { throw TestFailure("Re-presenting auto-restored broadcast") }

            store.toggleBroadcastInput(); store.setCompanionPane(.diff); s1.terminalView.insertText("comp\n")
            guard !store.isBroadcastInputEnabled, delivered.isEmpty else { throw TestFailure("Companion mode did not clear broadcast") }

            var zeroDelivered: [(UUID, Data)] = []
            let narrowStore = TerminalStore(maxTerminalLeaves: TerminalSplitTree.maxLeaves) { target, data in
                zeroDelivered.append((target.id, data)); target.sendData(data)
            }
            let chain = (1...8).map { MobileTerminalSessionController.makePreviewSession(title: "z-\($0)") }
            narrowStore.registerSessions(chain, selecting: chain[0].id)
            for idx in 1..<8 { guard narrowStore.splitSession(chain[idx - 1].id, axis: .horizontal, inserting: chain[idx].id) else { throw TestFailure("Chain split failed") } }
            presentStore(narrowStore, size: CGSize(width: 768, height: 1024))
            narrowStore.toggleBroadcastInput()
            chain[0].terminalView.insertText("vis\n"); chain[7].terminalView.insertText("col\n")
            guard narrowStore.visibleSessionIDs == [chain[0].id, chain[1].id, chain[2].id],
                  zeroDelivered.count == 2, zeroDelivered.map(\.0) == [chain[1].id, chain[2].id] else {
                throw TestFailure("Collapsed/zero-width leaves received broadcast sends: \(zeroDelivered.count)")
            }

            let hostModel = MobileAppModel(autoBootstrap: false)
            let liveChain = (1...8).map { MobileTerminalSessionController.makePreviewSession(title: "lz-\($0)") }
            hostModel.terminalStore.registerSessions(liveChain, selecting: liveChain[0].id)
            for idx in 1..<8 { _ = hostModel.terminalStore.splitSession(liveChain[idx - 1].id, axis: .horizontal, inserting: liveChain[idx].id) }
            hostModel.terminalStore.isPresentingWorkspace = true
            let narrowWindow = try makeHostedWorkspace(model: hostModel, forcedSize: CGSize(width: 768, height: 1024))
            defer { narrowWindow.isHidden = true }
            guard liveChain[0].terminalView.window === narrowWindow, liveChain[7].terminalView.window == nil,
                  !hostModel.terminalStore.visibleSessionIDs.contains(liveChain[7].id) else {
                throw TestFailure("Collapsed 8th leaf was mounted or visible in 768pt host")
            }
        }

        check("P2-06A A7: Telemetry, Diff, and SFTP companions are operable with 0 tree leaves and compact/regular keeps sessions") {
            let model = MobileAppModel(autoBootstrap: false)
            let servers = [
                ServerDefinition(id: FleetStore.demoIDs[0], name: "prod-01", host: "198.51.100.10", port: 22, username: "deploy", authentication: .password, privateKeyPath: "", usesSSHConfig: false, connectionTimeoutSeconds: 20),
                ServerDefinition(id: FleetStore.demoIDs[1], name: "mysql-01", host: "198.51.100.11", port: 22, username: "dba", authentication: .password, privateKeyPath: "", usesSSHConfig: false, connectionTimeoutSeconds: 20),
            ]
            model.fleetStore.configureForPreview(cloudHosts: FleetStore.demoFleetSnapshots(), localServers: servers, isDemoMode: true, hasCompletedInitialPoll: true, lastPollAt: Date())
            let s1 = MobileTerminalSessionController.makePreviewSession(
                title: "prod-01", target: .init(serverID: FleetStore.demoIDs[0].uuidString, host: "sftp-companion.example.invalid", port: 22, username: "deploy")
            )
            let s2 = MobileTerminalSessionController.makePreviewSession(
                title: "mysql-01", target: .init(serverID: FleetStore.demoIDs[1].uuidString, host: "mysql-companion.example.invalid", port: 22, username: "dba")
            )
            let summary = CockpitAutopilotSummary(
                id: "sum-a7", goal: "Fix SFTP resume", sessionID: s1.id.uuidString,
                subtasksPassed: 1, subtasksTotal: 1, diffPatch: MobileDiffSampleData.sftpResumePatch
            )
            model.cockpitStore.autopilotSummaries = [summary]
            let store = model.terminalStore
            store.registerSessions([s1, s2], selecting: s1.id)
            guard store.openSessionInRightSplit(s2.id) else { throw TestFailure("Expected dual split") }
            store.focusSession(id: s1.id); store.isPresentingWorkspace = true
            let window = try makeHostedWorkspace(model: model); defer { window.isHidden = true }

            store.setWorkspaceMode(.telemetryAndTerminal); pumpLayout(window)
            let f50 = s1.terminalView.convert(s1.terminalView.bounds, to: window)
            let compHit = window.hitTest(CGPoint(x: max(20, f50.minX * 0.5), y: f50.midY), with: nil)
            let termHit = window.hitTest(CGPoint(x: f50.midX, y: f50.midY), with: nil)
            guard store.companionPane == .telemetry, store.splitLeafIDs == [s1.id], store.visibleSessionIDs == [s1.id],
                  f50.minX > 100, compHit != nil, compHit !== s1.terminalView, termHit === s1.terminalView else {
                throw TestFailure("Telemetry companion failed live hit-test or layout invariant")
            }
            store.setCompanionFraction(0.64); pumpLayout(window)
            let f64 = s1.terminalView.convert(s1.terminalView.bounds, to: window)
            guard f64.minX > f50.minX + 20, f64.width < f50.width - 20 else { throw TestFailure("Companion divider resize failed") }
            store.resetCompanionFraction(); pumpLayout(window)

            store.setWorkspaceMode(.diffAndTerminal); pumpLayout(window)
            let fDiff = s1.terminalView.convert(s1.terminalView.bounds, to: window)
            let diffHit = window.hitTest(CGPoint(x: max(20, fDiff.minX * 0.5), y: fDiff.midY), with: nil)
            let parsedDoc = UnifiedDiffParser.parse(MobileDiffSampleData.sftpResumePatch, policy: .default, parseCollapsedLines: false)
            guard store.companionPane == .diff, store.splitLeafIDs == [s1.id], diffHit != nil, diffHit !== s1.terminalView,
                  MobileDiffTerminalBridge.matches(summary, sessionID: s1.id, ptySessionID: ""),
                  MobileDiffTerminalBridge.patch(for: summary, isDemoMode: false) == MobileDiffSampleData.sftpResumePatch,
                  !parsedDoc.files.isEmpty, MobileDiffTerminalBridge.reviewPayload("check line 12", bracketedPasteMode: true) != nil else {
                throw TestFailure("Diff companion operability or patch binding failed")
            }

            store.setWorkspaceMode(.sftpAndTerminal); pumpLayout(window)
            let fSftp = s1.terminalView.convert(s1.terminalView.bounds, to: window)
            let sftpArea = CGRect(x: 0, y: 0, width: max(1, fSftp.minX - 10), height: window.bounds.height)
            let sftpHit = window.hitTest(CGPoint(x: sftpArea.midX, y: fSftp.midY), with: nil)
            guard store.companionPane == .sftp, store.splitLeafIDs == [s1.id], sftpHit != nil, sftpHit !== s1.terminalView,
                  containsView(ofType: UINavigationBar.self, in: window, within: sftpArea, window: window) else {
                throw TestFailure("SFTP companion did not mount interactive embedded navigation chrome")
            }
            s1.phase = .connecting; pumpLayout(window)
            guard s1.terminalView.window === window, store.splitLeafIDs == [s1.id] else { throw TestFailure("SFTP phase switch detached terminal") }
            s1.phase = .connected

            store.setWorkspaceMode(.sideBySideTerminals)
            store.setCompactWidth(true)
            guard store.visibleSessionIDs == [store.selectedSessionID!], store.sessions.count == 2, store.splitLeafIDs == [s1.id, s2.id] else {
                throw TestFailure("Compact width did not preserve sessions and tree")
            }
            store.setCompactWidth(false)
            guard store.visibleSessionIDs == [s1.id, s2.id] else { throw TestFailure("Returning to regular width did not restore split visibility") }
        }

        check("P2-06A A8: Notification suppression follows displayed set (incl. zero-width & dismissed) and appearance baseline holds") {
            let store = TerminalStore(maxTerminalLeaves: TerminalSplitTree.maxLeaves)
            let (s1, s2, s3) = (
                MobileTerminalSessionController.makePreviewSession(title: "prod-01"),
                MobileTerminalSessionController.makePreviewSession(title: "mysql-01"),
                MobileTerminalSessionController.makePreviewSession(title: "staging")
            )
            store.registerSessions([s1, s2, s3], selecting: s1.id)
            guard store.openSessionInRightSplit(s2.id), store.focusSession(id: s1.id) else { throw TestFailure("Demo split init failed") }
            presentStore(store, size: CGSize(width: 1024, height: 768))

            let coordinator = MobileLifecycleCoordinator(); coordinator.terminalStore = store; coordinator.handleSceneActiveChanged(true)
            guard coordinator.shouldSuppressNotification(for: s1.id), coordinator.shouldSuppressNotification(for: s2.id),
                  !coordinator.shouldSuppressNotification(for: s3.id) else { throw TestFailure("Foreground split suppression mismatch") }
            store.setCompactWidth(true)
            guard coordinator.shouldSuppressNotification(for: s1.id), !coordinator.shouldSuppressNotification(for: s2.id) else {
                throw TestFailure("Compact suppression mismatch")
            }
            store.setCompactWidth(false); store.setCompanionPane(.telemetry)
            guard coordinator.shouldSuppressNotification(for: s1.id), !coordinator.shouldSuppressNotification(for: s2.id) else {
                throw TestFailure("Companion suppression mismatch")
            }
            coordinator.handleSceneActiveChanged(false)
            guard !coordinator.shouldSuppressNotification(for: s1.id) else { throw TestFailure("Background scene suppressed notification") }
            coordinator.handleSceneActiveChanged(true); store.isPresentingWorkspace = false
            guard !coordinator.shouldSuppressNotification(for: s1.id) else { throw TestFailure("Dismissed workspace suppressed notification") }

            let narrow = TerminalStore(maxTerminalLeaves: TerminalSplitTree.maxLeaves)
            let chain = (1...8).map { MobileTerminalSessionController.makePreviewSession(title: "n-\($0)") }
            narrow.registerSessions(chain, selecting: chain[0].id)
            for idx in 1..<8 { _ = narrow.splitSession(chain[idx - 1].id, axis: .horizontal, inserting: chain[idx].id) }
            presentStore(narrow, size: CGSize(width: 768, height: 1024)); coordinator.terminalStore = narrow
            guard coordinator.shouldSuppressNotification(for: chain[0].id), !coordinator.shouldSuppressNotification(for: chain[7].id) else {
                throw TestFailure("Collapsed zero-width leaf suppressed notification")
            }

            s1.resetTerminalFontSize(); let baseSize = s1.fontSize; s1.adjustTerminalFontSize(by: 1.5)
            guard abs(s1.fontSize - (baseSize + 1.5)) < 0.01, abs(s2.fontSize - s1.fontSize) < 0.01 else {
                throw TestFailure("P2-06-0 bindTerminalAppearance/adjustTerminalFontSize propagation regressed")
            }
            s1.resetTerminalFontSize()
        }
    }
}
#endif
