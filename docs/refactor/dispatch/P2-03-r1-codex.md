你是 Codex，执行 AirTTY 重构任务 **P2-03 返工（第 1 轮，也是唯一一轮）**。审查意见见 `docs/refactor/cards/P2-03.review.md` 的「第 1 次审查」。

**执行方说明**
- 工作区里 P2-03 的实现尚未提交；P2-01 可能仍在同一工作区执行。不要 commit。
- 只允许修改：`Packages/SwiftTerm/**`、`docs/refactor/cards/P2-03.progress.md`、`P2-03.result.md`、`docs/refactor/phase-2-evidence/p2-03-*`。不得修改 App、SSHMonKit、契约。构建目录用 `.build/p2-03-r1*`。

## 1 · 存档编码失败必须抛错（契约 §6.1 已更正）
- `Terminal.serializeState()`、`TerminalStateGuard.serializeState()` 改为 `throws -> Data`。
- `TerminalCheckpointError` 增加编码失败的分支；`CheckpointEncoder` 中 JSON 编码失败、行宽不符、裁行数异常、压缩失败等所有返回空 `Data` 的路径改为抛错。不得再用 `try?` 或空 `Data` 表示失败。
- 更新调用点与测试，并为至少一种失败路径补测试。

## 2 · 引擎不按代理具体类型分支
- `TerminalDelegate` 新增 `semanticMark(source:_:)`；协议扩展的默认实现调用原来的 `semanticCommandStateChanged(source:)`，旧视图行为不变。
- `TerminalEventCollector` 实现它；删除 `Terminal.emitSemanticMark` 中的 `tdel as? TerminalEventCollector` 判断。

## 3 · 补全结果文件（原卡验收第 5、6 项）
- 「给 P2-02b 与 P2-04 的交接」：
  - 解析线程如何驱动 `feed(_:budget:)`、`drainEvents()`，以及 `synchronizedOutputDeadline` / `expireSynchronizedOutput` 的一次性定时；
  - `TerminalParseEvent` 到契约 §4 `TerminalSignal` 的逐项映射表（`send` 写回 transport；`clipboardCopy`、`notification`、`sizeChanged` 由 Core 处理，不进插件）；
  - 渲染线程如何复用 `TerminalRenderFrame`，按 `dirtyLines` 与 `identity` 更新；
  - `readContent` 的使用边界（插件读屏、搜索、存档）。
- 「质询与未完成项」：含 `guardedParser` 双模式需在 P2-04 删除、单片偶尔超 2 ms 的原因。

## 验收（追加到 `P2-03.result.md` 的「返工 1」）
- `swift test --disable-sandbox --package-path Packages/SwiftTerm --scratch-path .build/p2-03-r1-spm`：输出摘要。
- 同一命令加 `--sanitize=thread --filter 'TerminalRenderFrameTests|TerminalGuardScrollTests|TerminalSliceTests|TerminalCheckpointTests'`：输出摘要。
- `git grep -n "as? TerminalEventCollector" Packages/SwiftTerm` 为空；`git grep -n "try?" Packages/SwiftTerm/Sources/SwiftTerm/Checkpoint` 为空。
