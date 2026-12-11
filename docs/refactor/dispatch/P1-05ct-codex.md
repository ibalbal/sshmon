你是 Codex，执行 AirTTY 重构任务 **P1-05 5c-t：查清真实 netd 测试偶发 `CancellationError` 的根因，并让测试的等待机制如实报告结局**。这是 5d 之前的前置卡。

**执行方说明**：本步获准修改 `Packages/SSHMonKit/Tests/**`、`App/Tests/**`。如果根因在生产代码中，也可以修改 `Packages/SSHMonKit/Sources/**`、`App/macOS/**`、`mesh/**`，但必须先在结果中写清根因的证据。不得修改 `App/iOS/**` 和 P1-00。工作区是干净的。不要 commit。

## 先读
1. `AGENTS.md`
2. `docs/refactor/BACKLOG.md` 中 `AirTTYNetdKillTests.swift`（SIGKILL 恢复用例）那一行
3. `docs/refactor/cards/P1-03.progress.md` 末尾「复跑结果（Claude，5c-2 + 3j 合在同一工作区）」
4. `Packages/SSHMonKit/Tests/SSHMonCoreTests/ConnectionSocketScript.swift`（`connectionTestDeadline`、`connectionTestEventually`）、`App/Tests/SSHMonAppTests/AirTTYTerminalTestSupport.swift`、`Packages/SSHMonKit/Sources/SSHMonCore/Connection/ConnectionTransport.swift`（约 116–126 行的 `run`）

## 现象（已核实）
- `SSHMonCoreTests.ConnectionNetdIntegrationTests.testPlanPTYRoundTripAndExecAgainstRealNetd` 在全量运行中失败一次，用时 8.5 秒，报 `caught error: "CancellationError()"`，位置是 `ConnectionTransport.swift:122` 的 `try Task.checkCancellation()`。单独连续运行 15 次全部通过。
- P1-03j 的 macOS 全量中，`AirTTYNetdKillTests` 也收到过一次 `cancelled`，复跑通过，没有保留失败输出。
- `connectionTestDeadline` 到期时，计时子任务抛出 `ConnectionTestFailure.timeout`，然后 `cancelAll()`。但实际报出的是 `CancellationError`，说明调用方拿到的不是超时错误，或者被取消的另有其人。
- `connectionTestEventually` 每 2 ms 轮询一次，期限固定 3 秒。

## 范围

### 1. 查清根因（必须先做，并保留证据）
- 在负载下复现：例如连续运行 Swift 包全量，或者在后台占满 CPU 的同时，连续运行这两个测试至少 50 次。每次失败都要记录：哪一个 `await` 抛出、谁取消了任务、各阶段用时（netd 启动、`plan`、`openPTY`、首帧输出、`write`）。
- 回答两个问题：
  1. 为什么到期后报出的是 `CancellationError` 而不是超时？例如 `withThrowingTaskGroup` 中，被取消的操作子任务先于计时子任务结束，`group.next()` 返回了它的错误。
  2. 负载下哪一步变慢了？是测试夹具或机器的问题，还是生产代码的问题（例如 PTY 首帧输出、`openPTY` 的握手、SSE 重连）？
- 如果根因在生产代码中（例如取消被错误地传进了不该取消的任务，或者某一步在负载下没有进展），按根因修复，并补一个能确定性复现的测试。

### 2. 等待机制如实报告结局
- `connectionTestDeadline`：到期时必须抛出带标签和已用时间的超时错误（例如 `ConnectionTestFailure.timeout(label:elapsed:)`），不能让被取消的操作子任务所产生的 `CancellationError` 掩盖超时。所有调用点都传入描述当前阶段的标签。
- `connectionTestEventually`：凡是有事件源可以等待的地方（`ConnectionEventStore.updates()`、`session(_:)` 流、句柄的流），改为等待事件，不再轮询。确实没有事件源的，在结果中逐一列出并说明原因。
- 真实进程测试（真实 netd、SIGKILL）中的期限只用来防止挂死，不用来断言速度。期限放宽，例如 30 秒，并在一个地方集中定义，说明理由；断言不得放宽。
- App 侧的 `waitForAirTTYTerminalState` 已经由 Observation 驱动；检查 `nextAirTTYTestEvent` 的期限和错误报告，按同一原则修改。

## 硬性要求
- 不得通过重试、放宽断言或跳过测试来「修复」。
- 生产代码中不得新增 sleep、轮询或固定超时。
- Swift 文件不超过 500 行；Swift 6 严格并发；不 commit；不修改 P1-00。

## 验收
```sh
for i in $(seq 5); do swift test --disable-sandbox --build-system native --package-path Packages/SSHMonKit --scratch-path .build/spm-sshmonkit || break; done
./scripts/check-apple-standards.sh && ./scripts/check-go-file-size.sh
./scripts/test-all.sh
```
- Swift 包全量连续 5 次全部通过。
- 在 CPU 满载下：`ConnectionNetdIntegrationTests` 连续 50 次通过；用 `AIRTTY_NETD_KILL_FIXTURE_DIR` 运行 `AirTTYNetdKillTests` 连续 20 次通过。日志中写明施加负载的方法。
- macOS App 测试全部通过；已知的 iOS 门禁和 iOS 构建失败不必修复。

## 交付
- 在 `docs/refactor/cards/P1-05.progress.md` 末尾追加「5c-t（Codex）」一节，先写根因和证据，再写改动。不要写单独的 result 文件。
- 修完后，在 BACKLOG 中把对应的一行标为 ✅。
- 日志写到 `docs/refactor/phase-1-evidence/p1-05ct-test.log`。
