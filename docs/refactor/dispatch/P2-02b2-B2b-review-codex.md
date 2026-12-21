# B2b 交付审查（续接你的卡审查会话）
agy 已按 `docs/refactor/cards/P2-02b2-B2b.md` 交付（worktree `/Users/y/data/ios/sshmon-wt/p2-02b2` 未提交改动；报告 `docs/refactor/phase-2-evidence/p2-02b2-B2b.md`；定向 SwiftTerm 46/46、SSHMonKit 119/119、TSan 通过）。
**Claude 裁定（已读 diff）**：调度器 `TerminalSessionConfiguration.swift`、颜色归 `Terminal`、`didRestoreState` 删除按值推断、剪贴板契约、writer 用 B1 `validate` 复核远端 resize——方向正确。但我拟 **REJECT（返工 1 轮）**，理由是两处同族「在多个调用点清理 / 关闭」：
1) 调度器终止有 6 个入口：`ParserDriver.swift:141`（gate 观察者，为此把 gate 单回调改成观察者数组）、`:146`、`:320`、`:361`、`EventHandler.swift:419`、`Restoration.swift:319`。应由一个生命周期所有者在一次终止转换中结算全部待决请求，删除其余入口。
2) `pendingRemoteResizeTarget` 暂存离线期间的网格变化，在 5 处清空（`Configuration.swift:195/204/249`、`EventHandler.swift:105/418`、`ParserDriver.swift:326`、`Restoration.swift:330`），在 3 处补发（`EventHandler.swift:162/188/242`）。我想改为：writer 记录「按 connectionEpoch 键的最近已发送尺寸」（键不同即不复用），每次有效附着 / 回放结束时把 `currentParsedSize` 交 writer，同值不重发；删除暂存与全部清空点。
3) 次要：`applyConfiguration` 与搜索 `finalizeSearchOutcome` 重复「从 guard 同步 scroll 镜像」代码块，收为一个 Core 方法。
请对抗审查：我的 1、2 方案是否正确、会漏掉什么（例如附着握手是否已带尺寸、回放期间、historyOnly、换 PTY），有无更简单方案；此外检查是否有我未发现的 P0/P1（R6 覆盖是否真实、`.unchanged` 是否依赖实际网格、OSC 104/110–112 重置到最新主题、scrollback 裁行锚点 / 选区 / 命中失效、冷恢复闸门在损坏回退 / 撤权 / 取消路径是否都释放或结算）。结论 APPROVE / REJECT（列返工项）。只读、不运行 git、只读改动片段、1 页内、中文、省额度。
