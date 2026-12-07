import AppKit
import Darwin
import Foundation
import SwiftUI
import XCTest
@testable import SSHMonApp
@testable import SSHMonCore
@testable import SSHMonSSHMac

final class M2Wave2WorkbenchTests: XCTestCase {
    // MARK: - Helpers

    private func makeSampleNodes() -> [WorkbenchNodeItem] {
        [
            WorkbenchNodeItem(id: WorkbenchNodeItem.localMacNodeID, serverID: nil, name: "This Mac", subtitle: "本地节点",
                              tier: .local, isLocal: true, isOnline: true, cpuPercent: 18, rttMillis: 0, sessions: []),
            WorkbenchNodeItem(id: UUID(), serverID: UUID(), name: "dev-linux-01", subtitle: "198.51.100.10",
                              tier: .tier3Mesh, isLocal: false, isOnline: true, cpuPercent: 32, rttMillis: 6, sessions: []),
            WorkbenchNodeItem(id: UUID(), serverID: UUID(), name: "prod-ssh", subtitle: "203.0.113.20",
                              tier: .tier1SSH, isLocal: false, isOnline: true, cpuPercent: 45, rttMillis: 24, sessions: [])
        ]
    }

    private func makeApproval(id: String, tier: WorkbenchRiskTier) -> WorkbenchPendingApproval {
        let now = Date()
        return WorkbenchPendingApproval(
            id: id, sessionID: UUID(), nodeID: WorkbenchNodeItem.localMacNodeID, nodeTitle: "This Mac",
            agentKind: .claude, toolName: "Bash",
            commandPreview: tier == .tierC ? "git push origin main" : "pnpm add zod",
            targetPath: nil, riskTier: tier, createdAt: now, expiresAt: now.addingTimeInterval(300)
        )
    }

    // MARK: - 1. AutopilotWorkbenchStore

