## B1 回归 · 返工 1：macOS 指定投递必须返回真实结果（agy，单进程，主仓库）
**先读 `docs/refactor/cards/AGY-CODE-RULES.md`。** 在当前未提交的改动上继续做（上轮报告：`docs/refactor/phase-2-evidence/p2-b1-legacy-delivery.md`）。所有测试前台运行，加 `timeout 900`。不要执行 kill / pkill，不读 `.git`，不运行 git。

### 问题（Codex P1，Claude 已核对）
- `App/macOS/Workbench/WorkbenchReviewPaste.swift:15–17` 无条件返回 `true`。
- `TerminalConnectionDriver.swift:96–106` 在准入拒绝时静默丢弃，并且用 `_ = try?` 吞掉写入结果。
- 后果：只读旁观者发出的批注没有送达，却被 `DiffReviewStore`（`:325–341`）标记为「已发送」，批注实际丢失。
- 调用方：`WorkbenchM3Wiring.swift:306、317`，`AppModel+WorkbenchBotIO.swift:168、173`。

### 要求（与 iOS 对齐，结果由所有者给出）
1. 投递结果的所有者是 `TerminalConnectionDriver`，与 iOS `MobileTerminalSessionController.writeReviewInput`（`:400`）同构：
   - `admission.admit(data, forSessionID: attached.sessionID)` 拒绝时返回 false；
   - 通过同一个输入 FIFO 按序提交，用 `writeImmediately` 的结果作为返回值；
   - 不吞错：异常视为 false。
2. 把这个异步结果经 `SSHShellView` 的 in-process 回调，一路传到 `WorkbenchReviewPaste.deliver`（改为 `async -> Bool`）。两个调用方 `await` 并返回真实结果。
3. 交互输入路径（`.interactive` 那条 `sendData`）保持现状，不要连带改动。
4. 测试：在 `testDiffDeliveryWritesStrictlyToDesignatedTerminalSession` 中断言只读 observer 投递返回 **false**，并且批注保持「待发送」；升权后返回 true。iOS 套件和 SSHMonKit 不应受影响，各跑一次。
5. 把结果追加到报告的「返工 1」一节，列出改动文件，然后停止。
