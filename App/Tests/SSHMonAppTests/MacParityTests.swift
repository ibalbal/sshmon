import AppKit
import SwiftUI
import Metal
import XCTest
import SSHMonTestSupport
@testable import SSHMonApp
@testable import SSHMonCore
@testable import SwiftTerm

@MainActor
final class MacParityTests: XCTestCase {
    func testLocalMenuAndSearchLayout() async throws {
        let model = AppModel(isDemo: true)
        let request = WorkbenchLaunchRequest(nodeID: WorkbenchNodeItem.localMacNodeID,
                                             directory: "/tmp", preset: .loginShell, customCommand: "")
        let pane = LocalPTYSession(request: request, isDemo: true, isDark: true, defaults: model.defaults,
                                   appearanceStore: makeTestAppearanceStore(), connectionService: nil,
                                   localPTYLauncher: nil, checkpoints: model.terminalCheckpointStore)
        model.registerLocalPTYSession(pane, as: TerminalTabID())
        let item = NSMenuItem(title: "向右分屏", action: #selector(SSHShellView.sshmonSplitRight(_:)), keyEquivalent: "d")
        XCTAssertTrue(pane.terminal.validateTerminalUserInterfaceItem(item))
        let surface = pane.surfaceView
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 660, height: 380),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = pane.terminal
        window.appearance = NSAppearance(named: .darkAqua)
        defer { window.orderOut(nil) }
        surface.frame = NSRect(x: 0, y: 0, width: 660, height: 380)
        surface.layoutSubtreeIfNeeded()
        let rows = surface.currentLayoutSnapshot.rows
        pane.terminal.findInOutput()
        surface.layoutSubtreeIfNeeded()
        XCTAssertLessThan(surface.currentLayoutSnapshot.rows, rows)
        pane.start()
        await pane.waitForLaunchSettlement()
        let core = try XCTUnwrap(pane.core)
        try await withAirTTYTestDeadline("local demo output", timeout: .seconds(4)) { @MainActor in
            while true {
                try Task.checkCancellation()
                let text = await core.screenText(range: TerminalTextRange(startRow: 0, startCol: 0, endRow: Int.max, endCol: Int.max))
                if text.contains("this-mac:") { return }
            }
        }
        try await Self.checkSearch(pane.terminal, surface, core, query: "/tmp", evidence: "local-search")
        XCTAssertFalse(surface.isFindBarVisible)
        XCTAssertTrue(window.firstResponder === pane.terminal)
        XCTAssertEqual(surface.currentLayoutSnapshot.rows, rows)
        await model.shutdown()
    }

