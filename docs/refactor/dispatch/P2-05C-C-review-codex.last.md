**REJECT（只读静审，2 项 P0、5 项 P1）。**
- **P0** `SSHShellView+KeyboardAndPaste.swift:407–421` 多行确认只保存文本，换壳后确认会投给新进程。未捕获 `writeTarget`，也无法反馈投递失败。
- **P0** `SSHShellView+KeyboardAndPaste.swift:407–411`、`SSHShellView+EventDelegate.swift:164` 确认回调缺失时直接发送，委托粘贴还绕过清洗和多行确认。
- **P1** `SSHShellView+KeyboardAndPaste.swift:374–389,421` 仅提交文本触发广播，普通按键、回车和粘贴不再广播到其他分屏。
- **P1** `SSHShellView+SemanticShellAndLinks.swift:92–96` 直接取最后一个命令块，新提示符出现后「复制上一条命令输出」失效。HEAD 优先取 `.finished`。
- **P1** `SSHShellView+MouseAndMenu.swift:135–156,317–321` 双击/三击异步选区尚未生效就自动复制，可能复制旧内容。Shift 单击扩选也被删除。
- **P1** `SSHShellView+MouseAndMenu.swift:25–41` 手指离开即清除滚动目标，松开 Option 后惯性事件可能转发远端，同一手势混发。
- **P1** `SSHShellView+SemanticShellAndLinks.swift:203–209` 隐式链接只解析当前物理行，软折行长 URL 的点击和右键复制会截断。