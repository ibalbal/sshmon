import os
import SwiftUI
import XCTest
@testable import SSHMonApp

/// ACC-00-H deterministic state-machine, monotonic-clock, single-terminal-authority,
/// keyed async-responder, and exhaustive bilingual / §4.4 disclosure tests.
/// Visual contrast, AX2 symbol clearance, real `NSScrollView` scroll, layout-frame, and
/// 64-PNG snapshot tests live in `RemoteAccessPrototypeTests+VisualAudit.swift`.
@MainActor
final class RemoteAccessPrototypeTests: XCTestCase {
    let baseNow = RemoteAccessPrototypeClock.referenceNow

    // MARK: - 1. Monotonic Live Clock & Host Single-Terminal-Authority Event Bridge

    func testLiveMonotonicClockAndBidirectionalConfirmationBridge() throws {
        // Real .live() clock backed by controllable monotonic elapsed seconds — NO timer ticks invoked.
        let elapsed = OSAllocatedUnfairLock<TimeInterval>(initialState: 0)
        let liveClock = RemoteAccessPrototypeClockSource.live(startingAt: baseNow) { elapsed.withLock { $0 } }
        let ctrl = RemoteAccessPrototypeSceneController(scene: .confirmationOwn, clock: liveClock)
        let ownID = try XCTUnwrap(ctrl.confirmationQueue.activeRequest?.requestID)

        XCTAssertEqual(ctrl.confirmationQueue.activeRequest?.requiredPrivacyDisclosures, RemoteAccessPrototypeScene.confirmationOwn.displayedPrivacyDisclosures)
        XCTAssertEqual(ctrl.clientPendingRequest.request.requiredPrivacyDisclosures, RemoteAccessPrototypeScene.confirmationOwn.displayedPrivacyDisclosures)
        let guestCtrl = RemoteAccessPrototypeSceneController(scene: .confirmationGuest, clock: .fixed(baseNow))
        XCTAssertEqual(guestCtrl.clientPendingRequest.request.requiredPrivacyDisclosures, RemoteAccessPrototypeScene.confirmationGuest.displayedPrivacyDisclosures)

        // Advance underlying monotonic time +43s WITHOUT calling refreshClock(); late allowOnce MUST fail closed!
        elapsed.withLock { $0 = 43 }
        XCTAssertFalse(ctrl.confirmationQueue.submitDecision(.allowOnce, for: ownID))
        XCTAssertEqual(ctrl.confirmationQueue.lastResolution, .expired(requestID: ownID))
        XCTAssertEqual(ctrl.clientPendingRequest.outcome, .expired)
        XCTAssertFalse(ctrl.clientPendingRequest.cancel())

        // Sampling-counting clock guarding against dual-sampling split-brain:
        // sample #1 (init)=0s, sample #2=41s (not expired), sample #3+=43s (expired).
        // Old dual-sampling client+host code would settle client=.canceled while host=.expired;
        // single host authority samples once (41s) so BOTH agree on .canceledByClient/.canceled!
        let dualSampleCalls = OSAllocatedUnfairLock<Int>(initialState: 0)
        let dualClock = RemoteAccessPrototypeClockSource.live(startingAt: baseNow) {
            let n = dualSampleCalls.withLock { $0 += 1; return $0 }
            if n == 1 { return 0 }
            return n == 2 ? 41 : 43
        }
        let dualCtrl = RemoteAccessPrototypeSceneController(scene: .confirmationOwn, clock: dualClock)
        let dualID = try XCTUnwrap(dualCtrl.confirmationQueue.activeRequest?.requestID)
        XCTAssertTrue(dualCtrl.clientPendingRequest.cancel())
        XCTAssertEqual(dualCtrl.confirmationQueue.lastResolution, .canceledByClient(requestID: dualID))
        XCTAssertEqual(dualCtrl.clientPendingRequest.outcome, .canceled)

        // When host's authoritative sample crosses deadline (43s), BOTH host and client settle on .expired!
        let expiredCancelElapsed = OSAllocatedUnfairLock<TimeInterval>(initialState: 0)
        let expiredCancelClock = RemoteAccessPrototypeClockSource.live(startingAt: baseNow) { expiredCancelElapsed.withLock { $0 } }
        let expiredCancelCtrl = RemoteAccessPrototypeSceneController(scene: .confirmationOwn, clock: expiredCancelClock)
        let expiredCancelID = try XCTUnwrap(expiredCancelCtrl.confirmationQueue.activeRequest?.requestID)
        expiredCancelElapsed.withLock { $0 = 43 }
        XCTAssertFalse(expiredCancelCtrl.clientPendingRequest.cancel())
        XCTAssertEqual(expiredCancelCtrl.confirmationQueue.lastResolution, .expired(requestID: expiredCancelID))
        XCTAssertEqual(expiredCancelCtrl.clientPendingRequest.outcome, .expired)

        // Client -> Host cancel before deadline drops ONLY target requestID on host, preserves queued items!
        let cancelCtrl = RemoteAccessPrototypeSceneController(scene: .confirmationOwn, clock: .fixed(baseNow))
        let cancelID = try XCTUnwrap(cancelCtrl.confirmationQueue.activeRequest?.requestID)
        XCTAssertTrue(cancelCtrl.clientPendingRequest.cancel())
        XCTAssertEqual(cancelCtrl.clientPendingRequest.outcome, .canceled)
        XCTAssertEqual(cancelCtrl.confirmationQueue.lastResolution, .canceledByClient(requestID: cancelID))
        XCTAssertFalse(cancelCtrl.confirmationQueue.submitDecision(.allowOnce, for: cancelID))
        XCTAssertEqual(cancelCtrl.confirmationQueue.activeRequest?.displayHintDeviceName, "iPad Pro")
        XCTAssertEqual(cancelCtrl.confirmationQueue.queuedCount, 1)

        // Host -> Client allowOnce, alwaysAllow, and Deny sync terminal outcomes to isolated client.
        let allowOnceCtrl = RemoteAccessPrototypeSceneController(scene: .confirmationOwn, clock: .fixed(baseNow))
        XCTAssertTrue(allowOnceCtrl.confirmationQueue.submitDecision(.allowOnce, for: try XCTUnwrap(allowOnceCtrl.confirmationQueue.activeRequest?.requestID)))
        XCTAssertEqual(allowOnceCtrl.clientPendingRequest.outcome, .allowed)

        let alwaysCtrl = RemoteAccessPrototypeSceneController(scene: .confirmationOwn, clock: .fixed(baseNow))
        XCTAssertTrue(alwaysCtrl.confirmationQueue.submitDecision(.alwaysAllow, for: try XCTUnwrap(alwaysCtrl.confirmationQueue.activeRequest?.requestID)))
        XCTAssertEqual(alwaysCtrl.clientPendingRequest.outcome, .allowed)

        let guestID = try XCTUnwrap(guestCtrl.confirmationQueue.activeRequest?.requestID)
        XCTAssertFalse(guestCtrl.confirmationQueue.submitDecision(.alwaysAllow, for: guestID))
        XCTAssertTrue(guestCtrl.confirmationQueue.submitDecision(.deny, for: guestID))
        XCTAssertEqual(guestCtrl.clientPendingRequest.outcome, .denied)
        XCTAssertEqual(guestCtrl.confirmationQueue.queuedCount, 0)
        XCTAssertFalse(guestCtrl.confirmationQueue.showsQueueFooter)
    }

