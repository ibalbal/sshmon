# P2-02b-2 B2a-S · 返工 1（agy，唯一一轮）

先读主仓库 `docs/refactor/cards/P2-02b2-B2a-common.md`（规则不变）与审查 `docs/refactor/dispatch/P2-02b2-B2a-review-codex.last.md`「S 卡」节。B2a-P 已完成，本轮只有你一个进程在此 worktree 修改。

## 根因（Claude 裁定）
四项 P1 同根：**搜索状态没有单一所有者**——代次一份在 Core、一份在全局 `SearchGenerationRegistry`；受理顺序靠跨 actor 跳转后的偶然入队；返回前不复核所有者的当前代次；有效性依据按「高度是否变化」分两套。按结构修，不要逐条打补丁。

## 要求
1. **guard 独占搜索代次**：代次计数器是 `TerminalStateGuard` 的存储属性（不放进会随 ED 3 / RIS 重置的 `TerminalViewport` 值），在 viewport 锁内分配并与提交同锁校验。删除 `SearchGenerationRegistry` 与 Core 的 `searchGeneration` 副本、`advanceSearchGeneration`；Core 只持有本次请求从 guard 得到的代次。
2. **受理即入队**：`search` / `moveSearch` 在 MainActor 受理时**同步**向 `parserQueue` 入队（例如 MainActor 上直接 `parserQueue.async` 并把 continuation 交进去），不得先跨入非隔离 async 再入队。测试不得依赖 `Task.yield()` 证明顺序。
3. **返回前复核**：MainActor 恢复后、执行滚动同步前，向 guard 复核本请求代次仍是最新；否则返回 `.superseded` 且不滚动、不改状态。
4. **一套有效性依据**：命中有效性对所有命中（含中间命中，不只目标与首尾）使用同一依据——Q2 逻辑行身份 + 行内容代次；删除「高度变化时只比 `eraseRevision`」的分支。无法证明时整体撤销并返回 `.stale`。
5. **拆文件**：guard 搜索实现移到新文件 `Packages/SwiftTerm/Sources/SwiftTerm/Concurrency/TerminalViewport+Search.swift`（单文件 ≤500 行），`TerminalViewport.swift` 回到搜索前的职责。
6. 删除 `TerminalSessionParserDriver.swift` 的 `searchGenLock`。
7. `!canRead` 返回值：保留脱敏，不改契约；在报告中写一句语义说明（P2，Claude 后续裁定）。

## 只能修改（本轮扩大）
B2a-S 原白名单 + `Packages/SwiftTerm/Sources/SwiftTerm/Concurrency/TerminalStateGuard.swift`（仅搜索代次存储与分配）+ 新文件 `TerminalViewport+Search.swift` + `Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionParserDriver.swift`（仅删 `searchGenLock`）。不得改 P 卡已交付的进度代码。

## RED → GREEN（新增确定性反例，先在当前代码上失败）
- 连续快速导航：MainActor 依次受理 next/next/previous，结果顺序与受理顺序一致（不用 `Task.yield()`）。
- 迟到返回：旧查询已提交、未回到 MainActor 时受理新查询 → 旧请求返回 `.superseded` 且不滚动。
- 同宽改高度后原位覆写命中行 → `.stale` 并撤销高亮。
- 中间命中被覆写（目标与首尾未变）→ `.stale`。
- ED 3 / RIS 之后旧代次请求 → `.superseded`（证明代次不随 viewport 重置丢失，且无全局表）。
段末：SwiftTerm + SSHMonKit 搜索定向全绿，两包同过滤器 `--sanitize=thread` 各一次；`rg -n 'SearchGenerationRegistry|advanceSearchGeneration|searchGenLock|searchGeneration' Packages/*/Sources` 零命中（或仅剩 guard 内新属性，报告说明）。

## 交付
在 worktree `docs/refactor/phase-2-evidence/p2-02b2-B2a-S.md` 末尾追加「fix1」节（改动文件、删除符号、测试命令与结果）后停止。
