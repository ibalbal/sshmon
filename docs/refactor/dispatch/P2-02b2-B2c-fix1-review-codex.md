# B2c fix1 复审（续接你的 B2c 审查会话）
agy 已按 `docs/refactor/cards/P2-02b2-B2c-fix1.md` 返工，worktree `/Users/y/data/ios/sshmon-wt/p2-02b2c`（未提交；报告见 `docs/refactor/phase-2-evidence/p2-02b2-B2c.md`「fix1」节）。
- 结构：输出边界改为由块本身持有。块在完成或断开时冻结 `SemanticSealedOutput`，记录每行的逻辑行标识、单元偏移和内容代次，见 `SemanticCommandBlock.swift:136–170`。`TerminalStateGuard+Semantics.swift:161` 起只读块自身状态，不再从下一个提示符推断。
- ID：`SemanticBlockIDAllocator` 由 Terminal 唯一持有，各缓冲的 tracker 通过 `bind` 接入，见 `SemanticShellIntegration.swift:12–60`。
- 端口基线：按 normal / alternate 缓冲分别保存（`TerminalHints.swift:145`）。
- 验证：SwiftTerm 276 executed / 0 failures；SSHMonKit 184 / 0；TSan 干净。SSHMonKit 缺少 RED（已如实注明）。

Claude 裁定：**APPROVE**。理由：P0 已从结构上消失，块不再借用下一个提示符；ID 分配器只有一个。
我的一个疑点，请重点核对：`BufferLine` 的复制构造（`BufferLine.swift:108–110、141–143、167–170`）都会分配新的内容代次，所以 agy 在每个复制或重排路径上转移封签，见 `Buffer.swift:430、489、637、742` 和 `SemanticCommandBlock.swift:379–450`。请判断这算不算「在每个调用点补检查」的同族问题；以及有没有漏掉的常用路径，会让已完成命令的输出变为 `.unprovable`（P1）或错配（P0）。
另请核对：tracker 在 bind 前自带的私有分配器（`SemanticShellIntegration.swift:34`）是否会导致 ID 重复。

只回答：上轮 P0 / P1 是否闭合；以上两个疑点；有无新 P0 / P1。结论 APPROVE / REJECT，一页以内，中文，只读，不运行 git，省额度。
