import SwiftUI
import XCTest
@testable import SSHMonApp
@testable import SSHMonCore

extension MacColdRestoreAndLifecycleTests {
    func testSessionListScreenshots() throws {
        guard let path = ProcessInfo.processInfo.environment["AIRTTY_CAPTURE_P205D2_DIR"] else { return }
        _ = NSApplication.shared
        let live = directoryFixture()
        let guest = directoryFixture(visitor: true)
        let id = TerminalSessionKey.hosted(accountID: "a", hostNodeID: "mac", ptySessionID: "pty")
        let peer = TerminalSessionKey.hosted(accountID: "a", hostNodeID: "studio", ptySessionID: "offline")
        let failure = TerminalSessionKey.direct(sessionID: UUID())
        let groups = TerminalSessionDirectory.rows(.init(accountID: "a", localNodeID: "mac",
            hostLists: ["mac": .listed(.owner, [live, guest], requestedAt: .now), "studio": .unreachable(.owner)],
            denials: [id: .init(reason: "宿主拒绝了结束请求")],
            openTabs: [.init(key: id, ref: .init(tabID: UUID()), state: .attached, attachedAt: .now)],
            checkpoints: [.init(key: peer, sessionID: UUID(), serverID: nil, title: "Data export", savedAt: Date())],
            pendingRemovals: [failure: .init(hostExitConfirmed: true)]))
        let active = try XCTUnwrap(groups[.active])
        let failed = try XCTUnwrap(groups[.lastScreen])
        let output = URL(fileURLWithPath: path, isDirectory: true)
        for dark in [false, true] {
            for large in [false, true] {
                let column: CGFloat = large ? 294 : 222
                let gallery = HStack(alignment: .top, spacing: 20) {
                    VStack(alignment: .leading) {
                        Label("这台 Mac", systemImage: "laptopcomputer").font(.headline)
                        captureList(active.filter { $0.id != peer } + failed)
                    }.frame(width: column)
                    Divider()
                    VStack(alignment: .leading, spacing: 12) {
                        Label("Mac Studio", systemImage: "desktopcomputer").font(.headline)
                        captureList(active.filter { $0.id == peer }, offline: true)
                        Divider()
                        Label("Build Mac", systemImage: "desktopcomputer").font(.headline)
                        captureList([], loading: true)
                        Divider()
                        Label("Mac mini", systemImage: "desktopcomputer").font(.headline)
                        captureList([])
                    }.frame(width: column)
                }
                .padding(18)
                .background(Color(nsColor: .windowBackgroundColor))
                .environment(\.colorScheme, dark ? .dark : .light)
                .environment(\.dynamicTypeSize, large ? .accessibility1 : .large)
                .environment(\.locale, Locale(identifier: "zh_CN"))
                let view = NSHostingView(rootView: gallery)
                view.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                view.frame.size = view.fittingSize
                let window = NSWindow(contentRect: view.frame, styleMask: [.borderless], backing: .buffered, defer: false)
                window.appearance = view.appearance
                window.contentView = view
                view.layoutSubtreeIfNeeded()
                let rep = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                view.cacheDisplay(in: view.bounds, to: rep)
                let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
                let filename = "\(dark ? "dark" : "light")-\(large ? "large" : "default").png"
                try png.write(to: output.appendingPathComponent(filename))
                window.contentView = nil
            }
        }
    }

    private func captureList(_ rows: [TerminalSessionRow], loading: Bool = false, offline: Bool = false) -> some View {
        WorkbenchSessionList(rows: rows, loading: loading, offline: offline, error: nil, refresh: {}, create: {}) { row in
            WorkbenchSessionLine(row: row, name: row.hostInfo?.name ?? row.checkpoint?.title ?? "旧日志",
                subtitle: row.openTab == nil ? nil : "zsh · ~/Projects", activity: nil, selected: row.openTab != nil,
                busy: false, commands: row.actions.map { MacSessionCommand($0) {} }, close: nil)
        }
    }
}
