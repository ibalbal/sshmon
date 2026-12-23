**REJECT（只读复审）**。上轮四项主路径均已修复，另发现 3 个 P1。
- **P1** `TerminalSessionPage.swift:194,457–459`、`TerminalSessionStatePresentation.swift:371–385`：关闭反馈另存一份，点「知道了」清除副本又触发重显，旧拒绝结果还会遮蔽新的未确认退出提示。
- **P1** `TerminalRecoveryPolicyModels.swift:312`、`TerminalSessionPage.swift:150–155`：离线历史明确 `canReconnectAsNew=false`，进入后仍无条件提供新建连接按钮，且忽略失败结果。
- **P1** `TerminalTabStrip.swift:342–350`：HEAD 第 236–241 行的已连接会话手动重连入口仍丢失，仅重连中或已结束时提供操作，与行为对照表不符。