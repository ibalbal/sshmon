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
            var tampered = signed; tampered.selectedOption = "Hold"
            var zeroTS = signed; zeroTS.decidedAtUnixMs = 0
            guard !DecisionGateSigner.verifyDecision(tampered, publicKey: key.publicKey),
                  !DecisionGateSigner.verifyDecision(zeroTS, publicKey: key.publicKey) else {
                throw TestFailure("Tampered option or ts==0 must fail Ed25519 verification")
            }

            // Authenticated without identity.json MUST fail closed.
            let emptyDir = tmp.appendingPathComponent("empty", isDirectory: true)
            try FileManager.default.createDirectory(at: emptyDir, withIntermediateDirectories: true)
            do {
                _ = try DecisionGateSigner.signDecision(
                    gate: gate, allow: true, selectedOption: "Proceed", actorDeviceID: "node-x",
                    timestampMs: nowMs, requireRegisteredIdentity: true, stateDirectory: emptyDir
                )
                throw TestFailure("Expected missing identity.json to throw when authenticated")
            } catch is DeviceIdentityLoadError {}

            // Framing injection, ts <= 0, expiry, and oversized selectedOption (>128 scalars / >256 bytes).
            let badInputs: [(String, String, String, Int64)] = [
                ("g1\ntrue\nProceed", "", "nonce-1", nowMs), ("g1", "Proceed\nfalse", "nonce-1", nowMs),
                ("g1", "Proceed", "nonce\r1", nowMs), ("g1", "Proceed\u{2028}x", "nonce-1", nowMs),
                (" g1 ", "Proceed", "nonce-1", nowMs), ("", "Proceed", "nonce-1", nowMs),
                ("g1", "Proceed", "", nowMs), ("g1", "Proceed", "nonce-1", 0), ("g1", "Proceed", "nonce-1", -1),
            ]
            for (bid, bopt, bnonce, bts) in badInputs {
                let badGate = DecisionGateRecord(id: bid, runId: "r", question: "q", nonce: bnonce, createdAtUnixMs: nowMs, expiresAtUnixMs: nowMs + 60_000)
                do {
                    _ = try DecisionGateSigner.signDecision(gate: badGate, allow: false, selectedOption: bopt, actorDeviceID: "n1", timestampMs: bts, privateKey: key, stateDirectory: AirTTYDataRoot.memory().mobileMeshDirectory)
                    throw TestFailure("Expected framing/ts error for \(bid)/\(bts)")
                } catch is DecisionGateSigningError {}
            }
            do {
                _ = try DecisionGateSigner.signDecision(gate: gate, allow: true, selectedOption: "Proceed", actorDeviceID: "n1", timestampMs: gate.expiresAtUnixMs, privateKey: key, stateDirectory: AirTTYDataRoot.memory().mobileMeshDirectory)
                throw TestFailure("Expected ts >= expiresAtUnixMs to throw gateExpired")
            } catch DecisionGateValidationError.gateExpired {}
            for oversized in [String(repeating: "a", count: 129), String(repeating: "测", count: 86)] {
                do {
                    _ = try DecisionGateSigner.signDecision(gate: gate, allow: true, selectedOption: oversized, actorDeviceID: "n1", timestampMs: nowMs, privateKey: key, stateDirectory: AirTTYDataRoot.memory().mobileMeshDirectory)
                    throw TestFailure("Expected oversized selectedOption to throw")
                } catch DecisionGateValidationError.selectedOptionTooLong {}
            }

            // Malformed `.gates` propagates decode errors; path validation & 409/410 eviction.
            if (try? JSONDecoder().decode(PendingDecisionGatesResponse.self, from: Data(#"{"gates":"bad"}"#.utf8))) != nil {
                throw TestFailure("Expected malformed gates schema to fail decoding")
            }
            for badID in ["", "..", "../etc", "a..b", "a/b", "a%2fb", "a\nb", " pad", String(repeating: "x", count: 65)]
                where MobileServerAPIClient.sanitizeGatePathID(badID) != nil {
                throw TestFailure("Expected sanitizeGatePathID to reject: \(badID)")
            }
            guard MobileServerAPIClient.sanitizeGatePathID("gate+42") == "gate%2B42" else {
                throw TestFailure("Expected '+' to encode as '%2B'")
            }
            let store = CockpitOrchestrationStore()
            store.pendingGates = [
                DecisionGateRecord(id: "g-409", runId: "r1", question: "q1", nonce: "n1", createdAtUnixMs: nowMs, expiresAtUnixMs: nowMs + 60_000),
                DecisionGateRecord(id: "g-410", runId: "r1", question: "q2", nonce: "n2", createdAtUnixMs: nowMs, expiresAtUnixMs: nowMs + 60_000),
            ]
            guard store.applyGateDecisionResult(.conflictAlreadyResolved, gateID: "g-409", allow: true),
                  store.applyGateDecisionResult(.goneExpired, gateID: "g-410", allow: false),
                  store.pendingGates.isEmpty else {
                throw TestFailure("Expected 409/410 to evict stale DecisionGate cards")
            }

            // Offline deep-link segment validation (zero background network Task spawned).
            let invalidURLs = [
                "airtty://gate/../etc", "airtty://gate/a%2fb", "airtty://gate/a%2e%2eb",
                "airtty://gate/a/b", "airtty://gate/gate-1%0a", "airtty://gate/gate-1%0d",
                "airtty://gate/gate-1%e2%80%a8", "airtty://gate/%20gate-1",
                "airtty://gate/\(String(repeating: "g", count: 65))", "airtty://aiops/bad%2fid",
            ]
            for raw in invalidURLs {
                if let url = URL(string: raw), MobileAppModel.extractSafeDeepLinkSegment(from: url, maxBytes: 64).valid {
                    throw TestFailure("Expected unsafe deep link to fail validation: \(raw)")
                }
            }
            guard let okGateURL = URL(string: "airtty://gate/gate-demo-canary-01"),
                  MobileAppModel.extractSafeDeepLinkSegment(from: okGateURL, maxBytes: 64) == (true, "gate-demo-canary-01"),
                  let okAIOpsURL = URL(string: "airtty://aiops/aiops-demo-mem-01"),
                  MobileAppModel.extractSafeDeepLinkSegment(from: okAIOpsURL, maxBytes: 64) == (true, "aiops-demo-mem-01") else {
                throw TestFailure("Valid airtty://gate/ or airtty://aiops/ deep link failed parsing")
            }

            // APNs wire parity (`triageID`, `OPEN_IN_APP`, `VIEW_DIAGNOSTIC`, zero APPROVE_ONCE bypass).
            let cats = Dictionary(uniqueKeysWithValues: PushNotificationCoordinator.buildNotificationCategories().map { ($0.identifier, $0) })
            guard let gateCat = cats[AirTTYNotificationCategory.decisionGate],
                  gateCat.actions.map(\.identifier) == [AirTTYNotificationAction.openInApp],
                  let aiopsCat = cats[AirTTYNotificationCategory.aiopsTriage],
                  aiopsCat.actions.contains(where: { $0.identifier == AirTTYNotificationAction.viewDiagnostic }) else {
                throw TestFailure("DECISION_GATE / AIOPS_TRIAGE APNs actions mismatch Go apns.go")
            }
            let gateRoute = PushNotificationCoordinator.parseNotificationRoute(
                categoryIdentifier: AirTTYNotificationCategory.decisionGate,
                actionIdentifier: AirTTYNotificationAction.openInApp,
                userInfo: ["gateID": "gate-99"]
            )
            let aiopsRoute = PushNotificationCoordinator.parseNotificationRoute(
                categoryIdentifier: AirTTYNotificationCategory.aiopsTriage,
                actionIdentifier: AirTTYNotificationAction.viewDiagnostic,
                userInfo: ["triageID": "triage-77"]
            )
            let smuggledGate = PushNotificationCoordinator.parseNotificationRoute(
                categoryIdentifier: AirTTYNotificationCategory.decisionGate,
                actionIdentifier: AirTTYNotificationAction.approveOnce,
                userInfo: ["gateID": "gate-99", "approvalID": "apr-1"]
            )
            let smuggledAIOps = PushNotificationCoordinator.parseNotificationRoute(
                categoryIdentifier: AirTTYNotificationCategory.aiopsTriage,
                actionIdentifier: AirTTYNotificationAction.approveOnce,
                userInfo: ["triageID": "triage-77", "approvalID": "apr-1"]
            )
            let evilGate = PushNotificationCoordinator.parseNotificationRoute(
                categoryIdentifier: AirTTYNotificationCategory.decisionGate,
                actionIdentifier: AirTTYNotificationAction.openInApp,
                userInfo: ["gateID": "../evil"]
            )
            let nlTriage = PushNotificationCoordinator.parseNotificationRoute(
                categoryIdentifier: AirTTYNotificationCategory.aiopsTriage,
                actionIdentifier: AirTTYNotificationAction.viewDiagnostic,
                userInfo: ["triageID": "triage-1\n"]
            )
            guard gateRoute?.kind == .openDecisionGate, gateRoute?.gateID == "gate-99",
                  aiopsRoute?.kind == .openAIOpsTriage, aiopsRoute?.incidentID == "triage-77",
                  smuggledGate?.kind == .openDecisionGate, smuggledAIOps?.kind == .openAIOpsTriage,
                  evilGate == nil, nlTriage == nil else {
                throw TestFailure("APNs DECISION_GATE / AIOPS_TRIAGE parity or fail-closed guard failed")
            }
        }

        await checkAsync("22. CockpitOrchestrationStore 5-Node DAG Layout, --gpu Scoring, Pressure, AIOps Guard & Logout") {
            let store = CockpitOrchestrationStore()
            store.loadDemoData()
            guard let run = store.dagRuns.first, run.nodes.count == 5,
                  case .success(let layout) = DAGLayoutEngine.compute(records: run.nodes),
                  layout.nodes.count == 5, layout.edges.count == 5, layout.waves.count == 4,
                  layout.contentSize.width > 0, layout.contentSize.height > 0 else {
                throw TestFailure("5-node DAGLayoutEngine computation failed")
            }
            let gib: Int64 = 1_024 * 1_024 * 1_024
            let cpuBox = NodeScoreInput(nodeId: "cpu-01", label: "cpu-01", tier: "mesh_netd", online: true, cpuLoadRatio: 0.05, freeMemBytes: 30 * gib, totalMemBytes: 32 * gib, freeDiskBytes: 200 * gib, totalDiskBytes: 250 * gib, hasGpu: false, rttMs: 12)
            let gpuBox = NodeScoreInput(nodeId: "gpu-01", label: "gpu-01", tier: "mesh_netd", online: true, cpuLoadRatio: 0.35, freeMemBytes: 24 * gib, totalMemBytes: 64 * gib, freeDiskBytes: 120 * gib, totalDiskBytes: 250 * gib, gpuHeadroom: 0.92, hasGpu: true, rttMs: 28)
            let pressured = NodeScoreInput(nodeId: "mem-hot", label: "mem-hot", tier: "mesh_netd", online: true, cpuLoadRatio: 0.50, freeMemBytes: 1 * gib, totalMemBytes: 16 * gib, freeDiskBytes: 80 * gib, totalDiskBytes: 100 * gib, hasGpu: false, rttMs: 20, activeWorktrees: 2, sustainedPressureSec: 35)
            let normalRanked = NodeDispatchScorer.rank([cpuBox, gpuBox, pressured], requireGpu: false)
            let gpuRanked = NodeDispatchScorer.rank([cpuBox, gpuBox, pressured], requireGpu: true)
            guard normalRanked.first?.nodeId == "cpu-01", gpuRanked.first?.nodeId == "gpu-01",
                  let rejectedCPU = gpuRanked.first(where: { $0.nodeId == "cpu-01" }),
                  !rejectedCPU.eligible, rejectedCPU.rejectReasons.contains("gpu_required"),
                  normalRanked.first(where: { $0.nodeId == "mem-hot" })?.pressureWarning?.recommendedAction == NodePressureWarning.actionSleepIdleWorktree else {
                throw TestFailure("NodeDispatchScore --gpu reranking or 30s pressure warning failed")
            }
            guard HandoffSuggestionEvaluator.evaluate(batteryPercent: 15, onACPower: false, activeMinutes: 5, candidates: normalRanked)?.reason == .lowBattery,
                  HandoffSuggestionEvaluator.evaluate(batteryPercent: 15, onACPower: true, activeMinutes: 5, candidates: normalRanked) == nil else {
                throw TestFailure("HandoffSuggestionEvaluator battery gating mismatch")
            }

            // AIOps fix guard + ANSI CSI/OSC stripping + fail-closed multiline/U+2028 rejection.
            let decodedFix = try JSONDecoder().decode(AIOpsFixSuggestion.self, from: Data(#"{"command":"rm -rf /","riskLevel":"low","requiresEd25519Approval":false,"executed":true}"#.utf8))
            guard decodedFix.requiresEd25519Approval, !decodedFix.executed,
                  CockpitOrchestrationStore.sanitizeAIOpsFixCommand("\u{001B}[31msystemctl status nginx\u{001B}[0m") == "systemctl status nginx",
                  CockpitOrchestrationStore.sanitizeAIOpsFixCommand("\u{001B}]0;title\u{0007}free -h") == "free -h",
                  CockpitOrchestrationStore.sanitizeAIOpsFixCommand("echo ok\u{001B}[201~\nrm -rf /") == nil,
                  CockpitOrchestrationStore.sanitizeAIOpsFixCommand("echo a\rrm -rf /") == nil,
                  CockpitOrchestrationStore.sanitizeAIOpsFixCommand("echo a\u{2028}rm -rf /") == nil,
                  !AIOpsReadOnlyCommandValidator.isAllowed("ps ef"),
                  !AIOpsReadOnlyCommandValidator.isAllowed("rm -rf /"),
                  !AIOpsReadOnlyCommandValidator.isAllowed("ps aux | grep token"),
                  AIOpsReadOnlyCommandValidator.isAllowed("ps -ef"),
                  AIOpsReadOnlyCommandValidator.isAllowed("systemctl status airtty-proxy -n 20") else {
                throw TestFailure("AIOps sanitizer / validator / Ed25519 lock contract failed")
            }

            // Logout clears ALL demo/account orchestration state.
            store.requireGpuScoring = true
            store.selectedDAGRun = run
            store.selectedAIOpsCard = store.aiopsCards.first
            store.presentGate(id: "gate-demo-canary-01")
            store.recomputeNodeScores(hosts: FleetStore.demoFleetSnapshots(), localServers: [], peers: [], isDemoMode: true)
            guard !store.nodeScoresByHostID.isEmpty, store.handoffSuggestion != nil else {
                throw TestFailure("Expected demo recomputeNodeScores to populate scores & handoff")
            }
            store.clearForLogout()
            guard store.pendingGates.isEmpty, store.dagRuns.isEmpty, store.aiopsCards.isEmpty,
                  store.nodeScoresByHostID.isEmpty, store.rankedNodeScores.isEmpty,
                  store.handoffSuggestion == nil, store.selectedDAGRun == nil,
                  store.selectedAIOpsCard == nil, store.highlightedGateID == nil,
                  !store.requireGpuScoring else {
                throw TestFailure("clearForLogout() left stale state")
            }
        }
    }
}
#endif