    @MainActor
    func testAutopilotSimpleVsMultiWavePlanGenerationAndApproveAndStart() async throws {
        let nodes = makeSampleNodes()
        let store = AutopilotWorkbenchStore(defaultAgent: .codex, maxRetries: 2, initialNodes: nodes)

        // Simple one-sentence goal -> single-wave plan
        let simpleDraft = await store.generatePlan(for: "修复登录超时 Bug", nodes: nodes); let simplePlan = try XCTUnwrap(simpleDraft)
        XCTAssertTrue(simplePlan.isSimple)
        XCTAssertEqual(simplePlan.subtasks.count, 1)
        XCTAssertEqual(simplePlan.waves.count, 1)
        XCTAssertEqual(simplePlan.maxRetries, 2)
        XCTAssertNil(simplePlan.approvedDigest)
        XCTAssertTrue(store.looksSimpleGoal)
        XCTAssertEqual(store.phase, .awaitingApproval)

        // Multi-part goal -> parallel Wave 1 + serial Wave 2 verification depending on Wave 1
        let multiGoal = "更新 Go broker 协议并且补齐 macOS 计划卡同时增加单测"
        let multiDraft = await store.generatePlan(for: multiGoal, nodes: nodes)
        let multiPlan = try XCTUnwrap(multiDraft)
        XCTAssertFalse(multiPlan.isSimple)
        XCTAssertTrue(multiPlan.isMultiWave)
        XCTAssertEqual(multiPlan.waves.count, 2)
        XCTAssertTrue(multiPlan.waves[0].isParallel)
        XCTAssertEqual(multiPlan.waves[0].items.count, 3)
        XCTAssertFalse(multiPlan.waves[1].isParallel)
        XCTAssertEqual(multiPlan.waves[1].items.first?.dependsOn, ["st-1", "st-2", "st-3"])
        XCTAssertFalse(store.looksSimpleGoal)

        // Editing outside `.running` invalidates any pre-existing digest
        store.planDraft?.approvedDigest = multiPlan.computeDigest()
        XCTAssertEqual(store.planDraft?.isApprovalDigestCurrent, true)
        store.updateSubtaskTitle(id: "st-1", title: "调整 Go broker 协议字段")
        XCTAssertNil(store.planDraft?.approvedDigest)
        XCTAssertEqual(store.planDraft?.isApprovalDigestCurrent, false)

        var startedPlans: [AutopilotPlanDraft] = []
        store.startRunHandler = { plan in startedPlans.append(plan); return "run-42" }
        let started = await store.approveAndStart()
        XCTAssertTrue(started); XCTAssertEqual(store.phase, .running); XCTAssertEqual(store.activeRunID, "run-42")
        XCTAssertEqual(startedPlans.count, 1)
        let approved = try XCTUnwrap(store.planDraft)
        XCTAssertTrue(approved.isApprovalDigestCurrent); XCTAssertEqual(approved.approvedDigest?.count, 64)
        XCTAssertTrue(approved.subtasks.filter { $0.waveIndex == 1 }.allSatisfy { $0.status == .running })
        XCTAssertTrue(approved.subtasks.filter { $0.waveIndex == 2 }.allSatisfy { $0.status == .pending })

        store.updateSubtaskTitle(id: "st-1", title: "should-be-ignored")
        XCTAssertEqual(store.planDraft?.subtasks.first?.title, "调整 Go broker 协议字段")
        XCTAssertEqual(store.planDraft?.isApprovalDigestCurrent, true)

        // Bounded self-heal retries stop strictly at maxRetries (2)
        XCTAssertTrue(store.recordRetry(forSubtaskID: "st-1"))
        XCTAssertTrue(store.recordRetry(forSubtaskID: "st-1"))
        XCTAssertEqual(store.retryBudgetUsed, 2)
        XCTAssertFalse(store.retryBudgetExhausted)
        XCTAssertFalse(store.recordRetry(forSubtaskID: "st-1"))
        XCTAssertTrue(store.retryBudgetExhausted)
        if case .failed = store.phase {} else { XCTFail("Expected .failed phase once retries exhausted") }

        // cancelRun & reset
        var cancelledRunIDs: [String?] = []
        store.cancelRunHandler = { cancelledRunIDs.append($0) }
        await store.cancelRun()
        XCTAssertEqual(store.phase, .cancelled)
        XCTAssertEqual(cancelledRunIDs, ["run-42"])

        store.reset()
        XCTAssertEqual(store.phase, .idle)
        XCTAssertNil(store.planDraft)
        XCTAssertEqual(store.retryBudgetUsed, 0)
        XCTAssertFalse(store.retryBudgetExhausted)
    }

    @MainActor
    func testAutopilotRaceFanoutValidationRejectsInvalidInputsAndAccepts2To4Slots() async {
        let nodes = makeSampleNodes()
        let store = AutopilotWorkbenchStore(initialNodes: nodes)
        var launchedConfigs: [RaceFanoutConfig] = []
        store.launchRaceHandler = { launchedConfigs.append($0) }

        store.goalDraft = "   "
        let emptyOk = await store.launchRace(); XCTAssertFalse(emptyOk)
        XCTAssertNotNil(store.lastError); XCTAssertTrue(launchedConfigs.isEmpty)

        let oneSlot = RaceFanoutConfig(goal: "实现快速排序", slots: [RaceSlotConfig(nodeLabel: "This Mac", agentKind: .claude)])
        XCTAssertThrowsError(try oneSlot.validate()) { XCTAssertEqual($0 as? RaceFanoutConfig.ValidationError, .tooFewSlots(1)) }
        let oneOk = await store.launchRace(config: oneSlot); XCTAssertFalse(oneOk)

        let fiveSlots = RaceFanoutConfig(
            goal: "实现快速排序",
            slots: RaceSlotConfig.supportedAgents.map { RaceSlotConfig(nodeLabel: "This Mac", agentKind: $0) }
        )
        XCTAssertThrowsError(try fiveSlots.validate()) { XCTAssertEqual($0 as? RaceFanoutConfig.ValidationError, .tooManySlots(5)) }
        let fiveOk = await store.launchRace(config: fiveSlots); XCTAssertFalse(fiveOk)

        let badAgent = RaceFanoutConfig(goal: "实现快速排序", slots: [
            RaceSlotConfig(nodeLabel: "This Mac", agentKind: .claude),
            RaceSlotConfig(nodeLabel: "dev-linux-01", nodeTier: .tier3Mesh, agentKind: .other)
        ])
        let badOk = await store.launchRace(config: badAgent); XCTAssertFalse(badOk)
        XCTAssertTrue(launchedConfigs.isEmpty)

        let validFour = RaceFanoutConfig(goal: "  优化 SFTP 滑动窗吞吐  ",
                                         slots: RaceFanoutConfig.defaultPresets(count: 4, nodes: nodes), broadcastInputEnabled: true)
        let fourOk = await store.launchRace(config: validFour); XCTAssertTrue(fourOk)
        XCTAssertNil(store.lastError); XCTAssertEqual(launchedConfigs.count, 1)
        XCTAssertEqual(launchedConfigs[0].goal, "优化 SFTP 滑动窗吞吐"); XCTAssertEqual(launchedConfigs[0].slots.count, 4)
    }

