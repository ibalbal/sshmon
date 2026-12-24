# ACCOUNT-2 · Mac 切号：只封存账号的东西，本机工作连续（P1，Grok 执行，在 ACCOUNT-1 与 MAC-restore-control 合入后开工）

**不要使用任何 MCP 工具、记忆工具、技能或子代理。**命令被拒绝时不要重试，直接继续。开始前先读：
- `/Users/y/data/ios/sshmon/docs/refactor/cards/AGY-CODE-RULES.md`（违反即退回）
- `.claude/skills/emil-write-swift/SKILL.md`
- `docs/refactor/cards/ACCOUNT-1.md` 的「产品规则」一节（本卡与之一致）

工作区：`/Users/y/data/ios/sshmon-wt/account-2`。只改 `App/macOS/**`、`App/Tests/SSHMonAppTests/**`、`Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalCheckpointPermits.swift`、`TerminalCheckpointStore*.swift`、`TerminalCheckpointCatalog.swift`、`TerminalSessionDirectory.swift` 及其测试，以及 `docs/refactor/cards/ACCOUNT-2.result.md`。需要改别的文件才能结构性修复时，停下写质询。不要运行 git，不要读 `.git`。所有命令都在前台运行并等待完成。

## 产品行为（验收以此为准）
1. 用户在 Mac 上切换 Mesh 账号 A→B、或登出：
   - **本机标签、分屏、焦点、可写状态原样保留**，shell 不中断，本机 AI 代理的内联审批照常显示、照常可批（未登录时也可批）。
   - A 的账号数据立即从界面消失：A 同步来的主机（含 Mesh 对端主机）、A 期间经 Mesh 打开的会话标签（ACCOUNT-1 已在 netd 终止它们）、A 的这些会话的存档。
2. App 重启后：本机标签照常恢复（无论是否登录）；A 的账号数据仍不可见。
3. 再切回 A：本机标签不重复、不丢；A 的同步主机重新同步回来。

## 已核实的缺陷
- `AppModel+TerminalColdRestore.swift:345-375` 切号时清空全部本机标签、会话注册表与选中状态；`LocalPTYSession.swift:352-355` 解绑并 detach。
- `AppModel+TerminalColdRestore.swift:258-298` 把本机标签写进**账号**布局，`379-394` 撤权时连同删除；未登录时（`activeAccountID == nil`）根本不保存布局。
- 存档按 `CheckpointLogin`（`TerminalCheckpointPermits.swift:65-69`）整体撤销，本机会话的存档随之删除。
- `TerminalSessionDirectory.swift:17-23` 用**当前账号**构造 `hosted` 键，本机会话换账号后身份改变。
- `AppModel+MeshServerSync.swift:225-254` 未登录时直接返回，只有信令连上后才清理消失的对端主机；登出或 B 未连通期间 A 的主机仍在 `model.servers`（`ServerFleetWorkspaceView.swift:35-59`）。
- 分支 `refactor/account-seal-approvals`（审批封存 + 账号代次）作废，不合入；本卡不得重新引入审批封存。

## 要求（结构性：资源按归属分两个所有者）
1. **两个作用域**：本机作用域（machine）与账号作用域（account = 一次登录）。每类持久资源只属于一个作用域：
   | 资源 | 作用域 |
   | --- | --- |
   | 本机 shell 标签、分屏、焦点、其存档与布局 | machine |
   | 经 Mesh 的会话标签及其存档 | account |
   | 同步来的主机 / Mesh 对端主机 | account |
   | 本机代理审批（来自 netd broker） | machine（App 不封存，按 netd 为准） |
2. **切号 = 关闭 account 作用域**：同步地从界面移除 account 资源，异步删除其存档与布局；machine 作用域不动。不要在调用点逐个判断，由作用域所有者统一执行。
3. 存档与布局：machine 作用域的存档和布局不随登录撤销，未登录时也保存与恢复；account 作用域的保持现有撤权语义（含 `staleWrite` 保护）。会话目录的键：machine 会话不含账号。
4. 同步主机：切号时同步移除 A 的同步主机，不等待下一次信令同步。
5. 删除被取代的代码，报告列出删除的符号。

## 测试（确定性）
- 本机标签存活：开两个本机标签（其一分屏），切号 A→B：标签、分屏、选中、`canWrite` 不变，shell PID 不变，输入仍写入正确分屏。
- 登出后本机标签仍可用，App 重启后本机标签恢复；A 的 Mesh 会话标签、同步主机在切号后与重启后都不可见。
- 本机代理审批：切号前后 `pendingApprovals` 都来自 broker，未登录时批准成功写回 broker。
- A→B→A：本机标签不重复；A 的账号存档已删除不复活。
- 修改的 SSHMonKit 包跑全量 `swift test`；App：`.build/grok-tools/xctest.sh direct -only-testing:...` 定向，收尾 `./scripts/test-all.sh --only app` 与 `--only standards`。

## 报告
`docs/refactor/cards/ACCOUNT-2.result.md`：两个作用域的所有者是谁；资源归属表与实现位置；删除的符号；测试命令与 summary；改动文件清单；质询。
