# 正在执行的任务卡与文件占用（Claude 维护）

| 卡 | 执行方 | 占用范围 | 状态 |
| --- | --- | --- | --- |
| P2-01（netd 托管全部 PTY + 会话列表/命名） | Codex | `mesh/ptyhost/**`、`mesh/connsvc/**`、`mesh/conn/**`、`mesh/proto/**`（PTY 相关）、`mesh/netd/` PTY 相关文件、`mesh/cmd/airtty/`（term list）、`Packages/SSHMonKit/Sources/SSHMonCore/Connection/**`、`SSHMonCore/Testing/FakeConnectionService.swift`、SSHMonCoreTests 连接测试、`App/**`（仅 `shellReplaced` switch 分支） | 执行中（2026-12-12） |
| P2-02a（会话核心：不依赖 SwiftTerm 的部分） | Codex | `Packages/SSHMonKit/Sources/SSHMonCore/Terminal/**`、`SSHMonCore/Testing/FakeTerminalPTYTransport.swift`、`Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/**` | 执行中（2026-12-12） |
| P2-03（SwiftTerm 解析线程、渲染拷贝、存档） | Codex | `Packages/SwiftTerm/**` | 执行中（2026-12-12） |

各卡完成情况见 [TASKS.md](../TASKS.md)。
