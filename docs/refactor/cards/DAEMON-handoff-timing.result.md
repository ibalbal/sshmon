# DAEMON-handoff-timing

## 卡片方案 / 我的方案 / 理由

卡片方案：用例 2 给 mock 加 kickstart 事件流，测试先等该事件再断言 `runMode`，并改掉 `App/Tests` 里所有「`waitForAirTTYTerminalState` 的条件读不可观察 mock」的同类等待。用例 1 先用可控事件复现 76 之后第一次 `ensure` 失败；若升级重启的第一次尝试在结构上注定失败，就在启动新子进程处等到旧进程退出、锁释放后再启动。不在退避表或 `scheduleDaemonRecovery` 给 76 开特例，不加 sleep 或重试次数。

我的方案：用例 2 按卡片做。用例 1 的第一次失败来自测试替身，产品启动路径保持原样。假 netd 原先在公共路径上 `bind` 之后才 `listen`。就绪检查把目录项出现当成「已经在监听」，只探测一次；`connect` 得到拒绝后这次 `ensure` 失败，`step` 变成 1，记下 1 秒。真实 netd 是先 `listen` 再 `rename` 到公共路径。假 netd 改成同一顺序，并用 fifo 把 `rename` 停住，证明公共路径还不存在时第一次 `ensure` 不记退避。

理由：发布顺序的所有者是 `publishControlSocket`。测试替身跟它用同一种发布，76 的「路径出现即可连接」在假进程上与真进程一致。在产品里加第二次探测会把真的连接拒绝藏进空转，也违反卡片「不加 sleep、不加重试次数」。

代价：只改测试夹具和用例。产品的恢复、就绪探测、连接观察都没有动。

## 用例 1 · `testWithAppRelaunchesAChildThatExited76AtOnce`

根因：假 netd 把公共套接字路径在 `listen` 之前就放进目录。`waitForDaemonReadiness` 等到该路径出现后只调用一次 `probeDaemonStatus`（`App/macOS/Mesh/MeshDaemonController+DaemonReadiness.swift:73-86`，注释在 82 行：netd 在监听并收紧权限之后才发布套接字）。这一次探测失败，`scheduleDaemonRecovery` 把 `step` 加 1（`App/macOS/Mesh/MeshDaemonController+NetdLifecycle.swift:121-127`）。表的第 0 步是 `.zero`，第 1 步是 `.seconds(1)`（同文件 14 行）。76 走的是 `observeExit` → `scheduleDaemonRecovery(from: 0)`（348-356 行），所以记下来的就是这 1 秒。

RED（当前代码上、改发布顺序之前）：假 netd 先 `IO::Socket::UNIX` 绑到公共路径，停在 gate 上，然后才 `listen`。用例 `testWithAppRelaunchAfter76DoesNotBackOffWhileTheSocketIsBoundButNotListening` 在 0.754 秒失败：

```
MacDaemonLifecycleTests+Process.swift:125
XCTAssertEqual failed: ("[1.0 seconds]") is not equal to ("[]") - 76 waits for no backoff step
```

日志：`/tmp/airtty-app.06s7El/xcodebuild.log`（2026-12-24 13:00:45，`** TEST FAILED **`）。失败点是退避断言。它前面的 `lockIsFree()`、`waitUntilParked()`、以及横幅 / `lifecycleNotice` 等待都已经通过，否则失败会落在更早的断言上。

核对过的其他可能：

- 退出事件到达时状态目录锁已经空闲。`SpawnedDaemonHandle.recordExit` 在锁内 `waitpid` 之后才把退出交给等待者（`App/macOS/Mesh/SpawnedDaemonHandle.swift:84-106`）。内核在进程退出时放下 `flock`，`waitpid` 返回时锁已释放。RED 的 `lockIsFree()` 在记下 1 秒之前为真。
- 真实 netd 更早放锁：`Close` 的最后一个 `defer` 才 `stateLock.Release()`（`mesh/netd/daemon.go:417-420`），`main` 在 `Close` 返回之后才返回 `ErrBinaryReplaced`（`mesh/netd/cmd/sshmon-netd/main.go:199-203`），进程随后以 76 退出（`daemonExitCode`，250-255 行）。
- `spawnedDaemon` 只在退出事件之后清空（`observeExit` 351-353 行）。清空时子进程已经被 `waitpid` 收走。
- 这两个用例没有 `startObservingDaemonLink`。连接断开与子进程退出抢先不在这两次失败里。`scheduleDaemonRecovery` 的两个调用方仍是既有 P2，本卡没有改。
- 真实发布没有「路径已出现但还没 listen」的窗口：`publishControlSocket` 在临时名上 `Listen`、`chmod 0600`，然后 `Rename` 到公共路径（`mesh/netd/control_unix.go:56-77`）。

结论：产品的第一次 76 重启在结构上可以成功。失败窗口属于假 netd 的发布顺序。

GREEN：`AirTTYFakeNetd.serve` 在私有名 `.c$$` 上 `listen`，gate 文件存在时写 `parked` 并停住，然后 `rename` 到公共路径（`App/Tests/SSHMonAppTests/TestSupport/AirTTYNetdLifecycleTestSupport.swift:235-255`）。没有 gate 文件时直接 `rename`，原用例的竞态窗口随之消失。`testWithAppRelaunchAfter76WaitsUntilTheSocketIsPublished`（`MacDaemonLifecycleTests+Process.swift:107-136`）在停住期间断言公共路径不存在（`AirTTYControlSocketIdentity` 为 nil）、继任子进程已启动、没有错误横幅、`pauses == []`，然后 `release`，再断言仍然没有退避且第二次启动已应答。

## 用例 2 · `testChildWithSessionsStaysUntilIdleThenLaunchdTakesOver`

根因：`waitForAirTTYTerminalState` 只在 `withObservationTracking` 读到的状态变化时唤醒（`Packages/SSHMonKit/Sources/SSHMonTestSupport/AirTTYTestWait.swift:115-119`）。`performEnsureDaemonRunningIfNeeded` 先写 `runMode = mode`，再 `return await ensureManagedDaemon`（`MeshDaemonController+NetdLifecycle.swift:41-44`）。`ensureManagedDaemon` 才调用 `launchAgentController.start()`（227 行），`start()` 即 `kickstart(restarting: false)`（`App/macOS/Mesh/DaemonLaunchAgentController.swift:173-174`，187-189 行落到 mock）。`runMode` 是 `@Observable`。`agent.kickstarts` 是 `NSLock` 加数组（`AirTTYNetdLifecycleTestSupport.swift:55`），观察不到。`runMode` 已经是 `.managed` 而 kickstart 还没记上时，条件为假并重新武装；kickstart 之后没有新的可观察变化，等待停在 90 秒。

改法：`kickstartEvents()` 与请求日志共用一把锁（59-70 行，`kickstart` 106-112 行）。订阅者要么在日志里看到已有 kickstart，要么收到之后的 `yield`。`yield` 和 `finish` 都在锁外。用例在空闲切换之前订阅（`MacDaemonLifecycleTests+Process.swift:259`），空闲退出后 `nextAirTTYTestEvent` 等到 kickstart（281-284 行），再断言 `runMode == .managed` 且 `kickstarts == [false]`。

同类扫描：`App/Tests` 里 `waitForAirTTYTerminalState` 的条件，读不可观察 mock 的只有这一处 `agent.kickstarts`，已经改成事件流。其余 `agent.kickstarts` / `pauses.pauses` 都是等待返回之后的 `XCTAssertEqual`。`TestInMemoryClipboard` 是 `@Observable`（`MacTerminalInputTestSupport.swift:14-17`），`TerminalCoreEmulationTests.swift:81` 的 `clipboard.writeCount` 能被观察，留着。`AirTTYDaemonStatusTests.swift:199` 的 `observed.recordedStatusTimeouts.count` 是交给 `verifyAirTTYDaemonStatusRefresh` 的 `statusReadCount` 计数，在等待之外读取，留着。

## 符号

新增：

- `AirTTYMockLaunchAgentService.kickstartEvents()`、`kickstartWaiters`
- `AirTTYFakeNetd.holdNextSocketPublication()`、`publicationGate`、`publicationParked`
- `AirTTYSocketPublicationHold`（`waitUntilParked`、`release`）
- `testWithAppRelaunchAfter76WaitsUntilTheSocketIsPublished`

改了签名或函数体、调用方已全部迁到新发布顺序：

- `AirTTYFakeNetd.serve(lock:socket:control:gate:parked:)`，唯一调用在同文件 `init` 的脚本字符串（200 行）
- `kickstart(restarting:)` 的函数体：锁内记下请求并复制等待者，锁外 `yield`
- `deinit`：锁内取走等待者，锁外 `finish`
- `testChildWithSessionsStaysUntilIdleThenLaunchdTakesOver` 的等待

删除：无。RED 专用方法名 `testWithAppRelaunchAfter76DoesNotBackOffWhileTheSocketIsBoundButNotListening` 只存在于当时的工作副本，当前树零命中：

```
grep -n testWithAppRelaunchAfter76DoesNotBackOffWhileTheSocketIsBoundButNotListening App Packages
```

（本机没有 `rg`。仓库内无匹配。）

产品符号未改：`scheduleDaemonRecovery`、`recoveryBackoff`、`waitForDaemonReadiness`、`observeExit`、`startObservingDaemonLink`。

## 锁体

新增或改过的锁都是 `AirTTYMockLaunchAgentService.lock`（`NSLock`）。锁内只读写自身的等待者表和请求日志。

| 位置 | 锁内 | 锁外 |
| --- | --- | --- |
| `deinit` 45-50 行 | 复制 `kickstartWaiters` 并 `removeAll` | `waiter.finish()` |
| `kickstartEvents` 62-65 行 | 登记等待者，返回已有 `kickstartRequests` | 对已有记录 `yield`（69 行） |
| `onTermination` 67 行 | 按 id 删等待者 | 无 |
| `kickstart` 106-109 行 | `calls += 1`，追加请求，复制等待者与 `kickstartError` | `yield`，然后按错误 `throw`（111-112 行） |

`AirTTYSocketPublicationHold.release` 忽略 `Darwin.write` 的返回值。它从 `addTeardownBlock` 调用，闭包不抛错。写入失败时公共路径不会出现，后续断言（路径仍为 nil，或就绪等待超时）会失败，不会把失败记成通过。

## RED / GREEN

RED：

```
/Users/y/data/ios/sshmon/.build/grok-tools/xctest.sh direct -only-testing:SSHMonAppTests/MacDaemonLifecycleTests/testWithAppRelaunchAfter76DoesNotBackOffWhileTheSocketIsBoundButNotListening
```

结果：`xctest rc` 非 0，日志 `/tmp/airtty-app.06s7El/xcodebuild.log`。1 个测试失败，0.754 秒，`pauses == [1.0 seconds]`。

GREEN（发布顺序改完后的三个用例一次）：

```
/Users/y/data/ios/sshmon/.build/grok-tools/xctest.sh direct \
  -only-testing:SSHMonAppTests/MacDaemonLifecycleTests/testWithAppRelaunchAfter76WaitsUntilTheSocketIsPublished \
  -only-testing:SSHMonAppTests/MacDaemonLifecycleTests/testWithAppRelaunchesAChildThatExited76AtOnce \
  -only-testing:SSHMonAppTests/MacDaemonLifecycleTests/testChildWithSessionsStaysUntilIdleThenLaunchdTakesOver
```

结果：`xctest rc=0`，日志 `/tmp/airtty-app.qCQQES/xcodebuild.log`（2026-12-24 13:02:10）。Executed 3 tests, 0 failures, 1.488 秒，`** TEST SUCCEEDED **`。

## 两个原用例各 20 次

xcodebuild 把重复的 `-only-testing` 当成过滤器。一次命令里把同一个参数写 20 遍，仍然是 Executed 2 tests。20 次是 20 次独立的 `xctest.sh`，每次都是：

