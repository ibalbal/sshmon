你是 Codex，执行 AirTTY 重构任务 P1-05 的 **5b-r：netd 重启后终端自动续接（Q44）与 5b 审查返工**。

**执行方说明**：本步获准修改 `App/macOS/**`、`App/Tests/**`、`Packages/SSHMonKit/**`、`scripts/test-all.sh`；不得修改 `mesh/**`、`Packages/SwiftTerm/**`、iOS 代码（`App/iOS/**`，5d 处理）和 P1-00 契约文档。
产品尚无正式用户：不兼容旧版本，旧写法直接删除。工作区现在是干净的，没有需要避开的用户文件。

## 先读
1. `AGENTS.md`
2. `docs/refactor/cards/P1-00-interface.md` §10 **Q44**（本卡依据），以及 Q38、Q40、Q41、Q42
3. `docs/refactor/cards/P1-05.md` §0.3 交互表与 5b
4. `docs/refactor/cards/P1-05.progress.md`：「5b（Codex）」与「5b 审查（Claude）」

## 背景（审查发现的问题）
1. **netd 重启后终端不会自动恢复**。`App/macOS/Terminal/Session/TerminalConnectionDriver.swift` 的 `outputTask` 在通道断开后调用 `finishConnection`，要用户手动点「重新连接」，违反 P1-05 的验收要求「kill netd 后自动恢复」。
2. **契约漂移，还有兜底默认值**。`PTYHandle` 私自加了 `queuedInputBytes` 和 `wasTransportInterrupted`，还加了一个默认返回 `false` 的协议扩展。驱动每次写入后都轮询 `queuedInputBytes`，`inputEvents` 也会轮询。
3. **一次性闩锁**。`App/macOS/App/ApplicationDelegate.swift` 的 `AirTTYDaemonSocketReadiness` 在第一次确认后就不再检查 netd；保活逻辑挂在 `UnixSocketTransport.prepare` 钩子上。
4. **吞错**。`TerminalConnectionDriver.reconnectNow()` 用 `try?` 吞掉失败。
5. **续接失败直接结束**。`openTask` 遇到 `sessionNotFound` 时结束会话，而不是新开会话并提示。

## 范围

### A. 契约落地（`Packages/SSHMonKit`，单独一个「接口」提交的内容）
按 Q44 原文实现：
- `AirTTYDaemonLink` 与 `ConnectionEventState.link`（初值 `.down`）。
- `AirTTYConnectionErrorCode.daemonUnavailable` 只在客户端产生：从 wire 解码到它时按协议错误处理。同步更新 `ConnectionInvariantTests` 中错误码数量与可重试集合，并说明这是客户端专用代码。
- `AirTTYPTYInputEvent` 改为 `queued(totalBytes:)`、`flushed(bytes:)`、`discarded(bytes:)`、`queueFull(rejectedBytes:)`。
- 删除 `PTYHandle.queuedInputBytes`、`PTYHandle.wasTransportInterrupted` 及其默认扩展。`FakePTYHandle` 同步修改，不得在 Fake 中保留这两个成员。
- `UnixSocketTransport` 删除 `prepare` 参数与字段。

### B. 客户端（`SSHMonCore/Connection`）
- `ConnectionEventStore`：SSE 断开时发布 `link = .down`，`snapshotEnd` 时随整体替换发布 `.up(epoch)`。`ConnectionClient.init` 即启动 store，删除各处 `if interactive { await events.start() }`。退避仍是现有的 250 ms 到 5 s。
- `AirTTYConnectionHTTP.connectionError`：通道类失败（`AirTTYSocketError` 中除 `timedOut` 外的错误，`unexpectedEOF`）映射为 `daemonUnavailable`，不再映射为 `unreachable`。逐一检查 `timedOut`、`permissionDenied`、`peerUIDMismatch` 应映射为什么，并在结果中说明理由。
- `AirTTYPTYActivity`：
  - 每次入队后发 `.queued(totalBytes:)`；同一会话续接成功、把队列写出时，发 `.flushed(bytes:)`。
  - 可续接的句柄因 `daemonUnavailable` 结束后，进入「等待接手」状态：`write` 继续入队，上限不变，不抛错；直到 `relinquish` 或 `close()`。不论结束前处于哪个 phase 都这样处理（现在只在 `isQueueing` 时保留队列，这是缺口）。
  - 不可续接的句柄结束时丢弃队列，并发 `.discarded`。
- `AirTTYClientPTY.readOutput` 不再记录 `transportInterrupted`，结局只靠错误码在流内送达。

### C. macOS 终端驱动（`TerminalConnectionDriver`）
- **只保留一条打开路径**：首次打开、「立即重连」和自动续接都走它，参数是「接替哪个旧句柄」。
  - 旧句柄有 `ptySessionID`：`detach()` 取 offset，带 resume 打开。
  - 没有 `ptySessionID`，或续接返回 `sessionNotFound`：不带 resume 新开。终端不清屏，写入一行本地提示「原会话已随连接服务重启结束，已打开新会话」，样式沿用现有的本地提示行。
- **自动续接**：`openPTY` 或 `waitExit` 得到 `daemonUnavailable` 时，不调用 `finishConnection`。会话状态进入「连接服务重启中…」，在 `SSHTerminalSession` 的现有状态模型上增加一个明确的状态，不要复用 `reconnecting` 的文案。然后用 `for await state in service.events.updates()` 等到 `link` 为 `.up`，再走上面那条打开路径。不得使用 `Task.sleep`、轮询或次数上限。用户关闭终端时（`close()` / generation 变化），等待立刻结束。
- **队列显示**：`session.queuedInputBytes` 只由 `inputEvents` 更新：`queued` 设为 `totalBytes`，`flushed` 和 `discarded` 归零。删除写入后的读取和 notice 循环里的读取。
- **立即重连**：`reconnectNow()` 的失败通过 `session` 的现有错误展示途径显示（找现有的 banner 或提示状态，不新增 UI 组件）。如果当前是「连接服务重启中」，「立即重连」直接触发一次续接尝试，不调用 `service.reconnectNow`。
- 写入失败仍交给读端统一给出结局（Q41），这一处的 `catch` 保留，注释写明原因。

