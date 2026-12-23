# NETD-single-instance：结果

工作区：`/Users/y/data/ios/sshmon-wt/netd-single-instance`（未运行 git，未提交）。

## 0. 与卡片方案的差异（AGY-CODE-RULES 第 0 节）
- 卡片要求的二进制身份判断是「用已有信息，比如 binary SHA 和 pid」。我改用**设备号 + inode**：判断正在运行的 netd 进程映射的可执行文件，是不是内置的那个 netd 文件。
- 原因：原来的 SHA 只记在 App 进程内存里（`launchedBinarySHA256`），App 一重启就丢；路径比较又识别不了「同一路径原地重建」，HandsOnDerivedData 就属于这种情况。重建或重装后的二进制是一个新 inode，旧进程映射的还是旧 inode，所以 App 重启后照样能判断。
- 这样可以删掉进程级的哈希缓存单例（`BinaryHashCache.shared`），以及 App 侧那份重复的状态。
- 代价：这个判断依赖 `proc_pidinfo(PROC_PIDREGIONPATHINFO)`。实测对用户机器上正在运行的 netd 做一次完整扫描约 9ms。
- 「临时路径绑定再改名」这条发布路径保留，理由见 §2.3。

## 1. 根因（证据）

### 现场（只读核实，2026-12-23 10:4x）
- `ps`：App 15543 在 10:40:56 启动，1 秒后（10:40:57）拉起 netd 15565。孤儿 netd 8062（10:33，ppid 1）仍在运行。两个都带 `--state-dir …/AirTTY/mesh`，launchd 里没有 `com.airtty.netd`，说明两个都是 App 用 detached 方式拉起的。
- `lsof -U`：只有 15565 在 run 目录下有 socket，内核绑定名是 `.c0e09151b`。8062 已经没有可达的控制 socket。之后 `run/` 变空，`c.sock` 被删掉了。这与 Claude 补充的证据一致：SIGTERM 8062 后，它在退出时删掉了 15565 的 `c.sock`。

### 代码根因（同一族：没有人独占 state-dir 和 socket 路径）
1. **Go：state-dir 没有互斥。** `NewDaemon` 直接读身份、绑 socket、连服务端（HEAD `mesh/netd/daemon_startup.go:40-77`、`daemon.go:375-411`）。同一身份因此可以有两个实例同时在线，互相顶掉。
2. **Go：socket 路径谁都可以抢，退出时也谁都可以删。**
   - `publishControlSocket` 用 rename 覆盖路径上已有的任何东西（HEAD `control_unix.go:65`），会把活着的实例顶掉。
   - `Daemon.Close` 无条件调用 `cleanupControlSocket` 删除这个路径（HEAD `daemon.go:445` 和 `control_unix.go:83-86`）。被顶掉的实例退出时，会把接替者的 socket 删掉。这正是「15565 活着、连着服务端，但 `c.sock` 没了，App 连不上控制通道、显示重连不上」的直接原因。
3. **App：探测失败就直接拉起新进程，不知道是否已有实例。**
   - HEAD `MeshDaemonController+DaemonProcess.swift:63-105`：`probeDaemonStatus(timeout: 1.2)` 只要失败（没有 socket、超时、socket 被删），就进入 `startOrRecoverDaemon` 拉起新进程。这次是 socket 已被删，所以 ENOENT，然后拉起 15565，与 15543 启动 1 秒后拉起的现象吻合。
   - 「已有实例」只靠「socket 在 1.2 秒内回答」来判断，没有结构上的保证。
4. **App：身份判断在 App 重启后失效**（与先前「新 App 连到 15 天前旧 netd、登录报本地组网错误」同类）。
   - `launchedBinarySHA256` 只在本次 App 进程里有值（HEAD `+HotUpgrade.swift:64-68`）。
   - 路径比较（HEAD `+HotUpgrade.swift:69-80`）在「同一路径原地重建」时判定为一致，App 于是复用了旧构建的 netd。

## 2. 设计

### 2.1 Go：state-dir 锁是唯一的单实例所有者
- `NewDaemon` 在 `prepareDaemonConfig` 之后、读身份之前，对 `<state-dir>/netd.lock` 加 `flock(LOCK_EX|LOCK_NB)`（`daemon_startup.go:47`）。所以加锁一定发生在绑定控制 socket、连接 mesh 或服务端之前。
- 拿不到锁时返回 `ErrStateDirLocked`，错误信息里带上持有者 pid。锁文件内容只用于诊断，是否持有以锁本身为准。
- 拿不到锁的进程什么都不碰。`sshmon-netd daemon` 以退出码 **75**（`netd.ExitCodeStateDirLocked`）退出，stderr 输出 `sshmon-netd daemon: another netd instance holds this state directory (<dir>, holder pid N)`（`main.go:41,177-185`）。
- 锁由 Daemon 持有，在 `Close` 中**最后**释放（`daemon.go:417` 的 `defer`），晚于 socket 删除和 mesh 传输关闭。进程崩溃时内核会自动释放锁。
- 应用内嵌引擎（mobile）走的也是 `NewDaemon`，同样受这把锁保护。现有逻辑是先 Close 再重建，`./mobile/...` 测试通过。
- Windows 用 `LockFileEx`（`state_lock_windows.go`），`GOOS=windows go vet` 通过。

### 2.2 Go：socket 路径只由发布它的 listener 删除
- `publishedControlListener` 在发布时记录 socket 的 `FileInfo`。`Close()` 只在路径仍是自己发布的那个文件时（`os.SameFile`，即 dev+inode 相同）才删除（`control_unix.go:96`）。
- 已删除 `cleanupControlSocket`（unix 和 windows 两份），`Daemon.Close` 只关闭 listener。
- Windows 的 TCP 回退指针文件改由 `fallbackEndpointListener.Close` 删除。原生 AF_UNIX listener 关闭时会自行 unlink。

### 2.3 「临时路径绑定再改名」是否还需要：需要，保留
有了锁以后，这次 rename 只会替换已经死掉的持有者留下的残留 socket 文件，不可能再顶掉活着的实例。保留它有两个理由：
- **原子发布**：公共路径出现时，socket 已经在监听并且是 0600。App 的 `waitForAppearance` 依赖「路径出现即就绪」，`TestListenControlPublishesReadySocket` 也覆盖了这一点。
- **替换被 SIGKILL 的持有者留下的残留文件**：不需要「先 unlink 再 bind」，因此没有空窗。

### 2.4 App
- **一个复用步骤 `reuseRunningDaemon`**（`+HotUpgrade.swift:21`），处理已经回答了探测的 netd：
  - 版本兼容，且它映射的可执行文件就是内置文件，则复用；
  - 不一致且有活跃会话，则推迟升级（保留原来的行为）；
  - 不一致且没有会话，则走原有的 `stopExistingDaemonForUpgrade` 停掉它（确认退出），返回 `.replaced`。
- **`launchBundledDaemon`**（`+DaemonProcess.swift:100`）：
  1. 拉起内置 netd。
  2. 如果子进程以 75 退出（`AirTTYDaemonExit.stateDirectoryLocked`，`:174`），说明已有实例持有状态目录。这时清空 `spawnedDaemon`，用 `waitForDaemonReadiness(observing: nil)` 等待持有者回答，然后**回到同一个复用步骤**。
  3. 持有者如果是旧构建，就停掉并**最多再拉起一次**。
  4. 仍然失败就显示横幅「另一个 sshmon-netd 已占用组网状态目录，但控制通道无响应」，然后返回。
  
  拉起次数在结构上有上限（≤2），不会无限重试。
- **身份**：`NetdImageIdentity(fileAt:)` 加上 `isExecuted(by: pid)`，即遍历该进程带执行权限的映射区，比较 dev+inode（`NetdImageIdentity.swift`，`+HotUpgrade.swift:70`）。读不到映射时返回 nil，不判定为不一致。

## 3. 改动文件
- Go 新增：`mesh/netd/state_lock.go`、`state_lock_unix.go`、`state_lock_windows.go`、`state_lock_test.go`、`mesh/netd/cmd/sshmon-netd/single_instance_test.go`
- Go 修改：`mesh/netd/daemon_startup.go`（加锁、`newLockedDaemon`、与 `startMeshTransport` 对称的 `closeMeshTransport`）、`daemon.go`（`stateLock` 字段、Close 末尾释放锁，3628→3621 行）、`control_unix.go`、`control_windows.go`、`control_unix_test.go`、`mesh/netd/cmd/sshmon-netd/main.go`
- 脚本：`scripts/go-file-size-allowlist.txt`（daemon.go 的上限按脚本要求下调到 3621）
- App 新增：`App/macOS/Mesh/NetdImageIdentity.swift`、`App/Tests/SSHMonAppTests/AirTTYNetdSingleInstanceTests.swift`
- App 修改：`MeshDaemonController+DaemonProcess.swift`（448 行）、`MeshDaemonController+HotUpgrade.swift`（226 行）、`MeshDaemonController.swift`、`SpawnedDaemonHandle.swift`、`App/Tests/SSHMonAppTests/MacDaemonLifecycleTests+Regression.swift`（删除针对已删 SHA 缓存的断言）
- 返工（helloRequired）：Go `mesh/conn/wire.go`、`mesh/conn/WIRE.md`、`mesh/connsvc/http_util.go`、`mesh/connsvc/control_protocol.go`、`mesh/connsvc/control_protocol_test.go`、`mesh/connsvc/client_domain_test.go`；Swift `Packages/SSHMonKit/Sources/SSHMonCore/Connection/AirTTYConnectionErrors.swift`、`AirTTYControlNegotiator.swift`（259→288 行）、`Packages/SSHMonKit/Tests/SSHMonCoreTests/ConnectionInvariantTests.swift`、新增 `ConnectionControlHelloRequiredTests.swift`；`App/Tests/SSHMonAppTests/AirTTYNetdSingleInstanceTests.swift`

## 4. 删除的符号
- Go：`cleanupControlSocket`（unix 和 windows 两份）。
- Swift：`BinaryHashCacheEntry`、`BinaryHashCache`（含 `static let shared`）、`MeshDaemonController.cachedBinarySHA256`、`computeCachedBinarySHA256`、`launchedBinarySHA256`，以及 `evaluateUpgradeReason` 里的路径比较分支和 `Bundle.main.bundlePath.hasSuffix(".app")` 判断。

零命中检查：`rg -n "cachedBinarySHA256|launchedBinarySHA256|BinaryHashCache|computeCachedBinarySHA256|cleanupControlSocket" App Packages mesh`，退出码 1，零命中。

## 5. 行为对照（迁移的旧逻辑）

