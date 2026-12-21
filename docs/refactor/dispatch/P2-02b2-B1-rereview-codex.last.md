**结论：REJECT。原 P0 已闭合，新增 1 项 P1。**

1. **嵌套粘贴标记：已闭合。** `TerminalSessionTextAndSearch.swift:341–352` 逐字节消除完整标记，覆盖嵌套重新拼接。普通粘贴与指定投递共用该实现。

2. **统一判定：是。** `TerminalSessionInputGate.swift:121–148` 集中判定四类写入资格。未发现旁路、第二份资格状态或重启专用补丁。按键的 `.discarded` 分支仅负责反馈计量。

3. **P1 · shared 模式切换控制者时丢弃已准入输入。** `TerminalSessionInputGate.swift:146–147`、`TerminalSessionStreamReader.swift:40–41`、`TerminalSessionWriteQueue.swift:103–110`。

   复现场景：shared 模式下首笔写入阻塞，第二笔已准入排队。另一端取得控制，本端从 controller 转为 shared observer。两种角色均可写，附着、代次及失权序号均未变化，但 delivered 先于 parsed 更新，角色暂时不一致，立即触发 FIFO 清理，第二笔被永久丢弃。即使首笔在交接完成后才解除阻塞，第二笔也无法送达。

   交接期间应禁止实际写出，仍需保留未失权的已准入输入。此问题由事件处理顺序确定，不依赖理论竞态。

仅静态复审，未运行 Git 或测试。