    static func checkSearch(_ shell: SSHShellView, _ surface: MacTerminalSurfaceView,
                            _ core: TerminalSessionCore, query: String, evidence: String) async throws {
        surface.showFindBar(focusField: false)
        let bar = try XCTUnwrap(surface.findBarView)
        await core.waitUntilParserIdle()
        let previous = shell.currentSearchSummary?.generation
        bar.setQuery(.init(text: query), emit: true)
        try await withAirTTYTestDeadline("find bar query", timeout: .seconds(3)) { @MainActor in
            while shell.currentSearchSummary?.generation == previous || shell.currentSearchSummary?.status != .ready {
                try Task.checkCancellation()
                await core.waitUntilParserIdle()
            }
        }
        XCTAssertGreaterThan(shell.currentSearchSummary?.matchCount ?? 0, 1)
        var frame = TerminalRenderFrame()
        let model = TerminalRowModel()
        for step in 0...2 {
            if step > 0 {
                let next = await shell.navigateSearch(step == 1 ? .next : .previous)
                XCTAssertEqual(next?.currentIndex, step == 1 ? 1 : 0)
            }
            XCTAssertTrue(core.renderSource.copyFrame(into: &frame))
            let hit = try XCTUnwrap(frame.currentSearchHighlight)
            XCTAssertGreaterThanOrEqual(hit.startRow, frame.scroll.topLine)
            XCTAssertLessThan(hit.startRow, frame.scroll.topLine + surface.currentLayoutSnapshot.rows)
            let scene = model.buildScene(frame: frame, presentation: surface.presentationState,
                                         sessionID: 1, bindingGeneration: 1, sceneRevision: UInt64(step + 1))
            XCTAssertGreaterThanOrEqual(scene.presentedSnapshot.clipRect.minY, bar.frame.maxY)
            let current = try XCTUnwrap(scene.rows.first { $0.absoluteRow == hit.startRow })
            XCTAssertTrue(current.content.hasSearchHighlight)
            XCTAssertGreaterThanOrEqual(current.content.decorationQuads.count, 4)
            let glyph = try XCTUnwrap(current.content.glyphs.first { glyph in
                let x = Double(glyph.originX) / surface.currentLayoutSnapshot.scale
                return x >= Double(hit.startCol) * surface.currentLayoutSnapshot.cellMetrics.widthPoints
                    && x < Double(hit.endCol) * surface.currentLayoutSnapshot.cellMetrics.widthPoints
            })
            let text = glyph.color.relativeLuminance
            let bg = glyph.backgroundLuminance
            XCTAssertGreaterThanOrEqual((max(text, bg) + 0.05) / (min(text, bg) + 0.05), 4.5)
            let layout = surface.currentLayoutSnapshot
            let row = hit.startRow - frame.scroll.topLine
            XCTAssertGreaterThanOrEqual(layout.rowTopPoints(viewportRow: row), bar.frame.maxY)
            XCTAssertLessThanOrEqual(layout.rowBottomPoints(viewportRow: row), surface.bounds.height)
            for other in frame.searchHighlights {
                let line = try XCTUnwrap(scene.rows.first { $0.absoluteRow == other.startRow })
                XCTAssertTrue(line.content.hasSearchHighlight)
                if other.startRow != hit.startRow {
                    XCTAssertNotEqual(line.content.backgroundQuads.last?.color, current.content.backgroundQuads.last?.color)
                }
            }
            if step == 1 { try saveSearch(scene, surface: surface, name: evidence) }
        }
        let field = try XCTUnwrap(bar.subviews.compactMap { $0 as? NSStackView }.first?.arrangedSubviews.first as? NSSearchField)
        XCTAssertTrue(bar.control(field, textView: NSTextView(), doCommandBy: #selector(NSResponder.cancelOperation(_:))))
        try await withAirTTYTestDeadline("Esc clears search", timeout: .seconds(3)) { @MainActor in
            while shell.currentSearchSummary?.status != .cleared {
                try Task.checkCancellation()
                await core.waitUntilParserIdle()
            }
        }
        XCTAssertTrue(core.renderSource.copyFrame(into: &frame))
        XCTAssertTrue(frame.searchHighlights.isEmpty)
        XCTAssertNil(frame.currentSearchHighlight)
    }

    func testLocalCommandsLimitAndClose() async throws {
        let model = AppModel(isDemo: true)
        let controller = model.makeWorkbenchWindow()
        let delegate = ApplicationDelegate(keyWindowProvider: { controller.window })
        delegate.configureForTesting(model: model)
        model.launchWorkbenchSession(.init(nodeID: WorkbenchNodeItem.localMacNodeID,
            directory: "/tmp", preset: .loginShell, customCommand: ""), in: controller)
        let id = try XCTUnwrap(controller.state.selectedSessionID)
        let tab = try XCTUnwrap(model.workbenchApp.localTabs[id])
        let first = tab.displaySession
        let right = NSMenuItem(title: "向右分屏", action: #selector(SSHShellView.sshmonSplitRight(_:)), keyEquivalent: "d")
        let down = NSMenuItem(title: "向下分屏", action: #selector(SSHShellView.sshmonSplitDown(_:)), keyEquivalent: "D")
        XCTAssertTrue(delegate.validateMenuItem(right))
        XCTAssertTrue(first.terminal.validateUserInterfaceItem(down))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 660, height: 380),
                              styleMask: [.titled], backing: .buffered, defer: false)
        defer { window.orderOut(nil) }
        func pressD(_ shell: SSHShellView, modifiers: NSEvent.ModifierFlags) throws {
            window.contentView = shell
            XCTAssertTrue(window.makeFirstResponder(shell))
            let key = modifiers.contains(.shift) ? "D" : "d"
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers,
                timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: key,
                charactersIgnoringModifiers: key, isARepeat: false, keyCode: 2))
            XCTAssertTrue(shell.performKeyEquivalent(with: event))
            window.contentView = nil
        }
        try pressD(first.terminal, modifiers: .command)
        let second = tab.displaySession
        XCTAssertFalse(first === second)
        XCTAssertEqual(second.directory, first.workingDirectory)
        XCTAssertEqual(model.workbenchApp.localSessions.count, 1)
        XCTAssertNil(second.launchCommand)
        try await Self.snapshotSplit(tab, model: model, controller: controller)
        try pressD(second.terminal, modifiers: [.command, .shift])
        let third = tab.displaySession
        XCTAssertEqual(tab.leafIDs, [first.id, second.id, third.id])
        model.workbenchRouter.focusAdjacentPane(delta: -1, in: controller)
        XCTAssertTrue(tab.displaySession === second)
        XCTAssertEqual(model.workbenchRouter.closeActiveTabOrWindow(in: controller), .closedSplitPane)
        try await waitUntilMainActor("close focused pane") { tab.paneCount == 2 }
        XCTAssertEqual(tab.leafIDs, [first.id, third.id])
        tab.focus(first.id)
        first.terminal.sshmonCloseSplitOrTab(nil)
        try await waitUntilMainActor("close original pane") { tab.paneCount == 1 }
        XCTAssertTrue(tab.displaySession === third)
        XCTAssertEqual(controller.state.selectedSessionID, id)
        for _ in 1..<TerminalSplitTree.maxLeaves {
            delegate.sshmonSplitRight(nil)
        }
        XCTAssertEqual(tab.paneCount, TerminalSplitTree.maxLeaves)
        XCTAssertFalse(delegate.validateMenuItem(down))
        XCTAssertFalse(tab.displaySession.terminal.validateUserInterfaceItem(right))
        tab.displaySession.terminal.sshmonSplitDown(nil)
        XCTAssertEqual(model.workbenchApp.localPTYSessions.count, TerminalSplitTree.maxLeaves)
        await model.shutdown()
    }

