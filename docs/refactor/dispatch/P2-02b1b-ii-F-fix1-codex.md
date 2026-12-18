# P2-02b-1b-ii-F · 修复轮 fix1（Codex，唯一一轮返工）

审查原文：主仓库 `docs/refactor/dispatch/P2-02b1b-ii-F-review-codex.last.md`（REJECT：2 P0 + 4 P1；P2 残留目录进 BACKLOG，**不要碰**）。Claude 已核实 P0-1、P1-3。工作区 `/Users/y/data/ios/sshmon-wt/p2-02b1b-ii`；规则同 `P2-02b1b-ii-F-codex.md`（不运行 git、不读 `.git`、不 commit、不跑 test-all、不改系统网络配置）。

**原则（本卡曾因「局部豁免」三次被否）**：每项都用**删除或结构**修，不加新的条件分支或例外。修完后 `rg` 证明被删符号零命中。

1. **P0-1 旧账号上下文重新取得授权**：`TerminalCheckpointContext` 携带登录代次（`CheckpointLogin`），只在可信登录装配处取得；删除 Core / Scope 内「按账号字符串 `login(account:)` 取当前登录」的路径。旧代次 context → access 为 nil（键不同即不复用）。测试：审查复现场景（旧任务在 removeAll + 重新登录后 forget，不得删除新槽位）。
2. **P0-2 展示中的新存档被容量淘汰**：bind 在 Authority 锁内**实际建立**槽位并一并登记展示保护（不读字典默认值、不用可选链静默失效）；PTY 迁移提交**转移**展示保护而非清空。测试：审查复现场景（展示 A、首次保存、保存 B 至容量上限 → A 不被淘汰）。
3. **P1-3 周期保存旧资格豁免**：删除 `isOwnCommit(after:)` 与 Controller 自维护的成功水位作为资格依据；后续许可只由 Authority 签发（例如提交结果由 Authority 原子返回同绑定的后继许可，或周期保存直接向 Authority 申请当前许可）。资格只有一个来源。测试：审查复现场景。
4. **P1-4 敏感会话忘记后旧档仍在**：把「是否允许写盘」（持久化策略）与「删除 / 忘记资格」（binding）分开；`.doNotPersist` 不清除 binding，只禁止写；无 binding 时 forget 不得报告 `.forgotten` 成功。测试：审查复现场景。
5. **P1-5 普通断线清空画面**：`.reconnecting` 只暂停读帧与提交，**保留最后一帧和 Surface 绑定**；只有撤权、删除、会话切换（及规格要求重置的 shell 换代）才清帧 / 解绑。以接口卡第 554 行与 F 卡 C15 为准。测试必须经过真实 `.reconnecting` 事件路径（不是只测解析器）。
6. **P1-6 损坏档清理失败后无法再冷恢复**：清理失败时把占用的 `pending` 转为可重试的删除操作（或释放），不得永久阻塞读取许可；权限恢复后同进程再次打开可完成清理与回退启动。测试：EACCES → 恢复权限 → 重开。

## 省额度规则（用户要求）
- 先读审查原文与相关文件片段（`rg -n` + 行号），不通读大文件、不重读 F0–F4 报告全文。
- 每项先 RED 后 GREEN（确定性屏障 / 注入，不用 sleep）；只跑定向用例，段末对改动相关用例 TSan 一次。
- 文件 ≤500 行；报告 1 页：`docs/refactor/phase-2-evidence/p2-02b1b-ii-fence-fix1.md`，含每项 RED/GREEN、删除符号 `rg` 证明；写完停止。