    func testStructuredResourceTargetsAndWorkOwnershipConsequences() {
        let own = RemoteAccessConfirmationRequest.ownDevice(createdAtAnchor: baseNow)
        guard case .hostAccess(let session, let ports, let lanRules) = own.resourceScope else { return XCTFail("Expected hostAccess") }
        XCTAssertEqual(session?.sessionID, "mpty-ep7-4b1c"); XCTAssertEqual(session?.shellGeneration, 3)
        XCTAssertEqual(ports, [5432, 8080])
        XCTAssertEqual(lanRules, [RemoteAccessLANRule(cidr: "10.20.0.0/24", ports: [443], excludesHostInterfaces: true)])
        let guestSingle = RemoteAccessConfirmationRequest.guestSingleSession(createdAtAnchor: baseNow)
        let zh = RemoteAccessPrototypeCopy(locale: .zhHans), en = RemoteAccessPrototypeCopy(locale: .en)
        XCTAssertTrue(zh.disconnectConsequence(.localHostExisting, scope: guestSingle.resourceScope).contains("原宿主会话继续运行"))
        XCTAssertTrue(en.disconnectConsequence(.localHostExisting, scope: guestSingle.resourceScope).contains("host session keeps running"))
        XCTAssertTrue(zh.disconnectConsequence(.guestCreatedHostedShell, scope: own.resourceScope).contains("立即终止"))
        XCTAssertTrue(en.disconnectConsequence(.guestCreatedHostedShell, scope: own.resourceScope).contains("terminates immediately"))
    }

    // MARK: - 2. Surface 4: Device Removal Preflight -> 409 -> Cancel / Refresh -> Removed

