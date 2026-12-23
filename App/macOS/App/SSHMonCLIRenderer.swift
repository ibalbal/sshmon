import AppKit
import Foundation
import SSHMonCore
import SwiftUI

@MainActor
enum SSHMonCLIRenderer {
    static func runAndExitIfRequested(demoMode: Bool) {
        if CommandLine.arguments.contains("--render-view"),
           let index = CommandLine.arguments.firstIndex(of: "--snapshot"),
           index + 1 < CommandLine.arguments.count {
            renderPanelSnapshot(
                to: URL(fileURLWithPath: CommandLine.arguments[index + 1]),
                demoMode: demoMode
            )
            exit(0)
        }
        if CommandLine.arguments.contains("--render-settings"),
           let index = CommandLine.arguments.firstIndex(of: "--output"),
           index + 1 < CommandLine.arguments.count {
            renderSettingsGallery(
                to: URL(fileURLWithPath: CommandLine.arguments[index + 1], isDirectory: true)
            )
            exit(0)
        }
    }

    static func renderPanelSnapshot(to outputURL: URL, demoMode: Bool) {
        _ = NSApplication.shared
        AppAppearanceStore.shared.apply()
        let state = HostState(server: ServerDefinition(name: "production-01", host: "demo.invalid"), isDemo: demoMode, defaults: .init())
        let content = PanelView(model: state)
            .frame(width: 320, height: 660)
            .preferredColorScheme(AppAppearanceStore.shared.colorScheme)
        let renderer = ImageRenderer(content: content)
        renderer.scale = 2
        guard let image = renderer.nsImage,
              let tiff = image.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff),
              let data = rep.representation(using: .png, properties: [:]) else {
            fputs("SSHMonCLIRenderer: failed to render panel snapshot\n", stderr)
            exit(1)
        }
        do {
            try FileManager.default.createDirectory(
                at: outputURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try data.write(to: outputURL, options: .atomic)
        } catch {
            fputs("SSHMonCLIRenderer: failed to write panel snapshot to \(outputURL.path): \(error)\n", stderr)
            exit(1)
        }
    }