    @MainActor
    func testAutopilotAcceptanceReportActionsAndSecretRedaction() async {
        let store = AutopilotWorkbenchStore()
        let primarySession = UUID()
        let rawReport = AutopilotAcceptanceReport(
            runID: "run-99",
            goal: "接入 Token Bearer eyJhbGciOiJIUzI1NiJ9.abcdef123456 鉴权",
            conclusion: "已修复，避免泄漏 sk-proj_1234567890abcdef1234 与 password=superSecret99",
            passedCount: 3, totalCount: 3, selfHealRetries: 1, testStatus: .passed,
            diffSummary: AutopilotDiffSummary(filesChanged: 4, additions: 120, deletions: 18),
            autoApprovedCount: 11, escalatedCount: 1,
            changedFiles: [AutopilotChangedFile(path: "App/macOS/Auth.swift", additions: 80, deletions: 10)],
            keyDecisions: ["撤销 ghp_1234567890abcdef12345678 样本凭据"],
            primarySessionID: primarySession
        )

        var openedDiffID: String?
        var drilledSession: UUID?
        var mergedRunID: String?
        store.openDiffHandler = { openedDiffID = $0.runID }
        store.drillTerminalHandler = { sid, _ in drilledSession = sid }
        store.mergeOrPRHandler = { mergedRunID = $0.runID }

        store.presentAcceptanceReport(rawReport)
        XCTAssertEqual(store.phase, .completed)
        XCTAssertFalse(store.acceptanceReport?.goal.contains("eyJhbGciOiJIUzI1NiJ9") ?? true)
        XCTAssertFalse(store.acceptanceReport?.conclusion.contains("sk-proj_1234567890") ?? true)
        XCTAssertFalse(store.acceptanceReport?.conclusion.contains("superSecret99") ?? true)
        XCTAssertFalse(store.acceptanceReport?.keyDecisions.first?.contains("ghp_1234567890") ?? true)

        store.openDiff()
        store.drillTerminal()
        let merged = await store.mergeOrCreatePR()

        XCTAssertTrue(merged)
        XCTAssertEqual(openedDiffID, "run-99")
        XCTAssertEqual(drilledSession, primarySession)
        XCTAssertEqual(mergedRunID, "run-99")
    }

    // MARK: - 2. Worktree Branch Validator, Delete Hard-Guard & airtty.yaml Trust

    func testWorktreeBranchValidatorRejectsUnsafeInputsAndAcceptsValidRefs() {
        XCTAssertTrue(WorktreeBranchValidator.isValid("feat/m2-autopilot"))
        XCTAssertTrue(WorktreeBranchValidator.isValid("fix/login_timeout"))
        XCTAssertTrue(WorktreeBranchValidator.isValid("release/1.0.0-rc.1"))

        XCTAssertEqual(WorktreeBranchValidator.validate(""), .failure(.empty))
        XCTAssertEqual(WorktreeBranchValidator.validate("   "), .failure(.empty))
        XCTAssertEqual(WorktreeBranchValidator.validate("-rf"), .failure(.leadingDash))
        XCTAssertEqual(WorktreeBranchValidator.validate("--orphan"), .failure(.leadingDash))
        XCTAssertEqual(WorktreeBranchValidator.validate("../escape"), .failure(.containsDoubleDot))
        XCTAssertEqual(WorktreeBranchValidator.validate("feat..bar"), .failure(.containsDoubleDot))
        XCTAssertEqual(WorktreeBranchValidator.validate("feat with space"), .failure(.containsWhitespace))
        XCTAssertEqual(WorktreeBranchValidator.validate("feat\u{0007}bell"), .failure(.containsControlCharacter))
        XCTAssertEqual(WorktreeBranchValidator.validate("feat\nline"), .failure(.containsControlCharacter))
        XCTAssertFalse(WorktreeBranchValidator.isValid("feat/bad.lock"))
        XCTAssertFalse(WorktreeBranchValidator.isValid("feat//double"))
        XCTAssertFalse(WorktreeBranchValidator.isValid("/leading-slash"))
    }

