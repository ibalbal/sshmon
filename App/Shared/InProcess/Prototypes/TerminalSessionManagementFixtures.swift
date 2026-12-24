import Foundation
import SSHMonCore

enum TerminalSessionManagementFixtureBank {
    struct Bundle {
        let localSessions: [TerminalSessionManagementItem]
        let remoteSessions: [TerminalSessionManagementItem]
        let mobileSessions: [TerminalSessionManagementItem]
        let launchTabs: [TerminalSessionManagementTabFixture]
        let splitTree: TerminalSessionManagementSplitTree
        let panesByID: [UUID: TerminalSessionManagementPaneFixture]
    }

    static func sampleRoute(
        _ kind: AirTTYRouteKind, rtt: Int = -1, engine: AirTTYEngine = .sshcore,
        via: [String]? = nil, bypass: Bool = false
    ) -> AirTTYRoute {
        AirTTYRoute(
            kind: kind, engine: kind == .local ? nil : engine, via: via,
            rttMs: rtt, bypassTUN: bypass, interface: bypass ? "en0" : nil,
            peerService: engine == .netd ? .peer : nil,
            observedAt: Date(timeIntervalSince1970: 1_797_050_400)
        )
    }

    static func makeDefault() -> Bundle {
        let localRoute = sampleRoute(.local)
        let directRoute = sampleRoute(.direct, rtt: 18, bypass: true)
        let lanRoute = sampleRoute(.lan, rtt: 3, engine: .netd)
        let meshDirectRoute = sampleRoute(.meshDirect, rtt: 28, engine: .netd)
        let jumpRoute = sampleRoute(.jump, rtt: 64, engine: .openssh, via: ["bastion-hk"])

        let local: [TerminalSessionManagementItem] = [
            .init(
                id: UUID(uuidString: "00000000-0000-4000-8000-000000000101")!,
                name: "airtty-build", commandSummary: "zsh · ~/airtty", hostLabel: "这台 Mac",
                hosting: .localDaemon, openerKind: .thisDevice,
                openTabLabel: "标签 1", uptimeLabel: "3h 14m", observerCount: 1,
                controlRole: .localController, route: localRoute, routeState: .observing,
                isExited: false, hasVerifiedCheckpoint: true
            ),
            .init(
                id: UUID(uuidString: "00000000-0000-4000-8000-000000000102")!,
                name: "prod-db-tunnel", commandSummary: "psql · prod-eu-01", hostLabel: "这台 Mac",
                hosting: .localDaemon, openerKind: .ownDevice,
                openTabLabel: nil, uptimeLabel: "1h 42m", observerCount: 1,
                controlRole: .observingReadOnly(controllerDevice: "iPhone 17 Pro"),
                route: directRoute, routeState: .observing,
                isExited: false, hasVerifiedCheckpoint: true
            ),
            .init(
                id: UUID(uuidString: "00000000-0000-4000-8000-000000000103")!,
                name: "release-bastion", commandSummary: "ssh · bastion-hk", hostLabel: "这台 Mac",
                hosting: .localDaemon, openerKind: .thisDevice,
                openTabLabel: nil, uptimeLabel: "26m", observerCount: 0,
                controlRole: .observingShared(controllerDevice: "iPad Pro"),
                route: jumpRoute, routeState: .observing,
                isExited: false, hasVerifiedCheckpoint: true
            ),
            .init(
                id: UUID(uuidString: "00000000-0000-4000-8000-000000000104")!,
                name: "ci-debug-guest", commandSummary: nil, hostLabel: "这台 Mac",
                hosting: .localDaemon, openerKind: .share,
                openTabLabel: nil, uptimeLabel: "19m", observerCount: 1,
                controlRole: .sharedGuest(expiresAtLabel: "18:00"),
                route: meshDirectRoute, routeState: .observing,
                isExited: false, hasVerifiedCheckpoint: false
            ),
        ]

        let remote: [TerminalSessionManagementItem] = [
            .init(
                id: UUID(uuidString: "00000000-0000-4000-8000-000000000201")!,
                name: "gpu-train-01", commandSummary: "python · ~/ml/train.py", hostLabel: "Mac Studio",
                hosting: .peerDaemon(nodeID: "node-studio"), openerKind: .ownDevice,
                openTabLabel: "标签 2", uptimeLabel: "6h 08m", observerCount: 2,
                controlRole: .localController, route: lanRoute, routeState: .observing,
                isExited: false, hasVerifiedCheckpoint: true
            ),
            .init(
                id: UUID(uuidString: "00000000-0000-4000-8000-000000000202")!,
                name: "claude-refactor", commandSummary: "claude · ~/worktree/p2", hostLabel: "Mac Studio",
                hosting: .peerDaemon(nodeID: "node-studio"), openerKind: .ownDevice,
                openTabLabel: nil, uptimeLabel: "48m", observerCount: 1,
                controlRole: .observingReadOnly(controllerDevice: "iPad Pro"),
                route: lanRoute, routeState: .observing,
                isExited: false, hasVerifiedCheckpoint: true
            ),
            .init(
                id: UUID(uuidString: "00000000-0000-4000-8000-000000000203")!,
                name: "nightly-migration", commandSummary: "bash · ~/ops/migrate.sh", hostLabel: "Mac Studio",
                hosting: .peerDaemon(nodeID: "node-studio"), openerKind: .ownDevice,
                openTabLabel: nil, uptimeLabel: nil, observerCount: 0,
                controlRole: .exited(code: 0, savedAtLabel: "今天 14:32"),
                route: nil, routeState: .hidden,
                isExited: true, hasVerifiedCheckpoint: true
            ),
        ]

        let mobile: [TerminalSessionManagementItem] = [
            .init(
                id: UUID(uuidString: "00000000-0000-4000-8000-000000000301")!,
                name: "prod-db", commandSummary: "psql · main", hostLabel: "Mac Studio",
                hosting: .peerDaemon(nodeID: "node-studio"), openerKind: .ownDevice,
                openTabLabel: nil, uptimeLabel: "2h 15m", observerCount: 1,
                controlRole: .localController, route: lanRoute, routeState: .observing,
                isExited: false, hasVerifiedCheckpoint: true
            ),
            .init(
                id: UUID(uuidString: "00000000-0000-4000-8000-000000000302")!,
                name: "build-agent", commandSummary: "codex · refactor/p2", hostLabel: "MacBook Pro",
                hosting: .peerDaemon(nodeID: "node-mbp"), openerKind: .ownDevice,
                openTabLabel: nil, uptimeLabel: "39m", observerCount: 2,
                controlRole: .observingReadOnly(controllerDevice: "MacBook Pro"),
                route: meshDirectRoute, routeState: .observing,
                isExited: false, hasVerifiedCheckpoint: true
            ),
            .init(
                id: UUID(uuidString: "00000000-0000-4000-8000-000000000303")!,
                name: "staging-api", commandSummary: "tail -f app.log", hostLabel: "Mac Studio",
                hosting: .peerDaemon(nodeID: "node-studio"), openerKind: .ownDevice,
                openTabLabel: nil, uptimeLabel: nil, observerCount: 0,
                controlRole: .exited(code: 0, savedAtLabel: "今天 14:32"),
                route: nil, routeState: .hidden,
                isExited: true, hasVerifiedCheckpoint: true
            ),
            .init(
                id: UUID(uuidString: "00000000-0000-4000-8000-000000000304")!,
                name: "test-server", commandSummary: "deploy@198.51.100.10", hostLabel: "直连 SSH",
                hosting: .inProcess, openerKind: .thisDevice,
                openTabLabel: nil, uptimeLabel: nil, observerCount: 0,
                controlRole: .historyReadOnly(savedAtLabel: "昨天 21:09"),
                route: nil, routeState: .hidden,
                isExited: true, hasVerifiedCheckpoint: true
            ),
        ]

        let tabs = makeLaunchTabs(localRoute: localRoute, directRoute: directRoute, lanRoute: lanRoute)
        let (tree, panes) = makeSplitWorkspace(directRoute: directRoute, lanRoute: lanRoute)

        return Bundle(
            localSessions: local, remoteSessions: remote, mobileSessions: mobile,
            launchTabs: tabs, splitTree: tree, panesByID: panes
        )
    }

