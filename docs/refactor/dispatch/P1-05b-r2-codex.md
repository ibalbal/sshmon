你是 Codex，执行 AirTTY 重构任务 P1-05 的 **5b-r2：终端附着循环下沉到 SSHMonCore（Q46）、SSE epoch 响应头与 `daemonRejected`（Q45）**。

**执行方说明**：本步获准修改 `Packages/SSHMonKit/**`、`App/macOS/**`、`App/Tests/**`，以及 Go 侧的 `mesh/connsvc/**`（只限 `/v1/conn/events` 响应头及其测试）。不得修改 `Packages/SwiftTerm/**`、iOS 代码（`App/iOS/**`，5d 处理）和 P1-00 契约文档。
产品尚无正式用户：不兼容旧版本，旧写法直接删除。工作区是干净的（HEAD = 5b-r 的提交）。

## 先读
1. `AGENTS.md`
2. `docs/refactor/cards/P1-00-interface.md` §10 **Q45、Q46**（本卡依据），以及 Q38、Q40、Q41、Q44
3. `docs/refactor/cards/P1-05.progress.md` 中的「5b-r（Codex）」和「5b-r 审查（Claude）」两节

## 背景（5b-r 审查发现的问题）
1. `App/macOS/Terminal/Session/TerminalConnectionDriver.swift` 里的续接逻辑与平台无关，却依赖驱动上的共享可变状态：`daemonLink`、`readyVersion`、`openSignals`、`failedReadyVersion` 和 `lastAttemptedVersion`。`outputTask` 还会重新进入 `startOpening`。5d 的 iOS 驱动要与它同构，继续这样写会复制出两份。
2. `AirTTYSSEReader.next(keepalive:)` 与 `ConnectionEventStore.receivedKeepalive` 把 SSE 注释当作「链路已恢复」的信号。
3. `permissionDenied`、`peerUIDMismatch` 被映射为 `daemonUnavailable`，终端会一直停在「连接服务重启中…」。
4. `MeshDaemonController.startObservingDaemonLink` 中，ensure 失败后没有任何提示；同一处的 `continue` 还会跳过首次的 `refreshAfterBootstrap`。
5. 「连接服务重启中」状态下，按钮的 help 文案没有说明点击会做什么。

## 范围

### A. Go（`mesh/connsvc`，单独提交）
- `handleEvents` 在 `WriteHeader(200)` 之前设置 `AirTTY-Event-Epoch: <s.events.epoch>`。
- 加测试：首次连接、同 epoch 续接、epoch 不同，三种情况都带这个头，且值与事件 id 中的 epoch 一致。
- 运行 `cd mesh && go vet ./... && go test ./connsvc/...`。

### B. SSHMonCore 契约与客户端
- 新增 `AirTTYConnectionErrorCode.daemonRejected`：客户端专用，不可重试，`stage: .channel`，与 `daemonUnavailable` 一样在 wire 解码时拒收。`AirTTYConnectionHTTP.connectionError` 中，`permissionDenied`、`peerUIDMismatch`、`invalidSocketPath` 映射为它，并分别保留诊断消息。同步更新 `ConnectionInvariantTests`。
- SSE：`AirTTYConnectionHTTP.events` 的 `connected` 回调读取 `AirTTY-Event-Epoch`，缺失时按协议错误处理。`ConnectionEventStore`：如果本地游标的 epoch 与响应头相同，在 200 时立即发布 `.up(epoch)`；否则等 `snapshotEnd`。
- 删除 `AirTTYSSEReader.next(keepalive:)` 参数、`receivedKeepalive`，以及 `events(... keepalive:)` 回调。注释行一律忽略。
- **Q46 `AirTTYTerminalAttachment`**（新文件，放在 `SSHMonCore/Connection/`，按 Q46 原文实现，公开 API 的名字与形状照抄）：
  - 只有一个结构化任务。每轮先订阅 `service.events.updates()`，再 `openPTY`，所以「失败之后的下一次 `.up`」会留在迭代器的缓冲中，不需要版本计数器。
  - 规则：
    - 结局为 `daemonUnavailable`：先发 `.daemonRestarting`，再等 `link` 由非 `.up` 变为 `.up`。迭代器中已缓冲的这次转换也算数；仍是旧的 `.up` 时继续等。然后以旧句柄为前任重开。
    - 有 `ptySessionID`：`detach()` 取 offset 后带 resume 打开。
    - 没有 `ptySessionID`，或续接返回 `sessionNotFound`：不带 resume 新开，`attached.replacedSession = true`。
    - 其他错误或正常退出：发 `.ended`，然后结束流。
  - `reconnectNow()` 与链路信号合并到同一个输入流里，不要再加另一套 continuation 状态。等待期间调用会立即尝试一次打开。尝试失败时：`daemonUnavailable` 发 `.reconnectFailed` 后继续等待；其他错误照常结束。
  - `resize` 记住最新尺寸，重开时使用。`write` 与 `resize` 总是转发给当前句柄，等待期间也一样，Q44 的排队规则由句柄自身负责。
  - `close()` 与 `detach()` 会立即结束等待，不留下残留任务。
  - 不得出现 `Task.sleep`、轮询、计数器或一次性标志。
