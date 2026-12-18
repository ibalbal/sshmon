# P2-02b-2 B1 · 输入（Codex 串行执行）

规格：主仓库 `docs/refactor/cards/P2-02b2-B.md`（**裁定 1–4 优先**）+ 原卡 `docs/refactor/dispatch/P2-02b2-agy.md` §3.3、§5、§9、§10、§11（与输入相关的回归）、§12.1 ⑥⑨、§12.2–12.3、§13 R1/R3/R4/R8/R9 + `docs/refactor/cards/P2-00-interface.md` §13.1、§13.6.2、§13.7、§14.4。现状对照：`docs/refactor/dispatch/P2-02b2-replan-codex.last.md`（直接用其中文件行号）。

- 工作区 `/Users/y/data/ios/sshmon-wt/p2-02b2`（分支 `refactor/p2-02b2`，已含 A 段与最新主线）；主仓库只读。
- 不运行 git、不读 `.git`、不 commit、不跑 `test-all.sh`；绝不修改系统网络配置；不上传。
- 裁定要点：写入一律用显式写入令牌（不改 Connection）；输入自动跟随按 Core 准入接受的用户输入意图触发，不做逐笔接纳回执；**不改 App 页面、不加 UI**，App 只做编译所需最小迁移；新行为沿用 `TSScope.canRead`、`TerminalRenderAccess`、`TerminalCheckpointAuthority`，不新增资格判断。
- 不打补丁：新实现 → 迁移调用方 → 删除旧路径，`rg` 零命中证明。

## 省额度规则（用户要求，优先于其他习惯）
- 只读相关片段（`rg -n` + 行号），不通读大文件；原卡只读上面列出的小节。
- 不重复读已读文件；不把大段代码或输出贴回对话。
- 每项先 RED 后 GREEN（确定性屏障 / 注入，不用 sleep）；只跑定向用例；段末定向 TSan 一次。
- Swift 文件 ≤500 行；不做范围外重构；报告 1 页 `docs/refactor/phase-2-evidence/p2-02b2-B1<段>.md` 后**停止**。

## 段
- **B1a**：Core `.key` 接 A 段 `Terminal.encode`（预算、解析队列读实时模式、空编码无副作用）；写权限矩阵（未知角色、独占旁观者真实拒绝、自动应答、反馈去重）；Core `requestControl()`（结果映射、迟到失效、等待状态）。R1、R3、R4。
- **B1b**：指定会话可确认投递（目标、结果、同 FIFO 结算、取消清理，修 `TSTransportWriter` 吞错）；输入自动跟随（`TerminalAppearanceStore.scrollToBottomOnInput`、触发矩阵、按裁定 2）；§12.1 ⑥⑨ 删除与 12.2 审计；SSHMonKit + SwiftTerm 全量一次、`./scripts/check-unwired-hooks.sh`；写 worktree `docs/refactor/cards/P2-02.result.md` 新节「2b-2 B1 输入」。R8、R9。