    private static func makeLaunchTabs(
        localRoute: AirTTYRoute, directRoute: AirTTYRoute, lanRoute: AirTTYRoute
    ) -> [TerminalSessionManagementTabFixture] {
        let restoreLeft = TerminalSessionManagementPaneFixture(
            id: UUID(uuidString: "00000000-0000-4000-8000-000000000411")!,
            title: "airtty-build", hostLabel: "这台 Mac",
            route: localRoute, routeState: .observing,
            degradedStatus: nil, activePrompt: "y@mac:~/airtty $",
            commandSample: [
                "y@mac:~/airtty $ swift test --filter TerminalSplitTree",
                "Building for debugging...",
                "Build complete! (1.84s)",
                "Test Suite 'TerminalSplitTreeTests' passed.",
                "Executed 24 tests, with 0 failures in 0.041s",
            ]
        )
        let restoreRight = TerminalSessionManagementPaneFixture(
            id: UUID(uuidString: "00000000-0000-4000-8000-000000000412")!,
            title: "test-server", hostLabel: "直连 SSH",
            route: nil, routeState: .hidden,
            degradedStatus: "上次画面 · 昨天 21:09", activePrompt: nil,
            commandSample: [
                "deploy@198.51.100.10:~$ systemctl status nginx --no-pager",
                "● nginx.service - A high performance web server",
                "     Active: active (running) since Mon 19:02 UTC",
                "deploy@198.51.100.10:~$ ss -tlnp | grep 443",
                "LISTEN 0 511 0.0.0.0:443 0.0.0.0:*",
            ]
        )
        let gpuPane = TerminalSessionManagementPaneFixture(
            id: UUID(uuidString: "00000000-0000-4000-8000-000000000413")!,
            title: "gpu-train-01", hostLabel: "Mac Studio",
            route: lanRoute, routeState: .observing,
            degradedStatus: nil, activePrompt: nil,
            commandSample: [
                "y@studio:~/ml $ python train.py --epochs 20",
                "epoch 14/20  loss=0.1421  val_acc=96.8%  42.1s",
                "epoch 15/20  loss=0.1368  val_acc=97.0%  41.9s",
            ]
        )
        let prodPane = TerminalSessionManagementPaneFixture(
            id: UUID(uuidString: "00000000-0000-4000-8000-000000000414")!,
            title: "prod-db-tunnel", hostLabel: "prod-eu-01",
            route: directRoute, routeState: .observing,
            degradedStatus: nil, activePrompt: "deploy@prod-eu-01:~$",
            commandSample: [
                "deploy@prod-eu-01:~$ tail -n 3 /var/log/api.log",
                "[14:32:10] health=ok p95=12ms",
                "[14:32:15] workers=8 active=3",
            ]
        )

        return [
            .init(
                id: UUID(uuidString: "00000000-0000-4000-8000-000000000401")!,
                title: "airtty-build", hostLabel: "这台 Mac",
                route: localRoute, routeState: .observing,
                phase: .foregroundRestored, panes: [restoreLeft, restoreRight]
            ),
            .init(
                id: UUID(uuidString: "00000000-0000-4000-8000-000000000402")!,
                title: "gpu-train-01", hostLabel: "Mac Studio",
                route: lanRoute, routeState: .observing,
                phase: .backgroundSavedOnly, panes: [gpuPane]
            ),
            .init(
                id: UUID(uuidString: "00000000-0000-4000-8000-000000000403")!,
                title: "prod-db-tunnel", hostLabel: "prod-eu-01",
                route: directRoute, routeState: .observing,
                phase: .backgroundSavedOnly, panes: [prodPane]
            ),
        ]
    }