```
/Users/y/data/ios/sshmon/.build/grok-tools/xctest.sh direct \
  -only-testing:SSHMonAppTests/MacDaemonLifecycleTests/testWithAppRelaunchesAChildThatExited76AtOnce \
  -only-testing:SSHMonAppTests/MacDaemonLifecycleTests/testChildWithSessionsStaysUntilIdleThenLaunchdTakesOver
```

第 14–20 次由 `python3 /tmp/repeat-handoff-xctest.py` 逐次调用上面同一条命令（工作区 `/Users/y/data/ios/sshmon-wt/daemon-timing`）。每次都是 `xctest rc=0`，Executed 2 tests, 0 failures，`** TEST SUCCEEDED **`。

| # | 时间 | 日志 |
| --- | --- | --- |
| 1 | 13:05:47 | `/tmp/airtty-app.gOjE1Y/xcodebuild.log` |
| 2 | 13:06:31 | `/tmp/airtty-app.6lpQur/xcodebuild.log` |
| 3 | 13:06:52 | `/tmp/airtty-app.OgOwkp/xcodebuild.log` |
| 4 | 13:07:07 | `/tmp/airtty-app.AnCTdK/xcodebuild.log` |
| 5 | 13:07:20 | `/tmp/airtty-app.4FJiCn/xcodebuild.log` |
| 6 | 13:07:31 | `/tmp/airtty-app.Q02X5R/xcodebuild.log` |
| 7 | 13:07:41 | `/tmp/airtty-app.zNHSN8/xcodebuild.log` |
| 8 | 13:07:51 | `/tmp/airtty-app.zc5GKi/xcodebuild.log` |
| 9 | 13:08:00 | `/tmp/airtty-app.5ZWIiv/xcodebuild.log` |
| 10 | 13:08:10 | `/tmp/airtty-app.ACfxm3/xcodebuild.log` |
| 11 | 13:08:19 | `/tmp/airtty-app.4yzA9u/xcodebuild.log` |
| 12 | 13:08:29 | `/tmp/airtty-app.tiMOiP/xcodebuild.log` |
| 13 | 13:08:39 | `/tmp/airtty-app.720ue7/xcodebuild.log` |
| 14 | 13:09:16 | `/tmp/airtty-app.l98VtU/xcodebuild.log` |
| 15 | 13:09:22 | `/tmp/airtty-app.Bxa1dA/xcodebuild.log` |
| 16 | 13:09:28 | `/tmp/airtty-app.ok5Mmg/xcodebuild.log` |
| 17 | 13:09:34 | `/tmp/airtty-app.QPeMcY/xcodebuild.log` |
| 18 | 13:09:40 | `/tmp/airtty-app.sBTZL6/xcodebuild.log` |
| 19 | 13:09:46 | `/tmp/airtty-app.PQa4QA/xcodebuild.log` |
| 20 | 13:09:52 | `/tmp/airtty-app.tJSWH9/xcodebuild.log` |

第 1 次同时把每个 `-only-testing` 写了 20 遍，xcodebuild 仍只执行每个用例一次。上表这一次计入 20 次里的 1 次。

## 门禁

`./scripts/test-all.sh --only app`

- 目录：`.build/test-all/20261224-131026-38843/summary.txt`
- 结论：`PARTIAL`（脚本对任何 `--only` 都标 PARTIAL），退出码 0
- `netd-fixture` PASS（15 秒），`macos-app` PASS（3 分 19 秒，601 passed, 0 failed, 0 skipped），`required-tests` PASS
- 本卡三个用例都在这次 macos-app 里通过：`testChildWithSessionsStaysUntilIdleThenLaunchdTakesOver` 0.503 秒，`testWithAppRelaunchAfter76WaitsUntilTheSocketIsPublished` 0.462 秒，`testWithAppRelaunchesAChildThatExited76AtOnce` 0.476 秒（`logs/macos-app.log`）

`./scripts/test-all.sh --only standards`

- 目录：`.build/test-all/20261224-131408-41565/summary.txt`
- 结论：`PARTIAL`，退出码 0
- `apple-standards`、`data-isolation`、`unwired-hooks`、`go-file-size` 全部 PASS（10 秒）

全量不带 `--only` 的 `PASS` 本卡没有要求。脚本不会把 `--only` 记成 `PASS`。

## 改动文件

- `App/Tests/SSHMonAppTests/TestSupport/AirTTYNetdLifecycleTestSupport.swift`（416 行）
- `App/Tests/SSHMonAppTests/MacDaemonLifecycleTests+Process.swift`（376 行）

两份都低于 500 行。`App/macOS/Mesh/MeshDaemonController+NetdLifecycle.swift` 仍是 385 行，未改。

## 自查（AGY-CODE-RULES §2）

- 绕过所有权：无关联对象、进程级单例、全局注册表、反射、swizzle。kickstart 日志和等待者在同一个 mock 里。
- 豁免与特例：产品代码没有为 76 加分支、布尔参数或 `isTesting`。假 netd 的 gate 只在测试调用 `holdNextSocketPublication()` 时存在，普通启动没有这个文件，直接 `rename`。
- 事后对账：无 `didSet` 回写、无第二份状态对账。
- 可选依赖加回退：无新旧两条发布路径。`serve` 只有「listen 再 rename」这一条。
- 吞错：产品路径没有新的 `try?` 或空 `catch`。`release()` 忽略 `write` 返回值，见上面的锁体说明。
- 暂态拼凑：发布停住是一个 fifo 字节，不是多个标志拼出来的中间态。
- 测试补丁：没有 `sleep`、没有 `Task.yield()` 凑顺序。顺序由退出事件、`parked` 字节和可观察的 `spawnedDaemon` 决定。原断言 `pauses == []` 还在。

## 质询 / 未完成项

- 未改产品代码。连接断开与子进程退出抢先仍是两处 `scheduleDaemonRecovery`，卡片写明不在范围内，`docs/refactor/BACKLOG.md` 已有记录。
- 诊断目录 `/Users/y/data/ios/sshmon-wt/p2-07-wire/.build/test-all/` 不存在，门禁原文没有打开。
- 未提交。
- `--only` 的结论按脚本定义是 `PARTIAL`。所选步骤全部通过。

## 返工 1

Codex REJECT 里 Claude 采纳的 5 条都在测试侧。产品代码没有改。没有提交。

`AirTTYSocketPublicationHold` 从夹具文件拆出，两份都低于 500 行：`AirTTYNetdLifecycleTestSupport.swift` 407 行，`AirTTYSocketPublicationHold.swift` 118 行，`MacDaemonLifecycleTests+Process.swift` 383 行，`TerminalCursorAndRenderLifecycleTests.swift` 326 行。

### 1. 继任者启动期间不再抢锁

`testWithAppRelaunchAfter76WaitsUntilTheSocketIsPublished` 删掉了 `lockIsFree()`。`lockIsFree` 用 `flock(LOCK_EX|LOCK_NB)`（`AirTTYNetdLifecycleTestSupport.swift:375`），成功时测试自己持有锁。退出码 76 之后 App 立刻拉起继任者，继任者撞上这把锁会以 75 退出。

拿到锁的证据是继任者到达 parked。假 netd 只有在 `flock` 成功之后才写 `parked`（`AirTTYNetdLifecycleTestSupport.swift:250-260`）。用例在 `MacDaemonLifecycleTests+Process.swift:122` 等到这一字节。

本文件其余 `lockIsFree()` 都不在「App 正在拉起继任子进程」的窗口里，留着：

- `MacDaemonLifecycleTests+Process.swift:150`：退出之前，断言子进程仍持锁。`LOCK_NB` 失败就返回，测试不持有锁。
- `MacDaemonLifecycleTests+Process.swift:155`：`shutdown` 之后。子进程因管道关闭自行退出，启动记录仍是 1 次（157 行），没有继任者。
- `MacDaemonLifecycleTests+Process.swift:294`：空闲接管之后。launchd 是 mock，不抢这把锁。断言子进程已放锁，且 App 没有再拉起第二个子进程（295 行）。

### 2. 一次性、有期限的发布闸门

`waitUntilParked` 不再用没有超时的阻塞读。`AirTTYSocketPublicationHold.swift:45-100`：目录的 `O_EVTONLY` 写事件加上 parked fd 的非阻塞读，都在串行队列 `airtty.socket-publication-hold` 上。`look`（65-75 行）先读 parked fifo，读到字节即成功；否则若 `publish-exit` 能解析成退出码，立刻以 `AirTTYSocketPublicationError` 失败（8-22 行写明 70/71/73/74/75 和其余退出码）。等待走 `withAirTTYTestDeadline`（87-98 行），期限 `airTTYRealProcessTestHangLimit`，取消时 `continuation.finish()`。

闸门只生效一次。perl 读到放行字节后 `unlink $gate`（`AirTTYNetdLifecycleTestSupport.swift:267-270`）。`release()`（`AirTTYSocketPublicationHold.swift:102-105`）只写一个字节，不删 gate：在 perl 打开 gate 之前删掉它会让 perl 以 74 退出。同一实例之后的启动看不到 gate，直接 `rename`。

子进程在 parked 之前退出时，测试马上失败并带上原因：

- 进程在 `exec` 之前退出（含 `exitOnLaunch`）：脚本开头若 gate 已存在，EXIT trap 把 `$?` 写到 `publish-exit`（`AirTTYNetdLifecycleTestSupport.swift:199-201`）。第一个子进程启动时还没有 gate，不装这个 trap。
- `exec` 之后、写出 parked 之前退出：perl `END` 在 `$watch` 为真且 `$parked_ok` 仍为 0 时把 `$?` 写到同一路径（244-249 行）。`$parked_ok` 只在 parked 写完之后置 1（261 行）。`exec /usr/bin/perl`（239 行）必须保留：子进程就是持锁的 perl。改成 shell 包一层会让 `kill` 打不中持锁者，继任者以 75 退出。shell 的 EXIT trap 在 `exec` 时不执行。
- `holdNextSocketPublication`（217-218 行）在造 fifo 之前删掉残留的 `publish-exit`。

### 3. 放行前恢复仍在等，放行后只认新实例

`MacDaemonLifecycleTests+Process.swift:116-117` 在第一个子进程已经采纳状态之后、退出 76 之前，把报告里的 pid 设成 7601。公共套接字在闸门放开之前不存在。

放行前（130-131 行）：`daemonRecoveryTask != nil`，并且 `status.pid != 7601`。恢复还停在等发布。

放行后（133-136 行）等到三件同时成立：`spawnedDaemon` 不是第一个子进程，`daemonRecoveryTask == nil`，`status.pid == 7601`。7601 只来自这次为继任者设置的报告。这个用例不再读 `status.running`。

### 4. 写入改等事件，滚动单独观察

`TerminalCursorAndRenderLifecycleTests.swift:245-254`（`testReturnToLatestSmoothScrollAndInputAutoSnap`）。`FakePTYHandle.writtenData` 由 `NSLock` 保护（`FakePTYHandle.swift:56`），Observation 看不见。`setWriteAction`（203-204 行）在锁外调用（`write` 在 236 行记下数据并取出 action，240 行 `await action?(data)`）。用例在 `send` 之前装上这个回调，`nextAirTTYTestEvent` 等到 `echo hi\r`，再单独 `waitForAirTTYTerminalState` 观察 `view.scrollbackDistance == 0`（252-254 行）。

第 4 条只改了这一个用例。同文件其余 `scrollbackDistance` 是直接断言，不在 `waitForAirTTYTerminalState` 里。

检查范围：`App/Tests` 与 `Packages/**/Tests` 里每一个 `waitForAirTTYTerminalState`。这些调用的括号里没有再传闭包，调用名之后第一个配对的 `{…}` 就是条件。闭包全文对照下面这些锁保护字段：

