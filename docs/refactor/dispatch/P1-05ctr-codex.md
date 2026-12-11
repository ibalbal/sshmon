你是 Codex，执行 AirTTY 重构任务 **P1-05 5c-t-r：5c-t 审查返工**。

**执行方说明**
- 本步获准修改 `App/macOS/**`、`App/Tests/**`、`Packages/SSHMonKit/**`（含 `Package.swift`，仅用于新增测试支持目标）。
- 如果第 A 项查出根因在 netd，也可以改 `mesh/**`。
- 不得修改 `App/iOS/**`（5d）、`Packages/SwiftTerm/**` 和 P1-00。
- 5c-t 的改动还在工作区，没有提交，本卡直接在其上返工。不要 commit。
- 产品还没有正式用户：不兼容旧版本，旧写法直接删除。

**并行执行**：A、B 在 `App/macOS/Mesh/**` 和 App 测试上，C 在包测试和 `Package.swift` 上，两组文件不重叠，可以拆给子 agent 并行。B 依赖 A 的结论时，由主 agent 先合并 A。

## 先读
1. `AGENTS.md`
2. `docs/refactor/cards/P1-05.progress.md`：「5c-t（Codex）」和「Claude 审查（2026-12-11）」两节。本卡逐条解决审查里的第 1～4 条。
3. `docs/refactor/phase-1-evidence/p1-05ct-test.log`：第 31、2093、2183 行。

## A · 找出 App 侧 `context canceled` 的抛出点（审查第 2 条，先做）
- 证据日志写的是 `caught error: AirTTYConnError(cancelled, "context canceled")`，说明是测试方法自己抛出了这个错误。要找出：
  1. 是哪一次 `await` 收到了 netd 返回的 `context canceled`，netd 侧是哪个 `context` 被取消、被谁取消；
  2. 这个错误为什么能越过 `waitForAirTTYTerminalState` / `nextAirTTYTestEvent`，传到测试方法。
- 方法不限：可以去掉 5c-t 加的 `do { try await verifyRecovery } catch { XCTFail }` 包装后复现，再用 LLDB 断点（`swift_willThrow`，或在 `AirTTYConnError` 构造处）抓调用栈；或者在 netd 侧记录取消来源。
- 按根因修复。如果是生产代码的问题（例如某次请求在 netd 重启后仍沿用旧连接，或者错误分类不对），修生产代码，并补一个能稳定复现的确定性测试。
- 修好后删掉 `testRealDaemonKillRecoversLocalAndDirectSSHTerminalsWhenRequested` 中这层 `do/catch → XCTFail` 包装，测试方法直接 `throws`。
- 进度记录里写清楚：抛出点的调用栈、取消来源、修复内容。只说「XCTest 宿主的报告行为」不算根因。

## B · 守护进程生命周期改为由事件驱动（审查第 1、3 条）

### 现状的问题
- `performEnsureDaemonRunningIfNeeded`（`MeshDaemonController+DaemonProcess.swift`）用轮询等就绪：最多 25 次 `try? await client.status(timeout: 1.0)`，每次之间 `Task.sleep(80ms)`；发现进程退出就放弃，既不处理也不重启。`tryStartViaLaunchAgentIfEligible` 也是 10 次 `try?` 轮询。
- 5c-t 没有改这里，而是加了第二个重启触发（`onExit` → `recoverAfterDetachedDaemonExit`）。现在重启有两个入口，靠 `spawnedDaemon === handle && status.pid == handle.pid` 这条隐式不变量去重。
- 停止守护进程时（`:436-449` 附近），用 `Thread.sleep(0.03)` 轮询 `isRunning` 来等待退出，可是句柄已经有 kqueue 退出事件源。

### 目标设计
1. **`SpawnedDaemonHandle` 只提供一个退出事件。**
   - 对外提供 `var exit: Int32 { get async }`，或者同等的只产出一次退出码的异步接口，由已有的 `DispatchSourceProcess` 驱动。可以被多处等待，进程退出后再等待会立即返回。
   - 删除 `onExit` 回调和 `init(pid:onExit: = nil)` 的默认值。测试需要句柄时，直接用真实子进程创建。
   - `isRunning` 和 `terminationStatus` 如果还有调用方，就由同一份退出状态得出，不再在 getter 里调用 `waitpid`。
2. **用同一个函数等就绪：同时等待「就绪」和「退出」两个事件，以先到者为准。**
   - 就绪事件：控制 socket 在其所在目录出现（用 vnode 写事件监视目录，注册后先检查一次，避免错过已经存在的情况），然后只做一次 `status` 请求确认。如果你认为让 netd 通过继承的 fd 主动报告「已就绪」（类似 sd_notify）更好，写进「质询」，说明对 Go 侧的改动，不要自行修改契约。
   - 退出事件：来自上面的 `exit`。进程先退出时，直接返回带退出码的失败，不再等就绪。
   - 整体只设一个产品级启动期限，常量只定义一处，用于报告「守护进程启动后一直未就绪」。不得计数、不得 `Task.sleep`、不得用 `try?` 吞掉决定结局的错误。
   - 自启进程和 LaunchAgent 启动的进程走同一个等待函数。LaunchAgent 启动的进程不是本进程的子进程，可以按 PID 观察退出事件，也可以只等就绪事件和期限；请说明选择及理由。
