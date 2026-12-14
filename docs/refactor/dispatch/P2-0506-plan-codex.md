你是 Codex，**只读，不改任何文件**，中文回答。和 Claude 讨论 **P2-05（macOS 接入）与 P2-06（iOS 接入）** 的切片与体验方案，产出可派给 agy 的卡片草案。

依据：`docs/refactor/PLAN.md`（阶段 2、第 5 节页面流程与「灵魂」）、`docs/refactor/TASKS.md` P2-05/06/07/08 行；契约 `docs/refactor/cards/P2-00-interface.md`（§3 Core、§5 渲染内核含 5.2.1 全部补定、§6 存档）；`cards/P2-04.result.md` 交接与 `cards/P2-04.review.md`（P2-08 遗留）；`cards/P2-02.result.md` 的 2b-1a / 2b-1b-i 交接（2b-1b-i 在 worktree `/Users/y/data/ios/sshmon-wt/p2-02b1b` 收尾中，2b-1b-ii 卡 `dispatch/P2-02b1b-ii-agy.md`，2b-2 卡 `dispatch/P2-02b2-codex.md`）；现有 App 代码 `App/macOS/Terminal/**`、`App/iOS/**` 终端相关部分；`docs/refactor/BACKLOG.md` 中归 P2-05/06 的条目；`.claude/skills/apple-design/SKILL.md`。

约束：每张卡一个目标、一次交付可合入可验收；不打补丁（新建→迁移全部调用方→删除旧实现）；零假按钮；用户每主机只认证一次；agy 执行，最多 3 个子 agent。

请输出：
1. **现状盘点**：macOS / iOS 现有终端渲染、会话、分屏、存档、滚动各有哪些实现（文件 / 类型），哪些要删、被什么取代。
2. **切片方案**：P2-05、P2-06 各切几段（每段可单独合入且不留新旧并存），段间依赖，哪些段可以和 2b-1b-ii / 2b-2 并行（文件不重叠）。说明 `guardedParser` 与旧引擎兼容分支由谁删。
3. **体验方案**：接入新内核后用户能感到的变化与风险（首帧、切换标签、分屏、窗口拖动缩放、字体主题切换、断线 / 恢复 / 存档提示、选区与复制、输入法、VoiceOver），每项给出验收口径（可测量或可截图），哪些需要先出 SwiftUI 原型给用户审（PLAN 第 5 节）。
4. **需要 Claude / 用户裁定的问题**（如存档失败是否要向用户持续展示、iOS 存档恢复的入口），每个给出你的推荐与理由。
5. 第一段的派发卡草案（中文，可直接给 agy）。
