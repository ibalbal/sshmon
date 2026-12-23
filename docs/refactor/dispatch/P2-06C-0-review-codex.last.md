**REJECT — 7 项 P1，当前契约不足以支持三路独立开工。**
- P1 `MobileTerminalSessionContracts.swift:147–149`：延迟附着不能由模式和 `link` 推导，损坏存档回退也会暂存许可。应由 Core 直接提供只读状态。
- P1 `MobileTerminalSessionContracts.swift:126–128`：新建托管会话断线且尚无存档时，`link` 不含 PTY ID，无法维持恢复去重身份，迫使控制器另存副本。
- P1 `MobileTerminalSessionContracts.swift:95–346`：缺少宿主焦点查询、请求及释放能力，`MobileFullScreenTerminalView.swift:27–76` 无法按协议迁移。
- P1 `MobileTerminalHostContracts.swift:47–64,193`：搜索、快照、指令库快捷键缺 B→C 展示事件出口，搜索导航也缺统一的 generation 归属。
- P1 `MobileTerminalHostContracts.swift:168–269`：缺自定义指令列表下发及选中回调，现有变量模板与自动执行语义无法迁移（`MobileTerminalSessionController+BridgeAndPreview.swift:144–157`）。
- P1 `MobileTerminalSessionContracts.swift:293–303`：只有回底，没有锁定历史滚屏动作，现有菜单 `TerminalTabStrip.swift:208` 无法接线。
- P1 `MobileTerminalSessionContracts.swift:34–53,412–425`：未打开但仍托管且有存档的会话被去重至活跃组后，缺少「仅删除历史、保留进程」入口。