`writtenData`、`resizedSizes`、`detachCount`、`isDetached`、`isClosed`、`closeRequestCount`、`ptyHandles`、`sftpHandles`、`execHandles`、`monitorHandles`、`openedPTYRequests`、`openedExecRequests`、`openedSFTPRequests`、`openedMonitorRequests`、`openedPTYRequestContexts`、`openedSFTPTargets`、`openedMonitorTargets`、`plannedTargets`、`recordedForwardSyncs`、`recordedForwardStatusQueries`、`recordedPromptAnswers`、`recordedReconnectSessionIDs`、`recordedEvictServerIDs`、`recordedEnvironmentEvents`、`recordedRenegotiateCount`、`resetTargets`、`updatedHistory`、`detailActiveHistory`、`kickstarts`、`registerCalls`、`serviceCalls`、`unregisterCalls`、`loginItemSettingsOpens`、`recordedStatusTimeouts`、`engineOptionsCalls`、`testCalls`、`keygenCalls`、`deployKeyCalls`、`cwdSessionIDs`、`agentsCallCount`、`.pauses`、`writeCount`、`.restarts`、`launchArguments`、`lockIsFree`、`ptyAttachments`、`protocolState`、`fakePTYSessions`。

`FakePTYHandle` 上由锁返回的公开属性是 `route`、`writtenData`、`resizedSizes`、`isDetached`、`detachCount`、`isClosed`、`closeRequestCount`。`.route` 命中两处，都是可观察的会话状态，不是这把锁：`AirTTYTerminalConnectionTests.swift:20` 的 `session.connectionRoute`，`MeshHostSSHAppTests+MonitoringAndUpgrade.swift:99` 的 `monitorSession?.route`。

348 个闭包。命中锁字段的只有一处，留着：

- `App/Tests/SSHMonAppTests/TerminalCoreEmulationTests.swift:81`：`clipboard.writeCount == 1`。`TestInMemoryClipboard` 是 `@Observable`（`MacTerminalInputTestSupport.swift:14-17`），`writeCount` 的写入能被 Observation 看见。

改完之后，原先读 `writtenData` 的闭包现在是 `TerminalCursorAndRenderLifecycleTests.swift:252`，只读 `view.scrollbackDistance`。下面 347 条是闭包全文里没有这些锁字段的位置，包含改完之后的 `TerminalCursorAndRenderLifecycleTests.swift:252`。`file:line` 后面是条件摘要；一处超过 180 字，摘要截断，字段检查用的是全文。

#### 第 4 条检查过的闭包

