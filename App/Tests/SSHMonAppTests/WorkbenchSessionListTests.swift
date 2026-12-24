import AppKit
import SwiftUI
import XCTest
import SSHMonTestSupport
@testable import SSHMonApp
@testable import SSHMonCore

/// Sidebar session rows: words come from the Directory row plus the open display;
/// actions come from the Directory matrix only.
extension MacColdRestoreAndLifecycleTests {
    struct SessionRowCase {
        let name: String
        let input: TerminalSessionDirectoryInput
        let key: TerminalSessionKey
        let display: WorkbenchSessionRowContent.Display?
        let title: String
        let status: WorkbenchSessionRowContent.Status
        let subtitle: String
        let notes: [String]
        let primary: TerminalSessionAction?
    }

    static let rowNow = Date(timeIntervalSince1970: 1_800_000_000)
    static let rowStart = rowNow.addingTimeInterval(-(3 * 3_600 + 14 * 60))

    func hostedInfo(_ pty: String, name: String = "ly's MacBook Pro", isDefault: Bool = true,
                    attachments: [AirTTYPTYSessionInfo.AttachedDevice] = [],
                    exited: Bool = false, createdAt: Date = rowStart) -> AirTTYPTYSessionInfo {
        .init(ptySessionID: pty, shellGeneration: 1, name: name, nameIsDefault: isDefault,
              opener: .init(kind: .thisDevice, deviceName: "Mac", shareID: nil, shareLabel: nil, shareExpiresAt: nil),
              route: testRoute, serverID: nil, labels: nil, attachments: attachments,
              cols: 80, rows: 24, baseOffset: 0, currentOffset: 5, exited: exited, exitCode: nil,
              createdAt: createdAt, lastActivityAt: createdAt, detachedAt: nil)
    }

    func sessionRowCases() -> [SessionRowCase] {
        let now = Self.rowNow
        func key(_ pty: String) -> TerminalSessionKey { .hosted(accountID: "a", hostNodeID: "mac", ptySessionID: pty) }
        func input(_ infos: [AirTTYPTYSessionInfo], host: TerminalHostListResult? = nil, tabs: [TerminalOpenTab] = [],
                   checkpoints: [TerminalCheckpointRef] = []) -> TerminalSessionDirectoryInput {
            .init(accountID: "a", localNodeID: "mac",
                  hostLists: ["mac": host ?? .listed(.owner, infos, requestedAt: .now)], denials: [:],
                  openTabs: tabs, checkpoints: checkpoints, pendingRemovals: [:])
        }
        let attached = ContinuousClock.now
        let savedAt = now.addingTimeInterval(-600)
        let device = AirTTYPTYSessionInfo.AttachedDevice.self
        return [
            SessionRowCase(name: "active",
                input: input([hostedInfo("live", attachments: [device.init(deviceName: "Mac", isController: true)])],
                             tabs: [.init(key: key("live"), ref: .init(tabID: TerminalTabID()), state: .attached, attachedAt: .now)]),
                key: key("live"), display: .init(title: "zsh", directory: "~/Projects/airtty", role: .controller),
                title: "zsh", status: .running(since: Self.rowStart),
                subtitle: "~/Projects/airtty · \(WorkbenchSessionRowContent.duration(from: Self.rowStart, to: now))",
                notes: [], primary: .focus),
            SessionRowCase(name: "ended",
                input: input([], checkpoints: [.init(key: key("gone"), sessionID: UUID(), serverID: nil,
                                                     title: "npm run dev", savedAt: savedAt)]),
                key: key("gone"), display: nil, title: "npm run dev", status: .ended(exitCode: nil, at: savedAt),
                subtitle: "已结束 · \(WorkbenchSessionRowContent.moment(savedAt, now: now))", notes: [], primary: .viewHistory),
            SessionRowCase(name: "disconnected",
                input: input([hostedInfo("drop")], tabs: [.init(key: key("drop"), ref: .init(tabID: TerminalTabID()),
                                                                state: .disconnected, attachedAt: nil)]),
                key: key("drop"), display: .init(title: "vim", directory: "~/src"), title: "vim",
                status: .disconnected, subtitle: "已断开 · ~/src", notes: [], primary: .attach),
            SessionRowCase(name: "multi-controller",
                input: input([hostedInfo("watch", attachments: [device.init(deviceName: "iPad Pro", isController: true),
                                                                device.init(deviceName: "Mac", isController: false),
                                                                device.init(deviceName: "iPhone", isController: false)])],
                             tabs: [.init(key: key("watch"), ref: .init(tabID: TerminalTabID()), state: .attached, attachedAt: attached)]),
                key: key("watch"), display: .init(title: "htop", directory: nil, role: .observer), title: "htop",
                status: .running(since: Self.rowStart),
                subtitle: WorkbenchSessionRowContent.duration(from: Self.rowStart, to: now),
                notes: ["iPad Pro 正在控制", "本机旁观", "1 台设备旁观"], primary: .focus),
            SessionRowCase(name: "renamed-background",
                input: input([hostedInfo("bg", name: "Release Build", isDefault: false)]),
                key: key("bg"), display: nil, title: "Release Build", status: .background(since: Self.rowStart),
                subtitle: "后台运行 · \(WorkbenchSessionRowContent.duration(from: Self.rowStart, to: now))",
                notes: [], primary: .attach),
            SessionRowCase(name: "offline",
                input: input([], host: .unreachable(.owner), checkpoints: [.init(key: key("off"), sessionID: UUID(),
                    serverID: nil, title: "", savedAt: savedAt)]),
                key: key("off"), display: nil, title: "终端", status: .offline, subtitle: "离线 · 状态未知",
                notes: [], primary: .viewHistory),
        ]
    }

