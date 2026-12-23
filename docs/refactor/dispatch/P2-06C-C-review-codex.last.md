**REJECT（只读静态审查）**
- **P0** `TerminalSessionStatePresentation.swift:147–149,181`、`TerminalSessionPage.swift:359–364`：历史只读及所有 `.ended` 均直接 `forget(false)`，宿主退出未确认时再次关闭也会删除恢复记录。
- **P0** `MobileFullScreenTerminalView.swift:344–365`：结束确认仅绑定客户端 UUID，弹窗期间若原会话换壳，确认可误杀新进程。
- **P0** `TerminalSplitCompanionPanes.swift:95–97,182–191`：点击发送后才在异步回调读取 `writeTarget`，换壳窗口可将旧批注投给新进程。
- **P1** `TerminalStore.swift:449,468`：⌘W 仍直接 `stop()` 并移除标签，未接入 C 的确认流程，需与 D 联调闭合。
- **P1** `TerminalRecoveryPolicyModels.swift:130–135,202–205`、`TerminalRecoveryActionModifiers.swift:23–26,115–116`：离线未打开行无只读入口，同档又被去重，而且「忘记」仍提供结束进程。
- **P1** `TerminalSplitWorkspaceView.swift:183–189`、`TerminalSessionPage.swift:149–152`：将焦点等同可见性，iPad 非焦点可见窗格不会触发延迟附着。
- **P1** `TerminalTabStrip.swift:451–471`、`CockpitTerminalsView.swift:143–148`：丢失 HEAD 的标签重命名和终端列表额度徽标。