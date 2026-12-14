# 正在执行的任务卡与文件占用（Claude 维护）

| 卡 | 执行方 | 占用范围 | 状态 |
| --- | --- | --- | --- |
| P2-05A（macOS 分屏统一到 TerminalSplitTree） | agy `/swarm`（独立 worktree `../sshmon-wt/p2-05a`，分支 `refactor/p2-05a`） | 见 [卡](../dispatch/P2-05A-agy.md)「允许修改」：macOS 终端分屏视图、命令路由、分屏测试 | 执行中（2026-12-14） |
| P2-09（连接目标与凭据拆分） | agy `/swarm`（独立 worktree `../sshmon-wt/p2-09`，分支 `refactor/p2-09`） | 见 [卡](P2-09.md)：`mesh/conn/**`、`mesh/connsvc/**`、`mesh/sshcore/**`、`mesh/openssh/**`、`SSHMonCore/Connection/**`、`Testing/FakeConnectionService.swift`、`SSHMonSSHMac/Credentials/**`、App 构造目标与凭据的调用方 | 执行中（2026-12-14） |
| P2-02b-1b-i（TerminalSessionCore 会话核心） | agy `/swarm`（独立 worktree `../sshmon-wt/p2-02b1b`，分支 `refactor/p2-02b1b`） | `Packages/SSHMonKit/Sources/SSHMonCore/Terminal/**`、`Testing/FakeTerminalPTYTransport.swift`、`Packages/SSHMonKit/Package.swift`、SwiftTerm 两个扩展文件、`Tests/SSHMonCoreTests/Terminal/**` | 执行中（2026-12-14） |

各卡完成情况见 [TASKS.md](../TASKS.md)。