- `App/Tests/SSHMonAppTests/TerminalCursorAndRenderLifecycleTests.swift:147: core.state.scroll.bottomLine > 20`
- `App/Tests/SSHMonAppTests/TerminalCursorAndRenderLifecycleTests.swift:155: view.isAlternateScreen && view.isCursorHidden && core.state.modes.mouseReportingEnabled`
- `App/Tests/SSHMonAppTests/TerminalCursorAndRenderLifecycleTests.swift:161: !view.isAlternateScreen && !view.isCursorHidden && !core.state.modes.mouseReportingEnabled`
- `App/Tests/SSHMonAppTests/TerminalCursorAndRenderLifecycleTests.swift:209: !viewA.pendingFocusOnAttach && window.firstResponder === viewA`
- `App/Tests/SSHMonAppTests/TerminalCursorAndRenderLifecycleTests.swift:252: view.scrollbackDistance == 0`
- `App/Tests/SSHMonAppTests/MacSessionDirectoryReviewTests.swift:50: b.currentAttachmentIdentity != nil`
- `App/Tests/SSHMonAppTests/MacSessionDirectoryReviewTests.swift:81: opened.core?.writeTarget != nil`
- `App/Tests/SSHMonAppTests/MacSessionDirectoryReviewTests.swift:124: a.currentAttachmentIdentity != nil`
- `App/Tests/SSHMonAppTests/MacSessionDirectoryReviewTests.swift:197: session.isConnected && session.isRunning`
- `App/Tests/SSHMonAppTests/AirTTYLocalPTYLaunchClientTests.swift:78: core.metrics.totalParsedBytes > 0`
- `App/Tests/SSHMonAppTests/AirTTYLocalPTYLaunchClientTests.swift:267: session.linkError == expectedError`
- `App/Tests/SSHMonAppTests/AirTTYLocalPTYLaunchClientTests.swift:274: session.isConnected`
- `App/Tests/SSHMonAppTests/AirTTYLocalPTYLaunchClientTests.swift:279: pane.primaryBanner == .exited(0)`
- `App/Tests/SSHMonAppTests/AirTTYLocalPTYLaunchClientTests.swift:417: session.isConnected`
- `App/Tests/SSHMonAppTests/AirTTYLocalPTYLaunchClientTests.swift:420: quotaCoordinator.snapshotsByAgent[.claude]?.fiveHour?.remainingPercent == 45`
- `App/Tests/SSHMonAppTests/MacP205CDFix4RegressionTests.swift:42: sessionA.core?.state.modes.bracketedPasteMode == true`
- `App/Tests/SSHMonAppTests/MacP205CDFix4RegressionTests.swift:82: diffStore.comments.first?.status == .sentToAgent && !diffStore.isSendingNotes`
- `App/Tests/SSHMonAppTests/MacP205CDFix4RegressionTests.swift:119: !checksStore.isSendingChecksPrompt`
- `App/Tests/SSHMonAppTests/MacP205CDFix4RegressionTests.swift:149: sessionA.core?.state.modes.bracketedPasteMode == true && sessionB.core?.state.modes.bracketedPasteMode == true`
- `App/Tests/SSHMonAppTests/MacP205CDFix4RegressionTests.swift:183: diffStore.comments.first?.status == .sentToAgent && !diffStore.isSendingNotes`
- `App/Tests/SSHMonAppTests/MacP205CDFix4RegressionTests.swift:206: !checksStore.isSendingChecksPrompt`
- `App/Tests/SSHMonAppTests/MacP205CDFix4RegressionTests.swift:229: diffStore.lastError == "会话已变化，未执行。" && !diffStore.isSendingNotes && checksStore.lastError == "会话已变化，未执行。" && !checksStore.isSendingChecksPrompt`
- `App/Tests/SSHMonAppTests/MacP205CDFix1RegressionTests+ColdRestore.swift:47: reader.model.statusRevision > revBeforeUnlogged`
- `App/Tests/SSHMonAppTests/MacP205CDFix1RegressionTests+ColdRestore.swift:56: reader.model.session(byTabID: tab.tabID) != nil`
- `App/Tests/SSHMonAppTests/MacP205CDFix1RegressionTests+ColdRestore.swift:69: reader.model.statusRevision > revBeforeDup`
- `App/Tests/SSHMonAppTests/MacP205CDFix1RegressionTests+ColdRestore.swift:74: reader.model.statusRevision > revBeforeDup2`
- `App/Tests/SSHMonAppTests/MacP205CDFix1RegressionTests+ColdRestore.swift:158: reader.model.trustedIdentityProvider.activeAccountID != nil`
- `App/Tests/SSHMonAppTests/MacP205CDFix1RegressionTests+ColdRestore.swift:215: companion.status == .connected`
- `App/Tests/SSHMonAppTests/MacP205CDFix1RegressionTests+ColdRestore.swift:237: reader.model.session(byTabID: primaryTab.tabID) != nil`
- `App/Tests/SSHMonAppTests/MacP205CDFix1RegressionTests+ColdRestore.swift:276: harness.model.trustedIdentityProvider.activeAccountID != nil`
- `App/Tests/SSHMonAppTests/HybridSSHEngineAndOperationsTests.swift:82: !writer.isUpdatingServers`
- `App/Tests/SSHMonAppTests/MacP205CDFix3RegressionTests+StageMatrix.swift:35: standaloneRemotePane2.status == .connected && standaloneRemotePane2.currentAttachmentIdentity != nil`
- `App/Tests/SSHMonAppTests/MacP205CDFix3RegressionTests+StageMatrix.swift:49: botRemotePane2.status == .connected && botRemotePane2.currentAttachmentIdentity != nil`
- `App/Tests/SSHMonAppTests/MacP205CDFix3RegressionTests+StageMatrix.swift:272: let resolved = model.resolveWorkbenchStage(in: controller.state) guard resolved == testCase.expected else { return false } let mountedShells = Self.collectMountedShellViews(in: con…`
- `App/Tests/SSHMonAppTests/MacP205CDFix3RegressionTests+StageMatrix.swift:303: model.captureActiveWorkbenchWriteTarget(in: peer.state, window: peer.window)?.sessionID == standaloneLocal.id.rawValue`
- `App/Tests/SSHMonAppTests/MacP205CDFix3RegressionTests+StageMatrix.swift:459: session.isRunning && session.isConnected && session.core?.writeTarget != nil`
- `App/Tests/SSHMonAppTests/MacP205CDFix3RegressionTests+StageMatrix.swift:463: session.core?.state.modes.bracketedPasteMode == true`
- `App/Tests/SSHMonAppTests/TerminalTrailingProbeTests.swift:33: session.tabActivityState == .interactiveIdle`
- `App/Tests/SSHMonAppTests/TerminalTrailingProbeTests.swift:41: session.tabActivityState == .runningCommand`
- `App/Tests/SSHMonAppTests/TerminalTrailingProbeTests.swift:69: session.tabActivityState == .idlePrompt`
- `App/Tests/SSHMonAppTests/MacP205CDFix1RegressionTests.swift:54: tabStop.currentAttachmentIdentity == nil`
- `App/Tests/SSHMonAppTests/MacP205CDFix1RegressionTests.swift:84: splitPane.status == .connected && splitPane.currentAttachmentIdentity != nil`
- `App/Tests/SSHMonAppTests/MacP205CDFix1RegressionTests.swift:110: !tabInvisible.splitContainer.contains(splitPane.id)`
- `App/Tests/SSHMonAppTests/MacP205CDFix1RegressionTests.swift:140: mainSession.core?.state.modes.bracketedPasteMode == true && secondarySession.core?.state.modes.bracketedPasteMode == true`
- `App/Tests/SSHMonAppTests/MacP205CDFix1RegressionTests.swift:278: paneB.status == .connected && paneB.currentAttachmentIdentity != nil`
- `App/Tests/SSHMonAppTests/MacP205CDFix1RegressionTests.swift:297: paneB.lastLifecycleNotice == .removalFailed(hostExitConfirmed: true)`
- `App/Tests/SSHMonAppTests/MacP205CDFix1RegressionTests.swift:307: !paneA.splitContainer.contains(paneB.id)`
- `App/Tests/SSHMonAppTests/SFTPQuickLookAndExternalEditTests.swift:72: !session.transfers.contains(where: \.isActive)`
- `App/Tests/SSHMonAppTests/SFTPQuickLookAndExternalEditTests+ExternalEdit.swift:119: session.activeExternalEdits.first?.syncedCount == 1`
- `App/Tests/SSHMonAppTests/SFTPQuickLookAndExternalEditTests+ExternalEdit.swift:141: session.activeExternalEdits.first?.syncedCount == 2`
- `App/Tests/SSHMonAppTests/SFTPQuickLookAndExternalEditTests+ExternalEdit.swift:156: session.activeExternalEdits.first?.syncedCount == 3`
- `App/Tests/SSHMonAppTests/SFTPQuickLookAndExternalEditTests+ExternalEdit.swift:168: session.activeExternalEdits.first?.syncedCount == 4`
- `App/Tests/SSHMonAppTests/SFTPQuickLookAndExternalEditTests+ExternalEdit.swift:203: session.statusMessage == "快速预览：\(yamlEntry.name)"`
- `App/Tests/SSHMonAppTests/SFTPQuickLookAndExternalEditTests+ExternalEdit.swift:228: session.activeExternalEdits.first(where: { $0.id == item1.id })?.lastError != nil`
- `App/Tests/SSHMonAppTests/SFTPQuickLookAndExternalEditTests+ExternalEdit.swift:267: session.activeExternalEdits.first?.syncedCount == 1`
- `App/Tests/SSHMonAppTests/SFTPQuickLookAndExternalEditTests+ExternalEdit.swift:272: session.activeExternalEdits.first?.syncedCount == 2`
- `App/Tests/SSHMonAppTests/TerminalArchitectureUpgradeTests+PaletteAndSplits.swift:60: companionPane.status == .connected`
- `App/Tests/SSHMonAppTests/TerminalArchitectureUpgradeTests+PaletteAndSplits.swift:71: companionPane.tabActivityState == .interactiveIdle`
- `App/Tests/SSHMonAppTests/TerminalArchitectureUpgradeTests+PaletteAndSplits.swift:76: companionPane.tabActivityState == .runningCommand`
- `App/Tests/SSHMonAppTests/TerminalArchitectureUpgradeTests+PaletteAndSplits.swift:86: companionPane.tabActivityState == .waitingApproval`
- `App/Tests/SSHMonAppTests/TerminalArchitectureUpgradeTests+PaletteAndSplits.swift:283: primarySession.writeTarget != nil && crossCompanion.writeTarget != nil`
- `App/Tests/SSHMonAppTests/TerminalCoreEmulationTests.swift:170: core.state.scroll.bottomLine > 0`
- `App/Tests/SSHMonAppTests/TerminalCoreEmulationTests.swift:181: terminal.scrollbackDistance == previousOffset + 8`
- `App/Tests/SSHMonAppTests/TerminalCoreEmulationTests.swift:208: terminal.isAlternateScreen`
- `App/Tests/SSHMonAppTests/TerminalCoreEmulationTests.swift:338: core.state.modes.alternateScreen && core.state.modes.mouseReportingEnabled`
- `App/Tests/SSHMonAppTests/TerminalCoreEmulationTests.swift:374: core.state.scroll.bottomLine > 0`
- `App/Tests/SSHMonAppTests/TerminalCoreEmulationTests.swift:389: terminal.isAlternateScreen`
- `App/Tests/SSHMonAppTests/TerminalCoreEmulationTests.swift:424: liveSession.remoteDirectory == "/var/log/nginx"`
- `App/Tests/SSHMonAppTests/TerminalCoreEmulationTests.swift:429: liveSession.bellActive`
- `App/Tests/SSHMonAppTests/MacTerminalHostContractsTests.swift:251: core.writeTarget != nil`
- `App/Tests/SSHMonAppTests/AirTTYWorkbenchPromptScreenshotTests.swift:66: presenter.availability == .empty`
- `App/Tests/SSHMonAppTests/AirTTYWorkbenchPromptScreenshotTests.swift:69: presenter.availability == .offline`
- `App/Tests/SSHMonAppTests/AirTTYWorkbenchPromptScreenshotTests.swift:83: presenter.presentation.current == nil && presenter.presentation.waiting.count == 3`
- `App/Tests/SSHMonAppTests/AirTTYWorkbenchPromptScreenshotTests.swift:96: presenter.presentation.current == nil && presenter.presentation.waiting.count == 2`
- `App/Tests/SSHMonAppTests/AirTTYWorkbenchPromptScreenshotTests.swift:103: presenter.presentation.current?.id.promptID == "01-prod"`
- `App/Tests/SSHMonAppTests/AirTTYWorkbenchPromptScreenshotTests.swift:135: presenter.presentation.needsAttentionCount == 0`
- `App/Tests/SSHMonAppTests/AirTTYDaemonStatusTests.swift:67: controller.status.activePTYCount == 50`
- `App/Tests/SSHMonAppTests/AirTTYDaemonStatusTests.swift:107: controller.status.running`
- `App/Tests/SSHMonAppTests/AirTTYDaemonStatusTests.swift:126: controller.status.activePTYCount == 1`
- `App/Tests/SSHMonAppTests/AirTTYDaemonStatusTests.swift:223: controller.status.running`
- `App/Tests/SSHMonAppTests/AirTTYDaemonStatusTests.swift:246: controller.status.selfPolicy.allowHostMetrics == policy.allowHostMetrics`
- `App/Tests/SSHMonAppTests/MacParityTests.swift:358: pane.isConnected`
- `App/Tests/SSHMonAppTests/MacParityTests.swift:365: pane.isConnected`
- `App/Tests/SSHMonAppTests/MacParityTests.swift:367: pane.lastLifecycleNotice == .targetChanged`
- `App/Tests/SSHMonAppTests/MacTerminalP205CDScreenshotTests.swift:110: observerSession.isObserverReadOnly`
- `App/Tests/SSHMonAppTests/MacTerminalP205CDScreenshotTests.swift:137: historySession.isHistoryOnly`
- `App/Tests/SSHMonAppTests/MacTerminalP205CDScreenshotTests.swift:153: failSession.checkpointStatus.failure == .capacityExceeded`
- `App/Tests/SSHMonAppTests/AirTTYTerminalDirectoryTests.swift:38: session.connectionLifecycle?.phase == .connected`
- `App/Tests/SSHMonAppTests/AirTTYTerminalDirectoryTests.swift:51: session.status == .daemonRestarting`
- `App/Tests/SSHMonAppTests/AirTTYTerminalDirectoryTests.swift:55: session.status == .connected && session.currentAttachmentIdentity != oldIdentity`
- `App/Tests/SSHMonAppTests/MacColdRestoreAndLifecycleTests+RevocationAndWiring.swift:47: session.activeCommand == "secret-account-a-title" && session.fullRemoteDirectory == "/srv/secret-a"`
- `App/Tests/SSHMonAppTests/MacColdRestoreAndLifecycleTests+RevocationAndWiring.swift:81: model.trustedIdentityProvider.activeAccountID == accountB`
- `App/Tests/SSHMonAppTests/MacColdRestoreAndLifecycleTests+RevocationAndWiring.swift:101: model.terminalSessions.isEmpty && sessionB.terminal.driver == nil`
- `App/Tests/SSHMonAppTests/MacColdRestoreAndLifecycleTests+RevocationAndWiring.swift:220: session.checkpointStatus.failure != nil`
- `App/Tests/SSHMonAppTests/MacColdRestoreAndLifecycleTests+RevocationAndWiring.swift:242: session.checkpointStatus.failure == nil`
- `App/Tests/SSHMonAppTests/MacColdRestoreAndLifecycleTests+RevocationAndWiring.swift:267: tinySession.checkpointStatus.failure == .capacityExceeded`
- `App/Tests/SSHMonAppTests/MacColdRestoreAndLifecycleTests+RevocationAndWiring.swift:334: botSession.core?.state.modes.bracketedPasteMode == true && sessionB.core?.state.modes.bracketedPasteMode == true`
- `App/Tests/SSHMonAppTests/TerminalAICLIProtocolTests.swift:50: session.activeCommand == "Claude Code"`
- `App/Tests/SSHMonAppTests/TerminalAICLIProtocolTests.swift:55: session.activeCommand == "Working on task"`
- `App/Tests/SSHMonAppTests/TerminalAICLIProtocolTests.swift:65: session.terminal.scrollbackDistance == 0`
- `App/Tests/SSHMonAppTests/TerminalAICLIProtocolTests.swift:125: session.terminal.isCursorHidden`
- `App/Tests/SSHMonAppTests/TerminalAICLIProtocolTests.swift:129: !session.terminal.isCursorHidden`
- `App/Tests/SSHMonAppTests/TerminalAICLIProtocolTests.swift:202: core.state.modes.mouseReportingEnabled`
- `App/Tests/SSHMonAppTests/TerminalAICLIProtocolTests.swift:229: session.tabActivityState == .idlePrompt`
- `App/Tests/SSHMonAppTests/TerminalAICLIProtocolTests.swift:237: session.tabActivityState == .interactiveIdle`
- `App/Tests/SSHMonAppTests/TerminalAICLIProtocolTests.swift:239: session.activeCommand == "Claude Code"`
- `App/Tests/SSHMonAppTests/TerminalAICLIProtocolTests.swift:245: session.tabActivityState == .runningCommand && session.activeCommand == "Refactor terminal"`
- `App/Tests/SSHMonAppTests/TerminalAICLIProtocolTests.swift:256: session.tabActivityState == .interactiveIdle && session.hasCompletedUnreadTask`
- `App/Tests/SSHMonAppTests/TerminalAICLIProtocolTests.swift:265: session.activeCommand.isEmpty && session.tabActivityState == .idlePrompt`
- `App/Tests/SSHMonAppTests/TerminalAICLIProtocolTests.swift:271: session.tabActivityState == .interactiveIdle`
- `App/Tests/SSHMonAppTests/TerminalAICLIProtocolTests.swift:273: session.tabActivityState == .runningCommand`
- `App/Tests/SSHMonAppTests/TerminalAICLIProtocolTests.swift:276: session.tabActivityState == .interactiveIdle && session.hasCompletedUnreadTask`
- `App/Tests/SSHMonAppTests/TerminalAICLIProtocolTests.swift:282: session.activeCommand.isEmpty && session.tabActivityState == .idlePrompt`
- `App/Tests/SSHMonAppTests/TerminalAICLIProtocolTests.swift:290: session.tabActivityState == .runningCommand && session.activeCommand == "sleep 10"`
- `App/Tests/SSHMonAppTests/TerminalAICLIProtocolTests.swift:298: session.activeCommand.isEmpty && session.tabActivityState == .idlePrompt`
- `App/Tests/SSHMonAppTests/MacDaemonLifecycleTests+Process.swift:72: controller.spawnedDaemon.map { $0 !== first && controller.daemonRecoveryTask == nil } ?? false`
- `App/Tests/SSHMonAppTests/MacDaemonLifecycleTests+Process.swift:95: controller.spawnedDaemon.map { $0 !== first && controller.daemonRecoveryTask == nil } ?? false`
- `App/Tests/SSHMonAppTests/MacDaemonLifecycleTests+Process.swift:124: controller.spawnedDaemon.map { $0 !== first } ?? false`
- `App/Tests/SSHMonAppTests/MacDaemonLifecycleTests+Process.swift:133: controller.spawnedDaemon.map { $0 !== first && controller.daemonRecoveryTask == nil && controller.status.pid == successorPID } ?? false`
- `App/Tests/SSHMonAppTests/MacDaemonLifecycleTests+Process.swift:225: controller.spawnedDaemon.map { $0 !== first && controller.daemonRecoveryTask == nil } ?? false`
- `App/Tests/SSHMonAppTests/MacDaemonLifecycleTests+Process.swift:287: controller.status.pid == AirTTYFakeNetd.launchdStatusPID`
- `App/Tests/SSHMonAppTests/MacColdRestoreAndLifecycleTests.swift:64: tab1Split.status == .connected`
- `App/Tests/SSHMonAppTests/MacColdRestoreAndLifecycleTests.swift:329: tabA.status == .daemonRestarting`
- `App/Tests/SSHMonAppTests/MacColdRestoreAndLifecycleTests.swift:333: tabA.status == .connected && tabA.currentAttachmentIdentity != capturedOldIdentity`
- `App/Tests/SSHMonAppTests/MacColdRestoreAndLifecycleTests.swift:338: tabA.lastLifecycleNotice == .targetChanged`
- `App/Tests/SSHMonAppTests/MacColdRestoreAndLifecycleTests.swift:352: tabObserver.isObserverReadOnly`
- `App/Tests/SSHMonAppTests/MacColdRestoreAndLifecycleTests.swift:354: if case .closeDenied = tabObserver.lastLifecycleNotice { return true } return false`
- `App/Tests/SSHMonAppTests/MacColdRestoreAndLifecycleTests.swift:369: tabUnconfirmed.status == .failed`
- `App/Tests/SSHMonAppTests/MacColdRestoreAndLifecycleTests.swift:386: tabEnded.status == .ended`
- `App/Tests/SSHMonAppTests/AirTTYTerminalConnectionTests.swift:18: session.status == .connected`
- `App/Tests/SSHMonAppTests/AirTTYTerminalConnectionTests.swift:20: session.connectionRoute == self.route`
- `App/Tests/SSHMonAppTests/AirTTYTerminalConnectionTests.swift:25: session.connectionLifecycle?.phase == .connected`
- `App/Tests/SSHMonAppTests/AirTTYTerminalConnectionTests.swift:72: session.status == .ended`
- `App/Tests/SSHMonAppTests/AirTTYTerminalConnectionTests.swift:161: session.status == .connected && session.shellReplacedNotice && session.currentAttachmentIdentity != oldIdentity`
- `App/Tests/SSHMonAppTests/AirTTYTerminalConnectionTests.swift:214: session.isAutoReconnecting`
- `App/Tests/SSHMonAppTests/AirTTYTerminalConnectionTests.swift:220: session.queuedInputBytes == 5`
- `App/Tests/SSHMonAppTests/AirTTYTerminalConnectionTests.swift:222: if case .reconnecting(5, true, _) = session.recoveryNotice { return true } return false`
- `App/Tests/SSHMonAppTests/AirTTYTerminalConnectionTests.swift:227: session.queuedInputBytes == 0`
- `App/Tests/SSHMonAppTests/AirTTYTerminalConnectionTests.swift:229: session.status == .connected`
- `App/Tests/SSHMonAppTests/AirTTYTerminalConnectionTests.swift:253: session.status == .failed`
- `App/Tests/SSHMonAppTests/AirTTYTerminalConnectionTests.swift:284: session.queuedInputBytes == queued.count`
- `App/Tests/SSHMonAppTests/AirTTYTerminalConnectionTests.swift:289: session.status == .connected && session.inputNotice == .discarded(bytes: queued.count)`
- `App/Tests/SSHMonAppTests/AirTTYTerminalConnectionTests.swift:312: session.status == .failed`
- `App/Tests/SSHMonAppTests/AirTTYTerminalConnectionTests.swift:342: session.isAutoReconnecting`
- `App/Tests/SSHMonAppTests/AirTTYTerminalConnectionTests.swift:351: session.overlayState.statusToastMessage?.contains("Reconnect command failed") == true`
- `App/Tests/SSHMonAppTests/AirTTYTerminalConnectionTests.swift:411: session.status == .daemonRestarting`
- `App/Tests/SSHMonAppTests/MeshHostSSHAppTests+MonitoringAndUpgrade.swift:99: hostState.monitorSession?.route == hostSSHRoute`
- `App/Tests/SSHMonAppTests/MeshHostSSHAppTests+MonitoringAndUpgrade.swift:309: !model.isUpdatingServers`
- `App/Tests/SSHMonAppTests/MacOSAuthAndTwoFactorUXTests.swift:268: mesh.status.loggedIn`
- `App/Tests/SSHMonAppTests/ObservationAndActivitySnapshotTests.swift:157: session.tabActivityState == .runningCommand && session.activeCommand == "htop"`
- `App/Tests/SSHMonAppTests/ObservationAndActivitySnapshotTests.swift:186: session.tabActivityState == .idlePrompt`
- `App/Tests/SSHMonAppTests/ObservationAndActivitySnapshotTests.swift:190: session.tabActivityState == .runningCommand`
- `App/Tests/SSHMonAppTests/ObservationAndActivitySnapshotTests.swift:193: session.tabActivityState == .idlePrompt`
- `App/Tests/SSHMonAppTests/ObservationAndActivitySnapshotTests.swift:200: session.tabActivityState == .interactiveIdle`
- `App/Tests/SSHMonAppTests/ObservationAndActivitySnapshotTests.swift:203: session.tabActivityState == .runningCommand && session.activeCommand == "修复连接池"`
- `App/Tests/SSHMonAppTests/ObservationAndActivitySnapshotTests.swift:209: session.tabActivityState == .interactiveIdle && session.hasCompletedUnreadTask`
- `App/Tests/SSHMonAppTests/ObservationAndActivitySnapshotTests.swift:218: session.tabActivityState == .runningCommand`
- `App/Tests/SSHMonAppTests/ObservationAndActivitySnapshotTests.swift:220: session.tabActivityState == .interactiveIdle`
- `App/Tests/SSHMonAppTests/ObservationAndActivitySnapshotTests.swift:224: session.tabActivityState == .interactiveTUI && session.inAlternateScreen`
- `App/Tests/SSHMonAppTests/ObservationAndActivitySnapshotTests.swift:229: session.tabActivityState == .idlePrompt && !session.inAlternateScreen`
- `App/Tests/SSHMonAppTests/ObservationAndActivitySnapshotTests.swift:362: !strip.edge.presentation.mountsDrawer`
- `App/Tests/SSHMonAppTests/ObservationAndActivitySnapshotTests.swift:390: strip.session.previewID == host && strip.preview.isVisible`
- `App/Tests/SSHMonAppTests/ObservationAndActivitySnapshotTests.swift:413: strip.session.previewID == nil && !strip.edge.presentation.mountsDrawer`
- `App/Tests/SSHMonAppTests/ObservationAndActivitySnapshotTests.swift:426: strip.edge.drawerOpen`
- `App/Tests/SSHMonAppTests/WorkbenchBotCommandSyncTests.swift:168: pane.isRunning && pane.isConnected`
- `App/Tests/SSHMonAppTests/WorkbenchBotCommandSyncTests.swift:182: !self.synced(model, command, tab: tabID).isEmpty`
- `App/Tests/SSHMonAppTests/TerminalAIActivityStateTests+Sessions.swift:65: session.tabActivityState == .interactiveIdle`
- `App/Tests/SSHMonAppTests/TerminalAIActivityStateTests+Sessions.swift:76: session.tabActivityState == .runningCommand && session.activeCommand == "排查 SSH 延迟与状态闪烁"`
- `App/Tests/SSHMonAppTests/TerminalAIActivityStateTests+Sessions.swift:118: session.tabActivityState == .waitingApproval`
- `App/Tests/SSHMonAppTests/TerminalAIActivityStateTests+Sessions.swift:168: session.tabActivityState == .runningCommand`
- `App/Tests/SSHMonAppTests/TerminalAIActivityStateTests+Sessions.swift:173: session.tabActivityState == .interactiveIdle`
- `App/Tests/SSHMonAppTests/TerminalAIActivityStateTests+Sessions.swift:183: session.tabActivityState == .idlePrompt && session.activeCommand.isEmpty`
- `App/Tests/SSHMonAppTests/TerminalAIActivityStateTests+Sessions.swift:197: session.tabActivityState == .runningCommand`
- `App/Tests/SSHMonAppTests/TerminalAIActivityStateTests+Sessions.swift:206: session.tabActivityState == .interactiveIdle`
- `App/Tests/SSHMonAppTests/TerminalAIActivityStateTests+Sessions.swift:212: session.tabActivityState == .runningCommand`
- `App/Tests/SSHMonAppTests/TerminalAIActivityStateTests+Sessions.swift:242: session.tabActivityState == .interactiveIdle && session.hasCompletedUnreadTask`
- `App/Tests/SSHMonAppTests/TerminalAIActivityStateTests+Sessions.swift:276: session.tabActivityState == .runningCommand`
- `App/Tests/SSHMonAppTests/TerminalAIActivityStateTests+Sessions.swift:291: session.tabActivityState == .waitingApproval`
- `App/Tests/SSHMonAppTests/TerminalAIActivityStateTests+Sessions.swift:306: session.tabActivityState == .interactiveIdle`
- `App/Tests/SSHMonAppTests/TerminalAIActivityStateTests+Sessions.swift:315: session.tabActivityState == .runningCommand`
- `App/Tests/SSHMonAppTests/TerminalAIActivityStateTests+Sessions.swift:323: session.tabActivityState == .interactiveIdle`
- `App/Tests/SSHMonAppTests/TerminalAIActivityStateTests+Sessions.swift:331: session.tabActivityState == .idlePrompt && session.activeCommand.isEmpty`
- `App/Tests/SSHMonAppTests/TerminalAIActivityStateTests+Sessions.swift:346: session.tabActivityState == .idlePrompt`
- `App/Tests/SSHMonAppTests/TerminalAIActivityStateTests+Sessions.swift:365: aiAlt.inAlternateScreen && aiAlt.tabActivityState == .runningCommand`
- `App/Tests/SSHMonAppTests/TerminalAIActivityStateTests+Sessions.swift:370: aiAlt.inAlternateScreen && aiAlt.tabActivityState == .interactiveIdle`
- `App/Tests/SSHMonAppTests/TerminalAIActivityStateTests+Sessions.swift:380: vimAlt.tabActivityState == .interactiveTUI`
- `App/Tests/SSHMonAppTests/TerminalSplitPolishTests.swift:105: companion.writeTarget != nil`
- `App/Tests/SSHMonAppTests/TerminalPerformanceBaselineBench.swift:302: "\(ssh.status) \(ssh.statusText)"`
- `App/Tests/SSHMonAppTests/TerminalPerformanceBaselineBench.swift:310: "connected=\(local.isConnected)"`
- `App/Tests/SSHMonAppTests/ServerSpritePersistenceTests.swift:139: !model.isUpdatingServers`
- `App/Tests/SSHMonAppTests/TerminalInputLatencyAndCoalescingTests.swift:83: session.status == .ended`
- `App/Tests/SSHMonAppTests/AppleStandardsRemediationTests.swift:64: !model.isUpdatingServers && model.hasPendingPassword`
- `App/Tests/SSHMonAppTests/M3DiffAndSourceControlAppTests+TerminalDelivery.swift:54: s1.status == .connected && s2.status == .connected`
- `App/Tests/SSHMonAppTests/M3DiffAndSourceControlAppTests+TerminalDelivery.swift:57: s1.core?.state.modes.bracketedPasteMode == true && s2.core?.state.modes.bracketedPasteMode == true`
- `App/Tests/SSHMonAppTests/M3DiffAndSourceControlAppTests+TerminalDelivery.swift:108: obs.status == .connected`
- `App/Tests/SSHMonAppTests/M3DiffAndSourceControlAppTests+TerminalDelivery.swift:110: obs.core?.state.modes.bracketedPasteMode == true`
- `App/Tests/SSHMonAppTests/M3DiffAndSourceControlAppTests+TerminalDelivery.swift:128: obs.core?.writeTarget != nil`
- `App/Tests/SSHMonAppTests/TerminalSplitTreeMigrationTests+Lifecycle.swift:242: comp1.status == .connected`
- `App/Tests/SSHMonAppTests/TerminalSplitTreeMigrationTests+Lifecycle.swift:249: comp2.status == .connected`
- `App/Tests/SSHMonAppTests/TerminalSplitTreeMigrationTests+Lifecycle.swift:259: primary.canSubmitShellCommand && comp1.canSubmitShellCommand && comp2.canSubmitShellCommand`
- `App/Tests/SSHMonAppTests/MacAppStoreSandboxComplianceTests.swift:443: !model.isUpdatingServers`
- `App/Tests/SSHMonAppTests/TerminalArchitectureUpgradeTests.swift:165: core.state.scroll.bottomLine > 0`
- `App/Tests/SSHMonAppTests/WorkbenchWave2RedesignTests.swift:309: sampler.snapshot.diskUsedPercent != nil && sampler.snapshot.memoryUsedBytes != nil`
- `App/Tests/SSHMonAppTests/SSHTerminalConversationAndStatusBarTests.swift:100: session.fullRemoteDirectory == "/Users/deploy/data/ios/sshmon"`
- `App/Tests/SSHMonAppTests/SSHTerminalConversationAndStatusBarTests.swift:106: session.activeCommand == "Claude Code" && session.tabActivityState == .interactiveIdle`
- `App/Tests/SSHMonAppTests/SSHTerminalConversationAndStatusBarTests.swift:112: session.activeCommand == "你好"`
- `App/Tests/SSHMonAppTests/SSHTerminalConversationAndStatusBarTests.swift:115: session.activeCommand == "帮我优化登录接口并补充测试"`
- `App/Tests/SSHMonAppTests/SSHTerminalConversationAndStatusBarTests.swift:124: session.tabActivityState == .runningCommand`
- `App/Tests/SSHMonAppTests/SSHTerminalConversationAndStatusBarTests.swift:128: session.tabActivityState == .interactiveIdle`
- `App/Tests/SSHMonAppTests/SSHTerminalConversationAndStatusBarTests.swift:157: session.fullRemoteDirectory == "/Users/deploy/projects/sshmon"`
- `App/Tests/SSHMonAppTests/SSHTerminalConversationAndStatusBarTests.swift:164: session.activeCommand == "你好"`
- `App/Tests/SSHMonAppTests/SSHTerminalConversationAndStatusBarTests.swift:168: session.activeCommand == "修复磁盘 IO 监控"`
- `App/Tests/SSHMonAppTests/SSHTerminalConversationAndStatusBarTests.swift:183: session.activeCommand.isEmpty`
- `App/Tests/SSHMonAppTests/SSHTerminalConversationAndStatusBarTests.swift:190: session.activeCommand == "重构 SFTP 并发上传队列"`
- `App/Tests/SSHMonAppTests/SSHTerminalConversationAndStatusBarTests.swift:256: session.fullRemoteDirectory == "/Users/deploy/data/ios/sshmon"`
- `App/Tests/SSHMonAppTests/SSHTerminalConversationAndStatusBarTests.swift:262: session.tabActivityState == .interactiveIdle`
- `App/Tests/SSHMonAppTests/SSHTerminalConversationAndStatusBarTests.swift:275: session.activeCommand == "修复 SSH 终端上滑动花屏和输入延迟"`
- `App/Tests/SSHMonAppTests/SSHTerminalConversationAndStatusBarTests.swift:296: session.tabActivityState == .runningCommand`
- `App/Tests/SSHMonAppTests/SSHTerminalConversationAndStatusBarTests.swift:314: altSession.inAlternateScreen`
- `App/Tests/SSHMonAppTests/SSHTerminalConversationAndStatusBarTests.swift:317: altSession.activeCommand == "Refactor SFTP queue"`
- `App/Tests/SSHMonAppTests/TerminalWorkspacePresentationTests.swift:55: first.writeTarget != nil`
- `App/Tests/SSHMonAppTests/TerminalWorkspacePresentationTests.swift:84: shell.writeTarget != nil`
- `App/Tests/SSHMonAppTests/TerminalWorkspacePresentationTests.swift:156: shell.writeTarget != nil`
- `App/Tests/SSHMonAppTests/TerminalWorkspacePresentationTests.swift:270: shell.writeTarget != nil`
- `App/Tests/SSHMonAppTests/TerminalWorkspacePresentationTests.swift:340: shell.writeTarget != nil`
- `App/Tests/SSHMonAppTests/TerminalWorkspacePresentationTests.swift:363: session.writeTarget != nil`
- `App/Tests/SSHMonAppTests/MacDaemonLifecycleTests+Regression.swift:157: controller.status.pid == 2`
- `App/Tests/SSHMonAppTests/MacDaemonLifecycleTests+Regression.swift:159: controller.status.pid == 3`
- `App/Tests/SSHMonAppTests/MacDaemonLifecycleTests+Regression.swift:162: controller.status.pid == 5`
- `App/Tests/SSHMonAppTests/MacDaemonLifecycleTests+Regression.swift:164: controller.status.pid == 6`
- `App/Tests/SSHMonAppTests/MacDaemonLifecycleTests+Regression.swift:168: controller.status.pid == 7`
- `App/Tests/SSHMonAppTests/MacDaemonLifecycleTests+Regression.swift:203: controller.status.pid == running.pid`
- `App/Tests/SSHMonAppTests/MacDaemonLifecycleTests+Regression.swift:207: controller.bannerIsError`
- `App/Tests/SSHMonAppTests/MacDaemonLifecycleTests+Regression.swift:212: controller.daemonRecoveryTask != nil`
- `App/Tests/SSHMonAppTests/MacDaemonLifecycleTests+Regression.swift:215: controller.status == restarted && !controller.bannerIsError`
- `App/Tests/SSHMonAppTests/MacDaemonLifecycleTests+Regression.swift:244: controller.status.pid == 1`
- `App/Tests/SSHMonAppTests/MacDaemonLifecycleTests+Regression.swift:249: controller.status.pid == 3`
- `App/Tests/SSHMonAppTests/MacP205CDFix2RegressionTests+Layout.swift:64: reader.model.trustedIdentityProvider.activeAccountID != nil`
- `App/Tests/SSHMonAppTests/MacP205CDFix2RegressionTests+Layout.swift:150: reader.model.trustedIdentityProvider.activeAccountID != nil`
- `App/Tests/SSHMonAppTests/P209Closure1AppTests.swift:67: presentation.presentation.current?.prompt.id == promptID`
- `App/Tests/SSHMonAppTests/P209Closure1AppTests.swift:88: presentation.resolvedPasswordSaves == resolvedBefore + 1`
- `App/Tests/SSHMonAppTests/P209Closure1AppTests.swift:120: presentation.presentation.current?.prompt.id == promptCID`
- `App/Tests/SSHMonAppTests/P209Closure1AppTests.swift:130: presentation.resolvedPasswordSaves == resolvedBefore + 2`
- `App/Tests/SSHMonAppTests/P209Closure1AppTests.swift:188: presentation.resolvedPasswordSaves == resolvedBefore + 1`
- `App/Tests/SSHMonAppTests/P209Rework1MacCallerTests.swift:147: AirTTYConnectionPresentation.shared.resolvedPasswordSaves == before + 1`
- `App/Tests/SSHMonAppTests/P209Rework1MacCallerTests.swift:169: AirTTYConnectionPresentation.shared.resolvedPasswordSaves == before + 1`
- `App/Tests/SSHMonAppTests/TabIdentityTests.swift:87: model.workbenchBotStore.bot(id: bot.id)?.messages.contains { $0.sessionID == tabID && $0.command == "pytest -q" } == true`
- `App/Tests/SSHMonAppTests/TabIdentityTests.swift:145: sibling.currentAttachmentIdentity != nil`
- `App/Tests/SSHMonAppTests/TabIdentityTests.swift:214: survivor.currentAttachmentIdentity != nil`
- `App/Tests/SSHMonAppTests/MacSingleAuthMultiplexingTests.swift:88: tab1.status == .connected && tab2.status == .connected && tab3.status == .connected`
- `App/Tests/SSHMonAppTests/MacSingleAuthMultiplexingTests.swift:98: splitRight.status == .connected`
- `App/Tests/SSHMonAppTests/MacSingleAuthMultiplexingTests.swift:105: splitDown.status == .connected`
- `App/Tests/SSHMonAppTests/MacSingleAuthMultiplexingTests.swift:135: !tab1.splitContainer.contains(splitDown.id)`
- `App/Tests/SSHMonAppTests/MacSingleAuthMultiplexingTests.swift:158: tab2.status == .connected`
- `App/Tests/SSHMonAppTests/AirTTYNetdSingleInstanceTests.swift:153: guard let replacement = app.spawnedDaemon, replacement !== old else { return false } return app.status.pid == Int(replacement.pid)`
- `App/Tests/SSHMonAppTests/MacP205CDFix3RegressionTests.swift:35: childSession.core?.state.modes.bracketedPasteMode == true`
- `App/Tests/SSHMonAppTests/MacP205CDFix3RegressionTests.swift:58: controller.state.stageWidth >= WorkbenchStageResolution.minimumBotSplitStageWidth`
- `App/Tests/SSHMonAppTests/MacP205CDFix3RegressionTests.swift:185: sharedSession.core?.state.modes.bracketedPasteMode == true`
- `App/Tests/SSHMonAppTests/MacP205CDFix3RegressionTests.swift:250: pane2.status == .connected && pane2.currentAttachmentIdentity != nil`
- `App/Tests/SSHMonAppTests/MacP205CDFix3RegressionTests.swift:256: pane1.core?.state.modes.bracketedPasteMode == true && pane2.core?.state.modes.bracketedPasteMode == true`
- `App/Tests/SSHMonAppTests/MacP205CDFix3RegressionTests.swift:332: paneB.status == .connected && paneB.currentAttachmentIdentity != nil`
- `App/Tests/SSHMonAppTests/MacP205CDFix3RegressionTests.swift:349: !paneB.terminal.acceptsShellInput`
- `App/Tests/SSHMonAppTests/MacP205CDFix3RegressionTests.swift:376: paneB.terminal.acceptsShellInput && paneB.core?.writeTarget != nil`
- `App/Tests/SSHMonAppTests/WorkbenchV31BotConversationTests.swift:37: store.bot(id: bot.id)?.status == .completed`
- `App/Tests/SSHMonAppTests/WorkbenchV31BotConversationTests.swift:236: store.bot(id: bot.id)?.status == .pausedQuota`
- `App/Tests/SSHMonAppTests/WorkbenchV31BotConversationTests.swift:269: model.workbenchBotStore.bot(id: first.id)?.status == .completed`
- `App/Tests/SSHMonAppTests/MacDaemonLifecycleTests+RunModes.swift:330: controller.status.pid == 9 && controller.daemonRecoveryTask == nil`
- `App/Tests/SSHMonAppTests/MacDaemonLifecycleTests+RunModes.swift:352: controller.daemonRecoveryTask != nil`
- `App/Tests/SSHMonAppTests/MacDaemonLifecycleTests+RunModes.swift:354: controller.daemonRecoveryTask == nil`
- `App/Tests/SSHMonAppTests/MacDaemonLifecycleTests+RunModes.swift:357: controller.daemonRecoveryTask != nil`
- `App/Tests/SSHMonAppTests/SettingsTokensAndSafeSaveTests.swift:440: !model.isUpdatingServers`
- `App/Tests/SSHMonAppTests/BilingualAndMeshIntegrationTests.swift:174: !model.isUpdatingServers`
- `App/Tests/SSHMonAppTests/BilingualAndMeshIntegrationTests.swift:187: model.servers.contains { $0.peerNodeID == relayPeer.node.id }`
- `App/Tests/SSHMonAppTests/BilingualAndMeshIntegrationTests.swift:220: session.meshRouteKind == .meshDirect`
- `App/Tests/SSHMonAppTests/BilingualAndMeshIntegrationTests.swift:229: companion.meshRouteKind == .meshDirect`
- `App/Tests/SSHMonAppTests/MacTerminalInputTestSupport+Fixtures.swift:160: "parsedOffset=\(core.metrics.parsedOffset)"`
- `App/Tests/SSHMonAppTests/WorkbenchTabIdentityTests.swift:65: pane.isRunning && pane.isConnected`
- `App/Tests/SSHMonAppTests/WorkbenchTabIdentityTests.swift:71: model.workbenchBotStore.bot(id: bot.id)?.messages.contains { $0.sessionID == tabID && $0.command == "make test" } == true`
- `App/Tests/SSHMonAppTests/AirTTYNetdKillTests.swift:61: daemon.status.running`
- `App/Tests/SSHMonAppTests/AirTTYNetdKillTests.swift:83: local.status == .connected && ssh.status == .connected && local.connectionRoute != nil && ssh.connectionRoute != nil`
- `App/Tests/SSHMonAppTests/AirTTYNetdKillTests.swift:107: local.status == .daemonRestarting && ssh.status == .daemonRestarting`
- `App/Tests/SSHMonAppTests/AirTTYNetdKillTests.swift:113: ssh.queuedInputBytes == "not-sent\r".utf8.count`
- `App/Tests/SSHMonAppTests/AirTTYNetdKillTests.swift:119: local.queuedInputBytes == staleInput.count`
- `App/Tests/SSHMonAppTests/AirTTYNetdKillTests.swift:124: daemon.status.running && daemon.status.pid != Int(oldPID)`
- `App/Tests/SSHMonAppTests/MacP205CDFix2RegressionTests.swift:39: mainSession.core?.state.modes.bracketedPasteMode == true`
- `App/Tests/SSHMonAppTests/MacP205CDFix2RegressionTests.swift:108: sessionA.core?.state.modes.bracketedPasteMode == true && sessionB.core?.state.modes.bracketedPasteMode == true`
- `App/Tests/SSHMonAppTests/MacP205CDFix2RegressionTests.swift:123: sessionA.status == .ended`
- `App/Tests/SSHMonAppTests/MacP205CDFix2RegressionTests.swift:229: paneB.status == .connected && paneB.currentAttachmentIdentity != nil`
- `App/Tests/SSHMonAppTests/MacP205CDFix2RegressionTests.swift:242: paneB.lastLifecycleNotice == .removalFailed(hostExitConfirmed: true)`
- `App/Tests/SSHMonAppTests/MacP205CDFix2RegressionTests.swift:257: model.session(byTabID: paneA.tabID) == nil`
- `App/Tests/SSHMonAppTests/P209R2MacCallerTests.swift:51: forwards.statuses[server.id] != nil`
- `App/Tests/SSHMonAppTests/P209R2MacCallerTests.swift:141: AirTTYConnectionPresentation.shared.resolvedPasswordSaves == resolvedBefore + 1`
- `App/Tests/SSHMonAppTests/SFTPWorkspaceAppTests.swift:88: sftp.currentPath == deepPath`
- `App/Tests/SSHMonAppTests/SFTPWorkspaceAppTests.swift:96: sftp.currentPath == "/var/log"`
- `App/Tests/SSHMonAppTests/SFTPWorkspaceAppTests.swift:119: sftp.currentPath == "/etc/nginx"`
- `App/Tests/SSHMonAppTests/SFTPWorkspaceAppTests.swift:175: model.existingSFTPSession(for: hostID)?.isPresented == true`
- `App/Tests/SSHMonAppTests/SFTPWorkspaceAppTests.swift:317: firstTab.core?.writeTarget != nil`
- `App/Tests/SSHMonAppTests/AirTTYNetdKillTests+Authentication.swift:57: ssh.status == .connected`
- `App/Tests/SSHMonAppTests/AirTTYNetdKillTests+Authentication.swift:73: presentation.presentation.current?.prompt.kind == .password`
- `App/Tests/SSHMonAppTests/AirTTYNetdKillTests+Authentication.swift:153: state.snapshot?.serverUptime == 42`
- `App/Tests/SSHMonAppTests/AirTTYNetdKillTests+Authentication.swift:162: ssh.status == .connected && files.status == .connected`
- `App/Tests/SSHMonAppTests/AirTTYNetdKillTests+Authentication.swift:201: presentation.presentation.current?.prompt.kind == .password`
- `App/Tests/SSHMonAppTests/AirTTYNetdKillTests+Authentication.swift:223: !state.connecting && !state.isMonitoring && ssh.status != .connecting && files.status != .connecting`
- `App/Tests/SSHMonAppTests/AirTTYNetdKillTests+Authentication.swift:230: ssh.status == .connected && files.status == .connected && state.snapshot?.serverUptime == 42`
- `App/Tests/SSHMonAppTests/MacSessionDirectoryTests.swift:89: model.directoryRows.contains { $0.id == key && $0.liveness == .live }`
- `App/Tests/SSHMonAppTests/MacSessionDirectoryTests.swift:100: restored.currentAttachmentIdentity != nil`
- `App/Tests/SSHMonAppTests/MacSessionDirectoryTests.swift:120: pane.currentAttachmentIdentity != nil`
- `App/Tests/SSHMonAppTests/MacSessionDirectoryTests.swift:185: h.model.sessionCatalog.notice != nil || h.model.directoryRows.isEmpty`
- `App/Tests/SSHMonAppTests/MacSessionDirectoryTests.swift:204: other.currentAttachmentIdentity != nil`
- `App/Tests/SSHMonAppTests/MacSessionDirectoryTests.swift:212: other.status == .ended`
- `App/Tests/SSHMonAppTests/MacSessionDirectoryTests.swift:235: pane.currentAttachmentIdentity != nil`
- `App/Tests/SSHMonAppTests/MacSessionDirectoryTests.swift:271: model.directoryRows.count == 2`
- `App/Tests/SSHMonAppTests/MacSessionDirectoryTests.swift:322: other.currentAttachmentIdentity != nil`
- `App/Tests/SSHMonAppTests/AirTTYTerminalTestSupport.swift:22: session.status == .connected && session.connectionRoute == route`
- `App/Tests/SSHMonAppTests/TerminalSplitTreeMigrationTests+Rendering.swift:122: primary.status == .connected`
- `App/Tests/SSHMonAppTests/TerminalSplitTreeMigrationTests+Rendering.swift:137: companion.status == .connected`
- `App/Tests/SSHMonAppTests/TerminalSplitTreeMigrationTests+Rendering.swift:155: crossCompanion.status == .connected`
- `App/Tests/SSHMonAppTests/DemoTerminalPTYTransportTests.swift:205: if case .attached = core.state.link { return core.state.canWrite && core.state.controlRole == .controller } return false`
- `App/Tests/SSHMonAppTests/DemoTerminalPTYTransportTests.swift:228: core.metrics.parsedOffset > baselineOffset`
- `App/Tests/SSHMonAppTests/MeshAppTests.swift:138: !model.isUpdatingServers && model.servers.count == initialCount + 1`
- `App/Tests/SSHMonAppTests/MeshAppTests.swift:157: model.meshController.status.receivedGrants.contains { $0.code == "AT-7K9P-3M2W" }`
- `App/Tests/SSHMonAppTests/MeshAppTests.swift:347: !model.isUpdatingServers`
- `App/Tests/SSHMonAppTests/MeshAppTests.swift:361: !model.isUpdatingServers`
- `App/Tests/SSHMonAppTests/TabIdentityRework1Tests.swift:58: model.workbenchBotStore.bot(id: bot.id)?.status == .pausedQuota`
- `App/Tests/SSHMonAppTests/TabIdentityRework1Tests.swift:167: paneB.currentAttachmentIdentity != nil`
- `App/Tests/SSHMonAppTests/TestSupport/SSHTerminalTestCase.swift:37: !presentation.isAnimating`
- `Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/AirTTYLocalPTYLaunchTypesTests+Lifecycle.swift:37: controller.linkError == expectedError`
- `Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/AirTTYLocalPTYLaunchTypesTests+Lifecycle.swift:45: controller.isAttached`
- `Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/AirTTYLocalPTYLaunchTypesTests+Lifecycle.swift:72: controller.isAttached`
- `Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/AirTTYLocalPTYLaunchTypesTests+Lifecycle.swift:76: if case .ended(nil, let err) = controller.state?.link { return err != nil } return false`
- `Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/AirTTYLocalPTYLaunchTypesTests+Lifecycle.swift:110: controller.isAttached && controller.state?.controlRole == .observer`
- `Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/AirTTYLocalPTYLaunchTypesTests+Lifecycle.swift:135: controller.isAttached`
- `Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/AirTTYLocalPTYLaunchTypesTests+Lifecycle.swift:162: controller.isAttached`
- `Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/AirTTYLocalPTYLaunchTypesTests+Lifecycle.swift:185: controller.isAttached`
- `Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/AirTTYLocalPTYLaunchTypesTests+Lifecycle.swift:189: controller.currentAttachmentIdentity?.generation == staleIdentity.generation + 1`
- `Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/AirTTYLocalPTYLaunchTypesTests+Lifecycle.swift:253: controller.isAttached`
- `Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/AirTTYLocalPTYLaunchTypesTests+Lifecycle.swift:281: controller.isAttached`
- `Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/AirTTYLocalPTYLaunchTypesTests+Lifecycle.swift:327: controller.isAttached`
- `Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/AirTTYLocalPTYLaunchTypesTests+Reconciliation.swift:78: controller.isAttached`
- `Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/AirTTYLocalPTYLaunchTypesTests.swift:117: controller.isAttached`
- `Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/AirTTYLocalPTYLaunchTypesTests.swift:180: controller.isAttached`
- `Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/AirTTYLocalPTYLaunchTypesTests.swift:193: controller.isRequestingControl`
- `Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/AirTTYLocalPTYLaunchTypesTests.swift:203: controller.state?.controlRole == .controller && controller.state?.canWrite == true && !controller.isRequestingControl`
- `Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/AirTTYLocalPTYLaunchTypesTests.swift:213: controller.state?.controlRole == .observer && controller.state?.controllerDeviceName == "iPhone"`
- `Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/AirTTYLocalPTYLaunchTypesTests.swift:249: coldController.isAttached && coldController.state?.controlState?.role == .observer`
- `Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/AirTTYLocalPTYLaunchTypesTests.swift:308: if case .ended(_, let err) = controller.state?.link { return err != nil } return false`
- `Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/AirTTYLocalPTYLaunchTypesTests.swift:319: controller.isAttached`