| 旧行为（HEAD） | 新位置 | 覆盖测试 |
| --- | --- | --- |
| 探测成功、版本兼容、同一二进制时复用，并记录 `.reattachedExisting` | `+HotUpgrade.swift:21-35` | `testRestartedAppReusesTheRunningNetdWithoutLaunchingAnother` |
| 版本不兼容且有活跃会话时，进入 pending 并显示横幅，不停进程 | `+HotUpgrade.swift:36-47` | `testHotUpgradePrecheckDefersUntilIdleAndSupportsRestartNow` |
| bridge 升级的 pending 在例行 ensure 中保留 | `preservedBridgeUpgradeReason`（未改） | `testBridgeUpgradePending…` |
| 没有会话时停旧进程，再拉起新进程 | `.replaced` → `launchBundledDaemon` | `testRestartedAppReplacesANetdRunningAnOlderBuildAtTheSamePath`、`testConcurrentRestartNow…` |
| 二进制在运行期间被替换时判定为不一致（原来靠 SHA，只在同一 App 进程内有效） | `isExecuted(by:)` | 同上，加 `testImageIdentityMatchesOnlyTheFileAProcessExecutes` |
| `autoLaunchDaemon == false` 时，探测失败显示横幅 | `+DaemonProcess.swift:65-70` | `testDaemonLink…`（现有用例） |
| 找不到二进制、拉起失败、提前退出时显示横幅 | `startOrRecoverDaemon`（未改，只是返回值改为枚举） | `testDaemonLinkReportsEnsureFailure…`、`testDaemonThatExitsBeforeReadiness…` |

## 6. RED / GREEN

Go 工具链：`/opt/homebrew/opt/go@1.25/bin`（与 `mesh/go.mod` 和 `scripts/lib/go-toolchain.sh` 一致）。环境变量：`GOTOOLCHAIN=local GOFLAGS=-mod=readonly GOPROXY=off`，GOMODCACHE 只读使用主仓库 `.build/gopath`。

- **RED（Go）**：在 scratch 副本里换回 HEAD 源码，运行等价用例（`phase-2-evidence/netd-single-instance/go-red.txt`，用例源码在同目录 `go-red-*.txt`），3 个用例全部 FAIL：
  - `second daemon was created for a state directory another daemon owns`
  - `exiting replaced daemon deleted the successor's control socket`
  - `second netd for the same state dir is still running after 3s; socket replaced=true`
- **GREEN（Go）**：`cd mesh && go vet ./netd/... ./cmd/... && go test -count=1 ./netd/... ./cmd/...`，全部 ok（`go-green.txt`；netd 46s，sshmon-netd、airtty、airtty-hook-bridge 均 ok）。另外跑了以下检查，全部通过：
  - `go test -race` 跑新用例和 `TestListenControl*`
  - `go test ./mobile/...`
  - `GOOS=windows go vet ./netd/`
  - `gofmt -l` 无输出
  - `scripts/check-go-file-size.sh` PASS
  - `scripts/check-unwired-hooks.sh` 退出码 0
- **新增 Go 用例**：
  - `TestSecondDaemonForStateDirFailsBeforeBindingSocket`：同进程内两次 `NewDaemon`。第二次返回 `ErrStateDirLocked`，b.sock 不存在，a.sock 的 inode 不变；第一个 Close 后锁被释放，下一个可以拿到锁。
  - `TestSecondDaemonExitsWithoutTouchingTheRunningOne`：真实子进程。第二个进程以 75 退出，stderr 里有锁的错误信息，运行中实例的 socket 是同一个文件而且仍可连接；第一个收到 SIGTERM 退出后 socket 被删除，第三个能正常启动。
  - `TestClosingReplacedControlListenerKeepsSuccessorSocket`：A 发布后，B 替换同一路径；A 退出后 B 的 socket 仍然存在、仍可连接；B 退出后路径被删除。在同一 state-dir 下，这个场景已经被锁排除，上面的 `TestSecondDaemonForStateDirFailsBeforeBindingSocket` 证明了 B 根本拿不到锁。这个用例覆盖的是「listener 只删除自己的那一项」。
- **RED（App）**：换回 HEAD 的 Swift 源码，只加入新测试，用新 netd 夹具运行（`app-red.summary.txt`）：
  - `testLaunchThatFindsTheStateDirectoryLocked…` FAIL：`本地组网守护进程启动失败（进程退出码 75 · …another netd instance holds this state directory…）`，pid 为 0。
  - `testRestartedAppReplaces…SamePath` FAIL：`the older build was reused`。
  - `testRestartedAppReuses…` PASS。它是回归保护，旧代码本来就能通过。
- **GREEN（App）**：

  ```
  xcodebuild … -derivedDataPath .build/XcodeDerivedData TEST_RUNNER_AIRTTY_NETD_KILL_FIXTURE_DIR=.build/netd-fixture \
    -only-testing:SSHMonAppTests/{AirTTYNetdSingleInstanceTests,MacDaemonLifecycleTests,AirTTYDaemonStatusTests,AirTTYNetdKillTests,MacOSOptimizationRegressionTests} test
  ```

  结果为 `** TEST SUCCEEDED **`，37 个用例 0 失败（`app-green.summary.txt`）。夹具是本工作区用 `go build` 构建的（`.build/netd-fixture`）。这只是开发运行，不能算验收；双轨门禁由 Claude 跑。

## 7. 自查：AGY-CODE-RULES 第 2 节逐条确认
- **绕过所有权**：没有新增单例、关联对象或全局表，反而删掉了 `BinaryHashCache.shared`。
- **豁免与特例**：没有新增布尔参数或环境分支。删掉了 `.app` 后缀判断。退出码 75 是 netd 进程对外的接口，不是专为某个场景开的豁免。
- **事后对账**：没有新增 didSet 或 reconcile。
- **可选依赖加回退**：`isExecuted` 返回 nil 时表示「无法判断」，不当作不一致，这与原来 `executablePath` 返回 nil 的语义相同。没有新旧路径并存，SHA 和路径比较已经整体删除。
- **吞错**：Go 里 `Truncate`/`WriteAt` 写诊断 pid 失败时被忽略。这只是诊断内容，锁本身决定所有权，代码注释里已写明。listener 的 `os.Remove` 沿用原来 cleanup 的做法，没有新增吞错。
- **暂态拼凑**：`DaemonLaunch` 只有两个值，`DaemonReuse` 有三个值，没有组合标志。
- **测试补丁**：
  - 没有用 sleep 来证明先后顺序。只在等待外部进程就绪或退出时用了带超时的条件等待：Go 侧轮询 socket，App 侧用 `waitForAirTTYTerminalState`。
  - `testRestartedAppReplaces…` 中对 `ready` 的断言用了 `XCTExpectFailure`。这是**为一个已有缺陷单独做的明确标记**（见质询 3），不是放宽断言。它是严格模式：缺陷修好之后这条用例会失败，提醒删除标记。其余断言（不是复用、旧进程已退出、新 pid 可读到）都是严格断言。请 Claude 裁定。
- **锁（第 3 条）**：没有新增或修改任何 Swift 锁体，只有测试里的 `FirstStatusTimesOutClient` 的 `NSLock`，锁内只读写自己的 `failed` 字段。Go 侧没有新增 mutex，`flock` 是文件锁。

## 8. 质询
1. **契约字段建议**（未改 JSON）：
   - 现有的 hello（`protocol` + `instanceId`）和 status（`version`、`pid`）里都没有构建或二进制身份字段。
   - 建议在 `/v1/control/hello` 增加 `build: { executableSHA256, startedAt }`，由 netd 启动时对 `os.Executable()` 计算 SHA。这样 App 就不必依赖读取进程内存映射，Windows 和 Linux 也能使用同一规则。
   - 另外，退出码 75 和锁文件 `<state-dir>/netd.lock` 也应该由 Claude 记入 `mesh/CONTRACT.md`。
2. **LaunchAgent 交互**：`Config/LaunchAgents/com.airtty.netd.plist` 的设置是 `KeepAlive{SuccessfulExit=false}`。如果 launchd 拉起的 netd 拿不到锁，以 75 退出，launchd 会按节流间隔（约 10 秒）不断重拉。它每次都立即退出，不会顶掉谁，也不会连服务端，但会空转。
   - 方案一：锁冲突时以退出码 0 退出，launchd 就不会重拉。代价是 App 无法再靠退出码识别「已有实例」，要改成「子进程提前退出后一律回到复用步骤」。
   - 方案二：保留 75，接受 LaunchAgent 模式下每 10 秒空转一次。
   - 我倾向方案一，但这涉及 `Config/` 与退出码契约，不在我的白名单内，请裁定。
3. **已有缺陷（不在本卡范围，P1）**：netd 被替换后（升级或重启），App 控制客户端 `MeshIPCClient` 的协商器还保留着旧实例的 hello。新 netd 会以 `unknown or ambiguous client instance` 拒绝第一个请求；协商器按设计不重放请求，所以第一次 status 必然失败，结果是 ensure 返回 false 并显示「启动失败」横幅，下一次刷新才恢复。
   - `AirTTYNetdKillTests` 之所以通过，是因为链路刷新掩盖了这个问题。
   - 修复需要给 `MeshIPCClientProtocol` 增加「针对新实例重新协商」的能力（Swift protocol 属于契约），或者在服务端为这种拒绝给出明确的「未执行」原因码，请 Claude 出接口卡。
   - 本卡测试曾用 `XCTExpectFailure` 明确标出这个缺陷，返工后已删除（见下方「返工」）。
4. **过渡期**：本次修改之前版本的 netd（例如现场的 8062、15565）不持有锁。如果已经丢了 socket，App 无法发现它们。新版首次运行前，需要由 Claude 在现场手动清理这类孤儿进程。

### 裁定（Claude，2026-12-23）
- 质询 1：不增加 `build.executableSHA256`；退出码 75 和锁文件已由 Claude 写入补丁 E，本卡不改契约文档。
- 质询 2：保留退出码 75，不改 `Config/`。
- 质询 3：在本卡内按 P2-11 补丁 D（`helloRequired`）修复，见下方「返工」。
- 质询 4：现场的旧进程由 Claude 处理。

### 返工：helloRequired（P2-11 补丁 D）
**做了什么**
- Go `mesh/conn/wire.go`：新增冻结错误码 `ErrCodeHelloRequired = "helloRequired"`。`Valid()` 认可它；它不在不可重试列表里，所以 `Retryable()` 为 true。
- Go `mesh/connsvc/http_util.go` `errorStatus`：`helloRequired` 映射为 428 Precondition Required。
- Go `mesh/connsvc/control_protocol.go` `ControlMiddleware`：原来「未知或多个实例头」共用一个分支，现在拆成两个：
  - 带多个 `AirTTY-Instance` 头：仍返回 400 `invalidRequest`（"ambiguous client instance"）。
  - 单个头但本 netd 不认识这个实例：返回 428 `helloRequired`，stage 为 channel。中间件在任何 handler 之前返回，所以请求一定未执行。