    static func metalImage(_ scene: TerminalRenderScene) throws -> NSImage {
        let renderer = try TerminalMetalRenderer(device: XCTUnwrap(MTLCreateSystemDefaultDevice()))
        let capture = try renderer.captureOffscreen(scene: scene, cursorBlinkOn: true)
        let provider = try XCTUnwrap(CGDataProvider(data: capture.bgraPixels as CFData))
        let image = try XCTUnwrap(CGImage(width: capture.width, height: capture.height,
            bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: capture.bytesPerRow,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        return NSImage(cgImage: image, size: .zero)
    }

    static func snapshot(_ view: NSView) throws -> NSImage {
        let rep = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: rep)
        let image = NSImage(size: view.bounds.size)
        image.addRepresentation(rep)
        return image
    }

    static func save(_ image: NSImage, name: String) throws {
        guard let path = ProcessInfo.processInfo.environment["PARITY_EVIDENCE"] else { return }
        let rep = try XCTUnwrap(NSBitmapImageRep(data: XCTUnwrap(image.tiffRepresentation)))
        let data = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
        try data.write(to: URL(fileURLWithPath: path).appendingPathComponent(name + ".png"))
    }

    static func saveSearch(_ scene: TerminalRenderScene, surface: MacTerminalSurfaceView, name: String) throws {
        let bar = try XCTUnwrap(surface.findBarView)
        surface.layoutSubtreeIfNeeded()
        let canvas = try metalImage(scene)
        let controls = try snapshot(bar)
        let result = NSImage(size: surface.bounds.size)
        result.lockFocus()
        canvas.draw(in: surface.bounds)
        controls.draw(in: NSRect(x: bar.frame.minX, y: surface.bounds.height - bar.frame.maxY,
                                 width: bar.frame.width, height: bar.frame.height))
        result.unlockFocus()
        try save(result, name: name)
    }

    static func snapshotSplit(_ tab: TerminalSplitContainer<LocalPTYSession>, model: AppModel,
                              controller: WorkbenchWindowController) async throws {
        let view = WorkbenchLocalTerminalStage(tab: tab) { model.restartLocalPTYSession($0, in: controller) }
        let host = NSHostingView(rootView: view.environment(\.colorScheme, .dark))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1120, height: 320),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = host
        defer { window.orderOut(nil) }
        host.layoutSubtreeIfNeeded()
        var images: [(NSImage, NSRect)] = []
        for pane in tab.panes {
            await pane.waitForLaunchSettlement()
            let core = try XCTUnwrap(pane.core)
            try await withAirTTYTestDeadline("demo prompt", timeout: .seconds(3)) { @MainActor in
                while true {
                    try Task.checkCancellation()
                    let text = await core.screenText(range: TerminalTextRange(startRow: 0, startCol: 0, endRow: Int.max, endCol: Int.max))
                    if text.contains("this-mac") { return }
                }
            }
            let surface = pane.surfaceView
            var frame = TerminalRenderFrame()
            XCTAssertTrue(core.renderSource.copyFrame(into: &frame))
            let scene = TerminalRowModel().buildScene(frame: frame, presentation: surface.presentationState,
                                                      sessionID: 1, bindingGeneration: 1, sceneRevision: 1)
            let rect = host.convert(surface.bounds, from: surface)
            XCTAssertGreaterThan(rect.width, 100)
            images.append((try metalImage(scene), rect))
        }
        XCTAssertLessThanOrEqual(images[0].1.maxX, images[1].1.minX)
        let image = try snapshot(host)
        image.lockFocus()
        for (canvas, rect) in images {
            var target = rect
            if host.isFlipped { target.origin.y = host.bounds.height - rect.maxY }
            canvas.draw(in: target)
        }
        image.unlockFocus()
        try save(image, name: "local-split")
    }
}

