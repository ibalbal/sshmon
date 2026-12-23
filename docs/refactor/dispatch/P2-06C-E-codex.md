# P2-06C-E · 共同删除清单收尾（Codex 实现，agy 无额度期间）

先读 `docs/refactor/cards/AGY-CODE-RULES.md`，所有代码要求照常适用。
- 工作区：`/Users/y/data/ios/sshmon-wt/p2-06c-e`（基于主线，05C-D 和 06C-D 都已合入）。
- 不要运行 git，不要读 `.git`，不要读任何凭据文件。

**目标**：Mac 和 iOS 都已切到 `TerminalSessionCore` 加共享 Metal 内核。旧引擎的兼容分支和过渡类型现在已没有生产调用方，一次删干净。这张卡只做删除和随之必需的迁移，**不加新功能，不改行为**。

## 1. 删除清单
依据 `docs/refactor/cards/P2-06C.plan.md` 第 236、254 行，以及 `P2-06C.md` §2.5：

- `guardedParser` 和旧引擎兼容分支，涉及：
  - `Packages/SwiftTerm/Sources/SwiftTerm/` 下的 `Terminal.swift`、`KittyGraphics.swift`、`EscapeSequenceParser.swift`、`Checkpoint/TerminalCheckpoint.swift`、`Concurrency/TerminalStateGuard.swift`、`Concurrency/TerminalStateGuard+Semantics.swift`、`Apple/AppleTerminalView.swift`、`Apple/Metal/MetalColorSpace.swift`
  - 对应的测试 `TerminalRenderingAndMetalTests`、`TerminalSyncAndViewportTests`、`TerminalSemanticSnapshotTests`：迁移或删除只测旧路径的用例。
- `TerminalViewDeadline.swift`（05C-D 报告 §10 提到，归 06C-E 处理）。
- `Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalOutputCoalescer.swift` 中已没有生产调用方的旧接口，以及对应测试 `TerminalIOPerformancePrimitivesTests`、`Terminal/TerminalOutputBackpressureTests`、`Terminal/TerminalSessionBarrierBudgetTests` 里只测旧接口的部分。
- **Claude 裁定**：如果 `TerminalSessionInputAdmission` 已没有生产调用方，就删除它、它的旧单测，以及 `TerminalPTYTransport.swift` 中相关的部分。
- **Claude 裁定**：`WorkbenchBotStore.onDeliverInstruction` 已没有生产调用方，删除。断言它「不被触发」的 2 个测试一并删除或改写。
- 删除每一项之前，都要先 grep 确认它没有生产调用方。如果发现还有，**不要删**，写进报告的「质询」一节。

## 2. 零命中门禁
在源码中（排除 `docs/` 和 `.parity-head/`）搜索以下标识符，必须 0 命中：

`MobileTerminalRowShaper`、`MobileProceduralGlyphRenderer`、`PersistentPTYSessionStore`、`PersistentPTYSessionRecord`、`reattachPersistedPTY`、`guardedParser`、`CommittedViewportSnapshot`、`captureCommittedViewport`、`shouldHoldCommittedViewport`、`setMetalRendererEnabled`、`toggleMetalRenderer`、`LocalPTYMasterIO`、`LocalPTYProcessTransport`、`sshPTYBridge`、`TerminalViewDeadline`、`onDeliverInstruction`，以及（若已删除）`TerminalSessionInputAdmission`。

把 grep 命令和输出贴进报告。

## 3. 回归（删除每一处 `guardedParser` 之后都要通过）
- `KittyGraphics` 的裁剪和直传，锁预算 `max <= 0.5 ms`
- DEC 2026 门控
- OSC 9 通知
- 语义修订
- `TerminalCheckpoint` 的所有权前置校验

## 不做
- 粘贴清洗和多行判定在两端各有一份实现（BACKLOG 第 145 行），本卡不合并，仍留在 BACKLOG。

## 验收
- 先在本地跑：`swift test --package-path Packages/SwiftTerm` 和 `swift test --package-path Packages/SSHMonKit`。沙箱里如果缺 Metal，在报告里说明跳过了哪些。
- Claude 会在亮屏状态下跑双轨门禁，你不用跑。
- 写 `docs/refactor/cards/P2-06C-E.result.md`，内容包括：删除的文件和符号、迁移了哪些测试、零命中 grep 输出、回归结果、质询。

节省额度：用 grep 定位，不要通读整个仓库。
