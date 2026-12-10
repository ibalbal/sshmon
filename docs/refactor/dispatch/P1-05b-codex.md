你是 Codex，执行 AirTTY 重构任务 P1-05 的 **5b：macOS 终端与连接生命周期迁移到 `ConnectionService`**。

**执行方说明**：用户于 2026-12-10 把 P1-05 改派给你。本步获准修改 `App/macOS/**`、`App/Tests/**`、`Packages/SSHMonKit/**`；不得修改 `mesh/**`、`Packages/SwiftTerm/**` 和 P1-00 契约文档。
产品尚无正式用户：不兼容旧版本，旧路径直接删除。

**工作区注意**：以下文件有用户自己未提交的改动，**不要修改、不要格式化、不要还原**：
- `App/Tests/SSHMonAppTests/TerminalArchitectureUpgradeTests+PaletteAndSplits.swift`
- `App/Tests/SSHMonAppTests/WorkbenchBrokerAndLocalPTYTests.swift`
- `App/macOS/Resources/Localizable.xcstrings`
- `THIRD_PARTY_NOTICES.md`

如果本步必须改动其中某个文件，停下，在结果中说明原因和需要的改动。

## 先读
1. `AGENTS.md`、`.claude/skills/apple-design/SKILL.md`（涉及界面文字时）
2. `docs/refactor/cards/P1-05.md`：全卡，重点 §0、5b、决策 D1–D6
3. `docs/refactor/cards/P1-00-interface.md` §10 Q36–Q43
4. `docs/refactor/cards/P1-05.progress.md`：5a、5a-r 以及两次审查
5. `docs/refactor/cards/P1-03.result.md`「P1-05 Swift 迁移清单」中终端相关的行
6. 5a 的客户端：`Packages/SSHMonKit/Sources/SSHMonCore/Connection/*`

## 范围

### A. 组装根（macOS 直装）
- 在 App 启动时创建**唯一一个** `ConnectionClient(transport: UnixSocketTransport(...))`，并注入给需要它的模型。整个进程只有这一个实例，也只有一条 SSE。
- MAS 轨道在 5d 接 `CBridgeTransport`。本步用编译条件留出这一处入口，不得在 MAS 轨道里调用旧引擎。MAS 构建必须通过；如果 MAS 的终端在 5d 之前无法工作，在结果中写明。

### B. 终端会话迁移
- `TerminalConnectionDriver{,+InProcess,+Health}.swift`、`SSHTerminalSession+Connection.swift`，以及它们在 `SSHTerminalSession*` 中的调用点，改为只依赖 `ConnectionService`：
  - 用 `openPTY` 打开会话，`PTYHandle` 负责输出、写入、resize、detach、`waitExit`。
  - 状态从 `events`（`ConnectionEventStore.session(_:)`）读取：路由（RTT、实际链路）和 Lifecycle 状态。
  - 重连由 Go 负责（Q42，无上限）；Swift 不得再有自己的重连循环、探活（`probeSSHLiveness` 等）或心跳。
  - 唤醒、睡眠、网络变化统一调用 `notifyEnvironment`。
  - 托管会话（有 `ptySessionID`）的分离与续接：用 `resume` 参数，并按 Q40 把未发送的输入交给新句柄。
- 删除本步迁移后不再被引用的旧代码：
  - `TerminalConnectionDriver+InProcess.swift`、`TerminalConnectionDriver+Health.swift`（或其中旧逻辑）
  - 驱动里的 `attach-pty` 子进程路径、引擎梯子分支
  - 只被这些代码使用的 `NativeSSHTerminalLauncher`、`InProcessSSHTerminalSession` 等

  仍被 5c、5d 的调用方引用的旧代码保留到那一步，并在结果中列出。

### C. 本机终端的范围
- 终端驱动里「目标是本机」的分支（`shouldRouteToLocalPTY` 等）：如果它连的是 netd 的托管 PTY，就迁到 `openPTY`，本机目标由 Go 路由。
- Workbench 的 `LocalPTYSession`、`LocalPTYProcessTransport`、`LocalPTYMasterIO`（App 自己 fork 的本机 PTY）属于 P2-05，**本步不动**。如果发现它与本步迁移的代码有耦合，在结果中说明，并登记 BACKLOG。

