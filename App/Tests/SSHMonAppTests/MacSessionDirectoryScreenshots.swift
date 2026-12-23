import SwiftUI
import XCTest
@testable import SSHMonApp
@testable import SSHMonCore

extension MacColdRestoreAndLifecycleTests {
    /// Offscreen captures of the sidebar session list: typical rows and worst-case data,
    /// light and dark, default and large text.
    func testSessionListScreenshots() throws {
        guard let path = ProcessInfo.processInfo.environment["AIRTTY_CAPTURE_P205D2_DIR"] else { return }
        _ = NSApplication.shared
        let output = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let typical = typicalCaptureRows()
        let worst = worstCaptureRows()
        for dark in [false, true] {
            for large in [false, true] {
                let column: CGFloat = large ? 300 : 236
                let gallery = HStack(alignment: .top, spacing: 20) {
                    VStack(alignment: .leading, spacing: 6) {
                        Label("这台 Mac", systemImage: "laptopcomputer").font(.headline)
                        captureList(typical)
                        Label("Mac Studio", systemImage: "desktopcomputer").font(.headline)
                        captureList([], offline: true)
                        Label("Mac mini", systemImage: "desktopcomputer").font(.headline)
                        captureList([])
                    }.frame(width: column)
                    Divider()
                    VStack(alignment: .leading, spacing: 6) {
                        Label("最坏数据 · \(worst.count) 个会话", systemImage: "exclamationmark.triangle").font(.headline)
                        captureList(worst)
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

    private typealias CaptureSpec = (info: AirTTYPTYSessionInfo?, tab: TerminalOpenTab.State?, checkpoint: String?,
                                     display: WorkbenchSessionRowContent.Display?)
    private typealias Capture = (row: TerminalSessionRow, display: WorkbenchSessionRowContent.Display?, selected: Bool)

    private func captureRows(_ specs: [CaptureSpec], denial: Int? = nil, failure: Bool = false) -> [Capture] {
        var infos: [AirTTYPTYSessionInfo] = []
        var tabs: [TerminalOpenTab] = []
        var checkpoints: [TerminalCheckpointRef] = []
        var keys: [TerminalSessionKey] = []
        for (index, spec) in specs.enumerated() {
            let key = TerminalSessionKey.hosted(accountID: "a", hostNodeID: "mac",
                                                ptySessionID: spec.info?.ptySessionID ?? "gone-\(index)")
            keys.append(key)
            if let info = spec.info { infos.append(info) }
            if let state = spec.tab {
                tabs.append(.init(key: key, ref: .init(tabID: UUID()), state: state, attachedAt: state == .attached ? .now : nil))
            }
            if let title = spec.checkpoint {
                checkpoints.append(.init(key: key, sessionID: UUID(), serverID: nil, title: title,
                                         savedAt: Date().addingTimeInterval(-Double(index) * 4_000)))
            }
        }
        var removals: [TerminalSessionKey: TerminalRemovalFailure] = [:]
        if failure { removals[.direct(sessionID: UUID())] = .init(hostExitConfirmed: true) }
        let groups = TerminalSessionDirectory.rows(.init(accountID: "a", localNodeID: "mac",
            hostLists: ["mac": .listed(.owner, infos, requestedAt: .now)],
            denials: denial.map { [keys[$0]: .init(reason: "宿主拒绝了结束请求：仅控制者可结束")] } ?? [:],
            openTabs: tabs, checkpoints: checkpoints, pendingRemovals: removals))
        let rows = (groups[.active] ?? []) + (groups[.lastScreen] ?? [])
        let ordered = keys.compactMap { key in rows.first { $0.id == key } } + rows.filter { !keys.contains($0.id) }
        return ordered.enumerated().map { index, row in
            (row, keys.firstIndex(of: row.id).flatMap { specs[$0].display }, index == 0)
        }
    }

    private func capturedInfo(_ pty: String, minutes: Double, name: String = "ly's MacBook Pro", isDefault: Bool = true,
                              attachments: [AirTTYPTYSessionInfo.AttachedDevice] = []) -> AirTTYPTYSessionInfo {
        hostedInfo(pty, name: name, isDefault: isDefault, attachments: attachments,
                   createdAt: Date().addingTimeInterval(-minutes * 60))
    }

    private func typicalCaptureRows() -> [Capture] {
        let device = AirTTYPTYSessionInfo.AttachedDevice.self
        let me = device.init(deviceName: "Mac", isController: true)
        return captureRows([
            (capturedInfo("zsh", minutes: 194, attachments: [me]), .attached, nil,
             .init(title: "zsh", directory: "~/Projects/airtty", role: .controller)),
            (capturedInfo("dev", minutes: 42, attachments: [me]), .attached, nil,
             .init(title: "npm run dev", directory: "~/Projects/web", role: .controller, activity: "有未读输出")),
            (capturedInfo("vim", minutes: 300), .disconnected, nil, .init(title: "vim", directory: "~/src/netd")),
            (capturedInfo("top", minutes: 26, attachments: [device.init(deviceName: "iPad Pro", isController: true),
                                             device.init(deviceName: "Mac", isController: false)]), .attached, nil,
             .init(title: "htop", directory: "~", role: .observer)),
            (capturedInfo("bg", minutes: 1_510, name: "Release Build", isDefault: false), nil, nil, nil),
            (nil, nil, "cargo test", nil),
        ], denial: 2, failure: true)
    }

    private func worstCaptureRows() -> [Capture] {
        let longPath = "~/Developer/very/deeply/nested/monorepo/packages/client-application/src/components/terminal"
        let longCommand = "python3 -m http.server 8080 --bind 127.0.0.1 --directory ./dist/public"
        var specs: [CaptureSpec] = [
            (capturedInfo("long", minutes: 5), .attached, nil, .init(title: longCommand, directory: longPath, role: .controller)),
            (capturedInfo("cjk", minutes: 61), .attached, nil,
             .init(title: "构建服务器 🚀 部署脚本（生产环境）", directory: "~/项目/文档/设计稿 🎨", role: .controller)),
            (capturedInfo("x", minutes: 0), .attached, nil, .init(title: "x", directory: "/", role: .controller)),
            (capturedInfo("crowd", minutes: 4_400, attachments: (0..<12).map { .init(deviceName: "Device \($0)", isController: $0 == 0) }),
             nil, nil, nil),
        ]
        for index in 0..<36 {
            specs.append((nil, nil, index % 3 == 0 ? "会话 \(index) · 😀" : "ssh deploy@host-\(index).example.com", nil))
        }
        return captureRows(specs)
    }

    private func captureList(_ rows: [Capture], loading: Bool = false, offline: Bool = false) -> some View {
        WorkbenchSessionList(rows: rows.map(\.row), loading: loading, offline: offline, error: nil,
                             refresh: {}, create: {}) { row in
            let capture = rows.first { $0.row.id == row.id }
            return WorkbenchSessionLine(content: .init(row: row, display: capture?.display),
                selected: capture?.selected == true, busy: false,
                commands: row.actions.map { MacSessionCommand($0) {} }, close: nil)
        }
    }
}
