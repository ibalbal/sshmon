# 正在执行的任务卡与文件占用（Claude 维护）

| 卡 | 执行方 | 占用范围 | 状态 |
| --- | --- | --- | --- |
| P2-11（版本与能力握手，返工 2 收尾） | agy | `mesh/proto/`、`mesh/conn/`、`mesh/connsvc/`、`mesh/netd/`（控制路由、入站流、PTY 入站）、`mesh/mobile/runtime.go`、`mesh/cmd/airtty/`、`SSHMonCore/Connection/**`、`Testing/FakeConnectionService.swift`、`SSHMonSSHMac/MeshIPC/**`、SSHMonCoreTests 连接测试、App（仅穷尽 switch 补分支）；返工 2 另加 `AutonomyAndQuotaSettingsView.swift`、`AutonomySettingsTests.swift`、`scripts/e2e/lib/conn.sh`、`mesh/internal/testkit/e2e/` | 执行中（2026-12-13） |
| P2-04（共享终端渲染内核） | agy `/swarm` | `Packages/SwiftTerm/**`（`ST/Mac/**`、`ST/iOS/**`、`AppleTerminalView.swift`、`ST/Checkpoint/**` 只读）、`docs/refactor/cards/P2-04.*`、`phase-2-evidence/p2-04-*` | 执行中（2026-12-13） |

各卡完成情况见 [TASKS.md](../TASKS.md)。