    func testSessionRowContentDerivesFromDirectory() throws {
        for item in sessionRowCases() {
            let groups = TerminalSessionDirectory.rows(item.input)
            let row = try XCTUnwrap(groups.values.flatMap { $0 }.first { $0.id == item.key }, item.name)
            let content = WorkbenchSessionRowContent(row: row, display: item.display)
            XCTAssertEqual(content.title, item.title, item.name)
            XCTAssertEqual(content.status, item.status, item.name)
            XCTAssertEqual(content.subtitle(now: Self.rowNow), item.subtitle, item.name)
            XCTAssertEqual(content.notes, item.notes, item.name)
            XCTAssertFalse(content.subtitle(now: Self.rowNow).contains("ly's MacBook Pro"), item.name)
        }
    }

    func testSessionRowActionsAreTheDirectoryMatrix() throws {
        let h = try makeIsolatedTestHarness(servers: [])
        scheduleDirectoryCleanup(h.stateDir)
        for item in sessionRowCases() {
            let row = try XCTUnwrap(TerminalSessionDirectory.rows(item.input).values.flatMap { $0 }.first { $0.id == item.key })
            let commands = h.model.commands(for: row, in: nil)
            XCTAssertEqual(Set(commands.map(\.action)), row.actions, item.name)
            let line = WorkbenchSessionLine(content: .init(row: row, display: item.display), selected: false,
                                            busy: false, commands: commands)
            XCTAssertEqual(line.primary?.action, item.primary, item.name)
        }
        XCTAssertEqual(MacSessionCommand(.focus) {}.title, "显示标签页")
    }

    /// H6: "New Shell" on an ended tab starts the shell in that tab's place.
    func testNewShellReplacesEndedTabInPlace() async throws {
        _ = NSApplication.shared
        let server = ServerDefinition(name: "Studio", host: "peer.test", username: "ops",
                                      usesSSHConfig: false, peerNodeID: "peer", isPeerSelfHost: true)
        let h = try makeIsolatedTestHarness(servers: [server])
        scheduleDirectoryCleanup(h.stateDir)
        let model = h.model
        await model.refreshSessions(on: "peer")
        let ended = try XCTUnwrap(model.makeTerminalSession(for: server.id))
        _ = try await openAirTTYTestTerminal(ended, using: h.service, route: testRoute)
        let neighbor = try XCTUnwrap(model.makeTerminalSession(for: server.id))
        XCTAssertEqual(model.terminalSessions.map(\.tabID), [ended.tabID, neighbor.tabID])
        // The fake transport attaches locally, so a newer peer list without it proves the exit.
        await model.refreshSessions(on: "peer")
        let row = try XCTUnwrap(model.directoryRows.first { $0.openTab?.paneID == ended.id })
        XCTAssertTrue(row.actions.contains(.reconnectNew))
        let fresh = h.service.openedPTYRequests.filter { $0.resume == nil }.count

        try await model.manage(.reconnectNew, target: model.managementTarget(row))

        XCTAssertEqual(model.terminalSessions.map(\.tabID), [ended.tabID, neighbor.tabID],
                       "The ended tab keeps its identity and position, not joined by a second tab")
        let panes = ended.splitContainer.panes
        XCTAssertEqual(panes.count, 1)
        XCTAssertFalse(panes.contains { $0 === ended }, "The new shell took the ended pane's slot")
        _ = try await nextAirTTYTestEvent(h.service.openedPTYHandles, "replacement shell PTY")
        XCTAssertEqual(h.service.openedPTYRequests.filter { $0.resume == nil }.count, fresh + 1)
        await model.shutdown()
    }

    /// H7: VoiceOver names the chevron menu by what it does, not by the symbol's description.
    func testNewSessionMenuAccessibilityLabel() throws {
        _ = NSApplication.shared
        let view = NSHostingView(rootView: WorkbenchNewSessionMenu(
            canOpenInCurrentDirectory: true, onInstantNewShell: {}, onNewTabInCurrentDirectory: {},
            onCreateNewBot: {}, onOpenQuickLauncher: {}, onNewWindow: {}))
        view.frame = NSRect(x: 0, y: 0, width: 40, height: 28)
        let window = NSWindow(contentRect: view.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = view
        view.layoutSubtreeIfNeeded()
        defer { window.contentView = nil }
        func popups(_ root: NSView) -> [NSPopUpButton] {
            (root as? NSPopUpButton).map { [$0] } ?? root.subviews.flatMap(popups)
        }
        let found = popups(view)
        XCTAssertEqual(found.count, 1)
        for popup in found {
            // VoiceOver speaks the label, else the title, else the image's description.
            let spoken = [popup.accessibilityLabel(), popup.title, popup.image?.accessibilityDescription,
                          popup.selectedItem?.image?.accessibilityDescription]
                .compactMap { $0 }.first { !$0.isEmpty }
            XCTAssertEqual(spoken, "更多新建选项", "label=\(popup.accessibilityLabel() ?? "nil") title=\(popup.title) "
                + "image=\(popup.image?.accessibilityDescription ?? "nil") item=\(popup.selectedItem?.title ?? "nil")")
        }
    }
}