- `mesh/conn/WIRE.md` 错误表：新增 428 一行。
- Swift `AirTTYConnectionErrors.swift`：`AirTTYConnectionErrorCode` 新增 `.helloRequired`，解码直接支持（它不是客户端专用码），并归入可重试类。文档注释里的数量由 20 改为 22。
- Swift `AirTTYControlNegotiator`：
  - 原来的 `open` 主体改名为 `private openOnce`，并新增一个 428 分支：解出 `helloRequired`；如果当前 hello 仍是这次请求使用的那个，就作废它，然后抛出。
  - `open` 是唯一的重放所有者：捕获 `helloRequired` 后再调用一次 `openOnce`，后者内部会先 `ensure()` 重新握手，再原样发送同一组 method、path、headers、body、cancelDrain 和 beforeWrite。第二次仍是 `helloRequired` 就直接抛出，不循环。
  - `MeshDaemonController` 和其他调用点都没有加重试。
- 测试：
  - `ConnectionInvariantTests`：错误码数 23 改为 24，可重试集合 6 改为 7（加入 helloRequired）。
  - 新增 `ConnectionControlHelloRequiredTests`（2 个用例）：一是替换实例后第一个请求重放一次并成功（hello 2 次、plan 3 次，重放的 body 与被拒的相同）；二是连续第二次 `helloRequired` 直接抛出，不再重放（plan 恰好 3 次）。
  - Go 新增 `TestUnknownClientInstanceIsRejectedBeforeTheHandler`：未知实例得到 428、`helloRequired`、可重试、stage 为 channel，handler 调用次数为 0；多个头得到 400 `invalidRequest`；hello 之后 handler 正常执行一次。
  - Go 已有的 `TestUnknownInstanceRequiresHello` 期望值由 400 `invalidRequest` 改为 428 `helloRequired`。
  - `AirTTYNetdSingleInstanceTests.testRestartedAppReplacesANetdRunningAnOlderBuildAtTheSamePath`：删除 `XCTExpectFailure`，以及为绕开缺陷加的 `refreshStatusSilently` 补救；`ready` 和 `status.pid == replacement` 改为严格断言。

**删除了什么**
- 中间件里「unknown or ambiguous client instance」合并分支（`rg "unknown or ambiguous client instance" mesh Packages App` 零命中）。
- 测试里的 `XCTExpectFailure` 和 `refreshStatusSilently` 补救（`rg XCTExpectFailure App/Tests/SSHMonAppTests/AirTTYNetdSingleInstanceTests.swift` 零命中）。

**RED / GREEN**
- Go RED（`go-red-hellorequired.txt`，HEAD 中间件加上新测试）：2 个 FAIL。
  - `HTTP status = 400, want 428 ... "unknown or ambiguous client instance"`
  - `unknown instance: 400 invalidRequest ..., handler calls 0; want 428 retryable channel helloRequired`
- Swift RED（`swift-red-hellorequired.txt`，HEAD 协商器加上新测试）：2 个 FAIL。
  - 替换用例抛出 `CancellationError`：请求没有重放，400 响应被当成业务结果。
  - 二次用例的计数为 `[2, 2]`，期望 `[2, 3]`。
- Go GREEN（`go-green-rework.txt`）：`go vet` 加 `go test -count=1 ./conn/... ./connsvc/... ./netd/... ./cmd/...` 全部 ok；另外 `./internal/testkit/...`、根包 `.` 和 `./mobile/...` 也都 ok。
  - 对改动的包跑了 `-race`：ok。
  - `GOOS=windows go build ./connsvc/ ./netd/...`：ok。（`GOOS=windows go vet ./connsvc/` 失败在 `p2_09_rw1_cp4_sshd_test.go:224` 的 `undefined: readPTYFixtureText`，HEAD 上一样失败，与本卡无关。）
  - `gofmt` 干净，`check-go-file-size.sh` PASS，`check-unwired-hooks.sh` rc 0。
- SSHMonKit GREEN：`swift test`（与 `test-all.sh` 相同的 EXTERNAL_TOOLCHAINS_DIR 设置）全量 1028 个测试，只有 2 个失败，都与环境有关，重跑后通过：
  - `ConnectionNetdIntegrationTests`：PATH 上是 go 1.24，换成 go@1.25 后通过。
  - `AgentDiscoveryTests.testDetectAllRuns…`：单独重跑通过。
  - 定向复跑（`swift-green-hellorequired.txt`）：40 个测试，0 失败。
- App（`app-green-rework.summary.txt`，netd 夹具已按新 Go 代码重建）：37 个测试中 36 个通过，`AirTTYNetdSingleInstanceTests` 4 个全部通过（严格断言）。唯一失败的是 `AirTTYNetdKillTests.testRealDaemonKillRecoversLocalAndDirectSSHTerminalsWhenRequested`（"Timed out waiting for observer relaunched isolated netd"），这是本卡之前就存在的竞态，见下一节。

### 新发现：kill 用例的重拉竞态（HEAD 已有，不在本卡范围，P1 候选）
- 现象：SIGKILL 旧 netd 之后，App 没有重新拉起 netd，30 秒超时。在当前机器负载下，大约每 2 到 5 次出现 1 次。
- 证据：
  - 把 HEAD 的 App 和 Swift 文件连同 HEAD Go 夹具整体换回 worktree，迭代运行时第 1 次就同样失败（`app-kill-race-head.txt`），然后已恢复本卡代码。
  - 只换回 HEAD 协商器时也会失败。
  - 所以这个竞态与 helloRequired 重放和锁都无关。
- 根因（临时 NSLog 观测，已全部删除）：
  1. 链路断开后，probe 连到正在死亡的旧进程，得到 `malformedHTTPResponse`。
  2. 接着进入 `startOrRecoverDaemon` 开头的「已拥有 handle 且仍在运行」分支，调用 `waitForDaemonReadiness(observing: handle)`：旧 socket 文件还在，所以 status 立刻失败（`daemonUnavailable`）。此时 `exitIfAvailable()` 还拿不到退出状态，status 任务先于 exit 事件返回非 `.exited` 错误，结果落到通用 catch，返回 false。
  3. 观察者只在下一次链路断开时才会重试，而链路已经处于断开状态，所以永远不会重拉。
- 建议（未实现，请 Claude 裁定）：这个分支应由 handle 的结局决定，即 status 失败时等待该 handle 的 exit 事件，以 deadline 为上限，然后进入替换流程，而不是看 status 和 exit 谁先到。不能改 `waitForDaemonReadiness` 的通用语义，因为 `testNewDaemonSocketStatusFailureReturnsWhileProcessIsRunning` 要求新拉起的进程 status 失败时快速返回。

## 9. 未完成项
- 双轨门禁 `test-all.sh`（由 Claude 跑）。
- kill 用例的重拉竞态：Claude 裁定作为后续小卡「NETD-kill-recovery」在本工作区修复，见文末。

## NETD-kill-recovery（后续小卡，Claude 2026-12-23 裁定）

### 改了什么
- `App/macOS/Mesh/MeshDaemonController+DaemonProcess.swift` `startOrRecoverDaemon`：在「已拥有的 handle 仍在运行」这个分支里，原来只有 `catch AirTTYDaemonStartupError.exited` 会进入替换流程；status 失败之类的其他错误直接落到通用 catch，返回 false。
  - 现在新增 `catch { guard await handle.waitForExit(until: deadline) else { throw error } }`：status 失败后等这个 handle 的 exit 事件，上限是同一个启动 deadline。
  - 在 deadline 前退出：在本次操作内继续往下替换（再拉起一次）。
  - 超时或被取消：抛出原来的 status 错误，由原有通用 catch 显示横幅并返回 false。
  - 结果由 handle 的结局决定，不再看 status 和 exit 谁先到。
- `App/macOS/Mesh/SpawnedDaemonHandle.swift`：`waitForExit(until:)` 由 `private` 改为模块内可见，并补了文档注释。这是已有的唯一实现，没有新增等待逻辑。
- 没有改动的部分：
  - 没有改 `waitForDaemonReadiness` 的通用语义。`testNewDaemonSocketStatusFailureReturnsWhileProcessIsRunning`（新拉起的进程 status 失败时立即返回）仍然通过。
  - 没有加定时重试，也没有依赖观察者再触发一次。

### 删了什么
- 没有删除符号。原来的问题是只有 `.exited` 会触发替换，其他错误被通用 catch 吞成失败；这个隐含分支已经由上面的显式 catch 取代。

### 测试
- 新增 `MacDaemonLifecycleTests.testStatusFailureBeforeOwnedDaemonExitStillStartsReplacement`（文件 `MacDaemonLifecycleTests+Process.swift`，317 行）。它和已有的 `testDaemonExitDuringDownHandlingStartsReplacementWithoutSecondDown`（exit 先到）互为镜像：
  - 用可控的 status 应答和真实子进程 fixture：旧 socket 的确认请求先回 `daemonUnavailable`，这时进程仍在运行，然后才对它 SIGKILL。
  - 断言：替换进程被拉起；ensure 返回 true；`status.pid` 等于新 pid；共拉起 2 次。
- RED（`app-kill-recovery-red.txt`，修复前）：`Timed out waiting for replacement socket status confirmation`，即没有重新拉起。
- GREEN：
  - 相关 App 测试（`app-kill-recovery-green.summary.txt`）：38 个测试，0 失败。范围包括 AirTTYNetdSingleInstanceTests、MacDaemonLifecycleTests、AirTTYDaemonStatusTests、AirTTYNetdKillTests 和 MacOSOptimizationRegressionTests。
  - `AirTTYNetdKillTests.testRealDaemonKillRecoversLocalAndDirectSSHTerminalsWhenRequested` 用 `-test-iterations 10` 连跑（`app-kill-recovery-kill10.txt`）：10/10 通过，`** TEST SUCCEEDED **`。修复前在同样负载下，每 2 到 5 次就会失败 1 次。


## 审查返工 2（Codex REJECT 第 1、4、7 条，按 P2-11 补丁 E.1）

### 做了什么
- **Go `mesh/netd/state_lock.go`**：
  - pid 由「仅诊断」改为契约：拿到锁之后、绑定 socket 之前写入「十进制 pid + 换行」，由新函数 `writeLockHolder` 负责。
  - 写入失败时启动直接报错，不再 `_ =` 吞掉错误。
  - `state_lock_test.go` 新增断言：锁文件内容等于本进程 pid 加换行。
- **App 新增 `NetdLockHolder`**（`App/macOS/Mesh/NetdLockHolder.swift`）负责确定持锁者：
  - 用 `flock(LOCK_EX|LOCK_NB)` 试一次锁，拿到就立即释放，结果为 `.none`；拿不到就读出 pid 再核实。
  - 核实通过得到 `.netd(pid)`：可以是本 App 拉起且仍在运行的子进程，也可以是可执行文件名为 sshmon-netd 的进程。
  - 核实不了得到 `.unverified(pid?)`，这种进程永不发信号。
