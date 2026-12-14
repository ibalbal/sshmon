import AppKit
import SwiftUI
import XCTest
@testable import SwiftTerm
@testable import SSHMonApp
@testable import SSHMonCore
@testable import SSHMonSSHMac

extension TerminalSplitAndPasteSanitizationTests {

    private final class MockMenuItem: NSObject, NSValidatedUserInterfaceItem {
        let action: Selector?
        let tag: Int

        init(action: Selector?, tag: Int = 0) {
            self.action = action
            self.tag = tag
        }
    }

    @MainActor
    func testStopCleansUpAllCompanionSessionsAndEnforcesMaxPanesCap() {
        _ = NSApplication.shared
        let server = ServerDefinition(name: "cleanup-host", host: "10.0.0.50", username: "root")
        let session = SSHTerminalSession(server: server, isDemo: false)
        let container = session.splitContainer

        var createdCompanions: [SSHTerminalSession] = []
        for idx in 0..<(TerminalSplitTree.maxLeaves + 2) {
            if let comp = container.split(axis: idx.isMultiple(of: 2) ? .horizontal : .vertical) {
                comp.terminal.acceptsShellInput = true
                createdCompanions.append(comp)
            }
        }
        XCTAssertEqual(container.paneCount, TerminalSplitTree.maxLeaves)
        XCTAssertFalse(container.canSplit)
        XCTAssertEqual(createdCompanions.count, TerminalSplitTree.maxLeaves - 1)

        var rejectedFactoryCalls = 0
        session.crossServerSessionFactory = { _, _ in
            rejectedFactoryCalls += 1
            return nil
        }
        XCTAssertNil(container.split(axis: .horizontal))
        XCTAssertEqual(rejectedFactoryCalls, 0, "9th pane split must be rejected before creating a companion session")
        session.crossServerSessionFactory = nil

        session.stop()
        XCTAssertFalse(container.hasSplits)
        XCTAssertEqual(container.paneCount, 1)
        XCTAssertTrue(container.companions.isEmpty)
        for comp in createdCompanions {
            XCTAssertFalse(comp.terminal.acceptsShellInput, "Stopped companion session must disable shell input")
            XCTAssertNotEqual(comp.status, .connected)
            XCTAssertNotEqual(comp.status, .connecting)
        }
    }