### D. 交互状态（不加新视觉，先接通状态）
按 P1-05 §0.3，把以下状态从连接服务接到终端会话模型（`SSHTerminalSession` 的现有状态属性）：
- 重连中：允许输入，输入按 Q40 排队；暴露已等待时长和排队字节数。
- 恢复到新会话时丢弃排队内容：暴露「已丢弃」通知。
- 流内 `error` 终态（Q41），包括拒绝原因（Q36）：终端保留输出、禁用输入，并暴露结构化错误。
- `sessionNotFound`：按「会话已结束」处理。

**界面限制**：
- 复用现有的状态展示，比如现有的标题栏状态和连接提示，把新状态映射过去。
- 新的横幅、排队标记、拒绝弹窗等视觉元素，要在 5e 原型审批之后才做。
- 不得添加未接通的按钮。「立即重连」只有在接到 `reconnectNow` 时才能出现；现有 UI 里已经有对应位置的，可以接上。

新增的用户可见文字，中英文都写进字符串目录。如果因为 `Localizable.xcstrings` 有用户改动而不能修改，就停下说明。

### E. 测试
- 用 `FakeConnectionService` 给终端会话写行为测试：打开、输出、写入、resize、断线重连中排队、续上后发出、新会话丢弃、`error` 终态禁用输入、拒绝原因透出、`sessionNotFound`。
- 迁移或删除测试旧引擎、`attach-pty` 的 App 测试（参考 P1-03.result.md 清单中的 `MeshAppTests+PeerDirect.swift`、`MeshNodeManagementAppTests.swift` 等），不得放宽仍然有效的断言。
- macOS App 测试和 MAS 构建都要跑。

## 硬性要求
- 新代码不得调用任何旧引擎（`NativeSSH*`、`InProcessSSH*`、`SSHInteractiveConnection*`、`sshmon-netd` 子命令）。
- Swift 文件 ≤500 行；macOS SwiftUI 视图文件以 350 行为目标；Swift 6 严格并发。
- 零假按钮：`scripts/check-unwired-hooks.sh` 必须通过。
- 不修改系统网络配置；不 commit；不改契约文档（有疑问写进「质询」）。
- 不得放宽断言；不得用定时等待掩盖时序问题。
- 已知不稳定测试（与本步无关，见 BACKLOG）：`SFTPUploadResumeTests.testZeroByteUploadAndAlreadyCompleteStagingPromotion`、`AgentDiscoveryTests.testDetectAllRunsParallelHandlesEnvNodeShebangAndConfigDirs`。

## 自查（写进结果）
1. 终端路径上还剩哪些 Swift 侧的连接决策、重连、探活或心跳？
2. 还有哪些旧引擎符号仍被引用？由哪一步（5c、5d、5f）负责删除？
3. 有没有更好的做法？

## 验收
```sh
swift test --disable-sandbox --build-system native --package-path Packages/SSHMonKit --scratch-path .build/spm-sshmonkit
./scripts/check-apple-standards.sh && ./scripts/check-unwired-hooks.sh
./scripts/test-all.sh
```
`test-all.sh` 包含 macOS App 测试和 iOS 构建。`swift test` 在默认构建系统下会卡住（见 5a 审查），如果 `test-all.sh` 因此卡住，可以在 `scripts/test-all.sh` 中统一改用 `--build-system native`，并在结果中说明。MAS 构建命令按仓库现有方式执行（参见 `SSHMON_MAS_BUILD`），并写进结果。iOS 在 5d 之前链接失败属于已知情况：写明失败的符号即可，不需要修复。

## 交付
- 在 `docs/refactor/cards/P1-05.progress.md` 末尾追加「5b（Codex）」一节，列出改动和删除的文件。
- 日志写到 `docs/refactor/phase-1-evidence/p1-05b-test.log`。
