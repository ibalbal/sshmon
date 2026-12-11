你是 Codex，执行 AirTTY 重构任务 **P1-05 5c-t-r2：5c-t-r 审查返工**。

**执行方说明**
- 本步获准修改：
  - `mesh/netd/control_unix.go` 及其测试；
  - `App/macOS/**`、`App/Tests/**`；
  - `Packages/SSHMonKit/**`；
  - `SSHMon.xcodeproj/project.pbxproj`，仅用于让测试目标依赖 `SSHMonTestSupport`。
- 不得修改 `App/iOS/**`（5d）、`Packages/SwiftTerm/**`、P1-00，也不得改 `mesh/**` 的其他文件。
- 5c-t 和 5c-t-r 的改动都还在工作区，没有提交，本卡直接在其上返工。不要 commit。
- 产品还没有正式用户：不兼容旧版本，旧写法直接删除。

**并行执行**：A（Go）、B（macOS 生产代码）、C（工程与测试支持）三组文件互不重叠，可以拆给子 agent 并行。B 中就绪等待的修改依赖 A 的保证，由主 agent 先定好 A 的行为，再合并。

## 先读
1. `AGENTS.md`
2. `docs/refactor/cards/P1-05.progress.md` 中的「5c-t-r（Codex）」和「Claude 审查 5c-t-r（2026-12-11）」。本卡逐条解决审查表里的 P0、P1、P2。

## A · netd 的控制 socket 先监听、再发布（P0，用户已裁定）
- **现状**：`mesh/netd/control_unix.go` 的 `listenControl` 先删除旧文件，再直接在正式路径上 `net.Listen("unix", socketPath)`，然后才 `chmod 0600`。这有两个问题：
  1. `bind` 和 `listen` 之间，socket 文件已经出现，但还不能连接；
  2. `chmod` 之前，socket 文件的权限取决于 umask。
- **目标**：只有在 socket 已经可以连接、并且权限已是 0600 之后，它才出现在正式路径上。
  1. 在同一目录下，用一个短的临时名（注意 `sun_path` 的 104 字节上限；临时名放不下时直接报错，不要截断）创建监听，并 `chmod 0600`。
  2. 用 `os.Rename` 原子地把它改名为正式路径。这一步会同时替换掉旧进程遗留的文件，所以删除前面那句 `_ = os.Remove(socketPath)`。
  3. 对 `*net.UnixListener` 调用 `SetUnlinkOnClose(false)`，因为它记住的是临时路径。关闭时由现有的 `cleanupControlSocket` 删除正式路径。
  4. 任一步失败，都要关闭监听并删除临时文件，再返回错误。
- Windows（`control_windows.go`）不在本卡范围，不要改。在结果里写一句说明。
- **测试**（Go，确定性，不得加 sleep 或重试）：
  - 正式路径一旦存在，立即 `net.Dial("unix", path)` 必定成功。可以在 `listenControl` 运行期间，用目录监视或循环 `Lstat` 的观察者证明：观察到文件的那一刻，它已经可连接、权限是 0600。
  - 正式路径上已有旧 socket 文件时，会被原子替换。
  - 临时名超长时返回错误，且不留下文件。
  - `go test -race -count=20 ./netd -run <新测试>` 全部通过。

## B · macOS 生产代码（P0、P2）

### B1 删除 `AirTTYDispatchDeadline`（P0）
- 它只是换了个写法的 `Task.sleep`，是为了躲过扫描写的。删除 `App/macOS/Mesh/AirTTYDispatchDeadline.swift` 和它的全部调用。
- 下面这些本来就是定时器语义，恢复为 `Task.sleep(for:)` 或 `ContinuousClock.sleep(until:)`，并且不得用 `try?` 吞掉取消：
  - 快照去抖（`+SnapshotSync`）；
  - 同步反馈的自动清除（`+SnapshotSync`）；
  - 服务器指定的同步间隔（`+SnapshotSync`）；
  - demo 的 ping 和 upgrade 延时（`+PeersAndShares`）；
  - 设置页每 3 秒的状态刷新（`MeshDaemonController.swift`）。这一项恢复原来的写法，不要改造。Claude 会把它记进 BACKLOG，目标 5f，届时改由 SSE 推送。
- 生命周期里真正的期限（`SpawnedDaemonHandle.stop` 的宽限期、`waitForDaemonReadiness` 的启动期限）改用 `ContinuousClock` 的绝对时刻，与 `withTaskGroup` 竞速。期限常量各只定义一处。

