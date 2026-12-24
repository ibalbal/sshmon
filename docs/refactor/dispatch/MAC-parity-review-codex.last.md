REJECT

1. **P1**：分离首窗格 A 后重新接回 A，会覆盖仍持有 B 的 `localTabs[A]`，导致 B 从工作台及恢复清单消失，后台 PTY 可能继续运行。`AppModel+SessionManagement.swift:206–230`、`AppModel+WorkbenchSessions.swift:57`。
2. **P1**：从其他标签通过会话列表聚焦首窗格 A 时，若原焦点为 B，仍会聚焦 B，随后 ⌘W 针对 B。`AppModel+WorkbenchActions.swift:229–238`。
3. **P1**：冷启动时首叶失效且无存档，恢复计划会改用存活叶 ID，但窗口仍按旧 ID 匹配，导致选中项丢失、工作区空白。`MacTerminalColdRestoreCoordinator.swift:155–157,247–248,273`。
4. 分屏树已统一，但本机标签 ID 与窗格 ID 的旧语义仍并存；未发现新增吞错。
5. iOS 搜索未发现明确回归，共享材质化仅调整匹配文字对比度；未执行 iOS 实测。