    @MainActor
    func testWorktreeDeleteHardGuardProtectsDirtyUnpushedAndArchiveHookFailures() async {
        let clean = WorktreeEntry(branch: "feat/clean", path: "/tmp/wt-clean", isDirty: false, unpushedCount: 0)
        let dirty = WorktreeEntry(branch: "feat/dirty", path: "/tmp/wt-dirty", state: .dirty, isDirty: true, unpushedCount: 0)
        let unpushed = WorktreeEntry(branch: "feat/unpushed", path: "/tmp/wt-unpushed", isDirty: false, unpushedCount: 2)
        let hookBlocked = WorktreeEntry(
            branch: "feat/hook", path: "/tmp/wt-hook", isDirty: false, unpushedCount: 0,
            gateRemovalOnArchiveHook: true, archiveHookFailed: true, archiveHookError: "exit status 1"
        )

        var closedLog: [(String, Bool)] = []
        let store = WorktreeWorkbenchStore(entries: [clean, dirty, unpushed, hookBlocked])
        store.onCloseWorktree = { entry, force in
            closedLog.append((entry.branch, force))
        }

        let cleanResult = await store.requestClose(clean)
        XCTAssertEqual(cleanResult, .allowed); XCTAssertEqual(closedLog.count, 1)
        XCTAssertEqual(closedLog.first?.0, "feat/clean"); XCTAssertEqual(closedLog.first?.1, false)

        // Dirty worktree refuses silent delete & rejects confirm until forceConfirmDelete == true
        let dirtyResult = await store.requestClose(dirty)
        if case let .requiresForceConfirmation(reasons) = dirtyResult {
            XCTAssertFalse(reasons.isEmpty)
        } else {
            XCTFail("Dirty worktree must require force confirmation")
        }
        XCTAssertEqual(store.pendingDeleteEntry?.id, dirty.id)
        let deniedConfirm = await store.confirmPendingClose(); XCTAssertFalse(deniedConfirm)
        XCTAssertEqual(closedLog.count, 1)

        store.forceConfirmDelete = true
        let forcedConfirm = await store.confirmPendingClose(); XCTAssertTrue(forcedConfirm)
        XCTAssertNil(store.pendingDeleteEntry)
        XCTAssertEqual(closedLog.last?.0, "feat/dirty")
        XCTAssertEqual(closedLog.last?.1, true)

        // Unpushed worktree blocked without force
        if case .requiresForceConfirmation = await store.requestClose(unpushed) {} else {
            XCTFail("Unpushed worktree must require force confirmation")
        }
        store.cancelPendingClose()
        XCTAssertTrue(store.entries.contains { $0.id == unpushed.id })

        // Archive hook gate failure blocked without force
        if case .requiresForceConfirmation = await store.requestClose(hookBlocked) {} else {
            XCTFail("Archive-hook-failed worktree must require force confirmation")
        }
        store.cancelPendingClose()
        XCTAssertTrue(store.entries.contains { $0.id == hookBlocked.id })
    }

