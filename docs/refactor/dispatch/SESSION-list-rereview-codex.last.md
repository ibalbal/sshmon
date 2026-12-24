**REJECT**（上一轮三项已修复，但发现 UUID 迁移遗漏）
1. **P0 已修复**：本机标签独立 UUID，重开历史不会覆盖原容器。`AppModel+WorkbenchSessions.swift:41–66`。
   **P1 已修复**：关闭动作来自 Directory，按行定位窗格。`WorkbenchSidebarView+Locations.swift:99–101`、`AppModel+SessionManagement.swift:134–142,291–300`。
   **P1 已修复**：原地替换不增加叶子数，满 8 窗格仍可执行。`TerminalSplitContainer.swift:171–186`。
2. **P1 漏迁**：Bot 持久化标签 UUID，冷启动却重新生成 UUID，原子终端无法匹配，退回对话页。`WorkbenchBotStore+TerminalSync.swift:74–100`、`AppModel+TerminalColdRestore.swift:146–155`、`WorkbenchStageResolution.swift:251–260,326–329`。
   **P1 漏迁**：本机命令完成回调仍传窗格 ID，无法找到所属 Bot。`AppModel+WorkbenchBotIO.swift:64–76`、`WorkbenchBotStore+TerminalSync.swift:196`。
   **P1 漏迁**：本机审批使用窗格 ID，却与标签 UUID 比较，内联审批无法匹配。`LocalPTYSession.swift:279,383`、`WorkbenchRootView.swift:108–110`。
   普通本机标签未发现冷恢复失败或重复注册。
3. 未发现 `replaceLeaf` 误杀会话或删除旧存档。仅 detach 并复核对象身份。`AppModel+SessionReplacement.swift:17–26`、`TerminalSessionLifecycle.swift:54–55,102–111`。
仅静态只读复审，未运行测试。