# B2c fix2c 窄审（续接）
背景：B2c 分支在门禁里确定性挂起 `TerminalCheckpointClosureGroupBTests/testP14`（主线正常）。agy 已修复，见 worktree 未提交 diff：`TerminalHints.swift:86–108`、`TerminalSessionProbes.swift`、`TerminalSessionParserDriver.swift:205–232`；报告在 `phase-2-evidence/p2-02b2-B2c.md`「fix2c」节。
- 根因：B2c 把端口提示做成了 `TerminalSessionProbes` 里的旁路 `portProbe`，并删除了对 `screenProbeInterval` 的读取。结果插件契约失效：声明为 nil 的插件也会收到 `.probeTick`。
- 修复：`LocalhostPortHint` 改为遵循 `TerminalSessionPlugin`，在 Probes 初始化时作为内建插件追加（`standard` 仍为 5 项）；统一按 `screenProbeInterval` 决定谁接收 probeTick，以及计时间隔。
- 第二处：空段在 `validateSegment` 之后立即跳过，不再改 `parsedShellGeneration`，也不再触发 live / replay 分支。与主线相比，空段不再设置 `sawLiveOutput` 或取消计时器。
- SSHMonKit 全量 1130/0、SwiftTerm 全量 280/0，P14 连续 20 次通过，TSan 干净。
Claude 裁定 APPROVE：旁路消失，端口提示回到唯一的插件路径；空段没有内容，不需要触发探测。只回答：空段改为提前跳过，会不会让回放结束或 live 开始这类以空段为信号的边界失效（P1）？有无其他 P0 / P1。APPROVE / REJECT，5 行以内，中文，只读，不运行 git。