    private static func makeSplitWorkspace(
        directRoute: AirTTYRoute, lanRoute: AirTTYRoute
    ) -> (TerminalSessionManagementSplitTree, [UUID: TerminalSessionManagementPaneFixture]) {
        let p1 = UUID(uuidString: "00000000-0000-4000-8000-000000000501")!
        let p2 = UUID(uuidString: "00000000-0000-4000-8000-000000000502")!
        let p3 = UUID(uuidString: "00000000-0000-4000-8000-000000000503")!
        let p4 = UUID(uuidString: "00000000-0000-4000-8000-000000000504")!
        var tree = TerminalSessionManagementSplitTree(leaf: p1)
        tree.split(p1, axis: .horizontal, inserting: p2)
        tree.split(p1, axis: .vertical, inserting: p3)
        tree.split(p2, axis: .vertical, inserting: p4)
        tree.focus(p1)

        let panes: [UUID: TerminalSessionManagementPaneFixture] = [
            p1: .init(
                id: p1, title: "airtty-core", hostLabel: "Mac Studio",
                route: lanRoute, routeState: .observing,
                degradedStatus: nil, activePrompt: "y@studio:~/airtty $",
                commandSample: [
                    "y@studio:~/airtty $ swift test --filter Core",
                    "Test Suite 'CoreTests' passed (68/68) in 1.42s",
                ]
            ),
            p2: .init(
                id: p2, title: "netd-logs", hostLabel: "Mac Studio",
                route: lanRoute, routeState: .observing,
                degradedStatus: nil, activePrompt: nil,
                commandSample: [
                    "$ tail -f /var/log/netd.log",
                    "[14:32:08] pty attach id=8a1c ok",
                    "[14:32:12] route=lan rtt=3ms",
                ]
            ),
            p3: .init(
                id: p3, title: "prod-db", hostLabel: "prod-eu-01",
                route: directRoute, routeState: .observing,
                degradedStatus: nil, activePrompt: "prod=#",
                commandSample: [
                    "prod=# SELECT count(*) FROM jobs;",
                    " count",
                    "-------",
                    "  1420",
                ]
            ),
            p4: .init(
                id: p4, title: "staging-api", hostLabel: "直连 SSH",
                route: nil, routeState: .hidden,
                degradedStatus: "上次画面 · 14:30", activePrompt: nil,
                commandSample: [
                    "$ journalctl -u api -n 3 --no-pager",
                    "Dec 22 14:29:54 api[412]: ready on :8080",
                    "Dec 22 14:30:01 api[412]: GET /health 200 1.2ms",
                ]
            ),
        ]
        return (tree, panes)
    }

