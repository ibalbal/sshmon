**结论：三张卡均需修改后派发。** ACCOUNT-1 与 MAC-restore-control 可以并行，但必须先统一租约身份和会话归属契约。

### 1. 阻断问题

**ACCOUNT-1**

- **P0｜节点公钥不能跨账号复用。** `ACCOUNT-1.md:36` 不应让执行方仅根据服务器验签规则决定。`mesh/netd/daemon.go:939-957` 按公钥识别同账号设备，`inbound_stream_auth.go:99-106` 按公钥验证受赠人。共用公钥会让切号后的设备仍能被其他节点识别为 A 的设备。节点密钥也必须按服务器和账号隔离。
- **P0｜未登录创建的 shell 存在授权空洞。** `mesh/ptyhost/caller.go:74,115` 将空 `hostUserID` 视为通配，登录 B 后 B 的远端设备可以访问此前未登录创建的 shell。另须按服务器和账号共同匹配，避免不同服务器相同 UID 串权。修正卡 `:33`。
- **P0｜登录所有者遗漏令牌刷新和目录回写。** `mesh/netd/daemon.go:2794-2808,2934,2956-2976`、`state_tx.go:100-119`。A 的迟到刷新可覆盖 B 的凭据，旧请求收到 401 后甚至可能取 B 的 refresh token 发往 A 的服务器。所有认证请求、重试、落盘和目录发布都须归属原登录。
- **P0｜关闭连接不等于关闭可续接后端。** `mesh/netd/resumable_session.go:252-272`、`resumable_manager.go:153-177` 保留断开的后端，仅按公钥和类型匹配。补入登录所有者，覆盖已 detach 的后端、guest PTY 和启动中的会话（`mesh/ptyhost/create.go:81-100`）。
- **P0｜A→B→A 旧授权复活。** `inbound_stream_auth.go:69-96` 仅增加 OwnerUserID 检查仍会接受切回 A 后未过期的旧票据。`mesh/ptyhost/detach.go:13-16` 也保留远端控制租约。若“关闭本次登录”意味着授权失效，须明确旧票据、旧远端租约的失效机制并验收。
- **P1｜直连 SSH 与产品规则冲突。** `mesh/connsvc/business.go:35-53,152-162`、`mesh/sshcore/pool_scope.go:240-243` 对直连同样按登录代次断池。仅给 Session 加归属不能保住原 shell。补验直连 SSHCore、OpenSSH 和经 Mesh 跳板的实际进程连续性。
- **P1｜远端托管的终止语义不明确。** `mesh/connsvc/stream_pty_peer.go:58-98`、`mesh/netd/pty_inbound.go:138-148`。本机登出只会断开附着，远端 PTY 仍可存活。须区分本机托管的 Mesh 会话与另一台机器托管的 PTY，明确后者是否要求终止。

**ACCOUNT-2**

- **P1｜缺少跨层归属契约。** `mesh/ptyhost/info.go:67-75`、`PTYSessionService.swift:46-69` 未输出创建时归属。Swift 无法可靠区别本机托管的直连、Mesh、远端创建会话。Claude 应先定义归属字段及目录、附着消费规则；卡 `:29-32` 补上直连与远端创建场景。
- **P1｜文件范围不足。** `TerminalSessionDirectoryTypes.swift:3-12,63-66` 固定使用账号和节点构造键，`TerminalCheckpoint.swift:319-320` 强制非空账号及节点。须允许修改目录类型及必要的存档身份类型，明确稳定 machine 身份，不依赖随切号变化的 `selfNodeID`。
- **P1｜一次登录与账号 ID 混用。** `MacTrustedIdentityProvider.swift:94-137`、`TerminalCheckpointAuthority.swift:84-93` 对相同账号复用身份；`AppModel+TerminalColdRestore.swift:383-391` 异步删除旧布局。快速 A→B→A、删除前强退均须验证旧存档不复活、新布局不误删。若严格按一次登录隔离，还需 `mesh/proto/models.go:888-910`、`MeshDaemonModels.swift:47` 提供可识别的登录身份。

**MAC-restore-control**

- **P1｜契约自相矛盾。** `P2-00-interface.md:987` 明令禁止租约写入存档。卡 `:10,22` 只允许修改第 971 行，必须同时修改 987，保留禁止写布局和日志。
- **P1｜文件范围不足，连续重启仍可能只读。** `TerminalSessionCheckpointController.swift:14-21` 的 CaptureInputs 无租约，`TerminalSessionEventHandler.swift:227-230` 控制变化不触发存档。每次成功续接都会换租约（`attach_leg.go:89-90`），无输出时再次强退可能仍读到旧租约。开放两文件，补无输出连续恢复测试。
- **P1｜漏掉 Mac 目录恢复。** `AppModel+SessionManagement.swift:219-220` 仍手写带存档的 `.observe`，应纳入范围并调用统一构造点。无存档的手动附着继续旁观。

### 2. 文件范围

- ACCOUNT-1 与 MAC 当前无交集，可以并行。
- ACCOUNT-2 与 MAC **有交集**，包括 `MacTerminalColdRestoreCoordinator.swift`、App 测试；扩大范围后还可能涉及存档类型。按现定顺序串行即可。

### 3. 控制权判断

- **其他设备已接管后不会被旧租约抢回。** `arbitration.go:223-231` 换发租约，`attach_leg.go:82-96` 只接受当前有效租约。
- **切号后不能笼统保证安全。** `close_verdict.go:66-78` 先比较 UserID，导致本机 A→B 后冷恢复反而失去控制；切回 A 时未撤销的旧租约又可能有效。应规定 machine 本机租约绑定本机身份，远端租约随登录关闭失效。不能依赖 Swift 删除存档代替宿主撤权。

### 4. 对取舍的意见

同意 P0-3 降 P1、审批转发留 P3-04、brokerNodeID 留 P3-00。会话归属表原则上同意，须补齐上述未登录、跨服务器、远端托管以及租约边界。