3. **重启只有一个入口。**
   - SSE `.down` 只表示「连接断了」。生命周期收到 `.down` 后，在原有串行入口里查看守护进程：如果进程已退出，或者在就绪等待中退出，就在同一次操作里重新启动；如果进程还在但连接不上，按现有规则处理。
   - 删除 `MeshDaemonController+DetachedRecovery.swift`、`recoverAfterDetachedDaemonExit` 和 `isObservedDaemon`。不需要第二个触发，也不需要靠 PID 判断去重。
   - 如果你认为应当把进程退出事件作为唯一的重启来源、SSE `.down` 只用于界面状态，写进「质询」，说明两种方案的取舍，按你认为更好的方案实现，并在结果里解释。前提是只有一个入口。
4. **停止守护进程也等同一个退出事件**：先发 SIGTERM，等 `exit`，到达一个期限后再发 SIGKILL。删除 `Thread.sleep` 轮询。
5. **重写回归测试 `testDaemonExitDuringDownHandlingStartsReplacementWithoutSecondDown`**：不得再用 `timeout == 1.2` / `timeout == 1` 区分阶段。测试直接控制事件顺序：SSE 先 `.down`，进程在就绪等待中退出，期望在只有一次 `.down` 的情况下启动替代进程。再补两项：
   - 进程刚启动就退出：返回带退出码的失败，横幅显示退出码，不会无限重启；
   - 停止守护进程：进程收到 SIGTERM 后退出时不发 SIGKILL；忽略 SIGTERM 时，到期限后发 SIGKILL。

## C · 测试等待器只保留一份（审查第 4 条）
- 新建一个共享的测试支持目标，例如 `Packages/SSHMonKit` 中的 `SSHMonTestSupport`，只供测试依赖。把下面三样放进去，各只保留一份：
  - 有期限的等待：先选定结局，再解阻、取消、收尾；超时报告阶段和耗时；
  - 等事件流中满足条件的元素；
  - 真实进程测试的防挂死上限：30 秒，只定义一次。
- 包测试（`SSHMonCoreTests`）和 App 测试（`SSHMonAppTests`）都改用它。删除 `connectionTestDeadline` 和 `withAirTTYTestDeadline` 中重复的实现，以及 `netdTestHangLimit` 和 `hangLimit` 两处常量。
- App 侧特有的 Observation 等待（`waitForAirTTYTerminalState`）保留在 App 测试里，但内部改用共享的等待器。
- `ConnectionTestDeadlineTests` 迁到共享目标的测试里。
- 如果 App 测试目标无法依赖包里的测试支持目标（Xcode 工程限制），写清楚原因和你采用的方案，不要复制代码。

## 硬性要求
- Swift 文件不超过 500 行，Go 文件行数门禁通过，Swift 6 严格并发，不新增第三方依赖，不修改系统网络配置，不 commit，不修改 P1-00。
- 新增的等待一律由事件驱动。不得使用 `Task.sleep`、`Thread.sleep`、轮询、计数重试、一次性标志、默认返回值的扩展，也不得用 `try?` 吞掉影响结局的错误。
- 不得靠重试、放宽断言、跳过测试来让测试通过。
- 改完后，下面的扫描在 `App/macOS/Mesh/MeshDaemonController*.swift` 和 `App/macOS/Mesh/DaemonLaunchAgentController.swift` 中零命中（逐条列出原有命中如何处理）：
  `rg -n 'Task\.sleep|Thread\.sleep|try\? await client\.status|for _ in 0\.\.<' App/macOS/Mesh/MeshDaemonController*.swift App/macOS/Mesh/DaemonLaunchAgentController.swift`

## 验收（全部写进 `docs/refactor/cards/P1-05.progress.md` 的「5c-t-r（Codex）」一节，不要另写结果文件）
1. 第 A 项：抛出点的调用栈、取消来源、修复内容；包装已删除。
2. 第 B 项：改造前后的生命周期路径（文字即可），以及上面扫描的结果。
3. 命令与结果：
   - `cd mesh && go vet ./... && go test ./...`（只有改了 Go 才需要）
   - Swift 包全量连续 5 次通过。
   - CPU 满载下，`ConnectionNetdIntegrationTests` 连续 50 次通过；带 `AIRTTY_NETD_KILL_FIXTURE_DIR` 的 `AirTTYNetdKillTests` 整类连续 20 轮通过（测试方法里已经没有包装）。
   - 新的生命周期回归测试连续 50 次通过。
   - macOS App 全量通过。
   - `./scripts/check-apple-standards.sh && ./scripts/check-go-file-size.sh` 通过；`./scripts/check-unwired-hooks.sh` 只允许出现既有的 iOS `NewSessionSheet.onConnected`。
4. 证据追加到 `docs/refactor/phase-1-evidence/p1-05ctr-test.log`。
5. 列出改动和删除的文件与符号。