    func testDeviceRemovalControllerPreflight409CancelAndRefreshLifecycle() {
        let zh = RemoteAccessPrototypeCopy(locale: .zhHans), en = RemoteAccessPrototypeCopy(locale: .en)
        let state = RemoteAccessPrototypeSceneController(scene: .deviceRemoval, clock: .fixed(baseNow)).deviceRemoval
        XCTAssertEqual(state.target.publicKeyFingerprint.count, "sha256:".count + 64)
        XCTAssertEqual(zh.deviceRemovalHeaderTitle(for: state.phase), "永久移除设备？")
        XCTAssertNotEqual(zh.retainedLocalWorkNote(.standardLocalWorkPreserved), zh.retainedLocalWorkNote(.localSessionsExplicitlyPreserved(localSessionCount: 2)))
        XCTAssertTrue(en.retainedLocalWorkNote(.localSessionsExplicitlyPreserved(localSessionCount: 2)).contains("2 local sessions"))

        XCTAssertFalse(state.canConfirmRemoval); XCTAssertFalse(state.tapSubmitRemoval())
        state.acknowledgedUnknownRealtime = true
        XCTAssertFalse(state.tapSubmitRemoval())
        XCTAssertEqual(state.phase, .impactChanged(stalePlanVersion: "pv-9f4e2a8c"))

        let post409Cancel = RemoteAccessPrototypeSceneController(scene: .deviceRemoval, clock: .fixed(baseNow)).deviceRemoval
        post409Cancel.acknowledgedUnknownRealtime = true; _ = post409Cancel.tapSubmitRemoval(); post409Cancel.tapCancel()
        XCTAssertEqual(post409Cancel.phase, .canceled(afterImpactChange: true))
        XCTAssertTrue(zh.deviceRemovalCanceledBody(afterImpactChange: true).contains("409 impactChanged"))
        XCTAssertTrue(en.deviceRemovalCanceledBody(afterImpactChange: false).contains("No removal request"))

        state.tapRefreshPlan()
        XCTAssertEqual(state.phase, .preflight); XCTAssertFalse(state.acknowledgedUnknownRealtime)
        XCTAssertTrue(state.tapSubmitRemoval())
        XCTAssertEqual(state.phase, .removed(retiredPlanVersion: "pv-a1c309b1"))
        XCTAssertEqual(zh.deviceRemovalHeaderTitle(for: state.phase), "设备已永久移除")
        XCTAssertTrue(zh.deviceRemovalSharesHeader(shareCount: 2, recipientCount: 3, completed: true).contains("已失效的共享"))
        XCTAssertFalse(state.tapSubmitRemoval())
    }

    // MARK: - 3. Surface 3: Live Clock Lease & All 4 Scope x Receipt Combinations (ZH + EN + Render)

    func testShareRevocationClockAllFourCombinationsAndViewRender() throws {
        let elapsed = OSAllocatedUnfairLock<TimeInterval>(initialState: 0)
        let liveClock = RemoteAccessPrototypeClockSource.live(startingAt: baseNow) { elapsed.withLock { $0 } }
        let ctrl = RemoteAccessPrototypeSceneController(scene: .shareRevocation, clock: liveClock)
        XCTAssertEqual(ctrl.revocationItems[0].receipt.leaseRemainingSeconds(at: ctrl.clock.now), 86)
        elapsed.withLock { $0 = 30 }; ctrl.refreshClock()
        XCTAssertEqual(ctrl.revocationItems[0].receipt.leaseRemainingSeconds(at: ctrl.clock.now), 56)
        elapsed.withLock { $0 = 90 }; ctrl.refreshClock()
        XCTAssertEqual(ctrl.revocationItems[0].receipt.leaseRemainingSeconds(at: ctrl.clock.now), 0)
        XCTAssertTrue(ctrl.revocationItems[0].receipt.isLeaseElapsedWithoutReceipt(at: ctrl.clock.now))

        let pendingActive = RemoteAccessRevocationReceipt.submittedAwaitingDevice(leaseExpiresAt: baseNow.addingTimeInterval(45))
        let pendingElapsed = RemoteAccessRevocationReceipt.submittedAwaitingDevice(leaseExpiresAt: baseNow.addingTimeInterval(-5))
        let confirmedHostKept = RemoteAccessRevocationReceipt.confirmedDisconnected(confirmedAt: "10:15:00", closedAccessCount: 1, terminatedGuestShellCount: 0)
        let confirmedGuestTerm = RemoteAccessRevocationReceipt.confirmedDisconnected(confirmedAt: "10:15:00", closedAccessCount: 1, terminatedGuestShellCount: 1)
        let zh = RemoteAccessPrototypeCopy(locale: .zhHans), en = RemoteAccessPrototypeCopy(locale: .en)

        for scope in [RemoteAccessRevocationScope.singleRecipient, .wholeShare] {
            let zhS = scope.canOwnerReinstate ? "仅你可手动恢复" : "shareRevoked"
            let enS = scope.canOwnerReinstate ? "only you can reinstate" : "shareRevoked"
            for (receipt, zhM, enM) in [
                (pendingActive, "45 秒", "45s left"),
                (pendingElapsed, "不能标记为设备已确认", "not yet confirmed by device"),
                (confirmedHostKept, "原宿主会话保持运行", "original host session stayed running"),
                (confirmedGuestTerm, "访客托管会话", "guest-created hosted shell"),
            ] {
                let dZh = zh.revocationReceiptDetail(scope: scope, receipt: receipt, now: baseNow)
                let dEn = en.revocationReceiptDetail(scope: scope, receipt: receipt, now: baseNow)
                XCTAssertTrue(dZh.contains(zhS) && dZh.contains(zhM), "ZH mismatch: \(dZh)")
                XCTAssertTrue(dEn.contains(enS) && dEn.contains(enM), "EN mismatch: \(dEn)")
                XCTAssertFalse(dEn.unicodeScalars.contains { (0x4E00...0x9FFF).contains($0.value) }, "CJK in revocation EN: \(dEn)")
            }
        }

        let fourItems: [RemoteAccessShareRevocationItem] = [
            .init(id: "c1", shareKind: .singleSession, shareCodeName: "s1", granteePrincipalName: "A", granteeHandle: "a@x", capabilities: [.terminalObserve], crossAccountRelayOnly: true, scope: .singleRecipient, receipt: pendingActive),
            .init(id: "c2", shareKind: .hostWide, shareCodeName: "s2", granteePrincipalName: "B", granteeHandle: "b@x", capabilities: [.filesSFTP], crossAccountRelayOnly: true, scope: .wholeShare, receipt: pendingElapsed),
            .init(id: "c3", shareKind: .singleSession, shareCodeName: "s3", granteePrincipalName: "C", granteeHandle: "c@x", capabilities: [.terminalObserve], crossAccountRelayOnly: true, scope: .singleRecipient, receipt: confirmedHostKept),
            .init(id: "c4", shareKind: .hostWide, shareCodeName: "s4", granteePrincipalName: "D", granteeHandle: "d@x", capabilities: [.terminalManage], crossAccountRelayOnly: true, scope: .wholeShare, receipt: confirmedGuestTerm),
        ]
        let (zh4, _) = try renderBitmapAndPNG(view: RemoteAccessShareRevocationView(items: fourItems, clock: .fixed(baseNow), platform: .macOS, copy: zh), canvas: CGSize(width: 720, height: 1120), scheme: .dark, dynamicTypeSize: .large, locale: Locale(identifier: "zh-Hans"), name: "rev4-zh")
        let (en4, _) = try renderBitmapAndPNG(view: RemoteAccessShareRevocationView(items: fourItems, clock: .fixed(baseNow), platform: .macOS, copy: en), canvas: CGSize(width: 720, height: 1120), scheme: .dark, dynamicTypeSize: .large, locale: Locale(identifier: "en"), name: "rev4-en")
        XCTAssertNotEqual(zh4, en4)
    }

