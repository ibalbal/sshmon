**REJECT（2 条 P1，无新增 P0）**
- **P1** `DiffReviewView.swift:146`、`ChecksPanelView.swift:82` 仍以 `sendToTerminal == nil` 禁用按钮，生产接线已改用 `sendToBoundTarget`，导致 Diff、CI 发送永久不可用。
- 上述入口 `:133、:70` 仍在 Task 内捕获目标，未落实 §5 的点击时同步绑定要求。
- **P1** `WorkbenchCommandRouter.swift:104–115` 打开远端普通终端可能复用 Bot 占用的活跃会话，随后被 `WorkbenchStageResolution.swift:263–265` 判为空舞台。应选择独立会话或新建。
- 舞台渲染与目标解析已统一，广播屏障迁移未发现 P0/P1。