extension MacColdRestoreAndLifecycleTests {
    func testRemoteSearchAcrossScreens() async throws {
        let server = ServerDefinition(name: "remote", host: "203.0.113.2", username: "ops", usesSSHConfig: false)
        let harness = try makeIsolatedTestHarness(servers: [server])
        scheduleDirectoryCleanup(harness.stateDir)
        let pane = try XCTUnwrap(harness.model.createAdditionalTerminalSession(for: server.id))
        pane.shellIntegrationAutoInject = false
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 660, height: 260),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = pane.terminal
        defer { window.orderOut(nil) }
        pane.terminal.layoutSubtreeIfNeeded()
        pane.terminal.findInOutput()
        let handle = try await openAirTTYTestTerminal(pane, using: harness.service, route: testRoute)
        let gap = (1...60).map { "output row \($0)\r\n" }.joined()
        handle.emitOutput("needle at top\r\n" + gap + "needle at bottom")
        _ = try await waitForAirTTYTerminalOutput(pane, containing: "at bottom")
        try await MacParityTests.checkSearch(pane.terminal, pane.surfaceView, XCTUnwrap(pane.core),
                                             query: "needle", evidence: "remote-search")
        XCTAssertTrue(window.firstResponder === pane.terminal)
        await harness.model.shutdown()
    }

    func testLocalNestedLayoutColdRestore() async throws {
        let writer = try makeIsolatedTestHarness(servers: [])
        scheduleDirectoryCleanup(writer.stateDir)
        await writer.model.coldRestoreTask?.value
        let ids = [TerminalPaneID(), TerminalPaneID(), TerminalPaneID()]
        let tabID = TerminalTabID()
        let node = WorkbenchNodeItem.localMacNodeID
        var tree = TerminalSplitTree(leaf: ids[0])
        tree.split(ids[0], axis: .horizontal, inserting: ids[1])
        tree.split(ids[1], axis: .vertical, inserting: ids[2])
        if case .split(let divider, _, _, _, _) = tree.root { tree.setRatio(0.38, split: divider) }
        tree.focus(ids[1])
        let leaves = ids.enumerated().map { index, id in
            MacColdRestorePlan.LeafPlan(sessionID: id, serverID: node, isLocal: true, instanceNumber: 1,
                splitPaneSlot: index, localDirectory: "/tmp/dir-\(index)", checkpointRead: nil,
                openIntent: .restore(.init(ptySessionID: "local-\(index)", resumeOffset: 0, attachIntent: .observe, controlLease: nil)),
                restorationMode: .deferredAttach, ptySessionID: "local-\(index)")
        }
        writer.model.restoreLocalTab(.init(tabID: tabID, serverID: node, isLocal: true,
                                          isForeground: true, splitTree: tree, leaves: leaves))
        let win = writer.model.makeWorkbenchWindow()
        win.state.selectedNodeID = node
        win.state.selectedSessionID = tabID
        try writer.model.saveSessionLayout()
        let account = try XCTUnwrap(writer.model.trustedIdentityProvider.activeAccountID)
        XCTAssertEqual(writer.model.workbenchApp.localTabs[tabID]?.splitTree, tree)
        let saved = try XCTUnwrap(writer.model.workspaceLayoutStore.load(forAccountID: account))
        XCTAssertEqual(saved.workbenchTabs.first?.splitTree, tree)
        XCTAssertEqual(saved.workbenchTabs.first?.tabID, tabID)
        XCTAssertEqual(saved.windows.first?.selectedTabID, tabID)
        let service = FakeConnectionService(defaultRoute: testRoute)
        let opener = AirTTYPTYSessionInfo.Opener(kind: .thisDevice, deviceName: "Mac", shareID: nil, shareLabel: nil, shareExpiresAt: nil)
        for id in leaves.compactMap(\.ptySessionID) {
            await service.fakePTYSessions.insert(AirTTYPTYSessionInfo(
                ptySessionID: id, shellGeneration: 1, name: "shell", nameIsDefault: true,
                opener: opener, route: testRoute, serverID: "local", labels: nil, attachments: [],
                cols: 80, rows: 24, baseOffset: 0, currentOffset: 0, exited: false, exitCode: nil,
                createdAt: Date(), lastActivityAt: Date(), detachedAt: Date()))
        }
        var pending: (@MainActor (NSApplication.ModalResponse) -> Void)?
        let confirmation = MacTerminalCloseConfirmation(presentSheet: { _, _, completion in pending = completion })
        let reader = try makeIsolatedTestHarness(servers: [], service: service, sharedStateDir: writer.stateDir,
                                                 closeConfirmation: confirmation)
        XCTAssertEqual(reader.model.trustedIdentityProvider.activeAccountID, account)
        let cold = try XCTUnwrap(reader.model.coldRestoreTask)
        await cold.value
        let readPlan = await reader.model.coldRestoreCoordinator.buildRestorePlan(knownServerIDs: [], peerNodeIDByServerID: [:])
        XCTAssertEqual(readPlan?.workbenchTabs.first?.splitTree, tree)
        let restored = try XCTUnwrap(reader.model.workbenchApp.localTabs[tabID], "The tab keeps its identity")
        XCTAssertEqual(restored.splitTree, tree)
        XCTAssertEqual(restored.panes.map(\.workingDirectory), leaves.compactMap(\.localDirectory))
        XCTAssertEqual(reader.model.workbenchApp.localSessions.count, 1)
        XCTAssertEqual(reader.model.workbenchWindows.first?.state.selectedSessionID, restored.id)
        #if SSHMON_MAS
        // MAS ships without a local terminal: restored local panes keep their layout but never open a PTY.
        XCTAssertTrue(service.openedPTYRequests.isEmpty, "MAS sandbox must never open a local PTY")
        for pane in restored.panes {
            guard case .daemonUnavailable = pane.createFailure else {
                return XCTFail("Expected MAS restored pane to report no local service, got \(String(describing: pane.createFailure))")
            }
        }
        #else
        for _ in ids {
            _ = try await nextAirTTYTestEvent(service.openedPTYHandles, "local pane restored")
        }
        XCTAssertEqual(Set(service.openedPTYRequests.compactMap { $0.resume?.ptySessionID }), Set(leaves.compactMap(\.ptySessionID)))
        XCTAssertEqual(service.openedPTYRequests.count, 3)
        #endif
        reader.model.settleLocalPTYForgetOutcome(.forgotten, sessionID: ids[0])
        let plan = await reader.model.coldRestoreCoordinator.buildRestorePlan(knownServerIDs: [], peerNodeIDByServerID: [:])
        tree.remove(ids[0])
        XCTAssertEqual(plan?.workbenchTabs.first?.splitTree, tree)
        XCTAssertEqual(plan?.workbenchTabs.first?.tabID, tabID, "Losing a pane keeps the tab's identity")
        XCTAssertEqual(plan?.windows.first?.selectedTabID, tabID)
        #if !SSHMON_MAS
        let window = try XCTUnwrap(reader.model.workbenchWindows.first)
        window.present(focus: false)
        let pane = try XCTUnwrap(restored.session(for: ids[1]))
        try await waitForAirTTYTerminalState("local attached") { pane.isConnected }
        restored.focus(ids[1])
        XCTAssertEqual(reader.model.workbenchRouter.closeActiveTabOrWindow(in: window), .closedSplitPane)
        let confirm = try XCTUnwrap(pending)
        restored.focus(ids[2])
        pane.attachExisting(ptySessionID: "replacement")
        let replacement = try await nextAirTTYTestEvent(service.openedPTYHandles, "new attachment")
        try await waitForAirTTYTerminalState("replacement attached") { pane.isConnected }
        confirm(.alertFirstButtonReturn)
        try await waitForAirTTYTerminalState("stale confirmation") { pane.lastLifecycleNotice == .targetChanged }
        XCTAssertFalse(replacement.isClosed)
        XCTAssertTrue(pane.isConnected)
        XCTAssertEqual(restored.leafIDs, [ids[1], ids[2]])
        #endif
        await reader.model.shutdown()
        await writer.model.shutdown()
    }
}