### 5. 接管后 launchd 实例应答了状态

kickstart 事件只证明 App 发出了请求。状态通道在 `AirTTYNetdLifecycleTestSupport.swift:321-325`：`agent.kickstarts` 非空时返回已报告的状态，并把 pid 改成只属于这条路径的 `launchdStatusPID`（178 行，8801）。子进程套接字那条路径不写这个 pid。kickstart 记进数组发生在事件 `yield` 之前，状态探测发生在 `kickstart()` 返回之后。

`MacDaemonLifecycleTests+Process.swift:287-289` 在 kickstart 事件之后等到 `controller.status.pid == AirTTYFakeNetd.launchdStatusPID`。随后的 `runMode == .managed` 与 `kickstarts == [false]` 仍在（290-291 行）。`MacDaemonLifecycleTests+RunModes.swift` 里使用同一 client、不断言这个 pid 的注册用例，包含在下面的 macos-app 601 个通过里。

### 锁体

新增一把锁：`AirTTYSocketPublicationHold.waitUntilParked` 的 `OSAllocatedUnfairLock`（`AirTTYSocketPublicationHold.swift:49-58`）。

```swift
let first = once.withLock { (flag: inout Bool) -> Bool in
    if flag { return false }
    flag = true
    return true
}
guard first else { return }
continuation.yield(result)
continuation.finish()
```

