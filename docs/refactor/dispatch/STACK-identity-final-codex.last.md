1. **已解决**。旧标签不再返回离树锚点，绑定粘贴可命中新面板。`TerminalSplitContainer.swift:149–153`、`MacSessionDirectoryReviewTests.swift:76–89`。
   `panes`、`focusedSession`、`displaySession` 均基于存活叶子，关闭、分离后仍有幸存面板，未发现回归。`TerminalSplitContainer.swift:135–164,272–321`。
2. **已解决**。`.bot` 明确选择对应 Bot 并打开对话。`AppModel+WorkbenchSessions.swift:295–306`、`TabIdentityRework1Tests.swift:205–226`。
3. **A4 改写正确**。离树 UUID 可以复用，查询优先返回新面板。存活 UUID 重复仍由分屏和替换入口拒绝。`TerminalSplitContainer.swift:174–176,201–203`、`TerminalSplitTreeMigrationTests.swift:214–245`。

静态复核，未运行测试，未发现新增 P0/P1。
**APPROVE**