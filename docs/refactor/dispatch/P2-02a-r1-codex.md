你是 Codex，执行 AirTTY 重构任务 **P2-02a 返工（第 1 轮，也是唯一一轮）**。审查意见见 `docs/refactor/cards/P2-02.review.md` 的「2a · 第 1 次审查」。

**执行方说明**
- 工作区里 P2-02a 的实现尚未提交；P2-01、P2-03 可能仍在同一工作区执行。不要 commit。
- 只允许修改：`Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalReconnectInputQueue.swift`（删除）、`Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSignal.swift`、`Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/**`、`docs/refactor/cards/P2-02.result.md`、`P2-02.progress.md`。
- 不得修改其他任何文件，包括 Connection、SwiftTerm、App、契约。构建目录用 `.build/p2-02a-r1*`。

## 1 · 删除重复的输入排队
- 删除 `TerminalReconnectInputQueue.swift` 和 `TerminalReconnectInputQueueTests.swift`。Q40 排队只在 `Connection/AirTTYPTYActivity.swift`（契约 §3 已更正）。
- `git grep -w TerminalReconnectInputQueue` 结果必须为空（结果与进度文件中的历史描述改为「已删除，见审查」）。

## 2 · `TerminalScreenReader` 不留默认实现
- 删除 `TerminalSignal.swift` 中 `TerminalScreenReader` 的协议扩展，九个成员全部是显式要求。
- `FakeTerminalScreenReader` 自己提供这些值（初始化参数带默认值即可），现有测试行为不变。

## 验收（追加到 `P2-02.result.md` 的「2a · 返工 1」）
- `swift test --disable-sandbox --package-path Packages/SSHMonKit --scratch-path .build/p2-02a-r1 --filter 'SSHMonCoreTests\.(ActivityDetector|TitleResolver|DirectoryTracker|TerminalPlugin|FakeTerminalPTYTransport|TerminalSplitTree|TerminalAppearanceStore|TerminalCheckpointStore|TerminalOutputBackpressure)'`：输出摘要。
- `./scripts/check-unwired-hooks.sh` 通过。
- `git grep -w TerminalReconnectInputQueue` 为空。
- 如果编译错误来自 P2-01/P2-03 正在改的目录，不要动手修，记进进度文件。