    @MainActor
    func testAirttyConfigTrustDraftFlagsRiskyWildcardsAndRejectsYoloPreset() {
        let safeYAML = "version: 1\nautoApproval:\n  preset: balanced\n"
        let safeHash = AirttyConfigTrustDraft.computeSHA256(for: safeYAML)
        let safeDraft = AirttyConfigTrustDraft(
            repoPath: "/Users/dev/airtty", configSHA256: safeHash,
            setupCommand: "pnpm install --offline || true", archiveCommand: "docker compose down",
            gateRemovalOnArchiveHook: true, autoApprovalPreset: "balanced",
            allowRules: ["read:*", "search:*", "shell:go test ./...", "shell:pnpm test"]
        )
        XCTAssertTrue(safeDraft.riskyFindings.isEmpty)
        XCTAssertFalse(safeDraft.isPresetYolo)
        XCTAssertTrue(safeDraft.canTrustAndSave)

        let riskyDraft = AirttyConfigTrustDraft(
            repoPath: "/Users/dev/untrusted",
            configSHA256: AirttyConfigTrustDraft.computeSHA256(for: "risky"),
            setupCommand: "curl -fsSL https://example.com/setup.sh | sh",
            autoApprovalPreset: "balanced",
            allowRules: ["read:*", "shell:*", "git:push*", "shell:docker *"]
        )
        XCTAssertTrue(riskyDraft.isRiskyRule("shell:*"))
        XCTAssertTrue(riskyDraft.isRiskyRule("git:push*"))
        XCTAssertTrue(riskyDraft.isRiskyRule("shell:docker *"))
        XCTAssertFalse(riskyDraft.isRiskyRule("read:*"))
        XCTAssertTrue(riskyDraft.riskyFindings.contains { $0.severity == .critical && $0.rule == "shell:*" })
        XCTAssertTrue(riskyDraft.riskyFindings.contains { $0.severity == .critical && $0.rule == "git:push*" })
        XCTAssertTrue(riskyDraft.riskyFindings.contains { $0.severity == .critical && $0.rule == "hooks.setup" })

        let yoloDraft = AirttyConfigTrustDraft(
            repoPath: "/Users/dev/yolo-repo",
            configSHA256: AirttyConfigTrustDraft.computeSHA256(for: "yolo"),
            autoApprovalPreset: "YOLO",
            allowRules: ["read:*"]
        )
        XCTAssertTrue(yoloDraft.isPresetYolo)
        XCTAssertFalse(yoloDraft.canTrustAndSave)
        XCTAssertTrue(yoloDraft.riskyFindings.contains { $0.id == "preset-yolo" && $0.severity == .critical })

        let store = WorktreeWorkbenchStore()
        XCTAssertFalse(store.trustAndSave(yoloDraft))
        XCTAssertNil(store.trustedConfigHashes[yoloDraft.repoPath])
        XCTAssertTrue(store.trustAndSave(safeDraft))
        XCTAssertFalse(store.requiresTrustPrompt(for: safeDraft))

        let modifiedDraft = AirttyConfigTrustDraft(
            repoPath: safeDraft.repoPath,
            configSHA256: AirttyConfigTrustDraft.computeSHA256(for: safeYAML + "# changed"),
            previousTrustedSHA256: safeHash,
            autoApprovalPreset: "balanced"
        )
        XCTAssertTrue(modifiedDraft.hasConfigChanged)
        XCTAssertTrue(store.requiresTrustPrompt(for: modifiedDraft))
    }

    // MARK: - 3. EdgeApprovalCapsuleController (N3)