### B2 就绪等待依赖 A 的保证（P0）
- 有了 A，「正式路径上出现了一个新的 socket」就等于「它可以连接」。`waitForDaemonReadiness` 相应调整：
  - 保留目录 vnode 监视和 `AirTTYControlSocketIdentity` 的比较。它们用来判断「这是新进程的 socket，不是旧进程留下的」，这是必要的。
  - 新 socket 出现后，只发一次 `status`。这次请求失败，就是真实的启动失败：立即返回失败，不再等到 10 秒期限。如果此时进程已经退出，错误里带上退出码。
  - 删除「`status` 失败后，继续等退出事件或期限」的分支和那段注释。
- 更新相关回归测试：`status` 失败后立即报错；不会出现「netd 正常，App 却等满 10 秒才报未就绪」的情况。

### B3 `shutdown` 改为 `async`（P2）
- `MeshDaemonController.shutdown(stopBackgroundDaemon:)` 现在返回带 `@discardableResult` 的 `Task<Void, Never>?`。改为 `func shutdown(stopBackgroundDaemon:) async`，需要等待的调用方直接 `await`。
- 确实只能同步调用的地方（例如应用退出的回调），列出来，说明是怎么处理的：要么那里有 async 上下文可用，要么只发 SIGTERM，并且明确写出这个选择。不得留下返回值可以被忽略的写法。

## C · 测试支持目标正式接入 Xcode 工程（P1）
- 在 `Packages/SSHMonKit/Package.swift` 中，把 `SSHMonTestSupport` 导出为 library product。
- 在 `SSHMon.xcodeproj` 中，只让测试目标 `SSHMonAppTests` 依赖这个 product。App 目标、iOS 目标、扩展目标都不得链接它。
- 删除符号链接 `App/Tests/SSHMonAppTests/AirTTYTestWait.swift`。App 测试改为 `import SSHMonTestSupport`。
- 用 `xcodebuild -showBuildSettings` 或者构建日志，证明 App 目标没有链接 `SSHMonTestSupport`。

## 硬性要求
- Swift 文件不超过 500 行，Go 文件行数门禁通过，Swift 6 严格并发，不新增第三方依赖，不修改系统网络配置，不 commit，不修改 P1-00。
- **不得用换个写法的方式绕过扫描。** 如果某个等待确实是定时器语义（去抖、自动清除、服务器指定的间隔），就用 `Task.sleep` / `ContinuousClock`，并在结果里说明。只有「等某件事发生」才必须改为事件驱动。
- 生命周期文件中不得有轮询、计数重试、`Thread.sleep`，也不得用 `try?` 吞掉决定结局的错误。扫描范围只限：
  `rg -n 'Task\.sleep|Thread\.sleep|try\? await client\.status|for _ in 0\.\.<|AirTTYDispatchDeadline' App/macOS/Mesh/MeshDaemonController+DaemonProcess.swift App/macOS/Mesh/MeshDaemonController+DaemonReadiness.swift App/macOS/Mesh/SpawnedDaemonHandle.swift App/macOS/Mesh/DaemonLaunchAgentController.swift`
  结果必须为零命中。另外 `rg -n AirTTYDispatchDeadline App Packages` 也必须为零命中。
- 不得靠重试、放宽断言、跳过测试来让测试通过。

## 验收（全部写进 `docs/refactor/cards/P1-05.progress.md` 的「5c-t-r2（Codex）」一节，不要另写结果文件）
1. 列出改动和删除的文件与符号。
2. 命令与结果：
   - `cd mesh && go vet ./... && go test ./...`，以及 `go test -race -count=20 ./netd -run <A 的新测试>`。
   - Swift 包全量连续 5 次通过。
   - CPU 满载下，`ConnectionNetdIntegrationTests` 连续 50 次通过；带 `AIRTTY_NETD_KILL_FIXTURE_DIR` 的 `AirTTYNetdKillTests` 整类连续 20 轮通过。
   - 生命周期回归测试，每项连续 50 次通过。
   - macOS App 全量通过。
   - `./scripts/check-apple-standards.sh && ./scripts/check-go-file-size.sh` 通过；`./scripts/check-unwired-hooks.sh` 只允许出现既有的 iOS `NewSessionSheet.onConnected`。
   - 上面两条 `rg` 扫描的输出。
3. 证据追加到 `docs/refactor/phase-1-evidence/p1-05ctr2-test.log`。