    // MARK: - 4. Keyed Async Responder (Business Failure, Errors, CancellationError, Stale-Token & Out-of-Order DisconnectAll)

    func testAsyncResponderRetryErrorsStaleCancelDevicesAndDisconnectAll() async throws {
        struct SimulatedTransportError: Error {}
        let retrySeq = OSAllocatedUnfairLock<Int>(initialState: 0)
        let retryGate = KeyedAsyncTestGate<String, RemoteAccessRetryOutcome>(honorCancellation: false)
        let disconnectGate = KeyedAsyncTestGate<String, Bool>(honorCancellation: true)

        let responder = RemoteAccessPrototypeResponder(
            serverPlanVersionForSubmission: { $0 == "pv-9f4e2a8c" ? "pv-a1c309b1" : $0 },
            performRetry: { deviceID, attempt in
                let seq = retrySeq.withLock { $0 += 1; return $0 }
                return try await retryGate.wait(key: "\(deviceID)#\(attempt)#\(seq)")
            },
            performDisconnect: { accessID, attempt in
                try await disconnectGate.wait(key: "\(accessID)#\(attempt)")
            }
        )

        let s2 = RemoteAccessPrototypeSceneController(scene: .interactionUnavailable, clock: .fixed(baseNow), responder: responder).interactionUnavailable

        // Path A: .stillUnavailable business failure -> .rejected(2)
        let bizTask = try XCTUnwrap(s2.tapManualRetry())
        try await retryGate.waitUntilWaiting(keys: ["nd-studio-mac#2#1"])
        retryGate.resume(key: "nd-studio-mac#2#1", with: .success(.stillUnavailable))
        try await awaitBounded(bizTask)
        XCTAssertEqual(s2.phase, .rejected(attempt: 2))

        // Path B: non-cancellation transport error -> .rejected(3)
        let errTask = try XCTUnwrap(s2.tapManualRetry())
        try await retryGate.waitUntilWaiting(keys: ["nd-studio-mac#3#2"])
        retryGate.resume(key: "nd-studio-mac#3#2", with: .failure(SimulatedTransportError()))
        try await awaitBounded(errTask)
        XCTAssertEqual(s2.phase, .rejected(attempt: 3))

        // Path C: responder independently throws CancellationError on a live task -> MUST recover to .rejected(4) (never jam)!
        let cancelErrTask = try XCTUnwrap(s2.tapManualRetry())
        try await retryGate.waitUntilWaiting(keys: ["nd-studio-mac#4#3"])
        retryGate.resume(key: "nd-studio-mac#4#3", with: .failure(CancellationError()))
        try await awaitBounded(cancelErrTask)
        XCTAssertEqual(s2.phase, .rejected(attempt: 4))

        // Path D: stale retry completion ignored even when IPC ignores cancellation; fresh retry succeeds cleanly.
        let staleTask = try XCTUnwrap(s2.tapManualRetry())
        try await retryGate.waitUntilWaiting(keys: ["nd-studio-mac#5#4"])
        s2.navigateBackToDevices(); XCTAssertEqual(s2.phase, .devicesList)
        s2.selectDevice(s2.devices[0])
        let freshTask = try XCTUnwrap(s2.tapManualRetry())
        try await retryGate.waitUntilWaiting(keys: ["nd-studio-mac#5#4", "nd-studio-mac#2#5"])
        retryGate.resume(key: "nd-studio-mac#5#4", with: .success(.hostUnlockedConnected))
        try await awaitBounded(staleTask)
        if case .retrying(2, _) = s2.phase {} else { XCTFail("Stale retry corrupted active retry") }
        retryGate.resume(key: "nd-studio-mac#2#5", with: .success(.hostUnlockedConnected))
        try await awaitBounded(freshTask)
        XCTAssertEqual(s2.phase, .connected(.afterManualRetry(deviceName: "Studio MacBook Pro")))

        // Dynamic selected device & connection path.
        s2.selectDevice(s2.devices[1]); XCTAssertEqual(s2.targetDeviceName, "Mac mini Lab")
        XCTAssertEqual(s2.phase, .connected(.directFromDevicesList(deviceName: "Mac mini Lab", availability: .readyAlwaysAllow)))
        s2.selectDevice(s2.devices[2]); XCTAssertEqual(s2.targetDeviceName, "Build Server")
        XCTAssertEqual(s2.phase, .connected(.directFromDevicesList(deviceName: "Build Server", availability: .readyLanDirect(rttMs: 6))))

        // Surface 5: D3/D15 defaults off, mutually exclusive settled states.
        let s5a = RemoteAccessPrototypeSceneController(scene: .metricsOnboarding, clock: .fixed(baseNow)).metricsOnboarding
        XCTAssertEqual(s5a.decision, .undecided); XCTAssertFalse(s5a.liveMetricsEnabled); XCTAssertFalse(s5a.cloudSnapshotUploadEnabled)
        XCTAssertTrue(s5a.enableQuietCompanionMonitoring())
        XCTAssertEqual(s5a.decision, .enabledLiveOnly); XCTAssertTrue(s5a.liveMetricsEnabled); XCTAssertFalse(s5a.cloudSnapshotUploadEnabled)
        XCTAssertFalse(s5a.keepOffForNow())
        let s5b = RemoteAccessPrototypeSceneController(scene: .metricsOnboarding, clock: .fixed(baseNow)).metricsOnboarding
        XCTAssertTrue(s5b.keepOffForNow()); XCTAssertEqual(s5b.decision, .keptOff); XCTAssertFalse(s5b.enableQuietCompanionMonitoring())

        // Surface 6: live elapsed, popover/drawers, keyed out-of-order tapDisconnectAll() & error/CancellationError recovery!
        let elapsed = OSAllocatedUnfairLock<TimeInterval>(initialState: 0)
        let liveClock = RemoteAccessPrototypeClockSource.live(startingAt: baseNow) { elapsed.withLock { $0 } }
        let s6Ctrl = RemoteAccessPrototypeSceneController(scene: .menuBarRoster, clock: liveClock, responder: responder)
        let roster = s6Ctrl.menuBarRoster
        elapsed.withLock { $0 = 65 }; s6Ctrl.refreshClock()
        XCTAssertEqual(roster.entries[0].elapsedText(at: roster.now), "15:33")
        roster.togglePopover(); XCTAssertFalse(roster.isPopoverOpen); roster.togglePopover(); XCTAssertTrue(roster.isPopoverOpen)
        XCTAssertNil(roster.activeDrawer)
        roster.toggleDrawer(.auditLog); XCTAssertEqual(roster.activeDrawer, .auditLog); XCTAssertFalse(roster.auditLogEntries.isEmpty)
        roster.toggleDrawer(.remoteAccessSettings); XCTAssertEqual(roster.activeDrawer, .remoteAccessSettings); XCTAssertFalse(roster.localPolicyEntries.isEmpty)
        roster.toggleDrawer(.remoteAccessSettings); XCTAssertNil(roster.activeDrawer)

        let ownID = roster.entries[0].id, guestID = roster.entries[1].id
        let allTasks = roster.tapDisconnectAll()
        let ownTask = try XCTUnwrap(allTasks[ownID]), guestTask = try XCTUnwrap(allTasks[guestID])
        try await disconnectGate.waitUntilWaiting(keys: ["\(ownID)#1", "\(guestID)#1"])
        XCTAssertEqual(roster.disconnectingIDs, [ownID, guestID]); XCTAssertEqual(roster.entries.count, 2)

        // Out-of-order completion keyed strictly by accessID: resolve GUEST first (false) while OWN is still in-flight!
        disconnectGate.resume(key: "\(guestID)#1", with: .success(false))
        try await awaitBounded(guestTask)
        XCTAssertEqual(roster.failedDisconnectIDs, [guestID]); XCTAssertEqual(roster.disconnectingIDs, [ownID])
        disconnectGate.resume(key: "\(ownID)#1", with: .success(true))
        try await awaitBounded(ownTask)
        XCTAssertEqual(roster.entries.map(\.id), [guestID]); XCTAssertTrue(roster.showsMenuBarIndicator)

        // Non-cancellation error & independent CancellationError on live disconnect task MUST record failedDisconnectIDs.
        let errDisc = try XCTUnwrap(roster.tapDisconnect(accessID: guestID))
        try await disconnectGate.waitUntilWaiting(keys: ["\(guestID)#2"])
        disconnectGate.resume(key: "\(guestID)#2", with: .failure(SimulatedTransportError()))
        try await awaitBounded(errDisc)
        XCTAssertEqual(roster.failedDisconnectIDs, [guestID])

        let cancelErrDisc = try XCTUnwrap(roster.tapDisconnect(accessID: guestID))
        try await disconnectGate.waitUntilWaiting(keys: ["\(guestID)#3"])
        disconnectGate.resume(key: "\(guestID)#3", with: .failure(CancellationError()))
        try await awaitBounded(cancelErrDisc)
        XCTAssertEqual(roster.failedDisconnectIDs, [guestID])

        // Retry #4 succeeds -> empty roster hides menu-bar indicator.
        let okDisc = try XCTUnwrap(roster.tapDisconnect(accessID: guestID))
        try await disconnectGate.waitUntilWaiting(keys: ["\(guestID)#4"])
        disconnectGate.resume(key: "\(guestID)#4", with: .success(true))
        try await awaitBounded(okDisc)
        XCTAssertTrue(roster.entries.isEmpty); XCTAssertFalse(roster.showsMenuBarIndicator)

        // Verify awaitBounded returns TimeoutError promptly against a hung non-cancelling task, then clean up.
        let hungGate = KeyedAsyncTestGate<String, Void>(honorCancellation: false)
        let hungTask = Task { @MainActor in
            do { try await hungGate.wait(key: "hung") } catch { return }
        }
        try await hungGate.waitUntilWaiting(keys: ["hung"])
        let t0 = ContinuousClock.now
        do {
            try await awaitBounded(hungTask, timeoutNanoseconds: 50_000_000)
            XCTFail("Expected TimeoutError on hung non-cancelling task")
        } catch is KeyedAsyncTestGate<String, Bool>.TimeoutError {
            XCTAssertLessThan(t0.duration(to: ContinuousClock.now), .milliseconds(500))
        }
        hungGate.resume(key: "hung", with: .success(()))
        try await awaitBounded(hungTask)
    }