    static func renderSettingsGallery(to directory: URL) {
        _ = NSApplication.shared
        if let index = CommandLine.arguments.firstIndex(of: "--language"),
           index + 1 < CommandLine.arguments.count,
           let language = AppLanguage(storageValue: CommandLine.arguments[index + 1]) {
            AppLanguageStore.shared.set(language)
        }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let model = AppModel(isDemo: true)
        let rect = NSRect(x: 0, y: 0, width: 860, height: 660)
        let window = NSWindow(
            contentRect: rect,
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.titlebarSeparatorStyle = .none
        window.isReleasedWhenClosed = false

        let pages: [(String, ColorScheme, () -> Void)] = [
            ("01-fleet-dark", .dark, { model.selectServer(model.servers.first?.id) }),
            ("02-fleet-light", .light, { model.selectServer(model.servers.first?.id) }),
            ("03-add-server-dark", .dark, { model.selectServer(nil) }),
            ("03-add-server-light", .light, { model.selectServer(nil) }),
            ("04-host-panel-dark", .dark, { if let id = model.servers.first?.id { model.showPanelSettings(for: id) } }),
            ("05-mesh-dark", .dark, { model.settingsRoute = .mesh }),
            ("06-mesh-light", .light, { model.settingsRoute = .mesh }),
            ("07a-identities-empty-dark", .dark, { model.settingsRoute = .identities }),
            ("07d-channels-empty-dark", .dark, { model.settingsRoute = .channels }),
            ("07b-identities-dark", .dark, {
                populateDemoIdentitiesAndChannels(on: model)
                model.settingsRoute = .identities
            }),
            ("07c-identities-light", .light, { model.settingsRoute = .identities }),
            ("07e-channels-dark", .dark, { model.settingsRoute = .channels }),
            ("07f-channels-light", .light, { model.settingsRoute = .channels }),
            ("07g-channels-failed-dark", .dark, {
                if model.jumpChannels.count > 1 {
                    model.jumpChannels.swapAt(0, 1)
                }
                model.settingsRoute = .channels
            }),
            ("08-workspace-panels-dark", .dark, { model.showGlobalSettings(page: .panels) }),
            ("08b-workspace-panels-light", .light, { model.showGlobalSettings(page: .panels) }),
            ("09-workspace-dock-dark", .dark, { model.showGlobalSettings(page: .strip) }),
            ("10-alerts-history-dark", .dark, { model.showGlobalSettings(page: .monitoring) }),
            ("11-system-sync-dark", .dark, { model.showGlobalSettings(page: .system) })
        ]

        func capture(_ view: some View, name: String, scheme: ColorScheme, width: CGFloat = 860) {
            model.updateAppAppearance(scheme == .dark ? .dark : .light)
            let appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
            let bounds = NSRect(origin: .zero, size: NSSize(width: width, height: rect.height))
            window.setContentSize(bounds.size)
            window.appearance = appearance
            let hosting = NSHostingView(
                rootView: view
                    .ignoresSafeArea(.container, edges: .top)
                    .environment(\.colorScheme, scheme)
                    .withAppLanguageEnvironment()
            )
            hosting.safeAreaRegions = []
            hosting.appearance = appearance
            hosting.frame = bounds
            window.contentView = hosting
            hosting.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.08))
            hosting.layoutSubtreeIfNeeded()
            if let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) {
                hosting.cacheDisplay(in: hosting.bounds, to: rep)
                if let png = rep.representation(using: .png, properties: [:]) {
                    try? png.write(to: directory.appendingPathComponent("\(name).png"))
                }
            }
        }

        for (name, scheme, configure) in pages {
            configure()
            capture(SettingsView(model: model), name: name, scheme: scheme)
        }

        func editorPreview(_ editor: some View) -> some View {
            ZStack {
                SettingsView(model: model)
                HStack(spacing: 0) {
                    Color.clear.frame(width: SettingsMetrics.sidebarWidth)
                    editor
                }
            }
            .tint(MonitorColor.mint)
        }

        for (suffix, scheme) in [("dark", ColorScheme.dark), ("light", .light)] {
            model.settingsRoute = .identities
            capture(editorPreview(SSHIdentityEditorSheet(model: model, onClose: {})),
                    name: "12-create-identity-\(suffix)", scheme: scheme)
            model.settingsRoute = .channels
            capture(editorPreview(SSHJumpChannelEditorSheet(model: model, onClose: {}, onOpenTrustList: {})),
                    name: "13-create-jump-\(suffix)", scheme: scheme)
        }

        model.selectServer(nil)
        capture(SettingsView(model: model), name: "03-add-server-narrow", scheme: .dark, width: 780)

        model.selectServer(model.servers.first?.id)
        capture(SettingsView(model: model), name: "14-fleet-narrow", scheme: .light, width: 780)
        model.settingsRoute = .identities
        capture(SettingsView(model: model), name: "15-identities-narrow-list", scheme: .dark, width: 780)
        if let id = model.identities.first?.id {
            model.showSettingsResource(.identity(id))
            capture(SettingsView(model: model), name: "16-identities-narrow-detail", scheme: .dark, width: 780)
        }
        model.settingsRoute = .channels
        capture(SettingsView(model: model), name: "17-channels-narrow-list", scheme: .light, width: 780)

        let dockSession = MonitorDockSession(model: model)
        dockSession.configure(ids: model.servers.map(\.id), preferences: model.dockPreferences)
        let edge = MonitorEdgeDockPresentation()
        for (name, expanded) in [("18-server-sidebar-handle", false), ("19-server-sidebar-expanded", true)] {
            edge.expanded = expanded
            edge.mountsDrawer = expanded
            let size = expanded ? CGSize(width: edge.drawerSize.width + edge.handleSize.width, height: edge.drawerSize.height) : edge.handleSize
            capture(
                ZStack(alignment: .trailing) {
                    SettingsPalette.sidebar
                    MonitorEdgeDockSurface(model: model, session: dockSession, presentation: edge, onReveal: {}, onCollapse: {})
                        .frame(width: size.width, height: size.height)
                },
                name: name, scheme: .dark, width: 540
            )
        }
    }

    static func populateDemoIdentitiesAndChannels(on model: AppModel) {
        guard model.identities.isEmpty, model.jumpChannels.isEmpty else { return }

        let prodKeyID = UUID(uuidString: "10000000-0000-0000-0000-000000000001") ?? UUID()
        let localKeyID = UUID(uuidString: "10000000-0000-0000-0000-000000000002") ?? UUID()
        let dbaPasswordID = UUID(uuidString: "10000000-0000-0000-0000-000000000003") ?? UUID()
        let agentID = UUID(uuidString: "10000000-0000-0000-0000-000000000004") ?? UUID()

        let identities: [SSHIdentityProfile] = [
            SSHIdentityProfile(
                id: prodKeyID,
                name: "生产集群主力密钥",
                username: "ops",
                authentication: .privateKey,
                privateKeyPath: SSHIdentityProfile.keychainPrivateKeyPath(for: prodKeyID),
                publicKey: "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIProdFleetKeyDemo2026 ops@sshmon",
                fingerprint: "SHA256:9xKmP4vR2tNqL8wZ1cJ5hB7yF3dG6sA0eU4iM8oW2kQ"
            ),
            SSHIdentityProfile(
                id: localKeyID,
                name: "研发环境本地私钥",
                username: "deploy",
                authentication: .privateKey,
                privateKeyPath: "~/.ssh/id_ed25519_dev",
                privateKeyBookmarkBase64: "ZGVtbw==",
                publicKey: "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIDevLocalKeyDemo2026 deploy@mac"
            ),
            SSHIdentityProfile(
                id: dbaPasswordID,
                name: "DBA 灾备运维密码",
                username: "dba_admin",
                authentication: .password,
                hasSavedPassword: true
            ),
            SSHIdentityProfile(
                id: agentID,
                name: "本机 SSH Agent",
                username: "",
                authentication: .agent
            )
        ]

        let bjBastionID = UUID(uuidString: "20000000-0000-0000-0000-000000000001") ?? UUID()
        let drBastionID = UUID(uuidString: "20000000-0000-0000-0000-000000000002") ?? UUID()

        let channels: [SSHJumpChannel] = [
            SSHJumpChannel(
                id: bjBastionID,
                name: "北京生产堡垒",
                host: "bastion-bj.prod.internal",
                port: 2222,
                username: "ops",
                authentication: .privateKey,
                identityFile: SSHIdentityProfile.keychainPrivateKeyPath(for: prodKeyID),
                identityID: prodKeyID
            ),
            SSHJumpChannel(
                id: drBastionID,
                name: "华东灾备跳板",
                host: "jump-sh-dr.example.net",
                port: 22,
                username: "dba_admin",
                authentication: .password,
                identityID: dbaPasswordID
            )
        ]

        model.identities = identities
        SSHIdentityRegistry.shared.replaceAll(identities)
        model.jumpChannels = channels

        let serverMappings: [String: (host: String, username: String, identityID: UUID?, jumpChannelID: UUID?, online: Bool, cpu: Double, mem: Double, os: String, kernel: String)] = [
            "production-01": ("10.20.1.11", "ops", prodKeyID, bjBastionID, true, 24, 38, "Ubuntu 24.04", "6.8.0"),
            "production-02": ("10.20.1.12", "ops", prodKeyID, bjBastionID, true, 18, 44, "Debian 12", "6.1.0"),
            "mysql-01": ("10.20.2.21", "ops", prodKeyID, bjBastionID, false, 0, 0, "Rocky 9.4", "5.14.0"),
            "cache-01": ("10.30.8.14", "dba_admin", dbaPasswordID, drBastionID, false, 0, 0, "Alpine 3.20", "6.6.0"),
            "staging": ("10.40.3.18", "deploy", localKeyID, nil, true, 91, 82, "Ubuntu 22.04", "5.15.0")
        ]
        let now = Date()
        for idx in model.servers.indices {
            let serverName = model.servers[idx].name
            guard let mapping = serverMappings[serverName] else { continue }
            model.servers[idx].host = mapping.host
            model.servers[idx].username = mapping.username
            model.servers[idx].identityID = mapping.identityID
            model.servers[idx].jumpChannelID = mapping.jumpChannelID
            if let state = model.states[model.servers[idx].id] {
                state.server = model.servers[idx]
                state.isMonitoring = mapping.online
                if mapping.online {
                    let totalMem: UInt64 = 16 * 1_024 * 1_024 * 1_024
                    let usedMem = UInt64(Double(totalMem) * (mapping.mem / 100.0))
                    state.snapshot = LinuxMetricsSnapshot(
                        receivedAt: now,
                        serverUptime: 86_400 * 14,
                        sequence: 1,
                        host: LinuxHostInfo(
                            hostname: serverName,
                            operatingSystem: mapping.os,
                            kernel: mapping.kernel,
                            coreCount: 8
                        ),
                        cpu: LinuxCPUUsage(
                            overallPercent: mapping.cpu,
                            perCore: [:],
                            loadAverages: [0.42, 0.38, 0.35]
                        ),
                        memory: LinuxMemoryUsage(
                            totalBytes: totalMem,
                            availableBytes: totalMem - usedMem,
                            usedBytes: usedMem,
                            swapTotalBytes: 0,
                            swapUsedBytes: 0,
                            cachedBytes: 0
                        ),
                        networks: [],
                        disks: [],
                        volumes: [],
                        temperatures: [],
                        processes: [],
                        containers: [],
                        modules: [
                            "cpu": LinuxModuleStatus(.available, sampledAt: now),
                            "memory": LinuxModuleStatus(.available, sampledAt: now)
                        ]
                    )
                } else {
                    state.snapshot = nil
                }
            }
        }

        let reachableReport = AirTTYProbeReport(
            ok: true,
            tcpConnectMs: 11,
            jumpConnectMs: 0,
            sshHandshakeMs: 19,
            totalMs: 38,
            serverVersion: "SSH-2.0-OpenSSH_9.6p1",
            hostKeyAlgorithm: "ssh-ed25519",
            hostKeyFingerprint: "SHA256:4kP9vR2tNqL8wZ1cJ5hB7yF3dG6sA0eU4iM8oW2kX9A",
            availableAuthMethods: ["publickey"],
            authenticated: true,
            remoteSystemSummary: "Linux 6.8 x86_64",
            failedStage: "", error: "",
            stages: [
                AirTTYProbeStage(name: "tcp", label: "TCP 连接", status: "ok", durationMs: 11, detail: "bastion-bj.prod.internal:2222"),
                AirTTYProbeStage(name: "handshake", label: "SSH 握手", status: "ok", durationMs: 19, detail: "SSH-2.0-OpenSSH_9.6p1"),
                AirTTYProbeStage(name: "auth", label: "跳板认证", status: "ok", durationMs: 8, detail: "用户 ops 认证通过")
            ]
        )
        let failedSummary = "第 1 跳外层 TCP 连接超时 (2500ms)"
        let failedReport = AirTTYProbeReport(
            ok: false,
            tcpConnectMs: 2500, jumpConnectMs: 0, sshHandshakeMs: 0,
            totalMs: 2500,
            serverVersion: "", hostKeyAlgorithm: "", hostKeyFingerprint: "", availableAuthMethods: [],
            authenticated: false, remoteSystemSummary: "", failedStage: "tcp",
            error: failedSummary,
            stages: [
                AirTTYProbeStage(name: "tcp", label: "TCP 连接", status: "failed", durationMs: 2500, detail: "连接 jump-sh-dr.example.net:22 超时"),
                AirTTYProbeStage(name: "handshake", label: "SSH 握手", status: "skipped", durationMs: 0, detail: ""),
                AirTTYProbeStage(name: "auth", label: "跳板认证", status: "skipped", durationMs: 0, detail: "")
            ]
        )
        model.jumpProbeStore.states[bjBastionID] = .reachable(rttMs: 38, report: reachableReport, testedAt: now)
        model.jumpProbeStore.states[drBastionID] = .failed(summary: failedSummary, report: failedReport, testedAt: now)
    }
}