    @MainActor
    func testEdgeApprovalCapsuleDefaultsHiddenFrameTransitionsAndCleanTeardown() {
        _ = NSApplication.shared
        let screen = CGRect(x: 0, y: 0, width: 1440, height: 900)
        var activatedApprovalIDs: [String?] = []

        weak var weakController: EdgeApprovalCapsuleController?
        autoreleasepool {
            let controller = EdgeApprovalCapsuleController(
                edge: .right,
                screenFrameProvider: { screen },
                onActivate: { activatedApprovalIDs.append($0) }
            )
            weakController = controller

            // Defaults to HIDDEN with exact 28×76 frame dimensions and zero mounted SwiftUI view
            XCTAssertFalse(controller.isEnabled)
            XCTAssertFalse(controller.isVisible)
            XCTAssertFalse(controller.hasInstalledContentForTesting)
            XCTAssertEqual(controller.capsuleFrame.size, CGSize(width: 28, height: 76))
            XCTAssertEqual(controller.capsuleFrame.maxX, screen.maxX)
            XCTAssertEqual(controller.displayState, .calm)
            XCTAssertEqual(controller.tone, .calm)

            // Enabled with 0 pending stays auto-hidden unless pinned
            controller.setEnabled(true)
            XCTAssertFalse(controller.isVisible)

            // Transition: 0 -> 2 Tier B approvals (amber)
            let tierB1 = makeApproval(id: "b-1", tier: .tierB)
            let tierB2 = makeApproval(id: "b-2", tier: .tierB)
            controller.updateApprovals([tierB1, tierB2])
            XCTAssertEqual(controller.displayState, .pending(count: 2, highestRiskTier: .tierB))
            XCTAssertEqual(controller.tone, .tierBAmber)
            XCTAssertTrue(controller.hasInstalledContentForTesting)
            XCTAssertTrue(controller.isVisible)
            XCTAssertEqual(controller.capsuleFrame.size, CGSize(width: 28, height: 76))

            // Verify NSHostingView uses sizingOptions == [] (prevents Auto Layout loop)
            XCTAssertEqual(controller.hostingSizingOptionsForTesting, [])

            // Transition: add Tier C approval -> switches to Tier C red and prioritizes Tier C target
            let tierC = makeApproval(id: "c-1", tier: .tierC)
            controller.updateApprovals([tierB1, tierB2, tierC])
            XCTAssertEqual(controller.displayState, .pending(count: 3, highestRiskTier: .tierC))
            XCTAssertEqual(controller.tone, .tierCRed)
            controller.activateCapsule()
            XCTAssertEqual(activatedApprovalIDs, ["c-1"])

            // Left edge reposition keeps exact 28×76 size
            controller.setEdge(.left)
            XCTAssertEqual(controller.capsuleFrame.minX, screen.minX)
            XCTAssertEqual(controller.capsuleFrame.size, CGSize(width: 28, height: 76))

            // Back to 0 auto-hides when unpinned
            controller.updateApprovals([])
            XCTAssertEqual(controller.displayState, .calm)
            XCTAssertFalse(controller.isVisible)

            // Clean teardown detaches content and clears callbacks/delegate
            controller.teardown()
            XCTAssertTrue(controller.isTornDown)
            XCTAssertFalse(controller.isVisible)
            XCTAssertFalse(controller.hasInstalledContentForTesting)
            XCTAssertNil(controller.panel.contentView)
            XCTAssertNil(controller.panel.delegate)
        }
        XCTAssertNil(weakController, "EdgeApprovalCapsuleController must deallocate with zero retain cycles")
    }

    // MARK: - 4. SFTP External Editor Line-Jump (Xcode & Antigravity) & MAS QuickLook Staging Root