锁内只读写 `flag`。`yield` 和 `finish` 在锁外。`release()` 仍忽略 `Darwin.write` 的返回值（102-105 行），不在锁内。写失败时公共路径不会出现，后面的断言会失败。

### 命令与结果

每个次数都是单独一次 `xctest.sh`，只带一个 `-only-testing`。一次命令里重复同一个 `-only-testing` 不会重复执行。四组全部通过。抽查每组最后一次日志：`Executed 1 test, with 0 failures`，`** TEST SUCCEEDED **`。

```
/Users/y/data/ios/sshmon/.build/grok-tools/xctest.sh direct -only-testing:SSHMonAppTests/MacDaemonLifecycleTests/testWithAppRelaunchesAChildThatExited76AtOnce
/Users/y/data/ios/sshmon/.build/grok-tools/xctest.sh direct -only-testing:SSHMonAppTests/MacDaemonLifecycleTests/testChildWithSessionsStaysUntilIdleThenLaunchdTakesOver
/Users/y/data/ios/sshmon/.build/grok-tools/xctest.sh direct -only-testing:SSHMonAppTests/MacDaemonLifecycleTests/testWithAppRelaunchAfter76WaitsUntilTheSocketIsPublished
/Users/y/data/ios/sshmon/.build/grok-tools/xctest.sh direct -only-testing:SSHMonAppTests/TerminalCursorAndRenderLifecycleTests/testReturnToLatestSmoothScrollAndInputAutoSnap
```

