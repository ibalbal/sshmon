**REJECT**

1. **P1** 管理命令来自 Directory，但视图额外添加「关闭标签页」，仅凭 `item` 是否存在决定。本机分屏关闭的是当前聚焦窗格，可能与所点行不同。`WorkbenchSidebarView+Locations.swift:103`、`WorkbenchRootView+Resizers.swift:90`。
2. **P0** 本机分屏替换主窗格 A 后，容器仍以 A 为键。重新查看 A 的历史会覆盖现有容器，导致其他窗格从注册表消失，并产生重复标签 ID。`AppModel+WorkbenchSessions.swift:57–59,196–198`、`AppModel+SessionManagement.swift:206–208,229–230`。
   - **P1** 本机和远端满 8 窗格时，H6 必然失败，因为替换需要先新增第 9 个窗格。`AppModel+SessionReplacement.swift:15–18`、`TerminalSplitContainer.swift:103,146`。
   - 单窗格未发现主动删除存档或误杀进程；无显示的宿主会话另开标签；宿主视角的访客会话没有 `reconnectNew`。访客自身仍受 Directory 校验。
3. 未发现新增的假按钮。H7 图标命名合理。H6 的「先分屏再删除」属于绕用现有 API，缺少容器原生替换操作，直接造成上述缺陷。

仅静态只读审查，未运行测试。