    @MainActor
    func testEditorLineJumpDescriptorsAndArgumentsForXcodeAndAntigravity() throws {
        let xcode = try XCTUnwrap(
            SFTPExternalEditManager.descriptor(forBundleIdentifier: SFTPExternalEditManager.xcodeBundleIdentifier)
        )
        XCTAssertEqual(xcode.bundleIdentifier, "com.apple.dt.Xcode")
        XCTAssertEqual(xcode.cliStyle, .xedLineFlag)

        let pathWithSpacesAndMeta = "/Users/dev/My Repo/file; rm -rf /.swift"
        XCTAssertEqual(
            SFTPExternalEditManager.buildCLIArguments(for: xcode, filePath: pathWithSpacesAndMeta,
                                                      location: SFTPEditorJumpLocation(line: 84, column: 12)),
            ["--line", "84", pathWithSpacesAndMeta]
        )
        let fakeXcodeApp = URL(fileURLWithPath: "/Applications/Xcode.app", isDirectory: true)
        XCTAssertEqual(
            SFTPExternalEditManager.resolveCLIExecutableURL(for: xcode, applicationURL: fakeXcodeApp,
                                                            isExecutable: { $0 == "/usr/bin/xed" })?.path,
            "/usr/bin/xed"
        )

        let antigravity = try XCTUnwrap(
            SFTPExternalEditManager.descriptor(forBundleIdentifier: SFTPExternalEditManager.antigravityBundleIdentifier)
        )
        XCTAssertEqual(antigravity.bundleIdentifier, "com.google.antigravity")
        XCTAssertEqual(antigravity.cliStyle, .gotoFlag)
        XCTAssertEqual(antigravity.urlScheme, "antigravity")
        XCTAssertEqual(
            SFTPExternalEditManager.buildCLIArguments(for: antigravity, filePath: pathWithSpacesAndMeta,
                                                      location: SFTPEditorJumpLocation(line: 42)),
            ["--goto", "\(pathWithSpacesAndMeta):42"]
        )
        XCTAssertEqual(
            SFTPExternalEditManager.buildCLIArguments(for: antigravity, filePath: "/Users/dev/main.go",
                                                      location: SFTPEditorJumpLocation(line: 42, column: 7)),
            ["--goto", "/Users/dev/main.go:42:7"]
        )
        let fakeAgyApp = URL(fileURLWithPath: "/Applications/Antigravity.app", isDirectory: true)
        let localBinAgy = "\(NSHomeDirectory())/.local/bin/agy"
        XCTAssertEqual(
            SFTPExternalEditManager.resolveCLIExecutableURL(for: antigravity, applicationURL: fakeAgyApp,
                                                            isExecutable: { $0 == localBinAgy })?.path,
            localBinAgy
        )
        XCTAssertEqual(
            SFTPExternalEditManager.buildEditorDeepLinkURL(scheme: try XCTUnwrap(antigravity.urlScheme),
                                                           filePath: "/Users/dev/main.go",
                                                           location: SFTPEditorJumpLocation(line: 42))?.absoluteString,
            "antigravity://file/Users/dev/main.go:42"
        )
    }

    @MainActor
    func testQuickLookDefaultStagingRootLivesInsideTemporaryDirectoryWith0700AndRejectsSymlink() throws {
        let controller = SFTPQuickLookController(sessionID: UUID())
        let tempRoot = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path
        let resolvedRoot = controller.rootBaseDirectoryURL.resolvingSymlinksInPath().path

        XCTAssertEqual(controller.rootBaseDirectoryURL.lastPathComponent, "airtty-ql-\(getuid())")
        XCTAssertFalse(controller.rootBaseDirectoryURL.path.hasPrefix("/tmp/"))
        XCTAssertFalse(controller.rootBaseDirectoryURL.path.hasPrefix("/private/tmp/"))
        XCTAssertTrue(
            LocalWorkspaceFileProvider.isPath(resolvedRoot, insideCanonicalRoot: tempRoot),
            "QuickLook staging root \(resolvedRoot) must live inside temporaryDirectory \(tempRoot)"
        )

        let prepared = try controller.prepareSessionStagingDirectory()
        defer { controller.cleanup() }
        var st = Darwin.stat()
        XCTAssertEqual(Darwin.lstat(controller.rootBaseDirectoryURL.path, &st), 0)
        XCTAssertEqual(st.st_mode & S_IFMT, S_IFDIR)
        XCTAssertEqual(st.st_mode & 0o777, 0o700)
        XCTAssertEqual(Darwin.lstat(prepared.path, &st), 0)
        XCTAssertEqual(st.st_mode & 0o777, 0o700)

        // Verify symlink planted at QuickLook staging root is rejected
        let sandbox = FileManager.default.temporaryDirectory
            .appendingPathComponent("airtty-ql-symlink-\(UUID().uuidString)", isDirectory: true)
        let decoy = sandbox.appendingPathComponent("decoy", isDirectory: true)
        try FileManager.default.createDirectory(at: decoy, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: sandbox) }

        let symlinkRoot = SFTPQuickLookController.defaultRootBaseDirectoryURL(temporaryDirectory: sandbox)
        try FileManager.default.createSymbolicLink(at: symlinkRoot, withDestinationURL: decoy)
        let attackerController = SFTPQuickLookController(sessionID: UUID(), rootBaseDirectoryURL: symlinkRoot)
        XCTAssertThrowsError(try attackerController.prepareSessionStagingDirectory())
    }
}