- 把 5b-r 驱动测试中与平台无关的用例移到 `SSHMonCoreTests` 中，针对 `AirTTYTerminalAttachment` 来写（用 `FakeConnectionService`）。至少覆盖：
  1. 托管会话：通道断开 → 等待 → `.up` 后续接，输出接上，排队输入写出。
  2. 无 `ptySessionID` 或 `sessionNotFound`：新开，`replacedSession` 为真，队列丢弃并通知。
  3. 失败时链路仍是旧的 `.up`：不重开，直到出现新的 `.up`。
  4. 失败与 `.up` 竞态：`.up` 在失败之前、订阅之后到达，不会漏掉。
  5. 等待期间调用 `reconnectNow`：立即尝试一次。
  6. 非等待状态下调用 `reconnectNow` 失败：发 `.reconnectFailed`，会话不结束。
  7. 等待期间 `close`：流结束，不再重开。
  8. `daemonRejected`：直接 `.ended`。

### C. macOS 驱动
- `TerminalConnectionDriver` 改为只持有一个 `AirTTYTerminalAttachment`，消费它的 `events`，再渲染到 `SSHTerminalSession`：
  - `attached`：设置 `connected`、路由、输入可用；`replacedSession` 时调用 `reportReplacementShell()`。
  - `daemonRestarting`：调用 `beginDaemonRestart()`。
  - `input`：调用 `applyInputNotice`。
  - `reconnectFailed`：调用 `reportReconnectFailure`。
  - `ended`：调用 `finishConnection`。
  - 继续按 `attached.sessionID` 观察 SSHCore 的会话状态（现有的 `stateTask`）。
- 删除驱动中的 `daemonLink`、`readyVersion`、`openSignals`、`OpenSignal`、`Opening`、`startOpening`、`observeDaemonLink`、`failedReadyVersion`、`lastAttemptedVersion`。驱动不再持有 `PTYHandle`，`SSHTerminalSession` 中对 `connectionDriver.handle` 的使用改为读取 `attached` 信息。
- `SSHTerminalSession.currentPTYSize` 只在首次打开时使用，之后的尺寸由 `resize` 传递。
- `TerminalConnectionActionButton`：`.daemonRestarting` 时 help 文案改为「连接服务重启中 · 点击关闭终端」，并加入 `Localizable.xcstrings`。
- 驱动测试改为验证渲染：每种事件都映射到对应的会话状态，并保留 5b-r 中的 `reconnectNow` 与关闭用例。`AirTTYNetdKillTests` 适配新 API 后保持通过。

### D. `MeshDaemonController`
- ensure 失败时，通过控制器现有的守护进程状态和错误展示途径报告失败（查找现有的 status 或错误字段，不新增 UI 组件）。下一次进入 `.down` 时照常再试。
- `refreshAfterBootstrap` 改为：每次 `link` 进入**新 epoch** 的 `.up` 时执行一次。首次连上也算新 epoch。删除 `initial` 判断，以及跳过刷新的 `continue`。
- 测试：ensure 失败时报告；新 epoch 的 `.up` 触发刷新，同一 epoch 重复 `.up` 不触发。

## 硬性要求
- Swift 文件 ≤500 行；Swift 6 严格并发；不新增依赖。
- 不修改系统网络配置；不 commit；不修改 P1-00。Q45 或 Q46 有做不通的地方，就停下来，写进结果的「质询」。
- 新增的等待一律由事件驱动，不得有 `Task.sleep`、固定超时、轮询，也不得有默认返回值的协议扩展。
- 以下扫描在 `App/macOS` 与 `Packages` 中必须无命中：`git grep -n "readyVersion\|openSignals\|receivedKeepalive\|keepalive:\|failedReadyVersion" -- Packages App/macOS`。

## 自查（写进结果）
1. 列出 `daemonUnavailable` 与 `daemonRejected` 的全部产生点和处理点。
2. `AirTTYTerminalAttachment` 的状态有哪些，各自的转换由什么触发。
3. 还有没有补丁写法？
4. iOS 驱动（5d）接入它还缺什么？

## 验收
在仓库根目录：
```sh
cd mesh && go vet ./... && go test ./... && cd ..
swift test --disable-sandbox --build-system native --package-path Packages/SSHMonKit --scratch-path .build/spm-sshmonkit
./scripts/check-apple-standards.sh && ./scripts/check-go-file-size.sh
./scripts/test-all.sh
```
- 已知可以不修：iOS 构建在 5d 之前失败；`check-unwired-hooks.sh` 报 iOS `NewSessionSheet.onConnected`。
- macOS App 测试必须全部通过。
- 用 `AIRTTY_NETD_KILL_FIXTURE_DIR` 跑一次 `AirTTYNetdKillTests`，复现方法见 `docs/refactor/phase-1-evidence/p1-05b-r-netd-kill.md`。
- 已知偶发失败：`SFTPUploadResumeTests.testZeroByteUpload…`、`AgentDiscoveryTests.testDetectAllRunsParallel…`。如果出现，单独复跑并记录。

## 交付
- 在 `docs/refactor/cards/P1-05.progress.md` 末尾追加「5b-r2（Codex）」一节，列出改动和删除的文件、符号。
- 日志写到 `docs/refactor/phase-1-evidence/p1-05b-r2-test.log`，端到端结果写到 `p1-05b-r2-netd-kill.md`。
