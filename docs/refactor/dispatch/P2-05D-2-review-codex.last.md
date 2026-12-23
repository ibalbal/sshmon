**REJECT**

只读对照主线及交付清单中的 55 个 Swift 文件。发现以下反例。

### 阻断项

- **P0｜访客会话结束可能误删其他存档。** `TerminalSessionDirectory.swift:52–57`、`AppModel+SessionManagement.swift:155–158,253–270`。同一宿主的 PTY ID 被访客会话复用，旧会话仍有删除失败记录。Directory 已隔离旧存档，但结束访客后，执行层重新按 ID 查找 pending Core，可能删除旧存档并关闭旧窗格，绕过本次确认的目标。
- **P1｜分离主窗格后无法接回。** `TerminalSplitContainer.swift:356–368`、`AppModel+SessionManagement.swift:203–205,285–291`。A、B 分屏，分离主窗格 A，B 继续运行。原标签仍占用 A 的 UUID，点击 A 的「接回」或「查看上次画面」必然被拒绝。
- **P1｜接回可能连带启动兄弟窗格。** `AppModel+SessionManagement.swift:171–182,189–199`、`SSHTerminalSession+Connection.swift:42–55,91–95`。冷恢复的后台分屏 A、B 均待附着，接回 A 后激活整个标签，`activate` 遍历所有窗格，B 也会附着。
- **P1｜历史接回存在不可执行的按钮。** `AppModel+SessionDirectory.swift:257–264`、`TerminalSessionDirectory.swift:132–134`、`AppModel+SessionManagement.swift:189–198`。宿主确认存活、标签为非 deferred 的 `.historyOnly` 时，Directory 提供 attach，执行层却直接抛出 changed。
- **P1｜旧列表可能误判新会话已结束。** `AppModel+SessionDirectory.swift:75–90,162–173`、`TerminalSessionDirectory.swift:87–95`。远端先返回空列表，随后新建并附着 PTY，侧栏折叠期间仍使用旧列表，已附着的会话会被判为 ended，并获得新建 Shell 权限。
- **P1｜管理能力仍有第二套判定。** `MacSessionCommands.swift:70–79`、`ApplicationDelegate+MainMenuBuilder.swift:68–72`、`SSHTerminalSession+Connection.swift:72–85`。例如 Directory 允许无 serverID 的直连历史 reconnectNew，App 再自行禁止。菜单栏也保留独立重连入口，已结束时「重新连接终端」实际新建 Shell。

### 待核实点与实现纪律

- **P2｜(a) 硬编码 owner 属实。** `TerminalSessionDirectory.swift:38–47`、`AppModel+SessionDirectory.swift:154–155`。访客删除失败后宿主失去验证，会以 owner 行进入管理列表。目前仅有 retryRemoval，无宿主管理权限提升，但违反 C14。
- **P2｜(b) 路由隐藏未完整落实。** `AppModel+Workbench.swift:154`、`WorkbenchTopBar.swift:123–125`、`MacSessionDirectoryTests.swift:152`。运行本机 PTY 时顶栏仍构造 `.session(nil)`。测试只断言节点徽标隐藏，无法证明完整窗口不显示「等待路由」。`WorkbenchLocalTerminalPane.swift:34–46` 本身没有底栏。
- **P2｜移除主机存在静默跳过清理。** `AppModel+TerminalHostRemoval.swift:45–49`、`AppModel+ServerManagement.swift:299–306`。分离期间登录变化，清理任务直接成功返回，调用方继续删除配置，未确认历史清理完成。

### 专项通过

- **P0 忘记弹窗通过。** `MacTerminalCloseConfirmation.swift:116–128,182–187`、`AppModel+SessionManagement.swift:143–144,266–270`。取消不会触发终止，旧破坏性回调已删除。
- **P0 整标签关闭通过。** `AppModel+TerminalTabLifecycle.swift:44–53`、`SSHTerminalSession+Lifecycle.swift:69–101`。未确认的活窗格保留，历史和自然退出窗格只分离。
- **主机移除正常路径通过。** `AppModel+TerminalHostRemoval.swift:10–48`。先分离再调用 removeAll，未请求结束宿主进程。许可作废的内部顺序属于未改动的 Store，本次未越界复核。

未运行 git、测试或应用，未修改文件、读取凭据。结论基于静态对照。