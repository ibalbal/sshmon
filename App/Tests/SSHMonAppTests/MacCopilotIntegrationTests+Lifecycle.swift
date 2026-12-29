import AppKit
import Foundation
import SSHMonShared
import SSHMonTestSupport
import Testing
@testable import SSHMonApp
@testable import SSHMonCore
@testable import SSHMonSSHMac

extension MacCopilotIntegrationTests {
    @Test("End-to-end PTY edit-proof freeze at 133;C, back-to-back FIFO completion, pre-handoff & mid-read invalidation, and same-UUID Core isolation")
    func endToEndPTYEditProofBackToBackFIFOEpochAndSessionInvalidation() async throws {
        let (model, service, sessionA, ptyA, _, _) = try await makeConnectedTwoHostFixture()
        defer { Task { await model.shutdown() } }

        let coordinator = model.copilotCoordinator
        coordinator.updatePreferences { $0.isEnabled = true }
        let attachA = MacCopilotPaneAttachment.forRemote(sessionA, hostState: model.states[sessionA.server.id], tabID: sessionA.tabID)
        let coreA = try #require(sessionA.core)
        let lowRisk = AirTTYCopilotRiskAssessment(level: .low, reason: "test", scope: "/", isConfirmed: true)
        let route = AirTTYRoute(kind: .direct, engine: .sshcore, rttMs: 4, observedAt: .now)

        func makeTarget(for core: TerminalSessionCore) async -> MacCopilotBoundTarget {
            let snap = await core.activeScreenSnapshot()
            return MacCopilotBoundTarget(
                tabID: sessionA.tabID, paneID: sessionA.id, sessionID: core.instanceID,
                remoteServerID: sessionA.server.id, writeTarget: attachA.writeTarget(),
                hostScope: attachA.hostScope, hostDisplayName: attachA.hostDisplayName,
                workingDirectory: attachA.workingDirectory,
                capturedFullPromptInput: snap.fullPromptCommandInput,
                capturedPromptProvenEmpty: snap.isProvenEmptyShellPrompt
            )
        }

        func installDeterministicGate() -> AsyncStream<Void>.Continuation {
            let (stream, cont) = AsyncStream<Void>.makeStream()
            coordinator.completionIngestionTailByPane[sessionA.id] = Task { @MainActor in
                for await _ in stream { break }
            }
            return cont
        }

        func reopenSessionWithNewCore(after previousPTY: FakePTYHandle, previousCore: TerminalSessionCore) async throws -> (FakePTYHandle, TerminalSessionCore) {
            sessionA.stop()
            sessionA.start(focusOnConnect: false)
            var reopened: FakePTYHandle?
            while reopened == nil {
                let candidate = try await nextAirTTYTestEvent(service.openedPTYHandles, "reopen PTY for \(sessionA.server.name)")
                if candidate.sessionID != previousPTY.sessionID { reopened = candidate }
            }
            let nextPTY = try #require(reopened)
            await service.emitRouteUpdate(route, forSession: nextPTY.sessionID)
            await service.emitStateUpdate(.connected, forSession: nextPTY.sessionID)
            try await waitForAirTTYTerminalState("reopened session connected and writable") {
                sessionA.status == .connected && sessionA.core !== previousCore && sessionA.core?.state.canWrite == true && sessionA.writeTarget != nil
            }
            return (nextPTY, try #require(sessionA.core))
        }

        let (writes, receipt) = AsyncStream<Data>.makeStream()
        defer { receipt.finish() }
        ptyA.setWriteAction { receipt.yield($0) }

        // 1. Pre-submit Backspace, ordinary text input, and paste after "填入终端" MUST ALL block lossless NBSP promotion!
        ptyA.emitOutput("\u{1b}[2J\u{1b}[H\u{1b}]133;A\u{07}deploy@prod-mac-a % \u{1b}]133;B\u{07}")
        _ = try await waitForAirTTYTerminalOutput(sessionA, containing: "deploy@prod-mac-a %")
        #expect(await coreA.activeScreenSnapshot().isProvenEmptyShellPrompt)
        let target1 = await makeTarget(for: coreA)
        #expect(target1.writeTarget != nil)
        coordinator.deliverBarCommand("cat note\u{00A0}", risk: lowRisk, execute: false, boundTarget: target1, activeAttachment: attachA, model: model)
        #expect(coordinator.barErrorMessage == nil)
        #expect(try await nextAirTTYTestEvent(writes, "fill 1 written") == Data("cat note\u{00A0}".utf8))
        #expect(coordinator.memoryStore.commandHistory(forHostScope: attachA.hostScope).isEmpty)
        coreA.send(.key(.init(key: .functional(.backspace))))
        _ = try await nextAirTTYTestEvent(writes, "backspace written")
        coreA.send(.key(.init(key: .functional(.enter))))
        _ = try await nextAirTTYTestEvent(writes, "enter 1 written")
        ptyA.emitOutput("cat note\r\n\u{1b}]133;C\u{07}ok\r\n\u{1b}]133;D;0\u{07}\u{1b}]133;A\u{07}deploy@prod-mac-a % \u{1b}]133;B\u{07}")
        try await waitForAirTTYTerminalState("block 1 recorded") { coordinator.memoryEntryCount == 1 }
        #expect(coordinator.memoryStore.commandHistory(forHostScope: attachA.hostScope).isEmpty)

        let target1b = await makeTarget(for: coreA)
        coordinator.deliverBarCommand("cat note\u{00A0}", risk: lowRisk, execute: false, boundTarget: target1b, activeAttachment: attachA, model: model)
        _ = try await nextAirTTYTestEvent(writes, "fill 1b written")
        coreA.send(.text(" "))
        _ = try await nextAirTTYTestEvent(writes, "text edit written")
        coreA.send(.key(.init(key: .functional(.enter))))
        _ = try await nextAirTTYTestEvent(writes, "enter 1b written")
        ptyA.emitOutput("cat note\r\n\u{1b}]133;C\u{07}ok\r\n\u{1b}]133;D;0\u{07}\u{1b}]133;A\u{07}deploy@prod-mac-a % \u{1b}]133;B\u{07}")
        try await waitForAirTTYTerminalState("block 1b recorded") { coordinator.memoryEntryCount == 2 }
        #expect(coordinator.memoryStore.commandHistory(forHostScope: attachA.hostScope).isEmpty)

        let target1c = await makeTarget(for: coreA)
        coordinator.deliverBarCommand("cat note\u{00A0}", risk: lowRisk, execute: false, boundTarget: target1c, activeAttachment: attachA, model: model)
        _ = try await nextAirTTYTestEvent(writes, "fill 1c written")
        coreA.paste(" ")
        _ = try await nextAirTTYTestEvent(writes, "paste edit written")
        coreA.send(.key(.init(key: .functional(.enter))))
        _ = try await nextAirTTYTestEvent(writes, "enter 1c written")
        ptyA.emitOutput("cat note\r\n\u{1b}]133;C\u{07}ok\r\n\u{1b}]133;D;0\u{07}\u{1b}]133;A\u{07}deploy@prod-mac-a % \u{1b}]133;B\u{07}")
        try await waitForAirTTYTerminalState("block 1c recorded") { coordinator.memoryEntryCount == 3 }
        #expect(coordinator.memoryStore.commandHistory(forHostScope: attachA.hostScope).isEmpty)

        // 2. Deterministic gated task-handle revocation + old-epoch `defer` tail isolation!
        let clearGate = installDeterministicGate()
        coordinator.memoryStore.stagePendingLosslessCommand(
            hostScope: attachA.hostScope, sessionID: coreA.instanceID, blockID: 777, expectedEditGeneration: 99, command: "cat cleared\u{00A0}"
        )
        let oldEpochTask = try #require(coordinator.handleCommandFinished(
            .init(sessionID: coreA.id, coreInstanceID: coreA.instanceID, blockID: 777, revision: coreA.state.semanticRevision, command: "cat cleared", exitCode: 0, frozenEditGeneration: 99),
            for: attachA
        ))
        coordinator.clearMemory()
        let newEpochGate = installDeterministicGate()
        let newEpochTail = try #require(coordinator.handleCommandFinished(
            .init(sessionID: coreA.id, coreInstanceID: coreA.instanceID, blockID: 778, revision: coreA.state.semanticRevision, command: "pwd", exitCode: 0, frozenEditGeneration: 100),
            for: attachA
        ))
        clearGate.finish()
        await oldEpochTask.value
        #expect(coordinator.completionIngestionTailByPane[sessionA.id] != nil)
        #expect(coordinator.memoryStore.commandHistory(forHostScope: attachA.hostScope).isEmpty)
        newEpochGate.finish()
        await newEpochTail.value
        #expect(coordinator.memoryStore.recentBlocks(forHostScope: attachA.hostScope).map(\.command) == ["pwd"])
        coordinator.clearMemory()

        // 3. R12 P1 #1 / §7 #1–#3: Deterministic PRE-MAINACTOR-HANDOFF invalidation across `clearMemory()`, `isEnabled` disable+re-enable, and same-UUID Core swap!
        do {
            let (handoffEntered, handoffEnteredCont) = AsyncStream<TerminalCommandCompletion>.makeStream()
            let (handoffRelease, handoffReleaseCont) = AsyncStream<Void>.makeStream()
            let (handoffDelivered, handoffDeliveredCont) = AsyncStream<TerminalCommandCompletion>.makeStream()
            let originalOnCommandFinished = sessionA.onCommandFinished
            defer {
                sessionA.debugBeforeCommandFinishedHandoff = nil
                sessionA.onCommandFinished = originalOnCommandFinished
            }
            sessionA.onCommandFinished = { completion in
                originalOnCommandFinished?(completion)
                handoffDeliveredCont.yield(completion)
            }
            sessionA.debugBeforeCommandFinishedHandoff = { completion in
                handoffEnteredCont.yield(completion)
                for await _ in handoffRelease { break }
            }
            ptyA.emitOutput("cat prehandoff-clear\r\n\u{1b}]133;C\u{07}ok\r\n\u{1b}]133;D;0\u{07}\u{1b}]133;A\u{07}deploy@prod-mac-a % \u{1b}]133;B\u{07}")
            let preClearCompletion = try await nextAirTTYTestEvent(handoffEntered, "pre-handoff clear completion queued")
            #expect(preClearCompletion.coreInstanceID == coreA.instanceID)
            coordinator.clearMemory()
            sessionA.debugBeforeCommandFinishedHandoff = nil
            handoffReleaseCont.finish()
            let deliveredAfterClear = try await nextAirTTYTestEvent(handoffDelivered, "pre-clear handoff drained through coordinator")
            #expect(deliveredAfterClear.blockID == preClearCompletion.blockID)
            #expect(coordinator.memoryEntryCount == 0)
            #expect(coordinator.memoryStore.recentBlocks(forHostScope: attachA.hostScope).isEmpty)
            let postClearSentinel = try #require(coordinator.handleCommandFinished(
                .init(sessionID: coreA.id, coreInstanceID: coreA.instanceID, blockID: 780, revision: coreA.state.semanticRevision, command: "whoami", exitCode: 0),
                for: attachA
            ))
            await postClearSentinel.value
            #expect(coordinator.memoryStore.recentBlocks(forHostScope: attachA.hostScope).map(\.command) == ["whoami"])
            #expect(!AirTTYCopilotPacket.render(
                task: .complete, host: attachA.buildHostProfile([]), text: "cat",
                recent: coordinator.memoryStore.recentBlocks(forHostScope: attachA.hostScope)
            ).contains("prehandoff-clear"))
            coordinator.clearMemory()
        }

        do {
            let (handoffEntered, handoffEnteredCont) = AsyncStream<TerminalCommandCompletion>.makeStream()
            let (handoffRelease, handoffReleaseCont) = AsyncStream<Void>.makeStream()
            let (handoffDelivered, handoffDeliveredCont) = AsyncStream<TerminalCommandCompletion>.makeStream()
            let originalOnCommandFinished = sessionA.onCommandFinished
            defer {
                sessionA.debugBeforeCommandFinishedHandoff = nil
                sessionA.onCommandFinished = originalOnCommandFinished
            }
            sessionA.onCommandFinished = { completion in
                originalOnCommandFinished?(completion)
                handoffDeliveredCont.yield(completion)
            }
            sessionA.debugBeforeCommandFinishedHandoff = { completion in
                handoffEnteredCont.yield(completion)
                for await _ in handoffRelease { break }
            }
            ptyA.emitOutput("cat prehandoff-disable\r\n\u{1b}]133;C\u{07}ok\r\n\u{1b}]133;D;0\u{07}\u{1b}]133;A\u{07}deploy@prod-mac-a % \u{1b}]133;B\u{07}")
            let preDisableCompletion = try await nextAirTTYTestEvent(handoffEntered, "pre-handoff disable completion queued")
            coordinator.updatePreferences { $0.isEnabled = false }
            let whileDisabledCompletion = TerminalCommandCompletion(
                sessionID: coreA.id, coreInstanceID: coreA.instanceID, blockID: 781, revision: coreA.state.semanticRevision, command: "cat while-disabled", exitCode: 0
            )
            coordinator.updatePreferences { $0.isEnabled = true }
            sessionA.debugBeforeCommandFinishedHandoff = nil
            handoffReleaseCont.finish()
            let deliveredAfterReenable = try await nextAirTTYTestEvent(handoffDelivered, "pre-disable handoff drained after re-enable")
            #expect(deliveredAfterReenable.blockID == preDisableCompletion.blockID)
            #expect(coordinator.handleCommandFinished(whileDisabledCompletion, for: attachA) == nil)
            #expect(coordinator.memoryEntryCount == 0)
            #expect(coordinator.memoryStore.recentBlocks(forHostScope: attachA.hostScope).isEmpty)
            let postEnableSentinel = try #require(coordinator.handleCommandFinished(
                .init(sessionID: coreA.id, coreInstanceID: coreA.instanceID, blockID: 782, revision: coreA.state.semanticRevision, command: "uname", exitCode: 0),
                for: attachA
            ))
            await postEnableSentinel.value
            #expect(coordinator.memoryStore.recentBlocks(forHostScope: attachA.hostScope).map(\.command) == ["uname"])
            coordinator.clearMemory()
        }

        // 4. Single-`emitOutput` back-to-back completions with runtime typeahead preserve FIFO order & `"sleep 1\u{00A0}"` lossless promotion!
        #expect(await coreA.activeScreenSnapshot().isProvenEmptyShellPrompt)
        let target3 = await makeTarget(for: coreA)
        coordinator.deliverBarCommand("sleep 1\u{00A0}", risk: lowRisk, execute: false, boundTarget: target3, activeAttachment: attachA, model: model)
        #expect(try await nextAirTTYTestEvent(writes, "fill 3 written") == Data("sleep 1\u{00A0}".utf8))
        coreA.send(.key(.init(key: .functional(.enter))))
        _ = try await nextAirTTYTestEvent(writes, "enter 3 written")
        let revBefore3 = coreA.state.semanticRevision
        ptyA.emitOutput("sleep 1\r\n\u{1b}]133;C\u{07}")
        try await waitForAirTTYTerminalState("133;C running freezes edit proof") { coreA.state.semanticRevision > revBefore3 }
        coreA.send(.text("pwd\r"))
        #expect(try await nextAirTTYTestEvent(writes, "typeahead pwd written after 133;C") == Data("pwd\r".utf8))
        ptyA.emitOutput("done\r\n\u{1b}]133;D;0\u{07}\u{1b}]133;A\u{07}deploy@prod-mac-a % \u{1b}]133;B\u{07}pwd\r\n\u{1b}]133;C\u{07}/Users/deploy\r\n\u{1b}]133;D;0\u{07}\u{1b}]133;A\u{07}deploy@prod-mac-a % \u{1b}]133;B\u{07}")
        try await waitForAirTTYTerminalState("both back-to-back completions recorded") { coordinator.memoryEntryCount == 2 }
        #expect(coordinator.memoryStore.recentBlocks(forHostScope: attachA.hostScope).map(\.command) == ["sleep 1", "pwd"])
        #expect(coordinator.memoryStore.commandHistory(forHostScope: attachA.hostScope) == ["sleep 1\u{00A0}"])
        coordinator.clearMemory()

        // 5. R12 P1 #1 / §7 #1, #4, #5: Pre-MainActor-handoff same-UUID `Core` replacement (`coreA -> coreA2`) MUST drop `coreA` completion across every handoff layer!
        let (swapEntered, swapEnteredCont) = AsyncStream<TerminalCommandCompletion>.makeStream()
        let (swapRelease, swapReleaseCont) = AsyncStream<Void>.makeStream()
        let (swapDrained, swapDrainedCont) = AsyncStream<TerminalCommandCompletion>.makeStream()
        sessionA.debugBeforeCommandFinishedHandoff = { completion in
            swapEnteredCont.yield(completion)
            for await _ in swapRelease { break }
        }
        sessionA.debugAfterCommandFinishedHandoff = { completion in
            swapDrainedCont.yield(completion)
        }
        coordinator.memoryStore.stagePendingLosslessCommand(
            hostScope: attachA.hostScope, sessionID: coreA.instanceID, blockID: 1, expectedEditGeneration: 1, command: "cat sameid\u{00A0}"
        )
        ptyA.emitOutput("cat prehandoff-oldcore\r\n\u{1b}]133;C\u{07}ok\r\n\u{1b}]133;D;0\u{07}\u{1b}]133;A\u{07}deploy@prod-mac-a % \u{1b}]133;B\u{07}")
        let preSwapCompletion = try await nextAirTTYTestEvent(swapEntered, "pre-handoff core-swap completion queued")
        sessionA.debugBeforeCommandFinishedHandoff = nil
        let (ptyA2, coreA2) = try await reopenSessionWithNewCore(after: ptyA, previousCore: coreA)
        #expect(coreA2.id == coreA.id && coreA2.instanceID != coreA.instanceID)
        swapReleaseCont.finish()
        let drainedSwap = try await nextAirTTYTestEvent(swapDrained, "pre-handoff core-swap task drained")
        #expect(drainedSwap.coreInstanceID == coreA.instanceID)
        sessionA.debugAfterCommandFinishedHandoff = nil
        sessionA.onCommandFinished?(preSwapCompletion)
        #expect(coordinator.handleCommandFinished(preSwapCompletion, for: attachA) == nil)
        #expect(coordinator.memoryStore.recentBlocks(forHostScope: attachA.hostScope).isEmpty)
        #expect(!AirTTYCopilotPacket.render(
            task: .complete, host: attachA.buildHostProfile([]), text: "cat",
            recent: coordinator.memoryStore.recentBlocks(forHostScope: attachA.hostScope)
        ).contains("prehandoff-oldcore"))

        // Valid completion on live `coreA2` whose block output was already evicted (`blockID: 999` not in buffer) STILL records into `recentBlocks` without inheriting `coreA`'s pending `"cat sameid\u{00A0}"`!
        let evictedValidTask = try #require(coordinator.handleCommandFinished(
            .init(sessionID: coreA2.id, coreInstanceID: coreA2.instanceID, blockID: 1, revision: coreA2.state.semanticRevision, command: "cat evicted-valid", exitCode: 0, frozenEditGeneration: 1),
            for: attachA
        ))
        await evictedValidTask.value
        #expect(coordinator.memoryStore.recentBlocks(forHostScope: attachA.hostScope).map(\.command) == ["cat evicted-valid"])
        #expect(coordinator.memoryStore.commandHistory(forHostScope: attachA.hostScope).isEmpty)
        coordinator.clearMemory()

        // 6. R12 §5 & §7 #3: True deterministic MID-READ invalidation (`setAfterCompletedBlockReadHook` — ZERO `Task.yield()`, ZERO `Task.sleep`)!
        ptyA2.emitOutput("\u{1b}[2J\u{1b}[H\u{1b}]133;A\u{07}deploy@prod-mac-a % \u{1b}]133;B\u{07}")
        _ = try await waitForAirTTYTerminalOutput(sessionA, containing: "deploy@prod-mac-a %")
        let (midReadEntered, midReadEnteredCont) = AsyncStream<Void>.makeStream()
        let (midReadRelease, midReadReleaseCont) = AsyncStream<Void>.makeStream()
        coreA2.setAfterCompletedBlockReadHook {
            midReadEnteredCont.yield(())
            for await _ in midReadRelease { break }
        }
        coordinator.memoryStore.stagePendingLosslessCommand(
            hostScope: attachA.hostScope, sessionID: coreA2.instanceID, blockID: 2, expectedEditGeneration: 1, command: "cat midread-forgotten\u{00A0}"
        )
        let forgetIngestionTask = try #require(coordinator.handleCommandFinished(
            .init(sessionID: coreA2.id, coreInstanceID: coreA2.instanceID, blockID: 2, revision: coreA2.state.semanticRevision, command: "cat midread-forgotten", exitCode: 0, frozenEditGeneration: 1),
            for: attachA
        ))
        _ = try await nextAirTTYTestEvent(midReadEntered, "entered completedBlockContext mid-read before forget")
        let forgetOutcome = await coreA2.forget(.historyOnly)
        #expect(forgetOutcome == .forgotten && !coreA2.isReadableSession)
        coreA2.setAfterCompletedBlockReadHook(nil)
        midReadReleaseCont.finish()
        await forgetIngestionTask.value
        #expect(coordinator.memoryStore.recentBlocks(forHostScope: attachA.hostScope).isEmpty)
        #expect(coordinator.memoryStore.commandHistory(forHostScope: attachA.hostScope).isEmpty)
        let hostProfile = attachA.buildHostProfile(coordinator.memoryStore.commandHistory(forHostScope: attachA.hostScope))
        #expect(AirTTYCopilotPacket.deterministicBestCompletion(host: hostProfile, text: "cat mid") == nil)
    }
}
