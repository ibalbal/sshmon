# P2-02b-2 B2c · 输出有效性重新设计（agy，单进程）

**先读 `docs/refactor/cards/AGY-CODE-RULES.md`。** 依据 `docs/refactor/dispatch/P2-02b2-B2c-fix1-review-codex.last.md`（同族 P0/P1，Claude 已核对 `BufferLine.swift:70–71`、`SemanticCommandBlock.swift:358–365`）、`P2-02b2-B2c-redesign-discuss-codex.last.md`、`P2-02b2-B2c-redesign2-codex.last.md`（Claude 裁定 + Codex 两处调整）。worktree `/Users/y/data/ios/sshmon-wt/p2-02b2c`，在现有未提交改动上修改；白名单同 `P2-02b2-B2c.md`，另允许 SSHMonKit 中 PTY 换代的所有者文件（报告列出）。不读 `.git`、不运行 git、不跑 test-all.sh。**所有测试在前台运行并等待结果。**

**更正**：fix1 卡 §1 要求用「逻辑行身份 + 内容代次」证明输出有效，这是 Claude 的错误前提。行复制、标记更新都会换代，导致每条路径都要补封签。本卡用更少的概念替换它。fix1 中已闭合的部分保留：唯一 ID 分配器、端口按缓冲分别保存基线、只有经过 C 才交付完成事件。

## 产品语义（Claude 裁定）
命令输出 = **同一 PTY 代次内**，该命令自己的 C 标记到终点标记之间**当前显示的文本**，与 iTerm2 / Ghostty 的语义一致。完成后同一 PTY 改写了这些行，返回的就是屏幕上显示的内容。

## 1. 边界只由块自己的标记决定
- 起点：C。终点：D 标记。运行中的活动块，终点为当前光标。
- 不从下一个提示符或光标推断旧块的终点。
- C 或 D 标记已不在缓冲区（行被裁出或回收）→ `.notFound`。

## 2. 跨 PTY 代次整体失效（Codex 的 P0：新 shell 用光标定位擦写旧 C/D 之间的行）
- 每个块在创建时记录所属的**输出代次**。
- PTY 身份变化时，由所有者推进一次代次：新的远端会话、新的本地进程、冷恢复都算。同一 PTY 重新附着不算。所有者放在 SSHMonKit 中知道 PTY 身份的唯一地方（B2b 的 `LocalResizeTarget.attached(attachEpoch, handleID, sessionID)` 一带），通过一个引擎入口通知 SwiftTerm。
- 读取旧代块的输出 → `.unavailable`。旧代块的命令文本、退出码、耗时照常保留；画面和单调 ID 也保留。
- 换代时仍在运行的旧代块：不交付完成事件，输出 `.unavailable`。
- **不需要**「断开终点」标记。
- 冷恢复：恢复出的块一律视为旧代，代次不能与新进程的代次重合。报告写明用什么方式保证。

## 3. 删除（零命中）
- 删除：`SemanticSealedOutput`、`SemanticOutputRowSeal`、`SemanticBlockOutputState` 中的封签类状态（`.sealed` / `.sealedEmpty` / `.restoredUnsealed` 等，按新语义收敛）、`buildRowSeals`、`validateSeal`、`transferValidSeals`（`Buffer.swift:430、489` 的调用）、`prepareForWidthChange` / `finishWidthChange` 中的封签部分（`Buffer.swift:637、742`）、`sealRestoredBlocks` / `sealRestoredBlocksIfNeeded`。若 `evictSemanticMarkers` / `noteEvictedMarkers` 在新语义下不再需要，一并删除；仍需要的写明原因。
- **保留** `BufferLine.semanticMarkers` 的 didSet 推进代次：渲染缓存依赖它（`TerminalRenderSource.swift:108、194`，`TerminalFrameLineBuilder.swift:130–135`，`TerminalRenderFrameTests.swift:25`）。

## 4. 错误映射
- revision 不符 → `.stale`。
- 块不存在，或 C / D 标记不在缓冲区 → `.notFound`。
- 旧代块，或块运行期间进入过备用屏、终点无法定位 → `.unavailable`。
- 读取文本保留软折行、硬换行、有效空格和宽字符；沿用现有脱敏与长度限制。

## 5. 测试（RED 用 fix1 现状或新语义断言，如实报告来源）
无换行输出后 D→A 同行仍可读；A 隐式完成；完成后同一 PTY 擦写 → 返回当前显示文本；换代后新 shell 擦写旧行 → 旧块 `.unavailable`；换代后新的 A；同一 PTY 重新附着仍可读；重排和同步刷新快照后仍可读；C 被裁出 → `.notFound`；冷恢复后旧块 `.unavailable`，新块可读；备用屏；纯 OSC 133 标记更新后渲染缓存刷新（已有测试不回归）。

## 交付
GREEN；SwiftTerm 与 SSHMonKit 定向测试 + 同过滤器 TSan；B1 / B2a / B2b 定向不回归；删除符号零命中。报告追加到 `docs/refactor/phase-2-evidence/p2-02b2-B2c.md`「fix2 · 重新设计」节（含 §4 自查与删除清单）后停止。
