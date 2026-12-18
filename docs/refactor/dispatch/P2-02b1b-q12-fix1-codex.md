# P2-02b-1b-i 质询收尾 · fix1（Codex，唯一一轮返工）

审查原文：主仓库 `docs/refactor/dispatch/P2-02b1b-q12-review-codex.last.md`（REJECT：1 P0 + 3 P1）。工作区 `/Users/y/data/ios/sshmon-wt/p2-02b1b-q12`；规则同 `P2-02b1b-q12-codex.md`（不运行 git、不读 `.git`、不 commit、不跑 test-all、不改系统网络配置；不碰按键编码与 P2-04 文件）。

**原则**：用结构修，不在调用点加检查。每项先按审查复现场景写 RED，再 GREEN；被删路径给 `rg` 零命中。

1. **P0 旧输入送入新会话**：写入资格不得依赖可缺省的 TaskLocal。准入时取得一个**显式写入令牌**（附着 / handle 身份 + 代次，键不同即拒），随写入签名显式传递到 Connection；删除 TaskLocal 校验与 App 端绕过 Core 准入的直写路径（macOS `TerminalConnectionDriver`、iOS 对应控制器都改为经 Core 准入）。Q44 新开另一 PTY 即使 shellGeneration 相同也因身份不同被拒，并交付一次 `.discarded`。
2. **P1 启动前输入静默丢失**：放行启动前队列的条件改为「可写 handle 已就绪」（Connection 交付的事件），不是 `.started`；handle 为空时的写入必须交付 `.discarded`，不得静默返回。测试：先 send 再 start、延迟真实 PTY 打开 → 输入送达或明确 `.discarded`，不静默。
3. **P1 菜单选项变化漏报**：菜单指纹纳入全部选项的规范化文本（不只首末项）。测试：仅中间项 A→B → 触发一次。
4. **P1 busy 期间新增审批永久漏报**：区分「回放基线」（回放时屏上已有、不重报）与「已发布」集合；实时新出现但因 busy 未发布的提示不得进入基线，busy 消失后仍在屏上则发布一次。以 P2-00「2b-1b-i 质询裁定」Q3 原文为准。测试：审查复现场景。

## 省额度规则（用户要求）
- 先读审查原文与相关片段（`rg -n` + 行号），不通读大文件、不重读 S1–S3 报告全文。
- 只跑定向用例；段末对改动相关用例 TSan 一次；SSHMonKit 需真实 netd 时用 `export PATH=/opt/homebrew/opt/go@1.25/bin:$PATH`。
- 文件 ≤500 行；报告 1 页：`docs/refactor/phase-2-evidence/p2-02b1b-q12-fix1.md`，并在 `P2-02.result.md`「2b-1b-i 质询收尾」节末追加 fix1 小结；写完停止。
