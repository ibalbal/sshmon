# P1-05 5e-r 请求来源对照

每个会建立连接的 `ConnectionClient` 方法都要求 `requestContext`。`ConnectionService` 和 `ConnectionMaintenanceService` 的便利重载、`SSHCoordinator`、`AirTTYMonitorStreamRunner`、`AirTTYTerminalAttachment` 与 `ConnectionService.exec` 转发同一个上下文。`ConnectionClient` 在流 upgrade 或阻塞 RPC 发出前记录 session ID、来源及页面所有者。Presenter 和测试夹具从 `ConnectionEventState.promptRequests` 获取来源。

| 平台和调用点 | 5e 阶段二归类 | 5e-r 的显式来源 |
| --- | --- | --- |
| macOS（直装与 MAS）· `SSHTerminalSession.activate/start`，工作台及独立终端窗口、终端视图、监控条预览、按键输入和 `TerminalSplitContainer` 的新分屏 | 用户打开终端／分屏，前台 | 前台，经 `TerminalConnectionDriver.open` → `AirTTYTerminalAttachment` → `openPTY`。页面所有者为终端 ID。 |
| macOS · `SSHTerminalSession.reconnect`；iOS · `MobileTerminalSessionController.reconnect` | 用户立即重连时，新附着前台；已有流自己的重连后台 | 已结束时由 UI 重新打开，前台；等待守护进程期间点击立即重连触发新附着，前台。已有流的 reconnect RPC 唤醒当前 Go 会话的重连，无新 ticket。 |
| iOS · `TerminalStore.openSessionForHost` | 用户打开前台，续接保存会话后台 | 无已存 PTY 记录时前台，有匹配记录时后台。经 `MobileTerminalSessionController.start` → `AirTTYTerminalAttachment` → `openPTY`。页面所有者为终端 ID。 |
| iOS · `TerminalStore.openCustomSession`、`duplicateSessionIntoSplit` | 新建终端及分屏前台 | `MobileTerminalSessionController.start()` 构造前台。 |
| iOS · `TerminalStore.reattachPersistedPTY`，Cockpit 中继续已有托管会话 | 会话恢复后台 | 显式后台，包括从 Cockpit 选择保存的 PTY。 |
| 双端 · `AirTTYTerminalAttachment.run/open`，App 与 netd 通道自动续接 | 后台 | `linkReady` 后显式后台。若保存的 PTY ID 已不存在，备用的 `openPTY` 延用此次尝试的来源。 |
| 双端 · `ConnectionEventStore.replace`，相同 session ID 的 SSHCore 自动重连 | 后台 | 已有流进入 `connected` 或 `reconnecting` 后把登记转为后台。保留 owner 与目标。 |
| macOS · `SSHSFTPSession.start`，工作台和独立文件面板、重新连接 | 前台 | 在 `openSFTP` 处显式前台，owner 为文件会话 ID。 |
| iOS · `MobileSFTPBrowserSheet.openSFTPClient`（`connectAndOpenInitialDirectory`） | 前台 | 在 `openSFTP` 处显式前台，owner 为 sheet 的 ID。 |
| macOS · `ConnectionController.connect`，主动开始监控／服务器编辑器提交后的启动 | 手动开始监控前台 | 当 `automatic == false` 显式前台传入 `SSHCoordinator.monitor` → `AirTTYMonitorStreamRunner.run` → `openMonitor`，owner 为服务器 ID。 |
| macOS · `ConnectionController.connect`，`AppModel+PanelsAndAppearance` 启动恢复、`AppModel+WorkspaceSessions` 和 `AppModel+TerminalFeatures` 的终端连接后自动监控 | 自动采集及恢复后台 | 当 `automatic == true` 显式后台。 |
| iOS · `FleetHostDetailView.startLiveStream` | 手动开始详情实时流前台 | `AirTTYMonitorStreamRunner.run` 显式前台，owner 为主机 ID。 |
| macOS · `AppModel.testServerConnection`，服务器诊断卡、链路拓扑测试 | 按钮测试前台 | `maintenance.test` 显式前台。 |
| macOS · `AppModel.deploySSHPublicKey`，服务器编辑器、身份及 Key Vault 界面 | 按钮部署前台 | `maintenance.deployKey` 显式前台。 |
| macOS · `AppModel.probeJumpChannel`，跳板编辑器和列表单项按钮 | 单项测试前台 | `maintenance.test` 接收显式前台。跳板列表的 Task 包装保留相同归类。 |
| macOS · `AppModel.probeAllJumpChannels` | 批量探测后台 | 每项以 `allowInteraction: false` 到达包装器，该值映射为显式后台。 |
| iOS · `ServerConnectionTestSection.startConnectionTest` | 按钮测试前台 | `maintenance.test` 显式前台，owner 为测试所在窗口。 |
| iOS · `ServerKeyVaultSection.startDeploy` | 按钮部署前台 | `maintenance.deployKey` 显式前台，owner 为操作所在窗口。 |
| macOS · `AppModel.syncPortForwards`，服务器检查器应用规则，`establishEphemeralLocalPortForward` 终端快捷转发 | 手动启停或添加前台 | 显式前台，`AirTTYPortForwardStore.sync` 传入 `syncForwards`。 |
| macOS · `ConnectionController.connect` 附带转发，`ConnectionController.disconnect` 清理，`AppModel.cleanupEphemeralLocalPortForwards` 清理终端临时规则 | 随监控、规则恢复及生命周期清理后台 | 显式后台，`AirTTYPortForwardStore.sync` 传入 `syncForwards`。断开时规则为空，仍传上下文。 |
| iOS · `MobilePortForwardSheet.applyRules`，快捷预览、添加与删除规则 | 手动转发前台 | 显式前台，经 `sync` 到 `syncForwards`，owner 为 sheet 的 ID。 |
| iOS · `MobilePortForwardSheet.refreshForwards`，规则已配置但服务当前无状态 | 恢复已有规则后台 | 显式后台，同一 `syncForwards` 入口。 |
| macOS · `AppModel.executeBotRemoteShell` | Workbench Bot 远端 exec 后台 | `ConnectionService.exec` → `openExec` 显式后台。 |

去除隐式传递后，现有界面与生命周期的前后台归类保持一致。以已有会话 ID 请求提前重连，和 UI 发起一次新的连接/附着，分别走上表中的既有流与新附着分支。
