# MAC-restore-control · App 重启后恢复的终端都是只读：控制租约随存档持久化（P1，Grok 执行）

**不要使用任何 MCP 工具、记忆工具、技能或子代理。**命令被拒绝时不要重试，直接继续。开始前先读：
- `/Users/y/data/ios/sshmon/docs/refactor/cards/AGY-CODE-RULES.md`（违反即退回；含数据隔离硬规则）
- `.claude/skills/emil-write-swift/SKILL.md`

工作区：`/Users/y/data/ios/sshmon-wt/mac-restore-control`。只改：
- `Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalCheckpoint*.swift`（**不含** `TerminalCheckpointPermits.swift`、`TerminalCheckpointStore*.swift`、`TerminalCheckpointCatalog.swift`）、`TerminalSessionCheckpointScheduler.swift`、`TerminalSessionCheckpointController.swift`、`TerminalSessionEventHandler.swift`、`TerminalSessionRestoration.swift`、`AirTTYLocalPTYSessionController.swift`、`Connection/AirTTYPTYCloseTracker.swift`，及其测试；
- `App/macOS/Terminal/Session/MacTerminalColdRestoreCoordinator.swift`、`App/macOS/App/AppModel+SessionManagement.swift`、`App/iOS/Stores/TerminalStore+ColdRestore.swift`、`App/iOS/Stores/TerminalStore+Recovery.swift`，及 `App/Tests/**` 中相关测试；
- `docs/refactor/cards/P2-00-interface.md` 第 971 行与第 987 行（只改这两条语义）、`docs/refactor/cards/MAC-restore-control.result.md`。
需要改别的文件才能结构性修复时，停下写质询。不要运行 git，不要读 `.git`。所有命令都在前台运行并等待完成。

## 现象（Claude 在签名版 C 上实测，证据 `docs/refactor/phase-2-evidence/p2-08/e2e-mac.md`「强退复测」）
`kill -9` App 后重开：shell 进程与输出完全连续，但标签显示「正在旁观 · 只读 / 申请控制」，必须手动点才能输入。App 每次重启（崩溃、更新、退出再开）所有恢复的终端都这样。

## 根因（Claude 读代码确认）
- 冷恢复一律 `.observe`、`controlLease: nil`：`MacTerminalColdRestoreCoordinator.swift:305-310`、`322-327`，`AirTTYLocalPTYSessionController.swift:229`，`TerminalSessionRestoration.swift:372`，iOS `TerminalStore+ColdRestore.swift:165`、`TerminalStore+Recovery.swift:55`。来源是 P2-00 契约 `P2-00-interface.md:971`。
- netd 早已支持「带有效租约的续接恢复为控制者」：`mesh/ptyhost/attach_leg.go:78-94`。控制者断开后租约仍有效（`detach.go:13-16` 不清租约）；租约按调用方身份匹配，不绑定进程实例（`close_verdict.go:37-70`）。任何其他设备申请或接管控制都会换发新租约，旧租约自动失效——所以用旧租约续接**不可能抢走别人的控制权**。
- App 进程内重连已经用这条路径：`AirTTYPTYControlState.runningResumeOptions`（`AirTTYPTYCloseTracker.swift:99-127`）。缺的只是：租约只在内存里，存档里没有。

## 契约改动（Claude 定）
`P2-00-interface.md:971` 改为：「冷恢复使用存档中的控制租约：存档记录了本端作为控制者时的租约，则以 `.auto` + 该租约续接——租约仍有效即恢复为控制者，已失效则由 netd 给旁观者；存档没有租约则 `.observe`。冷恢复从不发送 `claim_control`。成功恢复画面、成功附着、恢复控制权仍是三个独立事实。」其余各条（不隐式 `requestControl()` 等）不变。
同时把第 987 行改为：「新取得的 `controlLease` 由 Connection 用于运行中续接，并写入该会话的存档以供冷恢复；不写入布局、日志或其他平台持久化状态。」（存档位于同一 macOS 用户的数据目录，属同一信任域，威胁模型见用户 2026-12-16。）

## 要求
1. `TerminalCheckpoint` 增加可选 `controlLease`，存档输入（`TerminalSessionCheckpointController.CaptureInputs`）带上它：本端确认是 controller 且有非空租约时才写；变为 observer、会话结束时清空。格式版本直接升级，不保留旧格式兼容（项目无已发布用户）。
   - **租约变化本身必须触发存档**：每次续接成功 netd 都会换发新租约（`mesh/ptyhost/attach_leg.go:89-90`），而 `.controlChanged`（`TerminalSessionEventHandler.swift:227-230`）目前不触发存档。没有新输出时再次强退，存档里会是已失效的旧租约。控制状态变化要像输出一样调度存档（走现有 scheduler，不另开写盘路径）。
2. 「由存档得到续接参数」只写一处（SSHMonKit），复用 `runningResumeOptions` 的同一规则；Mac 冷恢复、Mac 会话目录带存档的附着（`AppModel+SessionManagement.swift:219-220`）、iOS 冷恢复全部调用它，删除各处手写的 `.observe, controlLease: nil`。没有存档的手动附着继续 `.observe`。
3. 存档的写入与撤权语义不变（账号切换时存档照旧删除，租约随之消失）。
4. 删除被取代的代码，报告列出删除的符号。

## 测试（确定性，只等事件，不用 sleep；优先真实 netd 进程用例）
- 本端为控制者 → 存档含租约 → 模拟 App 重启（新的 Core 与连接，同一调用方身份）冷恢复 → 角色为 controller，输入写入同一 shell。
- 两次重启之间另一调用方接管了控制 → 冷恢复为 observer，原控制者不被降级。
- 存档时本端为 observer → 存档无租约 → 冷恢复为 observer。
- **连续重启且无新输出**：第一次冷恢复成为 controller 后不产生任何输出，再次模拟重启 → 仍为 controller（证明换发的新租约已写入存档）。
- 会话目录中带存档的「附着」走同一构造点。
- 冷恢复从不发送 `claim_control`（断言发出的帧）。
- 跑修改包的全量 `swift test`；App 定向测试用 `.build/grok-tools/xctest.sh direct -only-testing:...`；收尾 `./scripts/test-all.sh --only app` 与 `--only standards`。

## 不在本卡范围
账号切换后本机租约的身份匹配（`close_verdict.go:66-78` 按 UserID 比较）由账号边界卡处理，本卡不改 Go。

## 报告
`docs/refactor/cards/MAC-restore-control.result.md`：唯一的续接参数构造点；删除的符号；测试命令与 summary；改动文件清单；质询。
