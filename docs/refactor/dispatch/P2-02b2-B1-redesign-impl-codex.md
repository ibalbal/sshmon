# B1 准入重设计 · 实现（Codex，用户指定 B1 由 Codex 收尾）

工作区 `/Users/y/data/ios/sshmon-wt/p2-02b2`；规则同 `P2-02b2-B1-codex.md`（不运行 git、不读 `.git`、不 commit、不跑 test-all、不改系统网络配置、不改 App 页面）。

**设计已定**：主仓库 `docs/refactor/dispatch/P2-02b2-B1-redesign-codex.last.md` §3「一个资格所有者，两种操作，零暂态」（Claude 采纳你的修订版）。背景见同目录 `P2-02b2-B1-redesign-codex.md`。严格按 §3 实现：

1. `capture(kind)`：用户输入从 MainActor **已发布**快照携带的不可变身份印章捕获（快照只带身份事实，不另存可写副本）；自动应答从解析片段捕获；捕获后立即用 delivered 校验。
2. `validate(admission)`：只依据原印章 + delivered + 生命周期；立即写（reply / delivery）另核在线连接。仅 有效 / 拒绝(原因)。
3. 跟随与用户活动：解析队列完成**非空编码 + 实际预算结算 + 最终校验**、成功提交 FIFO 时产生一次；删除其他位置的跟随判定（含 `TerminalSessionInputs.swift` 中写出时再判的路径）。MainActor 保留主动滚动优先与生命周期保护。
4. `unbound` 仅本地预算预留，永不升级为有效写入（首次附着丢弃并结算反馈）；Q40 由 Connection 独占，Core writer 不等待联网。保留 `update` 统一失效清理。
5. 保留独立的控制申请准入（R4：角色确认、在线身份、仲裁失效）与指定投递原印章（R8）。

**删除**（报告给 `rg` 零命中命令）：`WriteDecision.waiting` / `.waiting` 分支、`synchronized`、`delivered.role == parsed.role` 与 `parsed.writable` 写入条件、fix3 交接注释分支、fix3b 中仅为 waiting→ready 唤醒存在的路径（统一失效通知保留）。

**RED → GREEN**（先确认新增用例在当前代码上失败）：
- 复审 2 两项：交接期（exclusive observer→controller，解析暂停）新输入按已发布快照被拒；阅读历史时键入后交付 shared 换权，写出成功且恰好一次跟随与活动。
- Codex 反例：parsed 已推进到新 PTY、已发布快照仍是旧画面时按键 → 不得获得新 PTY 印章；按键编码为空 / 粘贴清理为空 / 超预算 → 不跟随。
- 保持全绿：B1a/B1b/Admission/PreStart/Rework1/Concurrency/AppearanceStore 过滤器、Q1–Q4 定向（旧输入不到新 PTY，含同代次重连）、TSan 一次、两个 macOS App 重启排队测试（`-only-testing`）。

省额度：只读相关片段；报告 1 页写入 worktree `docs/refactor/phase-2-evidence/p2-02b2-B1b.md` 末尾「redesign」小节（列出改动文件、删除符号、测试命令与结果）后停止。
