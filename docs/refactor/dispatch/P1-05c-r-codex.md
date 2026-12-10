你是 Codex，执行 AirTTY 重构任务 **P1-05 5c-r：P1-03h 与 5c-1 审查返工，并清理之前遗留的欠账**。

**执行方说明**：本步获准修改 `mesh/**`、`Packages/SSHMonKit/**`、`App/macOS/**`、`App/Tests/**`。不得修改 `App/iOS/**`（5d）、`Packages/SwiftTerm/**` 和 P1-00。工作区里有 P1-03h 和 5c-1 未提交的改动（已经审查，主体通过），在它们的基础上修改。不要 commit。
产品尚无正式用户：不兼容旧版本，旧写法直接删除。

**并行执行**：下面 G 组（Go）和 S 组（Swift）的文件互不重叠，按 AGENTS.md 拆给子 agent 并行；E 项同时涉及 Go 和 Swift，由主 agent 先定好 Go 接口，子 agent 只读不改。

## 先读
1. `AGENTS.md`
2. `docs/refactor/cards/P1-00-interface.md` §10 Q41、Q42、Q44、Q47
3. `docs/refactor/cards/P1-03.progress.md` 的「3h 审查（Claude）」
4. `docs/refactor/cards/P1-05.progress.md` 的「5c-1 审查（Claude）」
5. `docs/refactor/BACKLOG.md` 中 `ensureSignalLoop`、「netd 环境通知和 Mesh 地址发现」、`AgentDiscoveryTests`、`flushQueuedCommandIfNeeded`、`setBanner` 这几行。本卡完成后，把这几行标为 ✅，并写明由哪一步完成。

## G · Go

### G1 删除死代码上的启发式（3h 审查第 1 条）
- 删除 `sshcore.Pool.ActiveClient`、`MeasureRTT`、`ProbeInteractiveCWD`，以及只为它们存在的测试。如果 `ProbeInteractiveCWDOnClient` 仍有生产调用，就保留。
- `activeClientWithFingerprint` 改为只按指纹查找（去掉 `serverID` 参数和选择逻辑），`portforward.go` 同步修改。`byServer` 索引只保留给按主机记录回收使用；如果它也不再有调用方，一并删除。
- 结果中写明：删除前后的生产调用方清单。

### G2 sshcore 指纹改用 HMAC（3h 审查第 2 条）
- `ConnectionFingerprint` 中对口令、私钥、证书的摘要，从 `sha256.Sum256` 改为 HMAC-SHA256，密钥为进程私有的随机 32 字节，与 ControlMaster 的 `controlKey` 来源一致。如果两处可以共用同一把进程密钥，就共用，并说明放在哪里。
- 测试：同一份凭据在同一进程内得到相同指纹，不同凭据得到不同指纹，指纹中不包含明文或无键摘要。

### G3 netd 信令生命周期的数据竞争（BACKLOG `ensureSignalLoop`）
- `mesh/netd/daemon.go` 中，`ensureSignalLoop` 的 `wg.Add(1)` 与 `Daemon.Close` 的 `wg.Wait()` 存在竞争。按 Go 的约定修复：关闭标志和 `Add` 在同一把锁下判断，关闭之后不再 `Add`。或者改由启动时一次性建立的结构化生命周期负责。不得加 sleep 或重试。
- 验收：`go test -race -count=20 ./mobile ./netd` 全部通过，日志写进证据。

## S · Swift

### S1 SFTP 让路窗口的慢启动（5c-1 审查第 2 条）
- `AirTTYSFTPDelayController` 增加 RFC 6817 允许的慢启动：排队时延低于目标的一半（25 ms）时，每收到一个响应，窗口增加一个块（指数增长）；一旦排队时延达到目标的一半，就永久转入 LEDBAT 线性调整。之后如果因空闲回落到下限，也不再重新慢启动；如果你认为应当在长时间空闲后重新慢启动，写进「质询」，不要自行加计时器。
- 确定性测试：在零排队时延下，从一个块涨到 2 MiB 所需的响应数是对数级的；排队时延超过一半目标后，转为线性调整；已有的收缩和基准重新学习测试保持不变。

### S2 `AgentDiscoveryTests` 不再依赖计时（BACKLOG）
- `testDetectAllRunsParallelHandlesEnvNodeShebangAndConfigDirs` 现在用计时判断并发峰值。改为确定性的并发断言：例如用一个计数门闩，要求 N 个探测同时进入后才放行，以此证明它们是并行执行的。不得放宽断言，不得加容差或重试。
- 验收：这个测试连续运行 50 次全部通过，结果写进日志。

