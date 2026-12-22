## 06C-0 · 返工 1 补充：hostedPTYSessionID 改由所有者直接记录（agy，worktree `sshmon-wt/p2-06c`）
**先读 `docs/refactor/cards/AGY-CODE-RULES.md`。** 所有命令都在前台运行，加 `timeout 1200`，不要在后台运行任何命令。不要执行 kill/pkill，不要读 `.git`，不要运行 git。返工 1 的其他内容已通过 Claude 审查，不要改动。

问题（Claude 读代码时发现）：`TerminalSessionCore.swift:197–216` 用 `HostedPTYObserver` 包了一层 `hostingResolver`，在解析回调里旁路抓取 PTY ID，再用 `OSAllocatedUnfairLock` 和一份已发布副本做同步。这是在别人的调用点挂钩子，而不是让所有者直接记录。

要求：
- 删除 `HostedPTYObserver`、`latestHostedPTYSessionIDLock`，以及构造时对 resolver 的包装。
- 在 Core 主线程发布 `state` 的同一处，即现有的 `commit` 路径：新的 `state.link` 为 `.attached(info)`，并且 `hostingResolver.hosting(for: info)` 是托管类型时，把 `publishedHostedPTYSessionID` 设为 `info.ptySessionID`；同时发出 `hostedPTYSessionID` 的观察变更。
- 构造时的初始值 `initialHostedPTYSessionID` 保留。
- 现有的 `TerminalSessionDeferredAndIdentityTests` 必须全部通过（断线后 ID 不变；首次附着后得到 ID）。
- 跑 SSHMonKit 全量测试和 `scripts/check-unwired-hooks.sh`。在报告「返工 1」末尾追加一小段说明，然后停止。

### 追加（Codex P1，Claude 已核实）
`MobileTerminalSessionContracts.swift:365–370` 的 `hasLiveOrConnectingTransport` 没有排除 `isAwaitingDeferredAttach`。存档损坏回退时，`link == .connecting`，但 transport 实际还没启动，这个会话会被误算进运行列表、Live Activity 和 Mesh 保活需求。

修法：直接使用 Core 的 `isAwaitingDeferredAttach`，为 `true` 时返回 `false`。补一个测试：存档损坏回退、处于延迟状态时，`hasLiveOrConnectingTransport == false`。

### Claude 裁定（回复 agy 的质询，2026-12-22）
你提的两个冲突都成立：`hostingResolver` 只能解析一次；16 ms 合并发布可能把 `.attached` 和 `.ended` 合成一次发布，在发布点记录会丢掉 ID。停下来写质询是对的。
- **采用方案 B**：`handleAttached` 返回它那唯一一次解析得到的 `TerminalHosting`。`TerminalSessionParserDriver` 在 `parserQueue` 独占的状态里记录 `hostedPTYSessionID`，并随快照发布；Core 只读快照里的值。
- 白名单增加 `TerminalSessionParserDriver.swift`、`TerminalSessionCheckpointController.swift`。仍然**不要改** `TerminalSessionTypes.swift`、`TerminalSessionInputs.swift`、SwiftTerm `Terminal.swift`。
- 删除 `HostedPTYObserver`、`latestHostedPTYSessionIDLock` 和发布点的副本。
- 补一个测试：同一个合并窗内先 `.attached` 再 `.ended`，`hostedPTYSessionID` 仍然保留。
- 上面「追加」一节（`hasLiveOrConnectingTransport`）一起完成。
