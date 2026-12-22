# 窄审：B1 回归 · 旧控制器指定投递（只读，省额度，只报 P0 / P1）
**目标**：iOS / macOS 旧终端控制器的 Diff 批注要能可靠投递到**指定**会话，且不能放宽 B1 写入准入。

**根因（agy，Claude 已核对）**：两端控制器在收到 `.attached` 时就把状态发布为已连接。此时初始的 `.controlChanged` 还没交给准入，`gate.captureParsed` 因 `writable == false` 拒绝。另外，macOS 的 `WorkbenchReviewPaste` 走的是交互粘贴，会广播到其它分屏。

**改动**（工作区未提交，`git diff` 可见）：
- `App/iOS/MobileTerminalSessionController.swift:310–380`：`.attached` 先交给准入并暂存，等配对的初始 `.controlChanged` 到了才应用附着并发布 `.connected`。断线和恢复的 phase 改由 attachment 事件独占，删除 `observeSession` 里旁路改 phase 的逻辑。
- `App/macOS/Terminal/Session/TerminalConnectionDriver.swift:117–135`：同样的暂存与配对。
- `App/macOS/Workbench/WorkbenchReviewPaste.swift`：改走 `.currentAttachment`。
- `SSHShellView+KeyboardAndPaste.swift`：抽出 `encodedPasteBytes`。
- 测试：iOS M3 回归、macOS `testDiffDeliveryWritesStrictlyToDesignatedTerminalSession`、Core `testTerminalSessionInputAdmissionDesignatedSessionLifecycle`。

**Claude 裁定：APPROVE**。理由：Core 准入零改动；修复落在控制器这个所有者处；连接状态的唯一所有者从 snapshot 与 attachment 两份收敛为 attachment 一份。

**请挑战**：
- 有没有 `.attached` 之后不跟 `.controlChanged` 的路径（例如重连），导致界面永远停在连接中？以 `AirTTYTerminalAttachment.swift` 为准。
- iOS 删除 snapshot 驱动的 reconnecting 后，SSH 内核重连还会不会显示恢复界面？

结论 ≤ 8 行。
