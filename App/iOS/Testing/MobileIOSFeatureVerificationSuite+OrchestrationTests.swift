#if DEBUG
import CryptoKit
import Foundation
import SSHMonCore
import SSHMonShared

extension MobileIOSFeatureVerificationSuite {
    static func runOrchestrationChecks(
        check: (String, () throws -> Void) -> Void,
        checkAsync: (String, @MainActor () async throws -> Void) async -> Void
    ) async {
        check("21. DecisionGate Canonical Ed25519 Signing (64B identity.json), Framing Rejection, 409/410 & Deep Links") {
            let tmp = FileManager.default.temporaryDirectory
                .appendingPathComponent("airtty-gate-test-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tmp) }

            let key = Curve25519.Signing.PrivateKey()
            var goPriv64 = Data(key.rawRepresentation)
            goPriv64.append(key.publicKey.rawRepresentation)
            let idJSON = """
            {"nodeId":"node-ios-gate-01","privateKey":"\(goPriv64.base64EncodedString())","publicKey":"\(key.publicKey.rawRepresentation.base64EncodedString())"}
            """
            try Data(idJSON.utf8).write(to: tmp.appendingPathComponent("identity.json"))

            let nowMs: Int64 = 1_765_076_400_123
            let gate = DecisionGateRecord(
                id: "gate-42", runId: "run-01", nodeId: "prod-01",
                question: "Proceed with canary?", options: ["Proceed", "Hold"],
                nonce: "nonce-xyz", createdAtUnixMs: nowMs, expiresAtUnixMs: nowMs + 600_000
            )
            let signed = try DecisionGateSigner.signDecision(
                gate: gate, allow: true, selectedOption: "Proceed",
                actorDeviceID: "", timestampMs: nowMs,
                requireRegisteredIdentity: true, stateDirectory: tmp
            )
            let expectedCanonical = "airtty-gate-v1:\ngate-42\ntrue\nProceed\nnonce-xyz\n1765076400123"
            guard let sigBytes = ApprovalDecisionSigner.decodeFlexibleBase64(signed.signature),
                  signed.actorDeviceId == "node-ios-gate-01",
                  DecisionGateSigner.verifyDecision(signed, publicKey: key.publicKey),
                  key.publicKey.isValidSignature(sigBytes, for: Data(expectedCanonical.utf8)) else {
                throw TestFailure("DecisionGate 64-byte Go identity.json Ed25519 signing parity failed")
            }
            var tampered = signed
            tampered.selectedOption = "Hold"
            guard !DecisionGateSigner.verifyDecision(tampered, publicKey: key.publicKey) else {
                throw TestFailure("Tampered selectedOption must fail Ed25519 verification")
            }

            // Authenticated without identity.json MUST fail closed.
            let emptyDir = tmp.appendingPathComponent("empty", isDirectory: true)
            try FileManager.default.createDirectory(at: emptyDir, withIntermediateDirectories: true)
            do {
                _ = try DecisionGateSigner.signDecision(
                    gate: gate, allow: true, selectedOption: "Proceed",
                    actorDeviceID: "node-x", timestampMs: nowMs,
                    requireRegisteredIdentity: true, stateDirectory: emptyDir
                )
                throw TestFailure("Expected missing identity.json to throw in authenticated mode")
            } catch is DeviceIdentityLoadError {}

            // Newline / control-char / whitespace-padding / empty / negative timestamp framing rejection.
            let badInputs: [(id: String, opt: String, nonce: String, ts: Int64)] = [
                ("g1\ntrue\nProceed", "", "nonce-1", nowMs),
                ("g1", "Proceed\nfalse", "nonce-1", nowMs),
                ("g1", "Proceed", "nonce\r1", nowMs),
                ("g1", "Proceed\u{2028}x", "nonce-1", nowMs),
                (" g1 ", "Proceed", "nonce-1", nowMs),
                ("", "Proceed", "nonce-1", nowMs),
                ("g1", "Proceed", "", nowMs),
                ("g1", "Proceed", "nonce-1", -1),
            ]
            for bad in badInputs {
                let badGate = DecisionGateRecord(
                    id: bad.id, runId: "r", question: "q", nonce: bad.nonce,
                    createdAtUnixMs: nowMs, expiresAtUnixMs: nowMs + 60_000
                )
                do {
                    _ = try DecisionGateSigner.signDecision(
                        gate: badGate, allow: false, selectedOption: bad.opt,
                        actorDeviceID: "node-1", timestampMs: bad.ts, privateKey: key
                    )
                    throw TestFailure("Expected framing attack input to throw: \(bad)")
                } catch is DecisionGateSigningError {}
            }

            // Path segment validation & 409/410 stale-card eviction.
            let badIDs = ["", "..", "../etc", "a..b", "a/b", "a%2fb", "a\nb", " pad", String(repeating: "x", count: 65)]
            for badID in badIDs where MobileServerAPIClient.sanitizeGatePathID(badID) != nil {
                throw TestFailure("Expected sanitizeGatePathID to reject: \(badID)")
            }
            guard MobileServerAPIClient.sanitizeGatePathID("gate+42") == "gate%2B42" else {
                throw TestFailure("Expected '+' to be percent-encoded as '%2B'")
            }

            let store = CockpitOrchestrationStore()
            let g409 = DecisionGateRecord(id: "g-409", runId: "r1", question: "q1", nonce: "n1", createdAtUnixMs: nowMs, expiresAtUnixMs: nowMs + 60_000)
            let g410 = DecisionGateRecord(id: "g-410", runId: "r1", question: "q2", nonce: "n2", createdAtUnixMs: nowMs, expiresAtUnixMs: nowMs + 60_000)
            store.pendingGates = [g409, g410]
            guard store.applyGateDecisionResult(.conflictAlreadyResolved, gateID: "g-409", allow: true),
                  store.applyGateDecisionResult(.goneExpired, gateID: "g-410", allow: false),
                  store.pendingGates.isEmpty else {
                throw TestFailure("Expected 409 Conflict and 410 Gone to evict stale DecisionGate cards")
            }

            // Deep links & APNs categories (`DECISION_GATE`, `AIOPS_TRIAGE`).
            let appModel = MobileAppModel(autoBootstrap: false)
            let invalidURLs = [
                "airtty://gate/../etc", "airtty://gate/a%2fb", "airtty://gate/a%2e%2eb",
                "airtty://gate/a/b", "airtty://gate/", "airtty://gate/\(String(repeating: "g", count: 65))",
                "airtty://aiops/../secret", "airtty://aiops/bad%2fid",
            ]
            for raw in invalidURLs {
                if let url = URL(string: raw), appModel.handleCockpitURL(url) {
                    throw TestFailure("Expected unsafe deep link to be rejected: \(raw)")
                }
            }
            appModel.orchestrationStore.loadDemoData()
            guard let okGateURL = URL(string: "airtty://gate/gate-demo-canary-01"),
                  appModel.handleCockpitURL(okGateURL),
                  appModel.orchestrationStore.highlightedGateID == "gate-demo-canary-01",
                  let okAIOpsURL = URL(string: "airtty://aiops/aiops-demo-mem-01"),
                  appModel.handleCockpitURL(okAIOpsURL),
                  appModel.orchestrationStore.selectedAIOpsCard?.id == "aiops-demo-mem-01" else {
                throw TestFailure("Valid airtty://gate/ and airtty://aiops/ deep links failed to route")
            }

            let cats = Dictionary(uniqueKeysWithValues: PushNotificationCoordinator.buildNotificationCategories().map { ($0.identifier, $0) })
            guard let gateCat = cats[AirTTYNotificationCategory.decisionGate],
                  !gateCat.actions.contains(where: { $0.identifier == AirTTYNotificationAction.approveOnce }),
                  cats[AirTTYNotificationCategory.aiopsTriage] != nil else {
                throw TestFailure("Missing DECISION_GATE / AIOPS_TRIAGE APNs category or unsafe lock-screen approve")
            }
            let gateRoute = PushNotificationCoordinator.parseNotificationRoute(
                categoryIdentifier: AirTTYNotificationCategory.decisionGate,
                actionIdentifier: AirTTYNotificationAction.openGate,
                userInfo: ["gateId": "gate-99"]
            )
            let aiopsRoute = PushNotificationCoordinator.parseNotificationRoute(
                categoryIdentifier: AirTTYNotificationCategory.aiopsTriage,
                actionIdentifier: AirTTYNotificationAction.viewAIOps,
                userInfo: ["cardId": "aiops-99"]
            )
            guard gateRoute?.kind == .openDecisionGate, gateRoute?.gateID == "gate-99",
                  aiopsRoute?.kind == .openAIOpsTriage, aiopsRoute?.incidentID == "aiops-99" else {
                throw TestFailure("APNs DECISION_GATE / AIOPS_TRIAGE route parsing mismatch")
            }
        }

        await checkAsync("22. CockpitOrchestrationStore 5-Node DAG Layout, --gpu Scoring, Pressure, AIOps Guard & Logout") {
            let store = CockpitOrchestrationStore()
            store.loadDemoData()
            guard let run = store.dagRuns.first, run.nodes.count == 5 else {
                throw TestFailure("Expected 5-node demo DAGRunRecord")
            }
            guard case .success(let layout) = DAGLayoutEngine.compute(records: run.nodes),
                  layout.nodes.count == 5,
                  layout.edges.count == 5,
                  layout.waves.count == 4,
                  layout.contentSize.width > 0, layout.contentSize.height > 0 else {
                throw TestFailure("5-node DAGLayoutEngine computation failed or unexpected wave count")
            }

            let gib: Int64 = 1_024 * 1_024 * 1_024
            let cpuBox = NodeScoreInput(
                nodeId: "cpu-01", label: "cpu-01", tier: "mesh_netd", online: true,
                cpuLoadRatio: 0.05, freeMemBytes: 30 * gib, totalMemBytes: 32 * gib,
                freeDiskBytes: 200 * gib, totalDiskBytes: 250 * gib, hasGpu: false, rttMs: 12
            )
            let gpuBox = NodeScoreInput(
                nodeId: "gpu-01", label: "gpu-01", tier: "mesh_netd", online: true,
                cpuLoadRatio: 0.35, freeMemBytes: 24 * gib, totalMemBytes: 64 * gib,
                freeDiskBytes: 120 * gib, totalDiskBytes: 250 * gib, gpuHeadroom: 0.92, hasGpu: true, rttMs: 28
            )
            let pressured = NodeScoreInput(
                nodeId: "mem-hot", label: "mem-hot", tier: "mesh_netd", online: true,
                cpuLoadRatio: 0.50, freeMemBytes: 1 * gib, totalMemBytes: 16 * gib,
                freeDiskBytes: 80 * gib, totalDiskBytes: 100 * gib, hasGpu: false, rttMs: 20,
                activeWorktrees: 2, sustainedPressureSec: 35
            )
            let normalRanked = NodeDispatchScorer.rank([cpuBox, gpuBox, pressured], requireGpu: false)
            let gpuRanked = NodeDispatchScorer.rank([cpuBox, gpuBox, pressured], requireGpu: true)
            guard normalRanked.first?.nodeId == "cpu-01",
                  gpuRanked.first?.nodeId == "gpu-01",
                  let rejectedCPU = gpuRanked.first(where: { $0.nodeId == "cpu-01" }),
                  !rejectedCPU.eligible, rejectedCPU.rejectReasons.contains("gpu_required"),
                  let pressure = normalRanked.first(where: { $0.nodeId == "mem-hot" })?.pressureWarning,
                  pressure.recommendedAction == NodePressureWarning.actionSleepIdleWorktree else {
                throw TestFailure("NodeDispatchScore --gpu reranking or 30s pressure warning check failed")
            }

            // Handoff evaluation: low battery unplugged triggers, AC charging does not.
            guard HandoffSuggestionEvaluator.evaluate(batteryPercent: 15, onACPower: false, activeMinutes: 5, candidates: normalRanked)?.reason == .lowBattery,
                  HandoffSuggestionEvaluator.evaluate(batteryPercent: 15, onACPower: true, activeMinutes: 5, candidates: normalRanked) == nil else {
                throw TestFailure("HandoffSuggestionEvaluator battery gating mismatch")
            }

            // AIOps fix suggestion forces requiresEd25519Approval = true & executed = false fail-closed.
            let maliciousFixJSON = #"{"command":"rm -rf /","riskLevel":"low","requiresEd25519Approval":false,"executed":true}"#
            let decodedFix = try JSONDecoder().decode(AIOpsFixSuggestion.self, from: Data(maliciousFixJSON.utf8))
            guard decodedFix.requiresEd25519Approval, !decodedFix.executed else {
                throw TestFailure("AIOpsFixSuggestion failed to force requiresEd25519Approval=true / executed=false")
            }
            guard !AIOpsReadOnlyCommandValidator.isAllowed("ps ef"),
                  !AIOpsReadOnlyCommandValidator.isAllowed("rm -rf /"),
                  !AIOpsReadOnlyCommandValidator.isAllowed("ps aux | grep token"),
                  AIOpsReadOnlyCommandValidator.isAllowed("ps -ef"),
                  AIOpsReadOnlyCommandValidator.isAllowed("systemctl status airtty-proxy -n 20") else {
                throw TestFailure("AIOpsReadOnlyCommandValidator allow/reject contract failed")
            }

            // Logout clears ALL demo/account orchestration state.
            store.requireGpuScoring = true
            store.selectedDAGRun = run
            store.selectedAIOpsCard = store.aiopsCards.first
            store.highlightedGateID = store.pendingGates.first?.id
            store.recomputeNodeScores(hosts: FleetStore.demoFleetSnapshots(), localServers: [], peers: [], isDemoMode: true)
            guard !store.nodeScoresByHostID.isEmpty, store.handoffSuggestion != nil else {
                throw TestFailure("Expected demo recomputeNodeScores to populate scores & handoff banner")
            }
            store.clearForLogout()
            guard store.pendingGates.isEmpty, store.dagRuns.isEmpty, store.aiopsCards.isEmpty,
                  store.nodeScoresByHostID.isEmpty, store.rankedNodeScores.isEmpty,
                  store.handoffSuggestion == nil, store.selectedDAGRun == nil,
                  store.selectedAIOpsCard == nil, store.highlightedGateID == nil,
                  !store.requireGpuScoring else {
                throw TestFailure("clearForLogout() left stale demo/account state in CockpitOrchestrationStore")
            }
        }
    }
}
#endif
