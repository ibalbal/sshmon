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