- **ensure 只剩一个判定入口**（新文件 `MeshDaemonController+LockHolder.swift` 的 `ensureLockHolder`）：每一轮先确定持锁者，再分类处理。
  - `.none`：拉起。
  - 有持锁者：`awaitLockHolder` 先 probe 一次 status。失败后等以下任一事件：新 socket 发布、持锁者退出、截止时间（10 秒）。截止时间到了再补一次 status。
    - 应答：复用；或者在有活跃会话时推迟升级；或者是旧构建，就替换。
    - `upgradeRequired(localNetd)`：替换。先停掉持锁者，再调 `renegotiateControl` 清掉协商器缓存的升级状态，然后拉起。
    - 退出：拉起。
    - 到截止时间仍不应答：已核实的持锁者被停掉后拉起；未核实的不发信号，此时锁已释放就拉起，否则显示横幅后失败。
  - 拉起收到退出码 75：回到「确定持锁者」。一次 ensure 最多拉起 `maximumLaunchesPerEnsure = 2` 次，用完就显示横幅并停止。
  - `autoLaunchDaemon == false` 或 MAS：只 attach，即 probe 一次 status，应答就复用。行为与原来相同。
- **停止与关闭**：
  - `stopLockHolder()` 停掉持锁者并等它退出。未核实的持锁者只走 HTTP `/v1/shutdown`。
  - `daemonStopTarget(for:)` 的目标是已核实的持锁者，或本 App 拉起但未持锁的子进程。
  - `restartNow`、延迟升级、bridge 升级和 `shutdown(stopBackgroundDaemon:)` 都改用这条路径。
- **第 7 条**：`startBundledDaemon` 在 LaunchAgent 回退到 detached 拉起之前，再检查一次 `isShuttingDown`。
- **契约接线（请确认）**：`MeshIPCClientProtocol` 新增 `renegotiateControl(timeout:)`。`MeshIPCClient` 的实现就是调用契约 A（P2-11 interface 第 86 行）里已有的 `renegotiate()`；进程内客户端为空实现，测试桩各加一行。
  - 只在替换了不兼容的持锁者之后调用一次。不加这一步，协商器会一直缓存 `upgradeRequired`，新拉起的 netd 也永远无法就绪。

### 删除的符号（`rg` 零命中，rc=1）
- App：
  - `DaemonReuse`（及其 `.settled`、`.replaced`、`.unreachable`）、`reuseRunningDaemon`、`launchBundledDaemon`。
  - `.unreachable` 之后直接返回 false 的分支，以及「另一个 sshmon-netd 已占用……控制通道无响应」横幅分支。
  - `startOrRecoverDaemon`，由 `startBundledDaemon` 取代，并去掉了开头那个「已拥有 handle 仍在运行」的分支；NETD-kill-recovery 加的 catch 也随之删除，这类情况改由持锁者判定处理。
  - `DaemonLaunch.stateDirectoryOwnedByRunningDaemon`，改为 `.stateDirectoryLocked`。
  - `stopExistingDaemonForUpgrade(reportedPID:)`、`daemonStopTarget(reportedPID:)`，以及 restartNow 和延迟升级里的 `targetPID`。
  - `evaluateUpgradeReason` 里按监听 socket 解析 pid 的逻辑，改由调用方传入持锁者 pid。
  - `SpawnedDaemonHandle.waitForExit` 恢复为 private。
- SSHMonKit：`MeshIPCClient.resolveListeningDaemonPID`、`UnixSocketTransport.listeningPeerPID`。
- 测试：`testLaunchThatFindsTheStateDirectoryLockedReusesTheRunningNetd`，改写为 `testLockHolderThatMissesAStatusIsReusedNotReplaced`（真实 netd）。

### 测试（确定性）
- 新增 `MacDaemonLifecycleTests+LockHolder.swift`。fixture 的假 netd 用 perl 按契约加锁、写 pid，再 exec 到 nc，nc 继承锁。
  - `testIncompatibleLockHolderIsStoppedAndReplaced`：持锁者不兼容时被 SIGTERM 停掉；`renegotiateControl` 调用 1 次；替换成功；共拉起 2 次。
  - `testLaunchThatExitsLockedDeterminesTheHolderAgainAndLaunches`：持锁者死亡后，第一次替换拉起以 75 退出，回到判定后再拉起成功；共启动 3 次，本次 ensure 内拉起 2 次。
  - `testSilentLockHolderIsReplacedAtTheDeadline`：持锁者一直不应答；10 秒截止时间之后的最后一次 status 仍失败，才把它停掉并替换。
  - `testQuittingWhileWaitingForTheLockHolderLaunchesNothing`：等待持锁者期间关闭 App，ensure 返回 false，不拉起任何进程，持锁者保留。
  - `testEnsureStopsAfterTwoLaunchesThatFindTheLockHeld`：两次拉起都以 75 退出后停止，横幅显示「2 次」，不会循环。
- 改写的已有测试：
  - `testDaemonExitDuringDownHandling…` 和 `testStatusFailureBeforeOwnedDaemonExit…`：改成按持锁者等待，旧 socket 上不再发确认请求。
  - `assertStartupStatusFailure`：没有持锁者时直接拉起，不再先 probe。
  - 4 个假 IPC 热升级用例改为由测试进程真实持锁，pid 记录为未核实的 99999、88881、88882、88883：`testHotUpgradePrecheck…`、`testConcurrentRestartNow…`、`testDeferredUpgradeAborts…`、`testBridgeUpgradePending…`。
  - `testDaemonLinkReportsEnsureFailure…`：去掉为旧版 probe 准备的那次失败注入；最后一次 down 改为有持锁者时复用。
- **RED**：新用例依赖新契约符号（锁文件 pid 和 `lockHolder`），在旧代码上无法编译，所以没有单独的 RED 输出。对应的失败行为就是 Codex 审查第 1、4、7 条反例的路径：旧代码在 `.unreachable` 之后直接返回 false，`upgradeRequired` 被当成不可达。**这一项按「无证据」计，列为未完成。**
- **GREEN**：
  - 相关 App 测试（`review2-app-green.summary.txt`）：43 个测试，0 失败。范围包括 AirTTYNetdSingleInstanceTests、MacDaemonLifecycleTests、AirTTYDaemonStatusTests、AirTTYNetdKillTests 和 MacOSOptimizationRegressionTests。
  - kill 用例用 `-test-iterations 10` 连跑（`review2-kill10.txt`）：10/10 通过，`** TEST SUCCEEDED **`。
  - SSHMonKit 全量 1028 个测试，0 失败。
  - Go（`review2-go-green.txt`）：`./netd/... ./cmd/... ./conn/... ./connsvc/...` 全部 ok；`-race` ok；`GOOS=windows go build ./netd/...` ok。
  - `check-go-file-size` PASS，`check-unwired-hooks` rc 0。
  - Swift 文件都不超过 500 行：DaemonProcess 420、LockHolder 189、HotUpgrade 179。

### 自查与偏差（请裁定）
1. **未核实的持锁者**：契约写的是「视为没有可信的持锁者，等到截止时间」。实现是：永不对它发信号；它在 socket 上能应答就按 status 分类，替换时只用 HTTP shutdown；不应答就等到截止时间，此时锁已释放就拉起，否则显示横幅后失败。
   - 理由：pid 有可能尚未写入，或被别的进程复用。这时发信号可能误杀，但通过 socket 请求退出是安全的。
2. **核实方式**：本 App 拉起并仍在运行的子进程，pid 与锁文件一致就算已核实，与「可执行文件名为 sshmon-netd」并列。
   - 理由：这个子进程本来就是从内置 netd 拉起的。测试 fixture 也靠这一条（它是脚本，可执行文件路径不是 sshmon-netd）。
3. **截止时间**：每一轮判定使用自己的 10 秒截止时间，拉起使用 `startBundledDaemon` 自带的 10 秒。最坏情况下一次 ensure 约 50 秒（3 轮判定 + 2 次拉起），但不会循环。
4. **刻意保留的 catch**：`replaceIncompatibleLockHolder` 里 `renegotiateControl` 的 `catch {}` 是有意为之。持锁者已被停掉，hello 找不到 netd 是预期结果，同时也清掉了缓存的升级状态；如果仍返回 `upgradeRequired`，会走单独的分支显示横幅并失败。
5. **不改**：第 2、3、5、6 条由 Claude 记入 BACKLOG。

## 重新设计（补丁 F/F.1）· 进度（2026-12-23）——**被取代**：见下节「最终设计（补丁 F/F.1/F.2）」；本节所列「停在半路」各项已按 F.2 撤回

**已完成**（先 RED 后 GREEN；RED `phase-2-evidence/netd-single-instance/patchF-go-red.txt`，GREEN 含 -race `patchF-go-green-lockwait.txt`）：
- `--lock-wait=<时长>|forever`（CLI 默认 10s；`netd.Config.LockWait`，0 表示只试一次，`netd.LockWaitForever` 表示不设截止时间）。实现在 `mesh/netd/state_lock.go` 的 `lockWithin`：每 25ms 重试一次 `LOCK_NB`。锁文件里的 pid 改为仅供诊断（撤销 E.1）。
- `--exit-with-parent`：stdin 读到 EOF 或出错时调用 `RequestShutdown`，主循环随后执行 Close（`mesh/netd/cmd/sshmon-netd/main.go`）。
- `Config/LaunchAgents/com.airtty.netd.plist` 的 ProgramArguments 增加了 `--lock-wait=forever`。
- 测试：
  - `TestLockWaitForeverOutlastsAFiniteWaitAndTakesOver`（netd）；
  - `TestLockWaitTakesOverFromAnExitingHolder`（真实进程：有限等待以 75 退出，forever 等待接管后只剩一个就绪实例，之后再启动的实例以 75 退出）；
  - `TestExitWithParentShutsDownAtStdinEOF`（真实进程：关闭管道后以 0 退出、删除 socket、释放锁）；
  - `TestSecondDaemonExitsWithoutTouchingTheRunningOne` 改为传 `--lock-wait=0`。

**停在半路**（已写的代码按指令原样保留，未回退）：
- shutdown 的 `expectedInstance`/`ifIdle` 与 409 `instanceMismatch`/`busy`：
  - 已写：`netd/control.go` 的处理函数、`ptyhost.Host.CloseIfIdle`/`ErrHostClosed`（含 `ptyhost/close_if_idle_test.go`）、`conn.ErrorCode.HTTPStatus()`（取代并删除了 `connsvc.errorStatus`）、`proto.ControlShutdownRequest`。
  - 未做：netd 处理函数的测试、WIRE.md、Swift 错误码、`control_routes.go` 改用 `proto.ControlShutdownPath`。
  - 现状：shutdown 必须带请求体，而 Swift `MeshIPCClient.shutdown` 仍发 `{}`，会得到 409。netd 夹具尚未重建。
