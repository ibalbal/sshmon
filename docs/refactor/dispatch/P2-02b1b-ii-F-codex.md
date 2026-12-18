# P2-02b-1b-ii-F · Codex 串行执行包装（用户 2026-12-18 指定 Codex）

规格全文：主仓库 `docs/refactor/dispatch/P2-02b1b-ii-F-agy.md`（下称「F 卡」）+ 已冻结 `docs/refactor/cards/P2-00-interface.md`（含「2b-1b-ii 存档事务、统一授权栅栏与渲染撤权」与 §13.10）。F 卡内容全部有效，**以下覆盖其执行方式**：

- 执行者是 Codex 单代理，**不开子 agent**；F 卡的「主代理 / 子代理 A/B/C」改为下面的串行段，文件归属照旧（每段只改该段文件）。
- 工作区 `/Users/y/data/ios/sshmon-wt/p2-02b1b-ii`（基于现有未提交实现继续，不得从旧基线重来、不得丢弃有效测试）；主仓库只读。「GEMINI.md」改读主仓库 `AGENTS.md`。
- 该 worktree 基线早于 P2-09 与 P2-05A/B 合入：**不得改动凭据 / 认证 / `Connection/` 下除 F 卡点名的 `AirTTYTerminalAttachment.swift` 与必要启动撤权接线以外的文件**；合入主线由 Claude 在最后做。
- 不运行 git、不读 `.git`；不 commit；不跑 `test-all.sh`（Claude 跑）；绝不修改系统网络配置；不上传。

## 省额度规则（用户要求，优先于其他习惯）
- 只读与本段相关的文件；`rg -n` 定位后按行号读片段，不通读大文件、不读日志全文；F 卡只读本段对应小节 + §2、§4。
- 不重复读已读文件；不把大段代码或输出贴回对话。
- 测试只跑本段定向用例（`--filter` 精确匹配）；TSan 只在段末对本段定向跑一次。
- 不做范围外重构、改名、格式化；Swift 文件 ≤500 行；报告 1 页。
- 每段结束写报告 `docs/refactor/phase-2-evidence/p2-02b1b-ii-fence-<段>.md` 并**停止**。

## 段
- **F0 · 主代理前置**：F 卡 §4 八项写入 `docs/refactor/cards/P2-02.progress.md`；实现共享 Authority / Permit / 生命周期状态机（§5.1、§5.2）及其单测（§7 A 组）。
- **F1 · 目录事务与存档 Store**（原子代理 A）：§5.3，§7 D 组，及 A 组中属 Store 的用例。
- **F2 · 快照版本、保存调度与结算**（原子代理 B）：§5.6，§7 E 组。
- **F3 · SwiftTerm Q3 渲染撤权**（原子代理 C）：§5.4，§7 C 组；不碰 Kitty 按键、Q2 选区、P2-04 调度。
- **F4 · 实际启动、发布与收口**（主代理）：§5.5，§7 B、F 组，§6 删除清单（`rg` 零命中证明），§8 真实进程 R1–R5，§9.1–9.7（9.8 由 Claude 跑），写 `docs/refactor/cards/P2-02.result.md` 的本卡小节。