    // MARK: - 5. Exhaustive English Copy CJK Check & Exact Frozen §4.4 Disclosures

    func testExhaustiveEnglishCopyParityAndAllFivePrivacyDisclosures() {
        let zh = RemoteAccessPrototypeCopy(locale: .zhHans), en = RemoteAccessPrototypeCopy(locale: .en)
        let target = RemoteAccessRemovalPlanTarget.initialOffline()
        let enOutputs: [String] =
            RemoteAccessPrototypeCapability.allCases.map { en.capabilityTitle($0) } +
            [RemoteAccessLocalPolicyEntry.Tier.allow, .ask, .deny].map { en.policyTierTitle($0) } +
            [RemoteAccessAuditLogEntry.Outcome.allowedOnce, .denied, .disconnected].map { en.auditOutcomeTitle($0) } +
            [RemoteAccessDeviceRosterEntry.Availability.lockedAskRequired, .readyAlwaysAllow, .readyLanDirect(rttMs: 6)].map { en.deviceAvailabilityBadge($0) } +
            [
                RemoteAccessInteractionUnavailableState.ConnectionPath.afterManualRetry(deviceName: "Mac"),
                .directFromDevicesList(deviceName: "Mini", availability: .readyAlwaysAllow),
                .directFromDevicesList(deviceName: "Box", availability: .readyLanDirect(rttMs: 6)),
                .directFromDevicesList(deviceName: "Mac", availability: .lockedAskRequired),
            ].map { en.connectedToHostDetail($0) } +
            [RemoteAccessConfirmationResolution.allowedOnce(requestID: "r1"), .alwaysAllowed(requestID: "r2"), .denied(requestID: "r3"), .expired(requestID: "r4"), .canceledByClient(requestID: "r5")].map { en.resolutionSummary($0) } +
            [
                en.connectedStatusBadge, en.connectedToHostTitle(deviceName: "Mac"),
                en.principalDisplayName("Lin", role: .ownAccount), en.principalDisplayName("Chen", role: .externalGuest),
                en.sessionTargetSummary(.init(sessionID: "s", shellGeneration: 3, shellName: "zsh"), singleSession: true),
                en.lanRuleSummary(.init(cidr: "10.20.0.0/24", ports: [443], excludesHostInterfaces: true)),
                en.disconnectConsequence(.localHostExisting, scope: .singleSession(.init(sessionID: "s", shellGeneration: 1, shellName: "zsh"))),
                en.disconnectConsequence(.ownDeviceRemoteCreated, scope: .hostAccess(session: nil, forwardedPorts: [], lanRules: [])),
                en.disconnectConsequence(.guestCreatedHostedShell, scope: .hostAccess(session: nil, forwardedPorts: [], lanRules: [])),
                en.needsYourConfirmationBadge, en.confirmationModalTitle, en.authoritativeIdentityLabel, en.deviceHintPrefix,
                en.requestedScopeTitle, en.fullShellRiskTitle, en.singleSessionVisibleOnlyNote, en.allowOnceButton, en.alwaysAllowDeviceButton,
                en.denyButton, en.allowOnceFootnote, en.alwaysAllowFootnote, en.guestNoAlwaysAllowNote, en.clientWaitingTitle, en.clientWaitingSubtitle,
                en.cancelRequestButton, en.countdownText(42), en.queuedRequestsText(2), en.interactionUnavailableTitle, en.interactionUnavailableBadge,
                en.interactionUnavailableBody(deviceName: "Mac"), en.interactionUnavailableGuideTitle, en.interactionUnavailableGuideStep1(deviceName: "Mac"),
                en.interactionUnavailableGuideStep2, en.interactionUnavailableGuestNote, en.retryAfterUnlockButton, en.retryingButton, en.backToDevicesButton,
                en.shareRevocationTitle, en.relayOnlyBadge, en.revocationPendingTitle, en.revocationConfirmedTitle,
                en.revocationScopeBadge(.singleRecipient), en.revocationScopeBadge(.wholeShare),
                en.deviceRemovalHeaderTitle(for: .preflight), en.deviceRemovalHeaderTitle(for: .removed(retiredPlanVersion: "p")), en.deviceRemovalHeaderTitle(for: .canceled(afterImpactChange: true)),
                en.deviceRemovalSnapshotLabel, en.deviceRemovalKeyLabel, en.deviceRemovalLocalRetainedTitle, en.deviceRemovalOfflineWarningTitle,
                en.deviceRemovalOfflineWarningBody, en.deviceRemovalAcknowledgeCheckbox, en.deviceRemovalImpactChangedTitle, en.deviceRemovalImpactChangedBody(stalePlanVersion: "p"),
                en.deviceRemovalCanceledBody(afterImpactChange: false), en.deviceRemovalCanceledBody(afterImpactChange: true),
                en.retainedLocalWorkNote(.standardLocalWorkPreserved), en.retainedLocalWorkNote(.localSessionsExplicitlyPreserved(localSessionCount: 2)),
                en.deviceRemovalSharesHeader(shareCount: 2, recipientCount: 3, completed: false), en.deviceRemovalSharesHeader(shareCount: 2, recipientCount: 3, completed: true),
                en.deviceRemovalSessionsHeader(accessCount: 1, sessionCount: 2, completed: true), en.deviceRemovalShareRow(target.invalidatedShares[0]),
                en.deviceRemovalSessionRow(target.affectedActiveSessions[0]), en.refreshImpactButton, en.confirmRemoveDeviceButton, en.cancelButton,
                en.metricsOnboardingTitle, en.metricsLiveCardTitle, en.metricsLiveDefaultOffBadge, en.metricsLiveEnabledBadge, en.metricsLiveDescription,
                en.cloudUploadCardTitle, en.cloudUploadAlwaysOffBadge, en.cloudUploadDescription, en.phoneCloudUploadDescription, en.enableLiveMetricsButton,
                en.keepMetricsOffButton, en.phoneMetricsOffTitle, en.phoneMetricsOffBody(deviceName: "Mac"), en.rosterHeaderTitle, en.disconnectButton,
                en.disconnectingButton, en.disconnectFailedNotice, en.disconnectAllButton, en.masterSwitchOnBadge, en.auditLogAction,
                en.remoteAccessSettingsAction, en.netdNoticeOrthogonalStrip, en.netdNoticeRestartNowAction, en.connectedCountSubtitle(2),
                en.menuBarActiveAccessibilityLabel(2), en.connectedDuration("14:28"), en.transportBadge(.lanDirect(rttMs: 4)), en.transportBadge(.relayOnlyCrossAccount),
            ] + en.allFiveFrozenPrivacyDisclosures

        for sample in enOutputs {
            XCTAssertFalse(sample.unicodeScalars.contains { (0x4E00...0x9FFF).contains($0.value) }, "CJK leaked in EN: \(sample)")
        }
        XCTAssertTrue(en.cloudUploadDescription.contains("Allow Once") && en.cloudUploadDescription.contains("offline alerts"))
        XCTAssertTrue(en.phoneCloudUploadDescription.contains("Allow Once") && en.phoneCloudUploadDescription.contains("offline alerts"))

        // Exact full-string assertions for ALL 5 frozen §4.4 privacy disclosures (both ZH and EN).
        XCTAssertEqual(zh.privacyDisclosure(.relayAddressHiding), "仅中继（Relay-Only）或跨账号共享下，对端看不到本机局域网 / 公网候选地址与未授权主机指纹。")
        XCTAssertEqual(en.privacyDisclosure(.relayAddressHiding), "Under Relay-Only or cross-account sharing, the peer cannot see your LAN/WAN candidate addresses or unauthorized host fingerprints.")
        XCTAssertEqual(zh.privacyDisclosure(.serverSourceIP), "中继服务器与协调服务器仍可见连接的来源 IP。")
        XCTAssertEqual(en.privacyDisclosure(.serverSourceIP), "Relay and coordination servers can still see the connection source IP.")
        XCTAssertEqual(zh.privacyDisclosure(.persistentDeviceLinkability), "持久设备身份意味着同账号内的设备记录可被关联；仅移除设备会销毁本地身份与密钥。")
        XCTAssertEqual(en.privacyDisclosure(.persistentDeviceLinkability), "Persistent device identity means devices within the same account remain linkable; only removing the device destroys its local identity and keys.")
        XCTAssertEqual(zh.privacyDisclosure(.fullOSShell, localUser: "y"), "授予已有交互 shell 可操作权限（terminal.operate）等同于提供当前系统用户（y）的完整权限，不承诺关闭文件传输即实现系统用户内的文件隔离。")
        XCTAssertEqual(en.privacyDisclosure(.fullOSShell, localUser: "y"), "Granting interactive terminal control (terminal.operate) provides full permissions of local OS user (y); disabling file transfer does not isolate files within the shell.")
        XCTAssertEqual(zh.privacyDisclosure(.irreversibleExecutionAndHostTrust), "已送达对端或已执行的命令无法追溯擦除；在这台主机上登录账号即信任该主机持有账号令牌。")
        XCTAssertEqual(en.privacyDisclosure(.irreversibleExecutionAndHostTrust), "Commands already delivered or executed cannot be retroactively erased; signing in on a host trusts that host to hold account tokens.")
        XCTAssertEqual(Set(RemoteAccessPrototypeScene.allCases.flatMap(\.displayedPrivacyDisclosures)), Set(RemoteAccessPrivacyDisclosureID.allCases))
    }