    @MainActor
    func testResponderChainSelectorsAndContextMenuSplitAndMetalItems() throws {
        _ = NSApplication.shared
        let server = ServerDefinition(name: "menu-selectors", host: "10.0.0.88", username: "ops")
        let fontSizeKey = "terminal.fontSize.v1"
        let savedFontSize = UserDefaults.standard.object(forKey: fontSizeKey)
        defer {
            if let savedFontSize {
                UserDefaults.standard.set(savedFontSize, forKey: fontSizeKey)
            } else {
                UserDefaults.standard.removeObject(forKey: fontSizeKey)
            }
        }
        let session = SSHTerminalSession(
            server: server, isDemo: false,
            connectionService: FakeConnectionService()
        )
        let terminal = session.terminal
        let clipboard = session.useInMemoryClipboardForTesting()

        XCTAssertTrue(terminal.validateUserInterfaceItem(MockMenuItem(action: #selector(SSHShellView.sshmonSplitRight(_:)))))
        XCTAssertTrue(terminal.validateUserInterfaceItem(MockMenuItem(action: #selector(SSHShellView.sshmonSplitDown(_:)))))
        XCTAssertTrue(terminal.validateUserInterfaceItem(MockMenuItem(action: #selector(SSHShellView.sshmonClearScrollback(_:)))))
        XCTAssertTrue(terminal.validateUserInterfaceItem(MockMenuItem(action: #selector(SSHShellView.sshmonZoomIn(_:)))))
        XCTAssertTrue(terminal.validateUserInterfaceItem(MockMenuItem(action: #selector(SSHShellView.sshmonZoomOut(_:)))))
        XCTAssertTrue(terminal.validateUserInterfaceItem(MockMenuItem(action: #selector(SSHShellView.sshmonZoomReset(_:)))))
        XCTAssertTrue(terminal.validateUserInterfaceItem(MockMenuItem(action: #selector(SSHShellView.sshmonReconnectSession(_:)))))

        let baseFontSize = session.fontSize
        terminal.sshmonZoomIn(nil)
        XCTAssertEqual(session.fontSize, baseFontSize + 1)
        terminal.sshmonZoomOut(nil)
        XCTAssertEqual(session.fontSize, baseFontSize)
        terminal.sshmonZoomIn(nil)
        terminal.sshmonZoomReset(nil)
        XCTAssertEqual(session.fontSize, SSHTerminalAppearance.defaultFontSize)

        terminal.sshmonSplitRight(nil)
        XCTAssertEqual(session.splitContainer.paneCount, 2)
        terminal.sshmonSplitDown(nil)
        XCTAssertEqual(session.splitContainer.paneCount, 3)
        XCTAssertEqual(session.splitContainer.companions.count, 2)
        for companion in session.splitContainer.companions {
            XCTAssertTrue(companion.terminal.clipboard === clipboard, "Companion split panes must share the primary's injected clipboard")
        }

        let click = try XCTUnwrap(NSEvent.mouseEvent(
            with: .rightMouseDown, location: NSPoint(x: 20, y: 20), modifierFlags: [],
            timestamp: 0, windowNumber: 0, context: nil, eventNumber: 1, clickCount: 1, pressure: 1
        ))
        let menu = try XCTUnwrap(terminal.menu(for: click))
        let titles = menu.items.map(\.title)
        XCTAssertTrue(titles.contains("向右分屏 (⌘D)"))
        XCTAssertTrue(titles.contains("向下分屏 (⌘⇧D)"))
        XCTAssertTrue(titles.contains("关闭当前分屏"))
        XCTAssertTrue(titles.contains("GPU 硬件加速渲染 (Metal)"))

        session.stop()
    }

    // MARK: - 3. Experimental Metal GPU Renderer Preference & Sync

    @MainActor
    func testMetalRendererPreferenceTogglePersistenceAndCrossSessionSync() {
        _ = NSApplication.shared
        let defaults = UserDefaults.standard
        let key = SSHTerminalSession.metalRendererDefaultsKey
        let previousValue = defaults.object(forKey: key)
        defer {
            if let previousValue {
                defaults.set(previousValue, forKey: key)
            } else {
                defaults.removeObject(forKey: key)
            }
        }

        defaults.removeObject(forKey: key)
        XCTAssertTrue(SSHTerminalSession.preferredMetalRendererEnabled(defaults: defaults, hardwareSupported: true))
        XCTAssertFalse(SSHTerminalSession.preferredMetalRendererEnabled(defaults: defaults, hardwareSupported: false))
        let defaultExpected = SSHTerminalSession.isMetalHardwareSupported
        XCTAssertEqual(SSHTerminalSession.preferredMetalRendererEnabled(defaults: defaults), defaultExpected)

        let server = ServerDefinition(name: "metal-host", host: "10.0.0.99", username: "deploy")
        let sessionA = SSHTerminalSession(server: server, isDemo: false)
        let sessionB = SSHTerminalSession(server: server, isDemo: false)
        defer {
            sessionA.stop()
            sessionB.stop()
        }

        XCTAssertEqual(sessionA.metalRendererEnabled, defaultExpected)
        XCTAssertEqual(sessionA.canvasState.metalRendererEnabled, defaultExpected)
        XCTAssertEqual(sessionB.metalRendererEnabled, defaultExpected)

        sessionA.metalDeviceAvailableOverrideForTesting = true
        sessionB.metalDeviceAvailableOverrideForTesting = true

        sessionA.setMetalRendererEnabled(false)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertFalse(sessionA.metalRendererEnabled)
        XCTAssertFalse(sessionB.metalRendererEnabled)

        sessionA.setMetalRendererEnabled(true)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        XCTAssertTrue(sessionA.metalRendererEnabled)
        XCTAssertTrue(sessionA.canvasState.metalRendererEnabled)
        XCTAssertTrue(sessionA.terminal.metalRendererEnabled)
        XCTAssertTrue(SSHTerminalSession.preferredMetalRendererEnabled(defaults: defaults))
        XCTAssertTrue(sessionB.metalRendererEnabled, "Peer session must sync metalRendererEnabled via preferencesDidChangeNotification")

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 360),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = sessionA.terminal
        sessionA.applyMetalRendererPreference()

        sessionA.toggleMetalRenderer()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        XCTAssertFalse(sessionA.metalRendererEnabled)
        XCTAssertFalse(sessionA.canvasState.metalRendererEnabled)
        XCTAssertFalse(SSHTerminalSession.preferredMetalRendererEnabled(defaults: defaults))
        XCTAssertFalse(sessionB.metalRendererEnabled)
        #if canImport(MetalKit)
        XCTAssertFalse(sessionA.terminal.isUsingMetalRenderer)
        #endif

        window.close()
    }

    @MainActor
    func testSSHTerminalPaneRendersSplitTreeAndUpdatesChildDimensionsOnRatioChange() throws {
        _ = NSApplication.shared
        let server = ServerDefinition(name: "pane-ui", host: "demo.invalid", username: "deploy")
        let hostState = HostState(server: server, isDemo: true)
        let session = SSHTerminalSession(server: server, isDemo: true)
        session.showPreview()

        let paneView = SSHTerminalPane(
            session: session, hostState: hostState, tabs: [session],
            availableServers: [server], connect: { session.showPreview() }, collapse: {}
        )
        let rect = NSRect(x: 0, y: 0, width: 960, height: 600)
        let window = NSWindow(
            contentRect: rect, styleMask: [.titled, .resizable], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }

        let hosting = NSHostingView(rootView: paneView)
        hosting.frame = rect
        window.contentView = hosting
        window.makeKeyAndOrderFront(nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        hosting.layoutSubtreeIfNeeded()

        let unsplitCols = session.columns
        XCTAssertGreaterThan(unsplitCols, 60)

        let rightPane = try XCTUnwrap(session.splitRight())
        RunLoop.main.run(until: Date().addingTimeInterval(0.06))
        hosting.layoutSubtreeIfNeeded()
        session.refreshDimensions()

        XCTAssertTrue(session.terminal.window === window)
        XCTAssertTrue(rightPane.terminal.window === window)
        XCTAssertLessThan(session.columns, unsplitCols)
        XCTAssertGreaterThan(rightPane.columns, 20)

        if case .split(let splitID, _, _, _, _) = try XCTUnwrap(session.splitContainer.rootNode) {
            session.splitContainer.updateRatio(splitID: splitID, ratio: 0.7)
            RunLoop.main.run(until: Date().addingTimeInterval(0.06))
            hosting.layoutSubtreeIfNeeded()
            session.refreshDimensions()
            XCTAssertGreaterThan(session.columns, rightPane.columns)
        } else {
            XCTFail("Expected split root node")
        }

        let bottomRightPane = try XCTUnwrap(session.splitContainer.split(axis: .vertical, from: rightPane.id))
        RunLoop.main.run(until: Date().addingTimeInterval(0.06))
        hosting.layoutSubtreeIfNeeded()
        session.refreshDimensions()

        XCTAssertEqual(session.splitContainer.paneCount, 3)
        XCTAssertTrue(bottomRightPane.terminal.window === window)
        XCTAssertGreaterThan(bottomRightPane.rows, 4)
    }
}
