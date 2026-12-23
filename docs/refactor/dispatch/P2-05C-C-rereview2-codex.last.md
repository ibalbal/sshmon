**REJECT。锚定选区拒绝后清除已关闭，广播和输入跟随仍有缺口。**
- **P0** `SSHShellView+KeyboardAndPaste.swift:396–400,435–447` 排队按键捕获的 `writeTarget` 为 nil 时跳过校验，换壳后仍可能向新进程发送旧输入。
- **P1** `SSHShellView+Paste.swift:83–95`、`SSHShellView+KeyboardAndPaste.swift:425–430` 重连中的兄弟窗格被静默跳过粘贴，但后续回车仍可进入 Q40，恢复后可能执行原有命令。
- **P1** `TerminalSessionDelivery.swift:69` 交互粘贴未传 `inputFollow()`，关闭跟随已正确，默认开启时仍不回底，违反 `P2-00-interface.md:1758`。