    static func makeOfflinePreservedItem(name: String, commandSummary: String) -> TerminalSessionManagementItem {
        TerminalSessionManagementItem(
            id: UUID(uuidString: "00000000-0000-4000-8000-000000000801")!,
            name: name, commandSummary: commandSummary, hostLabel: "Mac Studio",
            hosting: .peerDaemon(nodeID: "node-studio"), openerKind: .ownDevice,
            openTabLabel: nil, uptimeLabel: nil, observerCount: 0,
            controlRole: .offlineUncertain(lastSeenLabel: "14:32"),
            route: nil, routeState: .hidden,
            isExited: false, isHostOffline: true, hasVerifiedCheckpoint: true
        )
    }

    static func makeRemovalRetryItem() -> TerminalSessionManagementItem {
        TerminalSessionManagementItem(
            id: UUID(uuidString: "00000000-0000-4000-8000-000000000901")!,
            name: "old-deploy-job",
            commandSummary: "bash · ~/ops/deploy.sh",
            hostLabel: "这台 Mac",
            hosting: .localDaemon,
            openerKind: .thisDevice,
            openTabLabel: nil,
            uptimeLabel: nil,
            observerCount: 0,
            controlRole: .exited(code: 0, savedAtLabel: "14:28"),
            route: nil,
            routeState: .hidden,
            isExited: true,
            hasVerifiedCheckpoint: true,
            pendingRemovalRetry: true,
            removalErrorDetail: "删除历史失败"
        )
    }
}
