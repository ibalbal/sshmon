# 正在执行的任务卡与文件占用（Claude 维护）

| 卡 | 执行方 | 占用范围 | 状态 |
| --- | --- | --- | --- |
| P2-02b-2 A 段（SwiftTerm 按键编码准备） | agy `/swarm`（独立 worktree `../sshmon-wt/p2-02b2`，分支 `refactor/p2-02b2`） | 见 [卡](../dispatch/P2-02b2-agy.md) 2.1：SwiftTerm Kitty 编码与新增按键文件、独立测试、`p2-02b2-a-*` 证据 | A 段执行中（2026-12-14）；B 段待 ii / P2-09 / Q1Q2 合入 |
| P2-05B（macOS 外观统一） | agy `/swarm`（独立 worktree `../sshmon-wt/p2-05b`，分支 `refactor/p2-05b`） | 见 [卡](../dispatch/P2-05B-agy.md)「允许修改」：macOS 外观、会话外观部分、LocalPTYSession 外观部分、相关测试 | 执行中（2026-12-14） |
| P2-02b-1b-ii（存档与冷恢复） | agy `/swarm`（独立 worktree `../sshmon-wt/p2-02b1b-ii`，分支 `refactor/p2-02b1b-ii`） | 见 [卡](../dispatch/P2-02b1b-ii-agy.md)「允许修改」：`SSHMonCore/Terminal/**`（Core 与存档）、相关测试与基准调用点 | 执行中（2026-12-14） |
| P2-09（连接目标与凭据拆分） | agy `/swarm`（独立 worktree `../sshmon-wt/p2-09`，分支 `refactor/p2-09`） | 见 [卡](P2-09.md)：`mesh/conn/**`、`mesh/connsvc/**`、`mesh/sshcore/**`、`mesh/openssh/**`、`SSHMonCore/Connection/**`、`Testing/FakeConnectionService.swift`、`SSHMonSSHMac/Credentials/**`、App 构造目标与凭据的调用方 | 执行中（2026-12-14） |

各卡完成情况见 [TASKS.md](../TASKS.md)。
