# P2-02b-2 B 段重新规划 · 对照（Codex，只读）

卡 `docs/refactor/dispatch/P2-02b2-agy.md`（1419 行）写于 2b-1b-ii 与 Q1–Q4 合入之前。主线现已合入（主仓库 `refactor/p1-03` 当前代码即为准）：
- 2b-1b-ii：统一存档授权（`TerminalCheckpointAuthority` 等）、SwiftTerm 渲染撤权（`TerminalRenderAccess`）；
- Q1–Q4：显式写入令牌、`claimControl` 连接层、锚定选区、提示基线；
- P2-09：契约 v2 认证。
A 段（SwiftTerm 按键编码）在 worktree `/Users/y/data/ios/sshmon-wt/p2-02b2`（agy 完成，未合入），报告见该 worktree `docs/refactor/phase-2-evidence/p2-02b2-a-*`。

请对照卡 §1 八项及 §3–§11、§12 删除清单、§13 R1–R9，逐条判定：
- **已完成**：给主线实现位置或测试名（一处）。
- **已过时**：所依赖的机制已被上述合入替换（说明替换成什么，卡文需改写的要点一句）。
- **仍需做**：缺什么、规模（小 / 中 / 大）、主要文件。

最后给出拆分建议：
- **B1 输入**（按键 Core 接线、控制权 Core 申请与平台接线、指定会话投递、输入自动跟随）；
- **B2 显示**（OSC 9;4 进度、搜索导航、引擎配置、语义 / 命令完成 / 端口）；
每张给目标、文件归属（两卡不重叠）、依赖关系、验收命令；并说明 A 段 worktree 合入主线时可能冲突的文件。

只读；不运行 git、不读 `.git`、不改文件、不跑测试。省额度（用户要求）：`rg -n` 定位后读片段，不通读大文件；输出表格，2 页内，中文。
