## Metal 帧节奏修正（agy，单进程；取代上一版测试修改）
**先读 `docs/refactor/cards/AGY-CODE-RULES.md`。** 依据 `docs/refactor/dispatch/FLAKY-metal-drawable-review-codex.last.md`（Claude 已核对：`MetalTerminalRenderer.swift:377–378` 与 `:428–432`、`+Encoding.swift:180–192`）。主仓库 `/Users/y/data/ios/sshmon`，在你上一版未提交的测试改动上继续（上一版的 `drawableID` 断言与逐帧 GPU 栅栏须删除）。

### 目标（用户可见）
平滑滚动与大量输出时，最后一帧永远会画出来：GPU 忙（三槽占满）时可以延后，但槽位释放后必须自动呈现最新视口，不需要用户再动一下。

### 缺陷
`frameSemaphore.wait` 失败后才 `markPendingRedraw()`；若此前在途的帧已全部完成并各自 `consumePendingRedraw()`，这次重绘请求无人唤醒（漏唤醒），画面停在旧内容直到下一次输入。

### Claude 裁定
- **帧节奏只有一个所有者**：渲染器内用一把锁同时管理「在途帧数」与「待重绘」，申请槽位、释放槽位、决定是否补画在同一临界区完成；删除 `frameSemaphore`（DispatchSemaphore）及其超时等待路径。槽满时只记待重绘并返回；完成回调释放槽位时若有待重绘，经现有调度入口请求一帧（不在完成回调里直接绘制）。
- 测试：
  1. **正常滚动**：沿用 4 次 tick，断言每个有效 tick 一次提交、视口逐步推进 6 pt、dirty 被消费、无 surface 恢复；删除 `drawableID` 与 `ObjectIdentifier` 一切身份断言、删除逐帧 GPU 栅栏。若测试环境能可靠得到 `addPresentedHandler` / `presentedTime > 0`，再加「实际上屏」断言并设整体超时；不能可靠得到时按 §0 说明不加。
  2. **背压恢复**（RED 先行）：确定性占满三槽（例如测试入口让完成回调延后释放），在槽满期间请求重绘，然后释放槽位，断言**无需新输入**即呈现最新视口；旧实现应失败。不得 sleep / yield / 逐帧排空 GPU。
- 只能修改：`Packages/SwiftTerm/Sources/SwiftTerm/Apple/Metal/MetalTerminalRenderer.swift`、`MetalTerminalRenderer+Encoding.swift`、必要时 `MetalDisplayLinkDriver` 所在文件（仅调度入口）、`Packages/SwiftTerm/Tests/SwiftTermTests/TerminalRenderingAndMetalTests.swift`。
- 验证：`swift test --filter TerminalRenderingAndMetalTests` 全绿；两个用例各连续 20 次通过，并在 6 进程 CPU 压力下各 20 次通过；`--sanitize=thread` 同过滤器一次。报告覆盖写入 `docs/refactor/phase-2-evidence/flaky-metal-drawable.md`（含 §4 自查）后停止。不读 `.git`、不运行 git。
