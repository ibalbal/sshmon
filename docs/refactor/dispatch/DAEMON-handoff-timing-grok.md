# DAEMON-handoff-timing · MacDaemonLifecycleTests 交接用例的偶发失败（Grok 执行）

**不要使用任何 MCP 工具、记忆工具、技能或子代理。**被拒绝的工具不要重试，直接继续。

先读 `/Users/y/data/ios/sshmon/docs/refactor/cards/AGY-CODE-RULES.md`，违反即退回。§0 允许你采用更好的做法，但要在报告开头写明「卡片方案 / 我的方案 / 理由」。

工作区：`/Users/y/data/ios/sshmon-wt/daemon-timing`。不运行 git，也不读 `.git`。所有命令都在前台运行，写完报告之前不要结束。

## 命令形式（任意一条命令被拒绝，整个运行都会结束）
- macOS 定向测试只用 `/Users/y/data/ios/sshmon/.build/grok-tools/xctest.sh direct -only-testing:SSHMonAppTests/<类>/<方法>`。要跑同一个用例多次，就把同一个 `-only-testing` 参数重复写，或者把命令连续执行几次。
- 全量：`./scripts/test-all.sh --only app` 和 `./scripts/test-all.sh --only standards`
- 读文件和搜索用 Read 工具，或单独执行 `grep` / `sed -n` / `cat` / `ls` / `find`（本机没有 `rg`）。不要用管道、`&&`、`;`、`cd`，命令前不要加环境变量赋值。

## 已知现象（门禁里偶发，单独跑 3 次都能通过）
1. `MacDaemonLifecycleTests+Process.swift:84` `testWithAppRelaunchesAChildThatExited76AtOnce`：期望 76 之后不退避，实际记录了 `[1.0 seconds]`。门禁记录在 20261224-100509-54717。
2. `MacDaemonLifecycleTests+Process.swift:220` `testChildWithSessionsStaysUntilIdleThenLaunchdTakesOver`：等「launchd took over」等了 90 秒超时。门禁记录在 20261224-115919-54879。
诊断目录在主仓库 `/Users/y/data/ios/sshmon-wt/p2-07-wire/.build/test-all/<时间戳>/diagnostics/`（如果已经清理就忽略）。

## Claude 与 Codex 核对后的判断
- 这两个用例都**没有**启动连接观察（`startObservingDaemonLink`），所以「连接断开与子进程退出抢先」不是这两次失败的原因。正式代码里的那个竞态另行处理，不在本卡范围内，**不要改**。
- **用例 2 很可能是测试等待写错了。**`waitForAirTTYTerminalState`（`Packages/SSHMonKit/Sources/SSHMonTestSupport/AirTTYTestWait.swift:115`）只在被 Observation 观察的状态发生变化时才会被唤醒。可是条件里的 `agent.kickstarts` 属于 `AirTTYMockLaunchAgentService`（`App/Tests/SSHMonAppTests/TestSupport/AirTTYNetdLifecycleTestSupport.swift`），是一个 NSLock 加数组，不能被观察。如果 `runMode` 先变成 `.managed`，kickstart 之后才记录，等待就不会再被唤醒，只能一直等到超时。
  - 修法：给 mock 加一个明确的 kickstart 事件流（参照同文件里已有的事件流写法），测试改成「先等 kickstart 事件，再断言 runMode」。
  - 再在 `App/Tests` 里查一遍：还有哪些 `waitForAirTTYTerminalState` 的条件读的是不可观察的 mock 状态，按同一方式改。这是同一族问题，要全部改掉。
- **用例 1：76 之后的第一次 ensure 为什么失败，要先查清楚。**76 走的是 `observeExit` → `scheduleDaemonRecovery(from: 0)`（`App/macOS/Mesh/MeshDaemonController+NetdLifecycle.swift:350–359`），循环第一轮不退避，直接调用 `ensureDaemonRunningIfNeeded`；只有这次失败，`step` 才会变成 1，于是记录下 1 秒的退避。
  - 写一个确定性测试来复现这次「第一次失败」。可能的原因比如：状态目录锁还没释放、新子进程的 socket 还没就绪、`spawnedDaemon` 已经清空但旧进程还在退出途中。复现时用可控的事件，不要用 sleep。
  - 如果确认是产品缺陷，即升级重启时第一次尝试在结构上注定失败，就在负责启动新子进程的地方修：等旧进程确实退出、锁确实释放之后再启动。修完之后，「76 立即重启」在任何时序下都要成立。
  - 不要在退避表或 `scheduleDaemonRecovery` 里给 76 开特例，也不要加 sleep 或重试次数。
  - 如果查不出确定的原因，就停下来，在报告里写清楚你排除了哪些可能、还剩哪些，不要猜着改。

## 验证
- 两个用例各连续跑 20 次，全部通过。在报告里写出命令和结果。
- `./scripts/test-all.sh --only app` 全量通过，`--only standards` 通过。

## 报告
写到 `docs/refactor/cards/DAEMON-handoff-timing.result.md`，内容包括：
- 两个用例各自的根因和证据（文件:行）；
- 改了和删了哪些符号；
- 测试命令和 summary 路径；
- 改动文件清单；
- 未完成项。
