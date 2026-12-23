**结论：REJECT。** Directory 作为唯一行推导与能力判定的纯函数是对的，但当前接口不足，Q2 也不能直接按现状简化。

### P0
- **[具体｜C5]** Mac 删除忘记弹窗第二个按钮后，若保留原回调，「取消」将变成结束进程。`MacTerminalCloseConfirmation.swift:130-136,213-217,239-243`。必须同步删除破坏性分支。
- **[一族｜C5/C6]** Mac 整标签关闭遍历所有分屏，连未参与结束确认的历史窗格也会删档。`AppModel+TerminalTabLifecycle.swift:48-53,103-110`、`SSHTerminalSession+Lifecycle.swift:91-111`。列表单行操作不能复用整标签销毁。
- **[一族｜C13]** 删除主机后，尚存活的 Core 可再次写回存档。Mac `SSHTerminalSession+Lifecycle.swift:161-165` 异步 detach，iOS `MobileAppModel.swift:370-377` 未停止会话。须先作废所属写权限，再清理。
- **[具体｜C13]** formatVersion 直接升 3 会丢弃全部旧历史，包括无关主机。只有明确接受全量清档才能如此处理。

### P1
- **[一族｜接口]** `TerminalSessionKey` 自动合成 Hashable 会把可选 UUID 纳入托管身份，同一 PTY 在打开、分离、存档后可能变成三行。改用托管 `(host,pty)` 与直连 `UUID` 两种互斥键，账号限定整个输入。
- **[一族｜接口/C4/C9]** 行缺 `shareID/shareExpiresAt/serverID`、独立存档 UUID、窗格定位及拒绝原因，动作缺分离和关闭显示。直接复用 `AirTTYPTYSessionInfo` 的元数据，避免 App 再维护映射。`PTYSessionService.swift:23-63`。
- **[具体｜C7]** iOS 已打开列表行仍走附着者结束，旁观者无法按所有者权限结束。`TerminalRecoveryActionModifiers.swift:57-68,125-137`。列表管理与标签关闭必须区分执行目标。
- **[具体｜C8]** 离线打开历史后，恢复在线接回会复用同一 UUID，被注册表拒绝，仍聚焦只读页。`TerminalStore+Recovery.swift:147-163,201-214`、`TerminalStore.swift:134-138`。
- **[一族｜C12]** 成功列表按授权过滤，缺席不必然代表退出。`mesh/ptyhost/info.go:95-106`。仅对已验证同账号、同宿主、完整可见的列表适用；Mac `.failed` 仍允许新建，见 `SSHTerminalSession+Connection.swift:72-87`。
- **[具体｜C14]** 访客本人分离后将再无入口找回自己开的 PTY，违反任意设备找回目标及 `P2-00-interface.md:819-822`，须区分本人访客与主人管理视角。

### Q2 与现有实现
- **[P1｜具体]** 活跃标签结束并删档已一致。Mac `AppModel+WorkbenchSessions.swift:183`、`AppModel+TerminalTabLifecycle.swift:50`，iOS `TerminalSessionLifecycleDialogs.swift:206-210`。
- **[P1｜具体]** iOS 未打开远端行普通「结束」只杀进程，组合操作才删档。`TerminalRecoveryActionModifiers.swift:137-149,173-179`。删除组合选项前必须迁移删档和失败重试。
- **[P1｜一族]** 忘记还会分离并关闭当前标签，见 `TerminalSessionLifecycle.swift:315-324`。自然退出后关闭也会删档，见 `AirTTYLocalPTYSessionController+Lifecycle.swift:120-126`、`TerminalSessionLifecycleDialogs.swift:234-237`。Q2 须明确仅删本机历史，并落实 C6。

### P2
- **[具体｜拆卡]** 05D-1 与 05D-2 都会涉及 `AppModel+WorkbenchSessions.swift`、`+WorkbenchActions.swift`、`+TerminalColdRestore.swift`，已有串行依赖，暂无并行撞写。D-0 漏列 `TerminalCheckpointTypes.swift:6-26`、`TerminalSessionCheckpointScheduler.swift:56-62` 及两端上下文传参归属。
- **[一族｜架构]** 纯函数只负责投影，执行仍归现有 Core／PTY 服务；两端统一消费动作与目标，删除旧能力判定。C2 保持现有拉取契约即可。