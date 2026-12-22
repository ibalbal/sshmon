**REJECT（只读静态复审，未重跑门禁）**
- **P0** `WorkbenchM3Wiring.swift:330–341`：选中尚无子终端的 Bot 时，目标解析回退到普通会话；`AppModel+Workbench.swift:156` 会取全局首个本机终端，Diff / CI 可送错对象。
- **P1** `AppModel+WorkbenchSessions.swift:48,298–300`：副窗口新建本机终端仍改写主窗口的 `selectedSessionID`，两个窗口同时切到新会话，破坏独立选择及恢复。
- **P1** `AppModel+TerminalColdRestore.swift:302–305,330–339`：关闭主窗口后退出，剩余副窗口的 frame 与已关闭主窗口的选择被拼成一条记录，重启恢复错误标签。
- **P1** `AppModel+TerminalTabLifecycle.swift:50–65,144–157`：整标签关闭时 A 删除成功、B 失败，重试 B 成功后只移除 B，已结束且删档成功的 A 仍残留。
- **P1** `WorkbenchWindowController.swift:216–227`、`WorkspaceWindowController+Actions.swift:340–356`：普通关窗只清呈现状态，未调用 Core 保存或分离，最后一个窗口关闭后仍保持附着。