| 用例 | 次数 | 时间 | 最后一次日志 |
| --- | --- | --- | --- |
| `testWithAppRelaunchesAChildThatExited76AtOnce` | 20/20 PASS | 13:35:28–13:37:13 | `/tmp/airtty-app.poyqxz/xcodebuild.log`（0.647 秒） |
| `testChildWithSessionsStaysUntilIdleThenLaunchdTakesOver` | 20/20 PASS | 13:37:19–13:39:04 | `/tmp/airtty-app.B9ANiE/xcodebuild.log`（0.517 秒） |
| `testWithAppRelaunchAfter76WaitsUntilTheSocketIsPublished` | 20/20 PASS | 13:39:10–13:40:55 | `/tmp/airtty-app.sNGMSx/xcodebuild.log`（0.577 秒） |
| `testReturnToLatestSmoothScrollAndInputAutoSnap` | 5/5 PASS | 13:41:01–13:41:22 | `/tmp/airtty-app.OUOvba/xcodebuild.log`（0.122 秒） |

逐次（`xctest rc=0`）：

- `testWithAppRelaunchesAChildThatExited76AtOnce` #1 13:35:28 PASS `/tmp/airtty-app.BWDlnC/xcodebuild.log`
- `testWithAppRelaunchesAChildThatExited76AtOnce` #2 13:35:34 PASS `/tmp/airtty-app.6yyzwk/xcodebuild.log`
- `testWithAppRelaunchesAChildThatExited76AtOnce` #3 13:35:39 PASS `/tmp/airtty-app.8lgaP0/xcodebuild.log`
- `testWithAppRelaunchesAChildThatExited76AtOnce` #4 13:35:44 PASS `/tmp/airtty-app.C6Wrd9/xcodebuild.log`
- `testWithAppRelaunchesAChildThatExited76AtOnce` #5 13:35:49 PASS `/tmp/airtty-app.x9Cczh/xcodebuild.log`
- `testWithAppRelaunchesAChildThatExited76AtOnce` #6 13:35:55 PASS `/tmp/airtty-app.DtDUSY/xcodebuild.log`
- `testWithAppRelaunchesAChildThatExited76AtOnce` #7 13:36:02 PASS `/tmp/airtty-app.3Al8Yd/xcodebuild.log`
- `testWithAppRelaunchesAChildThatExited76AtOnce` #8 13:36:07 PASS `/tmp/airtty-app.0sVMkL/xcodebuild.log`
- `testWithAppRelaunchesAChildThatExited76AtOnce` #9 13:36:13 PASS `/tmp/airtty-app.zQ2cx3/xcodebuild.log`
- `testWithAppRelaunchesAChildThatExited76AtOnce` #10 13:36:18 PASS `/tmp/airtty-app.5N80aO/xcodebuild.log`
- `testWithAppRelaunchesAChildThatExited76AtOnce` #11 13:36:24 PASS `/tmp/airtty-app.hQtIMt/xcodebuild.log`
- `testWithAppRelaunchesAChildThatExited76AtOnce` #12 13:36:29 PASS `/tmp/airtty-app.Jo4nQ4/xcodebuild.log`
- `testWithAppRelaunchesAChildThatExited76AtOnce` #13 13:36:34 PASS `/tmp/airtty-app.v5bUrQ/xcodebuild.log`
- `testWithAppRelaunchesAChildThatExited76AtOnce` #14 13:36:40 PASS `/tmp/airtty-app.rf4kqN/xcodebuild.log`
- `testWithAppRelaunchesAChildThatExited76AtOnce` #15 13:36:45 PASS `/tmp/airtty-app.UGIwKU/xcodebuild.log`
- `testWithAppRelaunchesAChildThatExited76AtOnce` #16 13:36:51 PASS `/tmp/airtty-app.rJGRsY/xcodebuild.log`
- `testWithAppRelaunchesAChildThatExited76AtOnce` #17 13:36:56 PASS `/tmp/airtty-app.Qdc760/xcodebuild.log`
- `testWithAppRelaunchesAChildThatExited76AtOnce` #18 13:37:02 PASS `/tmp/airtty-app.u11ASd/xcodebuild.log`
- `testWithAppRelaunchesAChildThatExited76AtOnce` #19 13:37:08 PASS `/tmp/airtty-app.4xKUCR/xcodebuild.log`
- `testWithAppRelaunchesAChildThatExited76AtOnce` #20 13:37:13 PASS `/tmp/airtty-app.poyqxz/xcodebuild.log`
- `testChildWithSessionsStaysUntilIdleThenLaunchdTakesOver` #1 13:37:19 PASS `/tmp/airtty-app.4K1Smd/xcodebuild.log`
- `testChildWithSessionsStaysUntilIdleThenLaunchdTakesOver` #2 13:37:24 PASS `/tmp/airtty-app.uE9CM2/xcodebuild.log`
- `testChildWithSessionsStaysUntilIdleThenLaunchdTakesOver` #3 13:37:30 PASS `/tmp/airtty-app.7V32DH/xcodebuild.log`
- `testChildWithSessionsStaysUntilIdleThenLaunchdTakesOver` #4 13:37:35 PASS `/tmp/airtty-app.weeB08/xcodebuild.log`
- `testChildWithSessionsStaysUntilIdleThenLaunchdTakesOver` #5 13:37:40 PASS `/tmp/airtty-app.qNvvxq/xcodebuild.log`
- `testChildWithSessionsStaysUntilIdleThenLaunchdTakesOver` #6 13:37:46 PASS `/tmp/airtty-app.NxL45U/xcodebuild.log`
- `testChildWithSessionsStaysUntilIdleThenLaunchdTakesOver` #7 13:37:51 PASS `/tmp/airtty-app.QiPtlG/xcodebuild.log`
- `testChildWithSessionsStaysUntilIdleThenLaunchdTakesOver` #8 13:37:57 PASS `/tmp/airtty-app.bhf3Iv/xcodebuild.log`
- `testChildWithSessionsStaysUntilIdleThenLaunchdTakesOver` #9 13:38:02 PASS `/tmp/airtty-app.8HTqXd/xcodebuild.log`
- `testChildWithSessionsStaysUntilIdleThenLaunchdTakesOver` #10 13:38:08 PASS `/tmp/airtty-app.K2XOhr/xcodebuild.log`
- `testChildWithSessionsStaysUntilIdleThenLaunchdTakesOver` #11 13:38:14 PASS `/tmp/airtty-app.9qXKGp/xcodebuild.log`
- `testChildWithSessionsStaysUntilIdleThenLaunchdTakesOver` #12 13:38:20 PASS `/tmp/airtty-app.UUORsH/xcodebuild.log`
- `testChildWithSessionsStaysUntilIdleThenLaunchdTakesOver` #13 13:38:25 PASS `/tmp/airtty-app.E4YkRQ/xcodebuild.log`
- `testChildWithSessionsStaysUntilIdleThenLaunchdTakesOver` #14 13:38:31 PASS `/tmp/airtty-app.N6iwsC/xcodebuild.log`
- `testChildWithSessionsStaysUntilIdleThenLaunchdTakesOver` #15 13:38:36 PASS `/tmp/airtty-app.rTyqDy/xcodebuild.log`
- `testChildWithSessionsStaysUntilIdleThenLaunchdTakesOver` #16 13:38:42 PASS `/tmp/airtty-app.FkItsL/xcodebuild.log`
- `testChildWithSessionsStaysUntilIdleThenLaunchdTakesOver` #17 13:38:47 PASS `/tmp/airtty-app.Qs8fKs/xcodebuild.log`
- `testChildWithSessionsStaysUntilIdleThenLaunchdTakesOver` #18 13:38:53 PASS `/tmp/airtty-app.hIDPCy/xcodebuild.log`
- `testChildWithSessionsStaysUntilIdleThenLaunchdTakesOver` #19 13:38:58 PASS `/tmp/airtty-app.lOHe3L/xcodebuild.log`
- `testChildWithSessionsStaysUntilIdleThenLaunchdTakesOver` #20 13:39:04 PASS `/tmp/airtty-app.B9ANiE/xcodebuild.log`
- `testWithAppRelaunchAfter76WaitsUntilTheSocketIsPublished` #1 13:39:10 PASS `/tmp/airtty-app.LUL7XE/xcodebuild.log`
- `testWithAppRelaunchAfter76WaitsUntilTheSocketIsPublished` #2 13:39:15 PASS `/tmp/airtty-app.4UHiaF/xcodebuild.log`
- `testWithAppRelaunchAfter76WaitsUntilTheSocketIsPublished` #3 13:39:21 PASS `/tmp/airtty-app.LY7tPA/xcodebuild.log`
- `testWithAppRelaunchAfter76WaitsUntilTheSocketIsPublished` #4 13:39:26 PASS `/tmp/airtty-app.mOayqj/xcodebuild.log`
- `testWithAppRelaunchAfter76WaitsUntilTheSocketIsPublished` #5 13:39:31 PASS `/tmp/airtty-app.EON6sO/xcodebuild.log`
- `testWithAppRelaunchAfter76WaitsUntilTheSocketIsPublished` #6 13:39:37 PASS `/tmp/airtty-app.QVXdLS/xcodebuild.log`
- `testWithAppRelaunchAfter76WaitsUntilTheSocketIsPublished` #7 13:39:42 PASS `/tmp/airtty-app.GrBePg/xcodebuild.log`
- `testWithAppRelaunchAfter76WaitsUntilTheSocketIsPublished` #8 13:39:48 PASS `/tmp/airtty-app.cPfvEt/xcodebuild.log`
- `testWithAppRelaunchAfter76WaitsUntilTheSocketIsPublished` #9 13:39:54 PASS `/tmp/airtty-app.piKg3k/xcodebuild.log`
- `testWithAppRelaunchAfter76WaitsUntilTheSocketIsPublished` #10 13:39:59 PASS `/tmp/airtty-app.5bLgND/xcodebuild.log`
- `testWithAppRelaunchAfter76WaitsUntilTheSocketIsPublished` #11 13:40:05 PASS `/tmp/airtty-app.c0RINL/xcodebuild.log`
- `testWithAppRelaunchAfter76WaitsUntilTheSocketIsPublished` #12 13:40:10 PASS `/tmp/airtty-app.VyL2FI/xcodebuild.log`
- `testWithAppRelaunchAfter76WaitsUntilTheSocketIsPublished` #13 13:40:16 PASS `/tmp/airtty-app.1UUrFT/xcodebuild.log`
- `testWithAppRelaunchAfter76WaitsUntilTheSocketIsPublished` #14 13:40:22 PASS `/tmp/airtty-app.jaFyTd/xcodebuild.log`
- `testWithAppRelaunchAfter76WaitsUntilTheSocketIsPublished` #15 13:40:27 PASS `/tmp/airtty-app.vzhrXS/xcodebuild.log`
- `testWithAppRelaunchAfter76WaitsUntilTheSocketIsPublished` #16 13:40:33 PASS `/tmp/airtty-app.pxc9uH/xcodebuild.log`
- `testWithAppRelaunchAfter76WaitsUntilTheSocketIsPublished` #17 13:40:38 PASS `/tmp/airtty-app.JfMuQ5/xcodebuild.log`
- `testWithAppRelaunchAfter76WaitsUntilTheSocketIsPublished` #18 13:40:44 PASS `/tmp/airtty-app.341aQA/xcodebuild.log`
- `testWithAppRelaunchAfter76WaitsUntilTheSocketIsPublished` #19 13:40:49 PASS `/tmp/airtty-app.0rCZTt/xcodebuild.log`
- `testWithAppRelaunchAfter76WaitsUntilTheSocketIsPublished` #20 13:40:55 PASS `/tmp/airtty-app.sNGMSx/xcodebuild.log`
- `testReturnToLatestSmoothScrollAndInputAutoSnap` #1 13:41:01 PASS `/tmp/airtty-app.eaVxo3/xcodebuild.log`
- `testReturnToLatestSmoothScrollAndInputAutoSnap` #2 13:41:07 PASS `/tmp/airtty-app.fMIYsd/xcodebuild.log`
- `testReturnToLatestSmoothScrollAndInputAutoSnap` #3 13:41:12 PASS `/tmp/airtty-app.Zc8ZOh/xcodebuild.log`
- `testReturnToLatestSmoothScrollAndInputAutoSnap` #4 13:41:17 PASS `/tmp/airtty-app.KhR3yy/xcodebuild.log`
- `testReturnToLatestSmoothScrollAndInputAutoSnap` #5 13:41:22 PASS `/tmp/airtty-app.OUOvba/xcodebuild.log`

`./scripts/test-all.sh --only app`

- `.build/test-all/20261224-134139-66125/summary.txt`
- 结论 `PARTIAL`（脚本对任何 `--only` 都标 PARTIAL），退出码 0，源码一致性一致
- `netd-fixture` PASS，`macos-app` PASS（601 passed，0 failed，0 skipped，3 分 11 秒），`required-tests` PASS（direct 轨道 5 个真实 netd 用例 PASS；未选择的步骤为 NOT-EVALUATED；2 个 mas 用例 N/A）

`./scripts/test-all.sh --only standards`

- `.build/test-all/20261224-134501-68241/summary.txt`
- 结论 `PARTIAL`，退出码 0
- `apple-standards`、`data-isolation`、`unwired-hooks`、`go-file-size` 全部 PASS（10 秒）。500 行硬限制通过。

全量不带 `--only` 的 `PASS` 本卡没有要求。

