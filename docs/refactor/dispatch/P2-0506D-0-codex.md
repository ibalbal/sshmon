# P2-0506D-0 · Core 会话目录 + 存档 serverID · Codex 实现

先读 `docs/refactor/cards/AGY-CODE-RULES.md`（含第 3 条锁规则），规则全部适用。
- 工作区：`/Users/y/data/ios/sshmon-wt/p2-0506d-0`
- 不运行 git，不读 `.git`，不读凭据。

## 规格
`docs/refactor/cards/P2-0506D.plan.md` 的 §1（裁定 C1–C15）、§3（接口 v2，唯一接口规格）、§4 和 §5（采纳记录）。
产品行为以 `docs/refactor/design/terminal-session-management/terminal-session-management.md` §4 能力矩阵为准，再叠加以下裁定：
- C3：访客会话不提供改名；
- C4：撤销共享只在宿主是本机时提供；
- C5（Q2）：「结束」= 结束进程并删除历史，「忘记」= 只删本机历史，宿主进程保留；
- C6：历史标签只关闭显示；
- C8、C12：已结束、离线状态的判定；
- C14：访客视角；
- C15：直连会话存活时不提供「忘记」。

## 范围（独占）
- `Packages/SSHMonKit/Sources/SSHMonCore/Terminal/`：
  - 新增 `TerminalSessionDirectory*.swift`，单个文件不超过 500 行；
  - 修改 `TerminalCheckpoint.swift`、`TerminalCheckpointTypes.swift`、`TerminalSessionCheckpointScheduler.swift`、`TerminalCheckpointStore.swift`、`TerminalCheckpointPermits.swift`：增加可选字段 `serverID`，新增 `removeAll(accountID:serverID:)`（先作废写入许可，再删除）。
- 对应的 `Packages/SSHMonKit/Tests/**`。
- **不改 `App/**`、SwiftTerm、`mesh/**`。** iOS `TerminalRecoveryPolicyModels` 的迁移和删除由 06D 负责，本卡不动它。但要读懂它，保证 Directory 能覆盖它现在的全部判定；对照结果写进报告。

## 要求
1. `TerminalSessionDirectory.rows` 是纯函数：没有 I/O，没有锁，不执行任何动作。
2. 两种身份键互斥：托管会话用 `(accountID, hostNodeID, ptySessionID)`，直连会话用 `UUID`。同一个托管 PTY，无论处于打开、分离还是只有存档的状态，都只出一行。
3. 用表驱动的单测覆盖能力矩阵的每一格：本机托管 / 对端托管 / 主人看访客 / 访客看自己 / 直连活跃 / 直连已断开 / 未知宿主，分别在 `live`、`ended`、`unknownOffline`、owner 列表缺席、guest 列表缺席、列表返回 `exited` 等状态下的组合，再加上去重、分组、拒绝记录、删除失败。
4. 存档 `serverID` 不得升级 formatVersion，旧存档必须仍可读（读出来为 nil）。做不到就停下来，写进「质询」。
5. `removeAll(accountID:serverID:)` 之后，被作废会话的任何写入都要被拒绝。用测试证明：作废之后，scheduler 到期也写不回来。

## 交付
写 `docs/refactor/cards/P2-0506D-0.result.md`，包括：
- 改动文件；
- 与 `TerminalRecoveryPolicyModels` 的判定对照表；
- 矩阵测试清单；
- RED/GREEN 结果；
- 质询。

运行 `swift test --package-path Packages/SSHMonKit --filter <相关>`。双轨门禁由 Claude 跑。
节省额度：用 grep 定位。