- 版本豁免：`connsvc.versionIndependent` 已写，现有 hello 412 用例 `TestControlProtocolHello`、`TestRuntimeControlProtocol`、`TestControlProtocolAfterAuthentication` 失败，尚未处理。
- hello 构建身份：`proto.ControlBuild`、`netd.ExecutableBuild`、`Config.Build`/`Hooks.Build` 已写，main 在启动时计算。golden 未更新，所以 `TestAirTTYContractGoldens` 失败。
- `check-go-file-size`：`netd/control.go` 为 673 行，超过 651 行上限（来自 shutdown 处理函数）。
- App 侧：本轮未改任何文件，仍是返工 2 的状态。

## 最终设计（补丁 F/F.1/F.2）（2026-12-23，本卡最终形态）

### 设计

**原则**：App 不按 pid 给任何进程发信号，只做三件事：注册、对话、请求退出。

**netd 的生命周期所有者**：
- 托管模式下是 launchd。
- 随 App 模式下是 App 子进程的 stdin 管道。
- 「程序文件换了没有」「能不能安全重启」两件事只由 netd 自己判断。

**Go**
- **撤回**（F.2）：shutdown 扩展（`expectedInstance`/`ifIdle`/409/`CloseIfIdle`）、版本豁免、hello build，连同它们的测试和错误码一起撤回。
  - `connsvc/control_protocol.go`、`http_util.go`、`service.go`、`conn/wire.go`、`proto/control_protocol.go` 恢复到 preF 状态。
  - `netd/control.go` 恢复后，status 部分移到新文件 `netd/control_status.go`。control.go 现为 628 行，上限 651。
  - 原来失败的 4 个用例恢复通过。
- **保留**（F/F.1）：
  - `--lock-wait=<时长>|forever`，CLI 默认 10s。
  - `--exit-with-parent`。
  - 75 `ExitCodeStateDirLocked`。
  - plist 带 `--lock-wait=forever`。
- **新增**（F.2）：
  - `netd/daemon_restart.go`（另有 `_unix`/`_windows`）：
    - 启动时记录 `os.Executable()`+`EvalSymlinks` 的 (dev, inode, size, mtime)，之后每 5 s stat 一次。
    - 状态只由 netd 持有，状态机为 none → pending → sealed，用 atomic 实现。
    - 文件消失时不触发，等它重新出现；值变了就视为程序被替换。
    - **只改 mtime（touch）也算替换**，测试 `TestTouchedExecutableCountsAsReplaced` 注明了这一点。
  - `ptyhost.Host.SealIfIdle()`：在 `m.mu` 内判断「无会话且无在建会话」，并原子地置 `sealed`。之后 `reserveSlot` 返回 `ErrHostSealed`。
  - 空闲时：`RequestShutdown` → Close → main 返回 `ErrBinaryReplaced` → 以 **76** 退出。
  - 有会话时：设置 `pendingRestart`，发布 daemonStatus。不轮询：由 ptyhost 的 `WithSessionCountChanged`（会话数变化）回调触发重新判断。
  - `/v1/status` 增加可选字段 `pendingRestart: {"reason":"binaryReplaced","liveSessions":N}`，定义在 `proto/pending_restart.go`。WIRE.md 已同步。

**App**
- **运行模式**：每次 ensure 判定一次。
  - **托管**：要求打包了 plist，且 agent 服务于本 controller 的路径。系统实现只认默认路径，所以测试和开发用的自定义路径永远不会交给 launchd。
    - `.enabled`：`kickstart`（不带 `-k`），然后 hello；无应答时等新 socket，直到截止时间。
    - `.requiresApproval`：显示提示，本次改用随 App 模式。
  - **随 App**：先 hello，有应答就用它。否则拉起子进程 `daemon … --lock-wait <截止时间一半>ms --exit-with-parent`，参数里有 `NetdChildSpawner`、stdin 管道、`SETSID|CLOEXEC_DEFAULT`。
  - **只连接**：MAS 或 `autoLaunch=false`，只做 hello。
- **子进程退出**（`SpawnedDaemonHandle` 只负责收尸和关管道）：
  - 76：立即重拉，不退避。
  - 已服务过的子进程崩溃：从退避第 1 步（1 s）开始。
  - 从未就绪的子进程：由发起的 ensure 报错，不重拉。
  - 75：提示「另一个 AirTTY 后台进程无响应」，告诉用户去活动监视器结束 sshmon-netd，不提供按钮。
- **重连**：controller 只持有一个 `daemonRecoveryTask`，按 0/1/2/5/10/30 s 重试，之后每 30 s 一次。链路恢复或退出 App 时取消。等待时间由注入的 `recoveryDelay` 决定，测试记录等待而不真的等。
- **提示**（`NetdNotice` / `NetdNoticeAction`，界面 `Views/NetdNoticeCallout.swift`，挂在 `MeshNetworkView` 横幅位置）：

  | 情形 | 文案 | 动作 |
  | --- | --- | --- |
  | 等待用户批准后台运行 | 「允许 AirTTY 在后台运行…」 | 「打开登录项设置」（`SMAppService.openSystemSettingsLoginItems`） |
  | 后台服务无应答 | 「后台服务无响应」 | 「重启后台服务…」 |
  | `pendingRestart` | 「AirTTY 后台服务已更新，将在 N 个本机会话结束后自动重启」 | 「立即重启…」，确认框写「将结束 N 个本机会话」 |
  | hello 返回 `upgradeRequired target=localNetd` | 同一条，另加「重启前部分功能不可用」 | 同上 |
  | `target=app` | 「请更新 AirTTY」 | 无 |
  | 只连接模式 | 只显示文字 | 无 |

  - 确认后：托管模式执行 `kickstart -k`；随 App 模式关闭管道，等子进程退出后重拉。
  - 确认对话框绑定打开时的提示（AGY 第 2 条）。确认时提示已变，就显示「后台服务状态已变化，未执行重启」。
- **退出 App**：
  - 默认：托管模式下 netd 继续运行；随 App 模式下关闭管道。
  - ⌥⌘Q：托管模式通过 socket 发 `shutdown`；随 App 模式关闭管道并等子进程退出。
  - 两种情况都不发信号。

### 改动文件

**Go**：
- 新增：`mesh/netd/daemon_restart.go`、`daemon_restart_unix.go`、`daemon_restart_windows.go`、`control_status.go`、`daemon_restart_test.go`；`mesh/proto/pending_restart.go`；`mesh/ptyhost/seal_if_idle_test.go`。
- 修改：`mesh/netd/daemon.go`、`daemon_startup.go`、`state_lock.go`、`state_lock_test.go`、`state_tx_guard_test.go`、`control.go`；`mesh/netd/cmd/sshmon-netd/main.go`、`single_instance_test.go`；`mesh/ptyhost/host.go`、`create.go`；`mesh/conn/WIRE.md`；`scripts/go-file-size-allowlist.txt`；`Config/LaunchAgents/com.airtty.netd.plist`。
- 恢复到 preF：`connsvc/control_protocol.go`、`http_util.go`、`service.go`，`conn/wire.go`，`proto/control_protocol.go`。
- 删除：`netd/executable_build.go`、`ptyhost/close_if_idle_test.go`。

**App**：
- 新增：`App/macOS/Mesh/MeshDaemonController+NetdLifecycle.swift`、`NetdNotice.swift`、`NetdChildSpawner.swift`、`Views/NetdNoticeCallout.swift`。
- 修改：`App/macOS/Mesh/MeshDaemonController.swift`、`+DaemonProcess.swift`（只剩日志、目录、睡眠断言）、`+DaemonReadiness.swift`、`SpawnedDaemonHandle.swift`、`DaemonLaunchAgentController.swift`、`Views/MeshNetworkView.swift`；`Packages/SSHMonKit/Sources/SSHMonCore/Mesh/MeshDaemonModels.swift`（`MeshPendingRestart`，删版本比较）；`Packages/SSHMonKit/Sources/SSHMonSSHMac/MeshIPC/MeshIPCClient.swift`（删 pid 路径识别）。
- 删除：`NetdLockHolder.swift`、`NetdImageIdentity.swift`、`MeshDaemonController+LockHolder.swift`、`MeshDaemonController+HotUpgrade.swift`。

**测试**：
- 新增：`MacDaemonLifecycleTests+RunModes.swift`、`TestSupport/AirTTYNetdLifecycleTestSupport.swift`（mock launchd、记录等待、假 netd）。
- 重写：`MacDaemonLifecycleTests+Process.swift`、`AirTTYNetdSingleInstanceTests.swift`。
- 修改：`MacDaemonLifecycleTests.swift`、`+Regression.swift`、`MacOSOptimizationRegressionTests.swift`、`SSHMonSSHMacTests/SFTPAndWorkspaceLayoutTests.swift`（删版本比较断言）。
- 删除：`MacDaemonLifecycleTests+LockHolder.swift`。

### 删除的符号（`rg` 零命中，范围 App Packages mesh scripts，不含 .md）

证据：`phase-2-evidence/netd-single-instance/patchF2-deleted-symbols.txt`，每行一个符号，全部为 `-> 0`。

- **持锁者与 pid**：`NetdLockHolder`、`lockHolder`、`stopLockHolder`、`daemonStopTarget`、`handle(forLockHolder:)`、`ensureLockHolder`、`maximumLaunchesPerEnsure`、`isSSHMonNetdProcess`、`executablePath(forPID:)`、`observingExternal`、`stopGracePeriod`、`stop(forceOnTimeout:)`、`exitIfAvailable`、`AirTTYDaemonExit.unavailable`。
- **detached 拉起**：`DetachedDaemonSpawner`、`startBundledDaemon`、`spawnDaemon`、`finishDaemonStartup`、`DaemonLaunch`、`isDaemonManagedByLaunchAgent`、`launchAgentUnavailable`、`requestStartIfBundled`、`startRegistered`、`DaemonLaunchMode`、`recordLaunchMode`、`lastLaunchMode`、`DaemonLaunchAgentStatus.displayMessage`、`daemonStartupTimeout`（改为 init 参数 `startupTimeout`）、`usesDefaultDaemonPaths`。
- **App 侧升级与构建比对**：`NetdImageIdentity`、`PendingDaemonUpgrade`、`DaemonUpgradeAction`、`pendingDaemonUpgrade`、`evaluateUpgradeReason`、`preservedBridgeUpgradeReason`、`recordPendingDaemonUpgrade`、`handlePendingDaemonUpgrade`、`restartNowForPendingUpgrade`、`deferDaemonUpgradeUntilIdle`、`reconcilePendingDaemonUpgrade`、`performDeferredUpgradeIfStillIdle`、`restartDaemonForBridgeUpgrade`、`isPerformingDeferredUpgrade`、`upgradeCompletionGeneration`、`lastUpgradeSucceeded`、`allowUpgradeCheckWithInjectedClient`、`minimumRequiredDaemonVersion`、`isVersionCompatible`。
- **Go 半成品**：`ExecutableBuild`、`ControlBuild`、`CloseIfIdle`、`ErrHostClosed`、`versionIndependent`、`ControlShutdownRequest`、`instanceMismatch`、`expectedInstance`。
- **测试**：`AirTTYDaemonProcessFixture`、`holdUnverifiedNetdLock`、`UpgradeProbeIPCClient`、`FirstStatusTimesOutClient`、`MockLaunchAgentService`（由 `AirTTYMockLaunchAgentService` 取代）。

