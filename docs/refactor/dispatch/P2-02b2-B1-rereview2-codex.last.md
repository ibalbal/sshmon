**REJECT。原 P1 已闭合，新增两项 P1。**

1. **原 P1 已闭合。** shared 交接保留已准入输入，解析同步后主动唤醒 FIFO。`TerminalSessionInputGate.swift:233–240` 在释放门锁后通知，未发现锁反转、通知重入或漏唤醒。

2. **新增 P1**
   - **交接期间新输入被放行。** `TerminalSessionWriteQueue.swift:186–194`。暂停解析，交付 exclusive observer → controller 的授权事件，在解析同步前键入。`.waiting` 被当作可预留，恢复解析后实际写出，违反交接期间拒绝新输入的要求。
   - **已准入输入写出却不跟随。** `TerminalSessionWriteQueue.swift:240–241`、`TerminalSessionInputs.swift:82–85`。阅读历史时暂停解析，先键入再交付 shared 换权事件。恢复解析后，按键在 `.waiting` 时编码入队，随后成功写出，但永久遗漏用户活动信号及回底回调。

3. **统一性。** 未发现第二份资格状态或交接专用分支。问题在于 `.waiting` 同时承担新输入准入和已准入输入保留，两者语义未区分。

仅静态复审，未运行 Git 或测试。