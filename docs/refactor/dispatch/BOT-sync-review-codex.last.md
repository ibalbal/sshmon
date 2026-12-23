**REJECT（P1，静态审查）**
1. 新建、冷恢复、分屏、原位替换、远端均经过 `bind`，未发现绕过路径（`TerminalSplitContainer.swift:77,114,183,206`）。
   **P1**：远端主窗格替换或关闭后再冷启动，持久化标签 ID 改为幸存窗格 ID，Bot 仍绑定旧 ID，导致漏同步（`AppModel+TerminalColdRestore.swift:327–329,396–400`；`WorkbenchBotStore.swift:111–115`）。
   另有已知 P1：异步读取时 revision 过期会静默漏同步（`AppModel+WorkbenchBotIO.swift:77–84`）。
2. 离开后才到达的事件被成员检查拦截（`TerminalSplitContainer.swift:102,137–139`）。
   **P2**：检查通过后若异步读取期间标签改绑，Store 会重新查归属，可能写给新 Bot（`AppModel+WorkbenchBotIO.swift:63–88`；`WorkbenchBotStore+TerminalSync.swift:196`）。
3. 备用屏过滤成立（`Terminal.swift:1111,2179`；`TerminalStateGuard+Semantics.swift:113–115,371–374`）。
   同一 block 仅完成一次，回放不发布完成事件（`SemanticShellIntegration.swift:136–149,248–252`；`TerminalSessionEventHandler.swift:34–36,49–54,69–78`）。