**保留的符号**：
- `renegotiateControl`：有新的调用方 `probeDaemonStatus`。缓存的 `upgradeRequired(localNetd)` 可能属于已经自重启的旧 netd，所以要用一次新 hello 核对。

**零信号**：`rg 'kill\(|SIGTERM|SIGKILL' App/macOS` 零命中（rc=1）。下列命中都在测试里，由测试自己发信号模拟崩溃，算夹具例外：
- `MacDaemonLifecycleTests+Process.swift:71`
- `AirTTYNetdKillTests.swift:106`、`:218`、`:291`
- 假 netd 是 perl 脚本，读到 stdin EOF 或控制 FIFO 的退出码时自行退出，不收信号。

### 测试（先 RED 后 GREEN）

**Go**：
- RED：`patchF2-go-red.txt`，编译失败，缺 `ErrHostSealed`、`PendingRestart`、`ExitCodeBinaryReplaced`。
- GREEN：`patchF2-go-green.txt`，vet、`go test ./...`、`-race`、windows build、gofmt 都通过。
  - `TestReplacedExecutableRestartsAnIdleDaemon`
  - `TestReplacedExecutableWaitsForTheLastSession`（liveSessions 2 → 1 → 76）
  - `TestExecutableCheckIgnoresAccessAndWaitsForAMissingFile`
  - `TestTouchedExecutableCountsAsReplaced`
  - `TestSealIfIdleRefusesWhileBusyAndBlocksLaunchesOnceSealed`
  - `TestReplacedExecutableExitsWithBinaryReplaced`（真实进程，76）
  - lock-wait 与 exit-with-parent 的用例见上节。
- netd 夹具已从 worktree 源码重建：`.build/netd-fixture`。

**App RED**：`patchF2-app-red.txt`。
- 实现先于测试写完，所以 RED 采用变异法：对 `MeshDaemonController+NetdLifecycle.swift` 注入 10 处行为变异后运行，15 个用例失败，之后恢复原文件（`diff -q` 无差异）。
- 每条要求的用例都在其对应的变异下失败。

**App GREEN**：`patchF2-app-green.txt`，46 个用例全部通过，覆盖 MacDaemonLifecycleTests、AirTTYNetdSingleInstanceTests（真实 netd）、AirTTYDaemonStatusTests、AirTTYNetdKillTests、MacOSOptimizationRegressionTests。

| 要求 | 用例 |
| --- | --- |
| F.1 #1 托管：已启用时 kickstart 并复用 | `testManagedModeKickstartsTheEnabledAgentAndUsesItsNetd`（kickstarts `[false,false]`，零拉起） |
| F.1 #2 需要批准 | `testManagedModeAwaitingApprovalShowsTheNoticeAndRunsWithTheApp`（提示、登录项动作已接通、本次走随 App） |
| F.1 #3 已有实例应答不拉起 | `testWithAppUsesAnAnsweringNetdWithoutLaunching`；真实 netd：`testSecondAppUsesTheRunningNetdWithoutLaunchingAnother` |
| F.1 #4 子进程被杀后退避重拉 | `testWithAppRelaunchesAChildThatDiedAfterTheFirstBackoffStep`（等待 `[1s]`）；kill 用例 ×10 |
| F.1 #5 退出 App 后管道 EOF，netd 退出并释放锁 | `testAppQuitClosesThePipeAndTheChildReleasesTheLock`（退出码 0，锁已释放）；真实 netd：`testAppQuitEndsItsNetdAndReleasesTheStateDirectory` |
| F.1 #9 无应答 | `testUnresponsiveManagedNetdRestartsOnlyAfterConfirmation`（确认前 kickstarts 只有 `[false]`；确认目标已变时不执行；确认后 `-k`） |
| F.1 #10 只连接模式零拉起 | `testAttachOnlyLaunchesNothingAndOffersNoRestart` |
| F.1 #11 非自有进程零信号 | `testUnresponsiveLockHolderIsReportedAndLeftRunning`；真实 netd：`testLockHeldByAnUnresponsiveProcessIsReportedAfterTheLockWait`（等锁 2 s 后 75，持锁者仍存活） |
| F.2 `pendingRestart` 提示与确认 | `testPendingRestartShowsTheSessionCountAndRestartsOnlyAfterConfirmation`（N=3，确认前不执行；会话数变为 2 后旧确认显示「已变化，未执行」）；随 App 模式：`testConfirmedRestartClosesTheChildPipeAndRelaunches` |
| F.2 随 App 模式下 76 立即重拉 | `testWithAppRelaunchesAChildThatExited76AtOnce`（等待 `[]`）；真实 netd 端到端：`testReplacedNetdRestartsItselfAndTheAppRelaunchesIt`（rename 替换程序文件，约 6 s 内 76，新 pid 应答） |
| F.2 `target=app` | `testAppUpdateRequiredShowsTheNoticeAndRestartsNothing`；`target=localNetd`：`testLocalNetdUpgradeRequiredShowsTheRestartNotice` |
| 重连退避 | `testRecoveryRetriesWithTheBackoffSequenceUntilNetdAnswers`（1,2,5,10,30,30）、`testLinkUpAndShutdownCancelTheRecovery` |

**其他**：
- kill 用例 ×10：`patchF2-kill-x10.txt`，10/10 通过。
- SSHMonKit 全量：`patchF2-sshmonkit.txt`，1028 个用例，0 失败，1 个跳过（原有）。
- `check-go-file-size` PASS；`check-unwired-hooks` PASS。
- MAS 轨道 `build-for-testing` 成功。
- Swift 文件都不超过 500 行，最大的是 `MeshDaemonController.swift`，469 行。

### 自查（AGY-CODE-RULES 第 2 节）

**锁体**：
- `SpawnedDaemonHandle.recordExit`：锁内只做 waitpid 和记录；`source.cancel()`、关管道、通知等待者都移到锁外。
- `releaseParentPipe`：锁内只取出句柄。
- `SealIfIdle`、`reserveSlot`：锁内只读写字段。
- 测试替身的锁内只改计数。

**逐项确认**：
- 没有单例或静态缓存（`recoveryBackoff` 是常量）。
- 没有豁免标志或测试专用分支。`serves(controlSocketPath:stateDirectory:)` 在生产中有实际含义：agent 只服务默认路径。
- 没有新增 didSet，并删除了 `applyStatus` 里的升级 reconcile。
- 没有 `try?`：关管道用 do/catch 加 `assertionFailure`，退出 App 时 shutdown 请求失败会记日志。
- 测试不靠 sleep：等待由注入的 `AirTTYRecoveryPauses` 记录，hold 模式靠流挂起直到取消。

### 与卡片的偏差和说明（请裁定）

1. **随 App 模式的 `--lock-wait`**：取截止时间的一半（默认 5 s，而不是 CLI 默认的 10 s）。这样 75 能在 App 的截止时间之前报告出来，不会被当作「无应答」。
2. **托管模式**：「已启用就 kickstart」每次 ensure 都执行（不带 `-k`，不影响正在运行的实例）。无应答时，只把截止时间到达映射为「后台服务无响应」，其他错误显示普通横幅。
3. **`liveSessions` 的计数**：沿用 `activePTYCount`，所以已退出但未关闭的会话也算在内。
4. **提示的显示位置**：`MeshNetworkView`（组网与协作页），与现有 `bannerMessage` 在同一位置。工作区内暂不显示，建议进 BACKLOG。
5. **BACKLOG 建议**：
   - 在建会话预约失败时 ptyhost 不发会话数事件，pending 的重启要等下一次会话数变化才重新判断。
   - `MacDaemonLifecycleTests+Regression`、`AirTTYDaemonStatusTests` 中原有的几个用例仍用默认路径（只连接模式加注入的 client），建议改为隔离路径，原因见下一节。

### 现场事故（必须告知）

14:00 跑 App RED 变异时，变异 6（只连接改为随 App）作用到了我新写的两个重连用例。这两个用例当时使用默认路径，结果用测试包里的 `Helpers/sshmon-netd` 在**用户默认的 state dir 和 socket** 上拉起了一个 netd。

**后果**：
- 用户正在运行的 netd（pid 25655，HEAD 构建，没有 flock）仍然活着，但默认 socket `~/Library/Application Support/AirTTY/run/c.sock` 已经不存在。原因是：我的子进程（日志里的 holder pid 25081）拿到锁，用 rename 顶替了 socket；测试结束后它退出，删除了自己的 socket。
- `mesh/` 下的 `netd.lock`、`netd.log`、`agent_quotas.json` 在 14:00 到 14:01 之间被改写过。凭据文件没有读。

**已做与未做**：
- 已把这两个用例改成隔离路径（scratch 目录，netd 不存在，mock launchd）。
- 没有启动或停止任何用户进程。
- 恢复现场（重启用户的 netd 或 App，让它重新发布 socket）由 Claude 处理。

## 测试路径隔离（2026-12-23，裁定 ③）

### 设计
- **唯一解析器**：新建 `Packages/SSHMonKit/Sources/SSHMonShared/AirTTYDataPaths.swift`，删除 `DaemonSocketPathResolver.swift`，原有的 socket 三档规则原样搬入。`AirTTYDataPaths.current()` 返回 `Root`，其中包括：
  - `directory`：Application Support/AirTTY；
  - `controlSocketPath`；
  - `stateDirectory`：`mesh`；
  - `inProcessStateDirectory`：`mesh-inproc`；
  - `file(_:)`。
- **唯一覆盖入口**：`AIRTTY_DATA_ROOT`，由测试运行器通过 `TEST_RUNNER_AIRTTY_DATA_ROOT` 传入。它整体搬走根目录，socket 也在内（`<root>/run/c.sock`）。
  - 路径必须是绝对路径，socket 必须放得进 sockaddr_un，否则报错，不回退。