### S3 `setBanner` 的来源改为必填（BACKLOG）
- 删除 `MeshDaemonController.setBanner(_:isError:source:)` 中 `source` 的默认值，所有调用点显式写明来源。如果现有的两个来源不够用，可以增加枚举值，但每个值都要有对应的清除规则，或者写明这一类横幅不会被自动清除。

### S4 shell 就绪后再注入，删除固定 200 ms 等待（BACKLOG）
- `SSHTerminalSession+InputAndPaste.swift` 的 `flushQueuedCommandIfNeeded` 现在固定 `Task.sleep(200 ms)` 后注入 shell 集成钩子和排队命令。改为由「shell 已就绪」事件触发：收到第一个 OSC 133 提示符（`A` 或 `B`）就触发；没有 OSC 133 时，以附着后收到的第一块输出为准。
- 这个事件由终端会话现有的输出处理路径产生，每次附着只触发一次，`generation` 变化后作废。不得使用计时器或轮询。
- 测试：
  - 先输出提示符再注入：注入发生在提示符之后。
  - 没有 OSC 133 时，以首块输出触发。
  - 自动新开 shell 后，旧 shell 的就绪事件不会触发新 shell 的注入。

## E · 环境通知只走一个入口（BACKLOG「netd 环境通知和 Mesh 地址发现」，Go 与 Swift）
- 现状：macOS 的睡眠、唤醒和换网事件通过 `ConnectionService.notifyEnvironment` 发给连接服务。Mesh 网络刷新（LAN/NAT 地址发现、重新打洞）在另一条路径上，也会通知 Lifecycle。结果是唤醒和换网时，Lifecycle 会收到两次通知。
- 目标：App 对每个系统事件只调用一次 `notifyEnvironment`。Go 侧由一个入口同时分发给 SSHCore Lifecycle 和 Mesh 的地址发现与打洞。删除 Mesh 刷新路径中对 Lifecycle 的通知，以及 Swift 侧另外触发 Mesh 刷新的那条路径（如果存在）。
- 结果中画出改造前后的调用路径（文字即可），并用测试证明一次唤醒只让 Lifecycle 收到一次通知、Mesh 发现也只执行一次。
- 如果统一入口需要修改 `/v1/conn/*` 的契约，停下来，写进「质询」。

## 硬性要求
- Swift 文件不超过 500 行，Go 文件行数门禁通过；Swift 6 严格并发；不新增依赖；不修改系统网络配置；不 commit；不修改 P1-00。
- 新增的等待一律由事件驱动；不得有 `Task.sleep`、固定超时、轮询、一次性标志、默认返回值的扩展，也不得用 `try?` 吞掉影响结局的错误。
- 以下扫描必须零命中：
  ```sh
  git grep -n "func ActiveClient\|func MeasureRTT\|func ProbeInteractiveCWD(" -- mesh
  git grep -n "source: BannerSource = " -- App/macOS
  git grep -n "Task.sleep(for: .milliseconds(200))" -- App/macOS/Terminal
  ```

## 自查（写进结果）
1. 每一项改了什么、删了什么。
2. E 项改造前后的调用路径。
3. 还有没有补丁写法？有没有更好的设计？

## 验收
在仓库根目录：
```sh
cd mesh && go vet ./... && go test ./... && go test -race -count=20 ./mobile ./netd && cd ..
swift test --disable-sandbox --build-system native --package-path Packages/SSHMonKit --scratch-path .build/spm-sshmonkit
./scripts/check-apple-standards.sh && ./scripts/check-go-file-size.sh
./scripts/test-all.sh
```
- 已知可以不修：iOS 构建在 5d 之前失败；`check-unwired-hooks.sh` 报 iOS `NewSessionSheet.onConnected`。
- macOS App 测试必须全部通过。
- 再跑一次 `AirTTYNetdKillTests` 和 3h 的四流共享 E2E（`bash scripts/e2e/selftest.sh`）。

## 交付
- 在 `docs/refactor/cards/P1-05.progress.md` 末尾追加「5c-r（Codex）」一节。
- 日志写到 `docs/refactor/phase-1-evidence/p1-05c-r-test.log`。
