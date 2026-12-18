# P2-02b-1b-i 质询收尾（Q1–Q4 + §13.1① Connection + §13.2② Core）· Codex 串行执行（用户 2026-12-18 指定）

规格：主仓库 `docs/refactor/dispatch/P2-02b1b-q12-agy.md`（下称「Q 卡」，内容全部有效）+ `docs/refactor/cards/P2-00-interface.md`「2b-1b-i 质询裁定」（约 903 行起）、「13.1 冷恢复后申请控制」（约 929 行）、「13.2 呈现快照锚定选区」（约 993 行）、§13.10、§14。**以下覆盖 Q 卡的执行方式**：Codex 单代理，不开子 agent，忽略模型指定。

- 工作区：`/Users/y/data/ios/sshmon-wt/p2-02b1b-q12`（分支 `refactor/p2-02b1b-q12`，基于主线 97a1935，已含 P2-09 与 2b-1b-ii）。主仓库只读。
- 不运行 git、不读 `.git`、不 commit、不跑 `test-all.sh`（Claude 跑）；绝不修改系统网络配置；不上传。
- 并行占用：`../sshmon-wt/p2-02b2`（agy 按键 A 段）改 SwiftTerm Kitty 按键文件——**不要碰按键编码文件**。Q2 只改 Q 卡点名的 `TerminalStateGuard+Session.swift` 及其测试；不改 P2-04 名下文件。
- 2b-1b-ii 新建的统一存档授权（`TerminalCheckpointAuthority` 等）与 SwiftTerm 渲染撤权（`TerminalRenderAccess`）已合入：写入代次、控制申请、选区若需与之交互，只调用其现有接口，不新增资格判断或豁免。
- 不打补丁：新签名落地 → 迁移全部实现与调用方 → 删除旧签名，报告给 `rg` 零命中。

## 省额度规则（用户要求，优先于其他习惯）
- 只读相关文件；`rg -n` 定位后按行号读片段，不通读大文件、不读日志全文；契约只读上面列出的小节。
- 不重复读已读文件；不把大段代码或输出贴回对话。
- 每项先 RED 后 GREEN（确定性屏障 / 注入，不用 sleep）；只跑定向用例；段末对本段定向 TSan 一次。
- Swift 文件 ≤500 行；不做范围外重构、改名、格式化；报告 1 页。
- 每段写报告 `docs/refactor/phase-2-evidence/p2-02b1b-q12-<段>.md` 后**停止**。

## 段
- **S1 · Connection**：Q1（写入代次，新签名、`.discarded` 一次、首写 nil）+ §13.1①（`claimControl(forSessionID:expectedGeneration:size:)` 经 `PTYFrameControl` 发 `claim_control`，写出前复核 handle / 连接身份 / 代次，不进 Q40 队列、不补发），迁移 `FakeTerminalPTYTransport`、`TerminalSessionCore` 写入准入、App 调用点（若有）。
- **S2 · SwiftTerm + Core 选区**：Q2 只读访问与逻辑行文本 + §13.2② Core 锚定选区公开入口。
- **S3 · Core 遗留**：Q3 提示基线判定、Q4 未启动即结束的反馈；收尾跑 SSHMonKit + SwiftTerm 全量、相关 TSan、`./scripts/check-unwired-hooks.sh`，写 worktree `docs/refactor/cards/P2-02.result.md` 新节「2b-1b-i 质询收尾」。