- **XCTest 宿主判定**：`AirTTYProcessKind.isXCTestHost` 满足以下任一条件即为宿主：
  - 环境里有 `XCTestConfigurationFilePath` / `XCTestBundlePath`；
  - 已加载 `XCTestCase` 类。SwiftPM 的运行器只满足这一条（RED 已证实只看环境变量会漏掉它）。

  宿主里没有覆盖变量时，`current()` 直接 `preconditionFailure`，不静默回退到真实路径。`L10n` 和 `AppLanguageStore` 原先各自判定，现在改用同一个判定，`L10n.isRunningUnderXCTest` 已删除。
- **迁移到 `current()` 的调用方**：
  - MeshDaemonController 的 socket 和 state dir；
  - `DaemonLaunchAgentController.serves`；
  - `ApplicationDelegate.inProcessStateDirectory`；
  - MonitoringServices（history 和 Snapshots 所在目录）；
  - `defaultWorkspaceDatabaseURL`；
  - `WorkbenchBotPersistence.defaultURL`，返回值不再是可选；
  - QuotaPopover 和 AutonomySettings 里的 setup 命令。
- **守卫查出的结构问题**：已修。`MeshIPCClient(socketPath:)` 和 `AirTTYLocalPTYClient` 只传了 socket 时，state dir 会落到默认值，于是去读**用户真实 state dir 里的 control.token**，SwiftPM 的 real-netd 用例就是这样中招的。
  - 修法：`UnixSocketTransport`、`MeshIPCClient`、`AirTTYLocalPTYClient` 的 `init(socketPath:stateDirectory:)` 都去掉默认值，socket 和 state dir 必须成对传入。
  - 跟着改的调用方：MeshDaemonController、`AppModel+Workbench`、`AppModel+WorkbenchBots` ×2、`AutonomyDefaultsStore.makeLive`（新增 `stateDirectory` 参数）、`createLocalPTY`，以及 3 个测试。
- **顺带的结构保证**：根目录被覆盖后，`serves()` 不再成立，测试里不可能走托管模式，因此也不会 kickstart 用户的 LaunchAgent netd。
- **测试迁移**：Regression、DaemonStatus 以及所有用默认路径的 App 测试都没有逐个改，全部由覆盖变量结构性接管。
  - GREEN 跑完后，覆盖根目录下出现了 `history.sqlite3`、`workspace.sqlite`、`workbench_bots.json`、`Snapshots`、`mesh`。这说明以前测试会写进用户真实目录的不只是 netd。
  - 少数测试另有调整：
    - `BilingualAndMeshIntegrationTests`（仅 MAS）的断言改为与 `current().inProcessStateDirectory` 比较；
    - `TerminalPerformanceBaselineBench` 原来把默认 socket 和一个临时 state dir 错配在一起，现在两者都取自 `current()`。

### 门禁脚本（`scripts/test-all.sh`，只新增，均在 `step_macos_app` 内）
```
210  # The App test host's only data root (AirTTYDataPaths); without it the host stops.
211  # Under /tmp so <root>/run/c.sock fits sockaddr_un from any checkout path.
212  export TEST_RUNNER_AIRTTY_DATA_ROOT="$(mktemp -d /tmp/airtty-app.XXXXXX)"
213  echo "App test data root: $TEST_RUNNER_AIRTTY_DATA_ROOT"
```
选 `/tmp` 而不是 `$RUN_DIR` 的原因：在本 worktree 下，`$RUN_DIR/.../run/c.sock` 长 106 字节，超过 sockaddr_un 上限，解析器会直接拒绝。

### rg 证明
- `rg "Application Support/AirTTY|applicationSupportDirectory|appSupportDirName" App/Tests`：零命中。
- `Packages/SSHMonKit/Tests` 里剩下的命中全在 `AirTTYDataPathsTests`：它们是纯函数针对虚构 home（如 `/Users/alice`）的期望字面量，不涉及真实路径拼接。另有 `BrandConstantsTests` 断言品牌名。
- macOS 与 SSHMonKit 源码里，`Application Support/AirTTY` 只出现在 `AirTTYDataPaths.swift`。
  - `App/Shared/iOS/MobileAppGroupCache.swift` 是 iOS 沙盒缓存，不属于 macOS 测试宿主。
  - Go 侧 `resolveDarwinControlSocketPath` 是跨进程的镜像实现，LaunchAgent 不传路径。保持不变，只更新了注释。
- 删除符号（`rg -F`，范围 App Packages mesh scripts）全部零命中：
  - `DaemonSocketPathResolver`、`DaemonSocketPathResolverTests`；
  - `defaultSocketPath`、`defaultStateDirectoryPath`、`defaultStateDirectory()`；
  - `isRunningUnderXCTest`、`primaryPath`、`cachesPath`、`temporaryPath`。
  - `resolvePath` 剩余的命中都是无关的 `WorkspaceFileProvider.resolvePath`。证据：`pathiso-deleted-symbols.txt`。

### 测试（先 RED 后 GREEN）
- **RED（SwiftPM）**：`testTheRunningTestProcessIsAnXCTestHost` 在只看环境变量时失败，证明 SwiftPM 运行器原先不受守卫保护。加入类加载判定后，全量 SwiftPM 跑出 `AirTTYLocalPTYLaunchClientTests.testRealNetd…` 触发守卫并崩溃，查出的就是上面的成对路径问题。
- **RED（App）**：不带覆盖变量运行 `MacDaemonLifecycleTests/testDaemonCoalescesFiftyRevisionsDuringBootstrapRead`，宿主报 `Fatal error: AirTTYDataPaths: XCTest host without AIRTTY_DATA_ROOT…`，xcodebuild rc=65。证据：`pathiso-app-red.txt`。
- **拒绝运行的测试**：`AirTTYDataPathsTests.testXCTestHostWithoutOverrideIsRefused` 覆盖两种情况：
  - 纯参数；
  - 本进程的真实环境去掉覆盖变量后，仍被拒绝。

  另有 `testOverrideMovesTheRootAndTheSocket`、`testOverrideMustBeAbsoluteAndFitTheSocketAddress`，原有 socket 分档边界用例全部保留。
- **GREEN**：
  - **macOS App 全量**：522 个测试，0 失败，0 跳过。real-netd 夹具已设置，Kill 和 SingleInstance 用例都实际跑过。证据：`pathiso-app-green.txt`。
  - **SSHMonKit 全量**：Core 1028、SSHMac 94（1 跳过）、Shared 35、Persistence 30、TestSupport 3，0 失败。证据：`pathiso-sshmonkit.txt`。
  - **MAS**：build-for-testing 成功，带覆盖变量跑 `BilingualAndMeshIntegrationTests` 3/3 通过。证据：`pathiso-mas-build.txt`。
  - `check-go-file-size` 和 `check-unwired-hooks` 均 PASS。

### 自查
- 没有单例或静态缓存：`current()` 每次从环境计算。
- 只有一个覆盖入口，没有为测试开的豁免分支。
- 没有 `try?` 或回退：解析失败即 `preconditionFailure`。
- 本节没有新增或修改任何锁体。
- 文件行数：
  - `AirTTYDataPaths.swift` 154 行，其测试 145 行；
  - `MeshDaemonController.swift` 471 行；
  - `AirTTYLocalPTYLaunchClientTests.swift`（757 行）和 `AutonomySettingsTests.swift`（1006 行）原本就超过 500 行，本节各只改了 1 行。
- 已知限制：在 Xcode 界面里直接跑测试，scheme 没有带这个变量，宿主会立即停止并在报错里给出变量名。scheme 按要求没有改；如果需要，可以在 scheme 的 TestAction 里补上（需要一个足够短的路径）。
- 违规自报：曾误执行一次 `git diff --no-index /dev/null /dev/null`。这是空操作，没有读 `.git`。

门禁修复（2026-12-23）：把 `AutonomySyncState` 和 `AutonomyDefaultsStore` 从 `AutonomyAndQuotaSettingsView.swift` 原样搬到同目录新文件 `AutonomyDefaultsStore.swift`（189 行），逻辑一行未改。各文件只留自己用到的 import：视图文件（164 行）只留 SSHMonCore 和 SwiftUI；存储文件用 AppKit、Foundation、SSHMonCore、SSHMonSSHMac、SSHMonShared、SwiftUI。检查结果：check-apple-standards、App build-for-testing、check-go-file-size、check-unwired-hooks 全部通过（rc=0）。

## 最终审查返工（2026-12-23，Codex final REJECT）

审查原文：`docs/refactor/dispatch/NETD-single-instance-final-review-codex.last.md`。契约见 P2-11 接口卡「补丁 F.3」，WIRE.md §daemonStatus 已同步。

### 逐条做法

**P0-1 测试不再可能拉起真实 LaunchAgent。**
- 模式判定只在 `resolveRunMode()` 一处。托管模式只在三个条件同时成立时选：默认数据根（`!dataRoot.isOverridden`）、没有自定义路径、App 打包了 plist。其余一律随 App 模式，而且不调用任何 launchd 接口。
- 控制器改为接收 `dataRoot: AirTTYDataPaths.Root`。`Root.isOverridden` 由 `socketTier == .override` 得出。
- `DaemonLaunchAgentController.init` 不再查询 `currentStatus()`，初始状态是 `.unknown`。
- 删掉了 `serves`、`canManage`（原先按路径判断，与模式判定重复）。
- 新测试 `testOverriddenDataRootRunsWithTheAppAndNeverAsksLaunchd`：覆盖根目录，plist 已打包，代理已启用。结果是随 App 模式，mock 的所有 launchd 调用计数（`serviceCalls`）为 0。
- 测试用的假 netd 改为「临时 home 下的默认根」，所以托管模式的用例仍然全部落在临时目录里。

**P0-2 确认之后会话变了，就不执行。**
- 新增 `POST /v1/restart {"confirmedSessions":[…]}`（`control_restart.go`）。`ptyhost.SealIfSessionsAre` 在同一把锁里完成两件事：封住新会话，并比对存活集合是否与确认时完全一致（数量、ID、无重复，且没有正在启动的会话）。
  - 一致：先写 200，再 `RequestShutdown`，以 76 退出。
  - 不一致：返回 409 `{"code":"sessionsChanged"}`，什么都不做。
- `pendingRestart` 增加 `sessions`，确认框绑定的是这组 ID。
- App 侧：`.restartPending(sessions:)` 走 `client.restart`，`MeshIPCError.sessionsChanged` 时横幅显示「本机会话已变化，未执行重启。」。
- 只有 netd 无应答时（`.unresponsive`，或者旧 netd 返回 `target=localNetd`、`sessions=nil`）才走 `kickstart -k` 或释放管道。这时确认文案是「将结束全部本机会话（数量未知）。」。