    private func awaitBounded(_ task: Task<Void, Never>, timeoutNanoseconds: UInt64 = 2_000_000_000) async throws {
        let state = BoundedAwaitState()
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let waiterTask = Task { @MainActor in
                await task.value
                guard !state.resumed else { return }
                state.resumed = true
                state.timerTask?.cancel()
                cont.resume()
            }
            state.timerTask = Task { @MainActor in
                do { try await Task.sleep(nanoseconds: timeoutNanoseconds) } catch { return }
                guard !state.resumed else { return }
                state.resumed = true
                waiterTask.cancel()
                cont.resume(throwing: KeyedAsyncTestGate<String, Bool>.TimeoutError())
            }
        }
    }
}

@MainActor
private final class BoundedAwaitState {
    var resumed = false
    var timerTask: Task<Void, Never>?
}

/// Request-keyed deterministic async gate with bounded waiting and targeted cancel/resume.
@MainActor
final class KeyedAsyncTestGate<Key: Hashable & Sendable, Value: Sendable> {
    struct TimeoutError: Error {}
    private let honorCancellation: Bool
    private var waiters: [Key: CheckedContinuation<Value, Error>] = [:]

    init(honorCancellation: Bool = true) { self.honorCancellation = honorCancellation }

    func wait(key: Key) async throws -> Value {
        if !honorCancellation {
            return try await withCheckedThrowingContinuation { cont in waiters[key] = cont }
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in waiters[key] = cont }
        } onCancel: {
            Task { @MainActor in self.cancel(key: key) }
        }
    }

    func waitUntilWaiting(keys: Set<Key>, timeoutNanoseconds: UInt64 = 2_000_000_000) async throws {
        let deadline = ContinuousClock.now + .nanoseconds(Int64(timeoutNanoseconds))
        while !keys.isSubset(of: Set(waiters.keys)) {
            if ContinuousClock.now >= deadline { throw TimeoutError() }
            try await Task.sleep(nanoseconds: 1_000_000)
        }
    }

    func resume(key: Key, with result: Result<Value, Error>) {
        guard let cont = waiters.removeValue(forKey: key) else { return }
        cont.resume(with: result)
    }

    private func cancel(key: Key) {
        guard let cont = waiters.removeValue(forKey: key) else { return }
        cont.resume(throwing: CancellationError())
    }
}