### D. netd 保活（`App/macOS/App`、`App/macOS/Mesh`）
- 删除 `AirTTYDaemonSocketReadiness`。
- `MeshDaemonController` 增加一个由组装根启动的观察任务，订阅 `connectionService.events.updates()`：`link` 每次**变为** `.down` 时（不是每份 `.down` 状态都调用）调用 `ensureDaemonRunningIfNeeded(silent: true)`。它本身会合并并发请求，不要再加锁或标志。启动时的初值 `.down` 也会触发一次，用它替代原来的首次检查。
- 观察任务的生命周期跟随 `MeshDaemonController`，App 退出（`isShuttingDown`）后不再拉起 netd。
- MAS（`SSHMON_MAS`）分支不建观察任务（5d 换成 cbridge 后进程内服务不会单独崩溃）；不新增 MAS 专用的兜底代码。

### E. `scripts/test-all.sh`
第 62 行的 `swift test` 加上 `--build-system native`（默认构建系统会卡在「Planning deferred tasks」）。

## 测试（新增或改写，不得放宽现有断言）
1. 客户端（`SSHMonCoreTests`，用假 transport 或 socketpair）：
   - SSE 断开时 `link` 变为 `.down`；拿到快照后变为 `.up(epoch)`；不同 epoch 的快照会整体替换状态。
   - PTY 流中途 EOF 且没有终态消息：`waitExit` 抛出 `daemonUnavailable`。连接 socket 失败时，`openPTY` 抛出 `daemonUnavailable`。
   - 可续接句柄在 `connected` 阶段遭遇通道断开后，`write` 入队并发出 `.queued`；随后 `openPTY(resume:)` 得到 `resumed == true` 且 ID 不变，按序写出并发出 `.flushed`；得到新会话则发出 `.discarded`。
   - 64 KiB 上限与 `.queueFull` 在「等待接手」状态同样生效。
2. macOS 驱动（`App/Tests/SSHMonAppTests`，用 `FakeConnectionService`）：
   - 通道断开后，在 `link` 重新 `.up` 之前不会重开；变为 `.up` 后自动续接，输出接续，排队输入写出。
   - 无 `ptySessionID` 或 `sessionNotFound`：自动新开，屏幕出现本地提示行，队列丢弃并提示。
   - 等待期间关闭终端：不再重开，没有残留任务。
   - `reconnectNow` 失败时，错误显示在会话上。
   - 等待期间点「立即重连」，会立即尝试一次续接。
3. netd 保活：`link` 从 `.up` 变为 `.down` 时调用一次 `ensureDaemonRunningIfNeeded`；连续多份 `.down` 不重复调用；`isShuttingDown` 后不调用。
4. **端到端（手工或脚本，证据写进 progress）**：启动 App，打开一个直连 SSH 终端和一个本机终端，`kill -9` netd。记录 launchd 或 ensure 拉起 netd 后两个终端的表现：新开、出现提示行、排队输入被丢弃并提示。如果有可用的 Mesh 对端，再测一次托管会话续接后排队输入被写出。条件不具备的项写明原因。

## 硬性要求
- Swift 文件 ≤500 行；Swift 6 严格并发；不新增依赖。
- 不修改系统网络配置；不 commit；不修改 P1-00 契约文档。如果 Q44 有做不通或不合理的地方，停下来，写进结果的「质询」。
- 新增的任何等待都必须由事件驱动（`events.updates()`、流结束、continuation）；不得出现 `Task.sleep`、固定超时、轮询，以及默认返回值的协议扩展。
- `git grep -n "wasTransportInterrupted\|queuedInputBytes\|AirTTYDaemonSocketReadiness\|prepare:" -- Packages App/macOS` 中只允许出现 `SSHTerminalSession.queuedInputBytes`（UI 状态）及其测试。

## 自查（写进结果）
1. 列出所有 `daemonUnavailable` 的产生点和处理点。
2. 列出 App 侧所有自动重试，以及每处的触发信号。应当只有 SSE 退避和终端续接两处。
3. 还有没有补丁写法（一次性标志、定时等待、吞错、默认返回值、轮询）？
4. 有没有更好的做法？

## 验收
在仓库根目录：
```sh
swift test --disable-sandbox --build-system native --package-path Packages/SSHMonKit --scratch-path .build/spm-sshmonkit
./scripts/check-apple-standards.sh && ./scripts/check-go-file-size.sh
./scripts/test-all.sh
```
已知且不必修复：iOS 构建在 5d 之前链接失败（写明失败的符号）；`check-unwired-hooks.sh` 报 iOS `NewSessionSheet.onConnected`（5d 处理）。macOS App 测试必须全部通过。已知偶发失败：`SFTPUploadResumeTests.testZeroByteUploadAndAlreadyCompleteStagingPromotion`、`AgentDiscoveryTests.testDetectAllRunsParallel…`；如果出现，单独复跑并记录结果。

## 交付
- 在 `docs/refactor/cards/P1-05.progress.md` 末尾追加「5b-r（Codex）」一节，列出改动和删除的文件、符号。
- 日志写到 `docs/refactor/phase-1-evidence/p1-05b-r-test.log`；端到端记录写到 `p1-05b-r-netd-kill.md`。
- 不要写 `P1-05.result.md`（5f 再写）。
