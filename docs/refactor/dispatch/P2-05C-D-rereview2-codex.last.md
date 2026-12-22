**REJECT（只读静态复审，未重跑门禁）**
- **P0** `WorkbenchM3Wiring.swift:324–329` 未判断实际分屏宽度；舞台缩至 860pt 以下时 Bot 终端已隐藏，Diff / CI 仍可投递给它（`WorkbenchRootView+Stage.swift:201–214`）。
- **P0** `AppModel+WorkbenchSessions.swift:440–445` 关闭本机标签后可选中 Bot 持有的会话；舞台过滤该会话，投递解析却未过滤，导致显示与接收对象不同。
- **P1** `MacTerminalColdRestoreCoordinator.swift:155–157,273` 删除主分屏后，保存的标签 ID 仍是原主窗格，恢复时改成存活窗格 ID，导致原选中项丢失。
- **P1** `SSHShellView+EventDelegate.swift:75–78,113–116` 关窗解绑会清除广播粘贴失败屏障；重开后回车可进入未收到粘贴的窗格，执行原有命令。