**P0-3 随 App 模式下，有会话时被批准了后台运行。**
- 判定为托管模式，但 App 自己的子进程还在时，先对它发 `restart(confirmedSessions: [])`。这复用了同一个原子封口：子进程空闲才会以 76 退出，App 等它退出后交给 launchd。只要子进程还有会话或正在启动会话，netd 就拒绝，App 继续保持随 App 模式。没有新增交接协议。
- 子进程会话数从大于 0 降到 0 时（`applyStatus` → `ensureAfterChildBecameIdle`），重新跑一次 ensure，由模式判定决定是否交接。
- 退出确认：随 App 模式下子进程有会话时，`applicationShouldTerminate` 弹出 NSAlert「退出将结束 N 个本机会话」，选项是「退出」和「取消」。⌥⌘「退出并停止后台会话」本身已表明意图，不再弹框。
- 数量来自 `MeshDaemonController.sessionsEndingOnQuit`：只在 withApp 且有子进程时取 `activePTYCount`，否则为 0。

**P1-4**：在等锁**之前**，用 `StatExecutableImage` 记录程序文件指纹（`Config.Executable`）。测试 `TestImageRecordedBeforeTheLockWaitSeesAReplacementDuringTheWait` 覆盖这一点。

**P1-5**：创建失败、授权失效等释放预约的路径，都通过 `m.updateSessions(releasePendingLocked)` 完成。`updateSessions` 在会话数变化或 `pendingSessions` 减少时，由唯一的所有者发出事件，pending 状态因此能推进。测试是 `TestReleasedLaunchReservationRestartsAPendingDaemon`，以及 `session_count_test` 的新期望值。

**P1-6**：只有连续两次检查（间隔 5 s）看到同一个新指纹，并且文件是可执行的普通文件，才判定为「已替换」。安装过程中的中间态会重置候选指纹。测试是 `TestReplacementWaitsForAStableExecutableFile`。

**P1-7**：`ensureRegistered()` 改为 throws。注册失败时显示 `.backgroundUnavailable(reason:)`「无法启用后台运行：<原因>」，并提供「重试」按钮。「重试」接通的是 `retryBackgroundRegistration()`，它会重新跑 ensure 并真正再次注册；测试里 `registerCalls` 从 1 变为 2，之后由 launchd 接管。

**P1-8**：横幅只有一个所有者，即控制器的 `netdNotices`，顺序是 `[netd 自身（lifecycleNotice ?? pendingRestart）, backgroundNotice]`。批准提示和注册失败另存在 `backgroundNotice`，只由模式判定写入。两条同时存在时都显示，各带自己的按钮，netd 的那条在前。`NetdNoticeCallout` 逐条渲染。测试是 `testApprovalDoesNotHideAPendingRestart`。

**P2-9**：删除了 `--watch-ppid` 和 `startParentWatchdog`（`ppid_unix.go` 和 `ppid_windows.go` 整个文件删除）。父进程生命周期只剩 stdin EOF 这一种机制。

### 删除的符号（`rg` 范围 App Packages mesh scripts，不含 .md，全部零命中）
`SealIfIdle`、`startParentWatchdog`、`watchPPID`、`func serves(`、`.serves(`、`canManage(`、`ensureRegisteredIfBundled`、`netdNoticeAction`、`var netdNotice`、`MeshPendingRestart(liveSessions:`、`restartPending(liveSessions:`。
`--watch-ppid` 只剩 3 处命中，都在 `TestWatchPPIDFlagIsGone` 里，用来断言该 flag 已不存在。被删除的测试是 `seal_if_idle_test.go` 和 `testSystemLaunchAgentServesOnlyTheDefaultPaths`。

### 锁体（新增或修改）
- `ptyhost.SealIfSessionsAre`（在 `m.mu` 内）：只比较 `pendingSessions`、`sessions` 的键和传入的切片，然后设置 `sealed`。不调用外部代码。
- `ptyhost.SessionIDs`（在 `m.mu` 内）：复制键并排序。
- `ptyhost.updateSessions`：锁内只执行传入的 `*Locked` 变更并计算 `changed`，回调在解锁之后调用。
- Swift 生产代码没有新增锁，全部在 MainActor 上。测试 mock（`AirTTYMockLaunchAgentService`、`SequencedUpgradeIPCClient.restart`）的锁体只做计数和取值，`restart` 的应答闭包在锁外调用。

### 测试（先 RED 后 GREEN，全部使用临时根目录）
- **Go RED**：`final-go-red.txt`。采用接口先行、保留旧行为的方式，8 个用例在断言处失败。
- **Go GREEN**：`final-go-green-targeted.txt`。Go 全量 vet + test + `-race`：`final-go-full-race.txt`，64 个包 ok，rc=0。
- **SPM RED**：`final-spm-restart-red.txt`。做法是删掉 409 → `sessionsChanged` 的映射，断言因此失败。
- **SPM GREEN**：`final-spm-restart-green.txt`，3/3。
- **App RED**：`final-app-red.txt`。对第 1、2、3、7、8 条同时做 5 处变异：去掉 `isOverridden` 判断、跳过子进程交接、吞掉注册错误、批准提示遮住其他横幅、跳过 `/v1/restart`。对应的 6 个用例全部失败（23 处断言）。
- **App GREEN**：见下方「结果」。

### 结果（最终代码，全部使用临时根目录）
- **macOS App 全量**：532 个测试，0 失败。证据：`final-app-full.txt`。其中 `MacDaemonLifecycleTests` 加 `AirTTYNetdSingleInstanceTests` 共 37 个，全部通过。netd 夹具已用本轮 Go 源码重新构建，路径是 `.build/netd-fixture`。
- **Kill 用例连跑 10 次**：每次 6 个，10 次全部 0 失败。证据：`final-kill-x10.txt`。
- **SSHMonKit 全量**：0 失败，Core 1044、SSHMac 97（1 跳过）、Shared 35 等。证据：`final-sshmonkit-full.txt`。
- **MAS**：build-for-testing 成功；`BilingualAndMeshIntegrationTests` 加 `MacDaemonLifecycleTests`（MAS 下共 10 个）通过。证据：`final-mas.txt`。
- **三项检查**：`check-go-file-size`、`check-unwired-hooks`、`check-apple-standards` 全部 PASS。证据：`final-checks.txt`。`daemon.go` 缩到 3612 行，allowlist 上限随之从 3614 降到 3612。

### 自查（AGY-CODE-RULES 第 2 节）
- **单例与静态缓存**：没有新增。
- **豁免标志与测试分支**：没有。托管模式的判定只看数据根和 plist。测试用「临时 home 下的默认根」来走托管路径，没有专为测试开的开关。
- **错误处理**：没有 `try?`，没有空 catch。`retireIdleChild` 分开处理两种情况：`sessionsChanged` 表示子进程有会话，保留；其他错误记 NSLog 后同样保留子进程，下次 ensure 再问。
- **didSet**：没有新增。
- **测试等待**：没有用 sleep，全部等事件或状态。
- **确认对象**：在弹框时绑定。`restartPending(sessions:)` 由 netd 原子比对；兜底路径比对当时的 `netdNotices`。不一致时都报「已变化，未执行」。
- **文件行数**：
  - `MeshDaemonController.swift` 482 行；`+NetdLifecycle` 385 行；新文件 `+NetdNotices` 95 行；`NetdNotice.swift` 92 行。
  - `NetdNoticeCallout` 56 行；`ApplicationDelegate.swift` 453 行。
  - 测试文件：`+RunModes` 358 行，`+Process` 339 行，`TestSupport` 308 行。
- **未做自动化测试的部分**：`ApplicationDelegate.confirmQuitEnding` 的 NSAlert 弹框本身。它的数量来源 `sessionsEndingOnQuit` 已有断言：有会话时为 2，launchd 接管后为 0。

### 偏差与说明
- **等待批准期间注册的结果**：若注册后状态是 `notRegistered` 或 `unknown`（不抛错，但也没启用），同样显示 `backgroundUnavailable`，原因写「登录项未能启用」。这样不会静默降级。
- **空闲交接的触发**：只在子进程会话数从大于 0 变为 0 时，以及每次 ensure 时检查。如果用户批准的时候子进程本来就空闲，要等下一次 ensure 才交接。
  - 会触发 ensure 的事件有：链路断开、恢复、点「重试」、App 启动。
  - 本卡没有新增轮询，也没有监听登录项状态变化。
- **夹具进程（只停了我自己启动的）**：
  - 本轮发现一个 11:05 残留的 `connection-ssh` 夹具，pid 47344，来自本工作区早先一次 kill 测试。已用 SIGTERM 停掉，并删除了它的临时目录。
  - 现在没有残留的测试进程。

### 现场事故 2（必须告知）
- **经过**：15:48 做 RED 时，`TestWatchPPIDFlagIsGone` 临时恢复了旧 flag，而且没有传路径。`runDaemonCmd` 因此解析到用户的默认路径，在真实状态目录上起了一个 netd。当时用户的 netd 没有运行。
- **影响**：
  - `~/Library/Application Support/AirTTY/mesh/netd.lock` 和 `session.json` 的修改时间变成 15:48。我没有读这两个文件。
  - 进程退出时删除了它自己的 socket，`run/` 的修改时间因此变成 15:53。
- **处理**：我用 SIGTERM 停掉了自己的测试进程（pid 79633），它正常退出。
- **结构性修复**：
  - 该测试改为传临时路径。
  - `runDaemonCmd` 在 `testing.Testing()` 下，没有给出 `--state-dir` 或 `--control-socket` 就拒绝运行。对应测试是 `TestDaemonCommandRefusesDefaultPathsInTests`。
  - 这条守卫的 RED 只做了编译级验证：在旧代码上跑它，本身就会再次触碰默认路径，所以没有实际运行。

源码复审返工（2026-12-23，复审原文：`docs/refactor/dispatch/NETD-single-instance-final-rereview-codex.last.md`）：

- **改动**：P1-6 判断程序文件「可执行」的方式，从 `Perm()&0o111` 改为以当前进程身份调用 `unix.Access(path, unix.X_OK)`。
  - 实现：`executableByThisProcess`，Unix 版在 `daemon_restart_unix.go`，Windows 版在 `daemon_restart_windows.go`；Windows 没有执行位，所以一律视为可执行。
- **新测试**：`TestReplacementNeedsAFileThisProcessMayExecute`。
  - 场景：文件权限为 0o011，即有执行位，但文件所有者（也就是当前用户）不能执行。这种情况不能判定为程序已替换；改成 0o744 之后才判定。
  - RED：用旧写法时该测试失败。GREEN：改用新写法后通过。证据：`final-access-red.txt`、`final-access-green.txt`。
- **全量验证**：
  - Go vet 通过（含 `GOOS=windows`）。
  - Go 全量测试加 `-race`：没有失败。证据：`final-access-go-full-race.txt`。
  - `check-go-file-size`：PASS。
- **不修**：旧 netd 返回的 `pendingRestart` 缺少 `sessions`。这个字段是本卡新加的，从未发布过不带 `sessions` 的版本，按裁定不做兼容。
