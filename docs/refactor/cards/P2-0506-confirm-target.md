# P2-0506-confirm-target · 用户确认的动作绑定确认时的目标（Claude 接口卡，2026-12-22）

## 为什么要单独做这张卡
Wave 1 六路里，有四路出现了同一类 P0：用户在确认框里点「确定」时，动作作用的是**那一刻**的进程，而不是**弹出确认框时**的进程。
- 05C-C、06C-B：多行粘贴。
- 06C-C：结束进程确认、批注发送。

如果弹出确认框之后 shell 被替换，旧内容就会进入新进程，或者确认会误杀新进程。

逐个调用点去补，已经补到第二轮了。这说明前提不对：Core 的破坏性 / 投递 API 允许「不带目标」调用。

## 设计（所有者是 Core，用「标识不同即不执行」）
- 投递类已经具备这个能力：`deliver(_:to: TerminalWriteTarget)` 中的 target 自带 admission 绑定，目标变了就不会写入。所以**投递类的规则**是：确认框弹出的那一刻调用 `core.writeTarget` 取得 target，保存在确认状态里；确认时用这个 target 调用 `deliver`。在确认回调里异步读取 target，等于没绑定。
- 结束进程类目前没有这个能力：`forget(terminating: true)` 和 `close()` 不带任何目标，确认期间如果换了 shell，会结束新进程。修法：
  1. Core 新增 `public var currentAttachmentIdentity: TerminalAttachmentIdentity?`。这是一个值类型，包含 `sessionID`、`attachmentID`、`generation`，旁观者也能取得（结束进程不要求写权限）。如果 `TerminalWriteTarget` 已经能表达这三项，就复用它的字段，不要再造一套。
  2. `forget(terminating: true, expecting: TerminalAttachmentIdentity)`：当前附着与 `expecting` 不一致时，返回新的 `TerminalForgetOutcome.targetChanged`，不发送终止帧，也不删除存档。
  3. **删除**不带 `expecting` 的 `forget(terminating: true)` 入口。`terminating: false`（只忘记历史）不涉及进程，签名保持不变。
- 规则写进 `AGY-CODE-RULES.md`：**用户确认类动作，在弹出确认框时取得目标；确认后带着这个目标调用 Core；目标已变时如实提示「会话已变化，未执行」。**

## 范围
- 只改 SSHMonCore：`TerminalSessionLifecycle.swift`、`TerminalSessionTypes.swift`（新增 outcome case / identity 类型）、对应测试。
- 不改 App。现有调用方的迁移归各平台块：
  - 05C-C、06C-B 的粘贴已改为在弹出时取 target，复核即可；
  - 06C-C 的结束进程和批注发送在它的返工 2 中迁移；
  - 05C-D、06C-D 集成时迁移剩余的调用方。
- 测试：
  - 确认期间换了 shell → 返回 `.targetChanged`，旧进程和新进程都没有被终止；
  - 附着身份一致 → 正常结束；
  - 旁观者能取得 identity。

## 追加（06C-B 复审 P1，2026-12-22）
`TerminalSessionLifecycle.swift:179–186、244–253`：一个已登录的新建会话，如果首次附着之前连接就失败了（`access != nil && !attached`，而且还没有任何存档），用户明确选择「忘记」时会永久返回 `.removalFailed`。

修法：「有没有可删的存档」以 Core 的存档绑定事实为准，也就是 authority 中这个 session 有没有已提交的槽位；不要用 `attached` 推断。没有已提交的存档时，「忘记」直接成功。补一个测试。

## 追加 2（05C-C 复审，2026-12-22）
`TerminalSessionDelivery.swift:69`：交互粘贴投递时没有传入 `inputFollow()`，默认开启跟随时粘贴后不回到底部，违反 `P2-00-interface.md:1758`。修法：`deliver(.paste…)` 与 `paste(_:)` 走同一个输入跟随判定。补测试：跟随开启时回底，关闭时不动。

## Claude 对 Codex 审查的裁定（2026-12-22）
- **P0 采纳**：公开的 `close()`（`TerminalSessionLifecycle.swift:114–116`）可以绕过 `expecting`。改为 `close(expecting: TerminalAttachmentIdentity)`，身份不一致时不发关闭帧，并返回 `.targetChanged`（返回值类型可以与 forget 共用，也可以新建一个 close outcome，取最简单的方案）。删除不带参数的 `close()`。Mac 与 iOS 契约中 `close()` 的签名，由 05C-D / 06C-D 跟进更新，本卡不改 App。
- **P0 降为 P2，进 BACKLOG**：Codex 指出，身份校验之后，换壳事件可能还卡在背压队列里没送到 Core，此时关闭帧可能结束新 shell。要彻底解决，需要关闭帧带上期望的 shellGeneration，并由宿主校验，这是 Go 与 Swift 双方的协议改动。降级理由：用户确认的是「关闭这个终端会话」，同一会话里刚被替换出来的新 shell 也属于用户要关闭的会话；而且这个窗口极窄，只有背压加换壳同时发生才会出现。这个问题不涉及安全，不会造成数据丢失，也不会把内容送错对象。
- **P1 降为 P2，进 BACKLOG**：不同 mode 的并发重试会争用同一个 `failedRemoval`，可能误报 `.removalFailed`。触发需要同时对同一会话发起两种 forget 并重试，窗口极窄，用户只会看到一次多余的重试提示。

本轮只做第一条（`close(expecting:)`），补测试，然后跑 SSHMonKit 全量。在报告末尾追加一段，然后停止。

## 契约跟进（Claude 2026-12-22，合入主线之前必须完成）
主线上的两份平台契约仍然引用旧签名。旧签名删掉后，主线 App 测试（Mac 的 `extension TerminalSessionCore: MacTerminalSessionDriver {}`，以及 iOS 契约测试替身）会编译失败，所以契约要跟着一起改。契约由 Claude 改，本卡代为执行：
- `App/macOS/Terminal/Host/MacTerminalHostContracts.swift`：
  - `close()` 改为 `close(expecting:) -> TerminalCloseOutcome`；
  - `forget(terminating:)` 改为 `forget(_ mode: TerminalForgetMode)`；
  - 新增 `var currentAttachmentIdentity: TerminalAttachmentIdentity? { get }`；
  - 文档注释同步更新。
- `App/iOS/Terminal/MobileTerminalSessionContracts.swift`：同样的三处改动，同时更新文档注释。
- 对应的测试替身与测试一起更新：`App/Tests/SSHMonAppTests/MacTerminalHostContractsTests.swift`，以及 `App/iOS/Testing/` 下实现 `MobileTerminalSessionDriving` 的替身。
- 验证：
  1. macOS App 测试目标中 `MacTerminalHostContractsTests` 通过（空 extension 的一致性声明仍能编译）；
  2. iOS 构建（`scripts/build-ios.sh`）通过；
  3. `scripts/check-unwired-hooks.sh` 通过。
