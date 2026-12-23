**结论：REJECT，1 个 P0、6 个 P1。只读静态审查，未运行测试。**
- **P0** `AppModel+WorkbenchSessions.swift:102–110` 丢失 `AIRTTY_WORKSPACE_ROOT`，netd 注入未补齐，导致越界写入的强制 Tier C 审批失效（`mesh/agent/policy.go:385`）。
- **P1** `AirTTYLocalPTYSessionController.swift:240–250` 将已执行并退出的会话误报为不存在，引导用户重试，可能重复执行命令。
- **P1** `AirTTYLocalPTYSessionController.swift:292–297` 创建中或结果未知时关闭标签直接返回 `.forgotten`，可能遗留后台进程并丢失核对入口。
- **P1** `AirTTYLocalPTYSessionController.swift:306–315` 无存档路径将普通 Shell 未确认退出判为成功，且读取易变的 `lastCloseOutcome`，违反 §13.8.2。
- **P1** `LocalPTYSession.swift:239–241` 重开更换 Hook UUID，窗格仍用旧 ID，Broker 审批与 Bot 事件无法关联（`WorkbenchBrokerCoordinator.swift:189–207`）。
- **P1** `WorkbenchLocalTerminalPane.swift:116–134` 普通 `.new` 连接失败没有错误横幅或重试入口，用户只看到空白终端。
- **P1** `LocalPTYSession.swift:361–371` 仅接尺寸回调，`onOutputChunk` 再无调用，本机 Agent／Bot 的被动配额更新中断。