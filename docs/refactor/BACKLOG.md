# 重构期范围外问题记录

执行代理发现但不属于当前任务卡的问题记在这里，由 Claude 分配到后续阶段。

| 日期 | 发现者 | 位置 | 问题 | 建议阶段 |
| --- | --- | --- | --- | --- |
| 2026-12-24 | GATE-determinism 补项 | `SwiftTermTests.TerminalRenderIsolationRealMetalTests/testRealMetal100CrossSessionMigrationsAndWindowMovesZeroWrongSessionPixels` | MAS 20261224-074204-48821 现场机器负载约 100 时超时。单独核查跨会话迁移、跨窗口移动的帧呈现等待及超时诊断，保留零错会话像素断言。 | P2 |
| 2026-12-24 | GATE-determinism 补项 | 测试夹具及运行器的 `$TMPDIR` | 测试结束后大量临时目录未清理。现场估算 `airtty-cp-test` 约 5.7 万个、`TemporaryDirectory` 约 2.5 万个。按创建者定位来源，在所属任务退出且写入结束后回收本轮目录，覆盖异常退出路径，避免误删并行作业。 | P2 |
| 2026-12-08 | Claude（审 P0-01） | `mesh/server/signal.go` 重连补发 / `handlers_inbox.go` | WS 重连补发判断过期用墙钟，HTTP 路径用 `SetClockForTest` 注入时钟，两处时钟来源不一致（P0-01 测试失败的根因）。审批链统一用服务端时钟源 | P3（3.3 审批链） |
| 2026-12-08 | Claude（审 P0-01） | `mesh/netd/tun_bypass_darwin.go:50-54` 与 `tun_bypass_darwin_test.go:34` | 包级可变测试钩子 `darwinSandboxCheckFn` 被测试改写时，其他测试残留的 magicsock 拨号 goroutine 仍在读 → `go test -race` 报 DATA RACE（`TestDarwinSandboxPhysicalBindAndSysctlRouting`）。迁入 `mesh/conn/bypass` 时改为依赖注入，删除包级测试钩子 | P1（1.3） |
| 2026-12-08 | Claude（审 P0-02） | 本机 PTY 输出路径（`LocalPTYSession` 无 coalescer、主线程解析） | 基线：本机 `cat` 50 MiB 主线程最长阻塞 **13.2 s**、掉帧 99.8%（SSH 路径 102 ms）。阶段 2 验收硬指标：本机最大主线程阻塞 ≤ 100 ms，吞吐 ≥ 基线 | P2（2.1/2.2） |
| 2026-12-08 | Claude（审 P0-02） | `WorkbenchBrokerAndLocalPTYTests.testForkPTY…` | 单独运行通过、全量宿主内失败：多线程 AppKit 进程内 `forkpty` 后 Ctrl-C 不生效、子进程不退出。印证本机 PTY 必须移出 App 进程 | P2（2.1） |
| 2026-12-08 | Claude（审 P0-02） | 工作区未提交的 `App/macOS/Resources/Localizable.xcstrings` | 本次重构开始前已存在的用户改动，82 条缺 `en` 译文，使 `check-apple-standards.sh` 失败。需用户决定：补齐译文或提交/还原 | 用户决定 |
| 2026-12-08 | Claude（P1-02 期间） | `mesh/mobile/machine_id_control_test.go:130` `TestMobileBridge_SetDeviceMachineIDAndNodeApproveDeleteControl` | 既有不稳定测试：在未改动的基线提交上运行 8 次失败 2 次（改动后 8 次失败 3 次）。`RefreshPeers` 与节点注册之间存在时序竞争，peers 列表偶尔为空。与 P1-02 无关。**P1-02 复审（19:13）**：`-race` 整包 3 次失败 1 次，单独跑 5 次第 1 次即失败，已间歇性挡住门禁。**已修（P1-03，2026-12-08）**：根因是 netd 应用 WS `peers_snapshot` 时把待审批对端当作已删除（服务端快照故意不含待审批节点）；`netd/daemon.go` 应用快照时保留 `PendingApproval` 对端，新增 `netd/peers_snapshot_pending_test.go`；`-race -count=15` 全过，见 `phase-1-evidence/p1-03-mobile-flake-fix.log` | ✅ 已修 |
| 2026-12-08 | Claude（P1-02 期间） | `mesh/sshcore/crypto_interactive_test.go:256` | 既有问题：`GOOS=windows go vet ./sshcore/` 报 `undefined: agentDialUnix`，Windows 下 sshcore 测试无法编译（基线提交同样如此）。需加构建标签或提供 Windows 实现 | ✅ 已完成（P1-03f，Unix agent 测试单独加构建标签，Windows vet 通过） |
| 2026-12-08 | agy（P1-04b），Claude 复核 | `mesh/conn/wire.go:380-395` `PromptRespondRequest.ToPromptAnswer` | 返回 `PromptAnswer` 时漏拷贝 §8 Q3 新增的 `Answers` 和 `Reason`，challenge 的答案和取消原因会被丢掉。补拷贝并加往返单测 | P1-02（必修） |
| 2026-12-08 | agy（P1-04b） | `mesh/sshcore/types.go:16-23`、`mesh/conn/wire.go:376` | 没有导出 `PromptChallenge = "challenge"`；`PromptRespondRequest.Reason` 是普通 `string`，没有枚举校验（只允许 `""` 或 `cancelled`） | P1-02（必修） |
| 2026-12-08 | agy（P1-04b） | `mesh/conn/interfaces.go:76` `PlatformCaps` | 缺 §8 Q20 规定的 `BypassTUN bool` | P1-02（必修） |
| 2026-12-08 | agy（P1-04b），Claude 裁定 | `mesh/conn/wire.go:77-86` `ErrorCode.Retryable()` | 按 P1-00 §9 Q22，`sessionNotFound` 改为不可重试；Swift 侧在 P1-05 第 0 步同步 | P1-02（Go）/ P1-05（Swift） |
| 2026-12-08 | Claude（审 P1-04b） | `mesh/conn/wire.go` PTY 控制消息 | 按 P1-00 §9 Q21 新增 `PTYSessionControlMessage` 和 golden `pty-session-control.json`，同一提交里更新 Swift harness 的注册表和计数（§9 Q26）；netd 发送由 P1-03 完成 | P1-02（类型 + golden）/ P1-03（发送） |
| 2026-12-08 | agy（P1-04b） | `mesh/conn/WIRE.md` §2.1、§3.3、§4 | 还留着 §7 的旧表述：trust 只读返回 `403`（应为 `409 trustReadOnly`）；示例错误码写成 `invalid_request` / `auth_failed`（应为 camelCase）；exec 默认超时写成 120 s（应为 60 s，上限 600 s）。另外，状态码表把重复回答 prompt 写成 409，需要与 §8 核对 | P1-02（必修） |
| 2026-12-08 | agy（P1-02） | `mesh/netd/netd_test.go` · `TestCrossAccountGrantTicketAndInstantRevocation` | 旧版拒绝 `PEER_PTY` 后关闭整条 QUIC 连接，和下一条持有效票据的 `PEER_METRICS` 复用连接竞争，导致后者收到前一条流的 `0x1401 unauthorized caller`。 | ✅ 已完成（P1-03 3f4，[race 证据](phase-1-evidence/p1-03f4-race.log)） |
| 2026-12-08 | Claude（审 P1-02） | `mesh/netd/pty_sessions_test.go` | 既有问题：`gofmt -l` 不干净（本卡未改动） | ✅ 已核实（P1-03f，gofmt 无输出） |
| 2026-12-08 | Claude（审 P1-02） | `mesh/mobile/mesh_client.go:1674-1918` peer PTY 重挂 | 对端 PTY 流断开后，在 2 分钟窗口内按 150 ms→2 s 退避重挂。这属于传输层续连，不是 SSH 重连，但与 Lifecycle 的 1/2/4/8/16 s 策略、sleep 期间暂停的语义并存。需要裁定是否并入 Lifecycle，或在 P1-00 中明确把它划为「流内续连」 | ✅ 已完成（P1-03，§10 Q30，PTY 流内续连） |
| 2026-12-08 | Claude（审 P1-02） | `mesh/conn/wire.go`（579 行） | 超过 500 行的文件上限，拆出 `wire_prompt.go` / `wire_pty.go` | ✅ 已完成（P1-03g，按职责拆分并移出文件 allowlist） |
| 2026-12-08 | Claude（复审 P1-02） | `mesh/sshcore/portforward.go`（1267 行，P1-02 +170） | 既有超大文件，超出 500 行约定。建议按 forward 规则管理、重连等待、状态上报拆分 | ✅ 已完成（P1-03g，按职责拆分并移出文件 allowlist） |
| 2026-12-08 | Claude（用户要求） | `mesh/conn/bypass/no_os_mutation_test.go:21-24` `TestNoOSNetworkMutation` | 静态检查只扫 `mesh/conn` 和 `mesh/netd`，没覆盖 `mesh/mobile`、`mesh/sshcore`、`mesh/agent`、`mesh/server`、`mesh/cmd` 等。改为从 `meshRoot` 扫整个 `mesh/`（继续跳过 `_test.go` 与 `testdata/`），并相应提高 `scanned` 下限。2026-12-08 用同一组规则预扫整个 `mesh/` 的非测试代码：无违规（只有 `conn/bypass/bypass_darwin.go:438/444` 读取 `/etc/resolv.conf`，属只读，规则不命中），扩大后应直接通过 | ✅ 已完成（P1-03f，全树扫描，无例外） |
| 2026-12-08 | Codex（P1-03b） | `GET /v1/conn/events`，P1-00 §7 #11 | 游标过期后，服务端重放当前快照。旧提示的关闭事件和旧会话的终态可能已被环形缓冲淘汰，客户端仅逐条合并快照时会保留这些旧记录。请在 Swift 接线前裁定快照边界与客户端清理规则。**Claude 审查补充**：netd 重启后事件 id 从 1 重新计数，客户端带旧的 `Last-Event-ID` 重连时同样会落到快照分支，且无法分辨这是快照还是补发。裁定方向（待写入 P1-00 §11）：快照前后加显式边界（例如带 `epoch` 的 `snapshot` / `snapshotEnd` 事件），客户端收到边界后以快照整体替换本地的提示与会话状态。 | ✅ Go 已完成（P1-03g／Q38）；Swift 整体替换归 P1-05 |
| 2026-12-08 | Claude（P1-03b 复审） | `mesh/netd/netd_test.go` · `TestCrossAccountGrantTicketAndInstantRevocation` | 全量 race 再次命中前一条 `PEER_PTY` 拒绝关闭 QUIC 连接与 `PEER_METRICS` 复用的竞争，错误出现在发送下一条流的请求头时。历史证据见 [3b 复审](phase-1-evidence/p1-03b-review2-race.log)和 [3f2](phase-1-evidence/p1-03f2-race.log)。 | ✅ 已完成（P1-03 3f4，同上） |
| 2026-12-09 | Codex（P1-03d） | `sshmon-netd direct-dial --target` | Swift 旧 OpenSSH 路径仍调用不带会话令牌的独立拨号模式。随 P1-05 删除 Swift OpenSSH 路径后在 3f 删除该模式，保留 Q31 会话令牌回连。 | ✅ 已完成（P1-03f，仅 Q31 回连，Swift 调用点交 P1-05） |
| 2026-12-09 | Claude（P1-03d 审查） | `mesh/netd/m5_control_test.go:347` `TestM5BrokerBridgeLRUEvictionPreservesActiveSession` | 不稳定测试：全量 `-race` 中失败 1 次（`expected hot-sess to retain 1 bridged entry without duplication, got 0`）；单独 `-count=10` 全过。与连接服务改动无关，见 `phase-1-evidence/p1-03d-review-race.log`。3f2 返工的整包及独立复跑再次观测到相同失败，见 `phase-1-evidence/p1-03f2-r-race.log`。该用例反复读取 hot-sess 时更新了 bridge cursor 的访问顺序，TranscriptRing 仍按事件时间淘汰。用例内这些时间相同，遍历 map 时可能淘汰热会话，保留的 cursor 又阻止回放。5c-r 首轮全量 race 20 次失败 1 次，未修改基线 `02b2f20` 定向 race 100 次复现 3 次，均无 race detector 报告。 [5c-r 证据](phase-1-evidence/p1-05c-r-test.log) | ✅ P1-05 5c-2（游标与转录共用访问顺序；定向 race 100 次通过） |
| 2026-12-09 | 用户（P1-03f 讨论） | 连接偏好 `conn_preferences.json`（P1-00 §10 Q34） | 偏好（bypassTUN、perHost）在 Apple 平台可通过 iCloud 在设备间同步。需要在 Go 存储与 Swift iCloud（如 NSUbiquitousKeyValueStore）之间定义同步边界与冲突规则；涉及核心技术选择，实施前与用户确认。 | 后期 |
| 2026-12-09 | Codex（P1-03f2） | `mesh/connsvc/http_plan_ticket.go` · 原生对端 SFTP | 3f2 删除旧 SFTP 入口时发现，现有 `/v1/conn/stream/sftp` 支持 SSHCore 和 OpenSSH，`PeerService=peer` 的 SFTP 票据被拒。P1-00 §8 Q1 未列 PEER_SFTP。无 sshd 的对端文件传输需裁定新入口及策略，并同步 `mesh/CONTRACT.md` §3.3 的旧 CLI 说明。 | ✅ 已完成（P1-03 3f2 返工，Q35 票据流与 §3.3） |
| 2026-12-09 | Codex（P1-03f2） | `mesh/connsvc/stream_monitor_peer.go` · 共享撤权后的连接状态 | 迁移真实共享测试时，撤权会让指标停止且新票据被拒，旧的 HTTP monitor 流在 3 秒内仍未到 EOF。Mesh wire 层的即时断流断言继续通过。需确认连接层怎样把撤权识别为终止条件及如何通知客户端。 | ✅ 已完成（P1-03 3f2 返工，严格验证 EOF 与 SSE 终态） |
| 2026-12-10 | Codex（P1-03f3） | `mesh/netd/agent_broker_control_test.go:498` · `TestAgentBrokerEventsRingPaginationTruncationAndControlTokenAuth` | 三轮 race 中偶发 `unexpected ring slice: len=5 firstSeq=4 nextSeq=8`。测试一次投递 532 个事件并依赖全部进入 512 槽的异步订阅队列。Broker 对已满的订阅队列会丢弃事件，调度影响可见游标。见 [3f3 race 日志](phase-1-evidence/p1-03f3-race.log)。 | **缺陷**（3f4 分析）：异步 512 槽订阅队列满时静默丢事件。应改为有界背压，或显式发出「丢失」标记让客户端重新同步，不能静默丢弃。归 Agent Broker 卡 |
| 2026-12-10 | 用户（P1-03 讨论） | Mesh 共享 · 文件 | 「只共享文件」需求：做成**限定目录**（可选只读）的文件共享，而不是开放整个账户的 SFTP。后者等同于可执行代码（可写启动脚本、authorized_keys），见 P1-00 §10 Q37。涉及授权范围与对端 chroot／路径校验，实施前与用户确认。 | 后期 |
| 2026-12-10 | Codex（P1-03g） | Windows 连接客户端 | `MeshPeerPtyTransport.cs` 仍请求 `/v1/bridge/pty` 并消费旧迁移帧。`SshShellTerminalTransport.cs`、`SshMultiplexedClient.cs` 仍启动旧 `direct-dial --target`／`dial-tcp`；`MeshPeerMonitorRunner.cs` 仍调用 `stream-metrics --peer`。终端 transport 测试也有旧桥接夹具。须迁至现行连接服务后再发依赖这些能力的 Windows 版本。 | Windows 客户端 |
| 2026-12-10 | Codex（P1-03g） | `mesh/server/{relay,udp_relay}.go` | ~~当前格式检查报两个文件。对 HEAD 文件执行 gofmt 显示同样的 const 对齐差异。~~ 已在 af74874 修复 | 已关闭 |
| 2026-12-10 | Codex（P1-03g） | Mesh 协调服务器与中继的旧协议分支 | `policy_updated` 接收端和自策略签名仍有 HOST_SSH 字段缺省相关兼容。UDP 中继仍有非扩展 PMTU 模式下的分片必要路径。统一协调服务版本时复核可删除的兼容分支，保留当前合法的缺省值与实时路径。 | Mesh 控制面与传输 |
| 2026-12-10 | Codex（P1-05 5a） | `scripts/check-apple-standards.sh` 第 6 项 | 基线的三份历史结果与一份门禁日志引用了地址扫描模式，导致现行门禁将这些文本当作违规地址。用 HEAD 的 `git grep` 复现四处命中，Swift 行数检查通过 | 门禁维护 |
| 2026-12-10 | Codex（P1-05 5a-r） | `mesh/netd/daemon.go` 的 `ensureSignalLoop` / `Close` | mobile 全量 race 偶发命中 `ensureSignalLoop` 的 `wg.Add(1)` 与 `Daemon.Close` 的 `wg.Wait()`。未改动的 HEAD `e02c4e7` 本地副本用 `go test -race -count=3 ./mobile` 复现相同调用栈，报告落在 `TestMobileBridge_SetDeviceMachineIDAndNodeApproveDeleteControl`。最终工作区全量复跑通过。[日志](phase-1-evidence/p1-05a-r-race.log) | ✅ P1-05 5c-r G3，共用关闭与登记锁，mobile/netd 最终各 20 轮 race 通过 |
| 2026-12-10 | Claude（P1-05 5a-r 审查） | `SSHMonKitTests`：`AgentDiscoveryTests.testDetectAllRunsParallelHandlesEnvNodeShebangAndConfigDirs` | **不稳定测试**：并发峰值断言依赖计时，应改为确定性并发断言。 | ✅ P1-05 5c-r S2，五探测并发门闩，连续 50 次通过 |
| 2026-12-10 | Codex（P1-05 5b） | `App/iOS/Terminal/NewSessionSheet.swift` · `onConnected` | iOS 声明可选回调，唯一构造点显式传 `nil`。门禁按名称全局匹配，旧 macOS 驱动的同名参数曾掩盖它。删除旧驱动后，全仓未接线门禁只剩此处阻断。iOS 迁移时删除死钩子或接到真实动作，并清理已过期的 macOS `onUpgradePeerDirect` allowlist 条目。 | ✅ P1-05 5d / 5f |
| 2026-12-10 | Codex（P1-05 5b） | Workbench `LocalPTYSession` 与终端视图 | App 自己 fork 的本机 PTY 和服务端托管 PTY 共享 `SSHShellView.InProcessTerminalCallbacks`、输出和 resize 入口。P2-05 将 App 内 fork 收拢到 `TerminalSessionCore` 时，可一并收拢终端视图的进程适配。 | P2-05 |
| 2026-12-10 | Codex（P1-05 5b） | netd 环境通知和 Mesh 地址发现 | macOS 的睡眠、唤醒和换网事件集中转发给连接服务。现有 Mesh 网络刷新还负责 LAN/NAT 地址发现与重打洞，直装 netd 在该路由内也通知 Lifecycle。可由 Go 统一入口协调两项职责，消除唤醒和换网时的双通知。 | ✅ P1-05 5c-r E，统一环境入口并验证单次唤醒 |
| 2026-12-10 | Claude（P1-05 5b-r2 审查） | `App/macOS/Terminal/Session/SSHTerminalSession+InputAndPaste.swift` `flushQueuedCommandIfNeeded` | 连接后固定 `Task.sleep(200 ms)`，再注入 shell 集成钩子和排队命令，属于计时补丁。应改为由 shell 就绪信号触发（首个 OSC 133 提示符，或首个输出块），不使用固定延时。 | ✅ P1-05 5c-r S4，输出触发并按附着身份隔离 |
| 2026-12-10 | Claude（P1-05 5b-r3 审查） | `App/macOS/Mesh/MeshDaemonController.swift` `setBanner(_:isError:source:)` | `source` 有默认值 `.operation`。今后新增的守护进程生命周期报错如果漏写 `.daemonLifecycle`，恢复后不会被清除，而且编译器不会提示。应删除默认值，所有调用点显式写明来源。 | ✅ P1-05 5c-r S3，横幅来源改为必填 |
| 2026-12-10 | Claude（P1-05 5c-r 审查） | `Packages/SSHMonKit/Tests/SSHMonCoreTests/DarwinCollectorTests.swift:316` `testDarwinBasicSubsecondUptimeAvoidsSameSecondRateHoles` | 不稳定测试：用真实时钟断言相邻采样间隔小于 0.95 秒，在机器负载高时（例如并行构建）会失败。应向采集器注入时钟源，确定性地验证亚秒分辨率。 | ✅ P1-05 5c-2（注入采样时钟；连续 50 次通过） |
| 2026-12-10 | Claude（P1-03j 审查） | `App/Tests/SSHMonAppTests/AirTTYNetdKillTests.swift`（SIGKILL 恢复用例） | 真实 netd 测试的等待期限曾在 XCTest 中被显示为清理阶段的取消。5c-t 复现了 Swift 撤销 PTY/SSE 后台读任务的报错，并定位到 macOS 本机 shell 初始化延迟与 SSE 断连早于旧进程退出的重启竞态。已补齐带阶段和耗时的等待错误、隔离 shell 配置并接入进程退出通知。Swift 满载 50/50，App 整类满载 20/20。[进度](cards/P1-05.progress.md) · [日志](phase-1-evidence/p1-05ct-test.log)。 | ✅ P1-05 5c-t |
| 2026-12-11 | Claude（P1-05 5c-t-r 审查） | `App/macOS/Mesh/MeshDaemonController.swift` 设置页状态刷新（`pollTask`，每 3 秒） | 设置页可见或已登录时，每 3 秒请求一次 `status`，属于轮询。应改为订阅 netd 的 SSE 事件，状态变化时才刷新，并删除 `pollTask`。 | 5f 阶段一已删除 `pollTask`；netd 没有「状态已变化」事件，后台变化不刷新。5f 阶段二按 Q51 补事件 → P1-05 5f 阶段二 |
| 2026-12-11 | Claude（P1-05 5c-t-r2 审查） | `mesh/netd/control_unix.go` `publishControlSocket` | 直接用 `syscall.Socket`/`Bind`/`Listen`/`ForkLock` 加 `net.FileListener`，并手写路径前缀处理（符号链接后接 `..`）。临时名随机、目录 0700 归 netd 所有，改为 `net.ListenUnix`（临时路径）→ chmod → rename 即可得到同样的保证。同时处理被忽略的 `rand.Read` 返回值，删除多余的 `tempName == socketName` 判断。 | ✅ P1-05 5f |
| 2026-12-11 | Claude（P1-05 5d 审查） | `SSHMonCore` `ConnectionClient(allowsInteractiveAuthentication:)`、`AirTTYTerminalAttachment(interactive:)` | 5e 之前的过渡开关：客户端级总开关会静默与上每次调用的 `interactive`。有了提示界面后，删除总开关和构造参数，所有入口都按交互请求。 | ✅ P1-05 5e 阶段二（删除两处过渡开关，应用入口按交互请求） |
| 2026-12-11 | Claude（P1-05 5d 审查） | `AirTTYConnectionErrors.swift` `errorDescription` | 写死了中英两套文案，并加了「中文 key 没有翻译就退回英文」的判断，绕开了本地化资源。改为使用包内本地化资源。 | ✅ P1-05 5e 阶段二（认证和连接文案迁入 SSHMonCore 双语资源） |
| 2026-12-11 | Claude（P1-05 5d 审查） | iOS 终端控制器 `exitCode ?? 0` | 退出码缺失时显示为 0，把「未知」当成「成功」。改为显示「退出码未知」。 | ✅ P1-05 5f |
| 2026-12-11 | Codex（P1-05 5d 自查） | `MobilePortForwardSheet` | 预填后，字段的视觉标签只留在无障碍树里（Medium）。 | P1-06 |
| 2026-12-11 | Claude（P1-05 5d 审查，用户裁定） | MAS 本机终端（`mesh/ptyhost` 经 cbridge 在 App Sandbox 内启动 `/bin/zsh`） | **产品要求（用户）：App Store 版也必须能打开本机终端，只是权限不同。** shell 在沙盒内运行，默认能访问 App 容器和用户授权过的文件夹，系统命令照常可用。现在返回 `operation not permitted`，被拒的步骤还没定位。要定位到具体调用和沙盒操作名称，再按根因修复（不另写一条执行路径，不用临时例外 entitlement）。MAS 的文件夹授权和权限说明先出原型。验收：MAS 版能打开本机终端、执行命令，并能访问已授权的文件夹。 | 5f 阶段一查实：App Sandbox 禁止 pty 从设备的 TIOCSCTTY/TIOCGPGRP/TIOCSPGRP，隐式获取控制终端同样被拒（Claude 探针）；同类 App：Termius 的 App Store 版无本机终端，Prompt 3 另装沙盒外组件。**用户裁定 2026-12-12 选 B：App Store 版另装本机终端组件，提供完整终端**；文件夹授权方案作废。**用户 2026-12-12 又裁定：App Store 版 Mac 的发布推迟到后期，本机终端组件随之推迟**，设计草案见 `dispatch/P1-05f2-codex.md` 的 git 历史（`88dbad0` 之后的首版） → MAS 发布（未排期） |
| 2026-12-11 | Claude（P1-05 5d 审查，用户裁定） | `trust` 接口 | 已删除或改名的服务器，其信任记录无法通过 `reset(target:)` 删除。`trust.list` 返回 Go 生成的条目 ID，新增 `trust.remove(id:)`。 | ✅ P1-05 5f |
| 2026-12-11 | Claude（P1-05 5e-r 审查） | `sshcore.DeployPublicKeyWithPool` 与 `DeployPublicKey` | 5e-r 改为 `PreparePublicKeyDeployment` 加 `DeployOnClient` 之后，正式代码已不再调用这两个函数，只有 sshcore 测试还在用。删除这两个函数，测试改为测试新入口。 | ✅ P1-05 5f |

| 2026-12-12 | Claude（P1-05 5f 阶段一审查） | 跨设备冒烟录屏 | 真实公网主机、同主机 iOS 前后台恢复、Mesh 对端主动撤权（MAS 本机终端已随 MAS 发布推迟），需要真机或第二台设备，由用户和 Claude 一起录。 | P2-08（原 P1-07，随验收推迟） |
| 2026-12-12 | Claude（P1-05 5f 阶段二审查） | `MeshDaemonController` 对 `daemonStatus` 的响应 | 每个对端每次 keepalive 回 pong 都会发出一次事件，App 每收到一次就整份读取一次状态，没有合并。改为同一时间最多一次读取，期间收到的新 revision 只记一个「需再读」标记，读完补读一次；不用定时器。 | P1-05 5f-r（用户 2026-12-12 裁定） |
| 2026-12-12 | Claude（P1-05 5f 阶段二审查） | netd 状态变化的发布点（约 45 处调用 `publishDaemonStatusChange`） | 每个变化点都要手动调用发布函数，新增变化点容易漏掉。应把 netd 的可见状态收拢到统一的 setter 里，由 setter 负责发布。 | P1-05 5f-r（用户 2026-12-12 裁定） |
| 2026-12-12 | Claude（P1-06 阶段二审查） | `ConnectionEventStore` `reconnectingSince` | 客户端在收到 `reconnecting` 时盖时间戳；SSE 快照重放会重置为当前时间，徽标的重连等待秒数归零。Go 状态事件不含时间戳，只影响显示。冒烟时观察是否明显。 | P2-08（原 P1-07，随验收推迟） |
| 2026-12-12 | Claude（P1-06 设计，用户裁定） | `WorkbenchNodeTier`（Autopilot、Worktree 中的字段）、`WorkspaceNodeTier` 及其 SQLite 列 | 按主机名猜的层级标签。所在的半成品模块会在 P4-00 整体删除，或在 P4 重新设计，因此 P1-06 不再改接真实路由，随所在模块一起删除。工作台节点行的 `.local` 后缀判断仍在 P1-06 删除。 | P4-00 |
| 2026-12-12 | Claude（P1-06 阶段一审查） | Windows 客户端中的 `MeshLinkType`（24 处） | Q52 之后，netd 的对端状态和端口转发状态改为输出 `route`，Windows 客户端仍在解码旧的 `linkType`。不在阶段 1（macOS 和 iOS）范围内。 | 做 Windows 客户端时 |
| 2026-12-12 | Claude（P2-00 设计，用户裁定） | 终端输入（SSHCore/Mesh 远端会话） | 高延迟（蜂窝网络、跨国）时打字要等一个 RTT 才上屏。做 mosh 风格的本地预测回显：先画出预测字符，服务器确认后校正；密码输入（回显关闭）与全屏程序中自动关闭。独立功能，单独立卡。 | 阶段 3 之后单独立卡 |
| 2026-12-12 | Claude（审 P2-03 返工） | SwiftTerm `testMetalDisplayLinkFramesRotateDrawablesAcrossSmoothScroll`（第 294 行） | 既有 Metal 测试偶发失败：相邻两帧拿到同一个 drawable。CAMetalLayer 不保证相邻帧换 drawable，断言本身依赖实现细节。执行方失败 1 次；Claude 复审单独跑 8 次全过。所在的旧 Metal 路径由 P2-04 重写，新渲染线程的测试不得再断言 drawable 身份。 | ✅ 2026-12-22 已修（单锁帧节奏 + 行为断言，见 `phase-2-evidence/flaky-metal-drawable.md`） |
| 2026-12-12 | Codex 全项目审阅 M9（Claude 采纳） | `mesh/netd` 整体 | netd 正承担网络、SSH、PTY、Agent、审批、调度、SQLite、Git 工作树与自动化，各模块生命周期和故障成本差别大。保持单一守护进程部署，但内部划清三个独立生命周期（连接与信任 / 进程与回放 / Agent·调度·工作树），各自有启动、停止与崩溃隔离边界，一处故障不拖垮托管中的终端 | P3-00 契约时定边界，P4 前落实 |
| 2026-12-12 | Codex 全项目审阅（产品建议） | App 首页信息架构 | 首页围绕「继续工作」组织，最高频入口压缩为四个：新建本机终端、连接最近主机、恢复正在运行的会话、查看需要我处理的审批。普通 SSH 与本机终端允许跳过账号与 Mesh 配置，高级网络能力按需出现 | P4-06 原型 / P5 |
| 2026-12-12 | Codex 全项目审阅（产品建议） | 审批卡（P3-07） | 审批卡优先回答五个问题：哪个 Agent 在请求、在哪台机器哪个工作区、准备做什么、可能影响什么、批准后是否已实际执行。Mac 完整上下文，iPhone 快速判断可展开，Watch 提醒与低风险决策；锁屏通知不出现敏感内容 | P3-07 |
| 2026-12-12 | Codex 全项目审阅（产品建议） | `Packages/SwiftTerm` 分叉维护 | 分叉承担并发、存档、Metal、跨平台渲染等深度改动，需维护上游版本、补丁分类、行为测试与上游合并记录（UPSTREAM.md 已有基础）；产品特有功能尽量留在 SSHMonKit，减少 SwiftTerm 与业务模型耦合 | P2-04 起持续 |
| 2026-12-12 | Codex 全项目审阅（产品建议） | 阶段 4 Bots 与编排首版范围 | 首版优先把「Mac 发起工作、服务器持续运行、iPhone 随时接管、回到 Mac 直接审查与交付」的闭环做可靠，再扩展多引擎竞赛、复杂 DAG、丰富触发器与 Bot 生态 | P4（里程碑划分时） |
| 2026-12-12 | Claude 子代理（P2-10） | `App/Tests/.../MacOSOptimizationRegressionTests.testDaemonStderrWritesOver64KBWithoutPipeDeadlockAndReadsFailureDiagnosticFromOffset` | MAS 轨道（`--track mas --only app`）在隔离副本中失败一次：`netd.log` 不存在。未确认能否稳定复现，也未在干净基线验证（证据 `phase-2-evidence/p2-10-mas-app.summary.txt`）。先复现，再判断是测试假设过期还是 MAS 日志路径问题。**2026-12-13 P2-02b-1a 返工在独立 worktree 再次复现**（`phase-2-evidence/p2-02b1a-r1-test-all-mas.summary.txt`，direct 通过），视为稳定失败：疑似 `#if SSHMON_MAS` 下禁止拉起外部 netd 而该测试缺 `#if !SSHMON_MAS` 保护 | P2-08 前 |
| 2026-12-12 | Claude 子代理（P2-10） | `App/Tests/.../WorkbenchBrokerAndLocalPTYTests.testForkPTY…` | 跳过原因「P2: local PTY moves to netd」，P2-01 已把本机 PTY 托管迁入 netd：该测试应删除（由 Go ptyhost 测试覆盖）或改写为针对 netd 的测试，不能长期跳过 | P2-05（macOS 迁移时） |

- **e2e `conn.sh` 协议版本来源简化**（P2-11 返工 2 审查，2026-12-13）：`scripts/e2e/lib/conn.sh` 取协议版本有三层兜底（`airtty version --json` → 正则读 `mesh/proto/control_protocol.go` → 无头 hello 的 412 `requiredVersion`）。测试夹具只需一个来源；收敛为 `airtty version --json`，删掉源码解析与「用服务端要求的版本」两条路径。
- **并行卡共享工作区时的门禁**（P2-11 返工 2，2026-12-13）：P2-04 改 SwiftTerm 期间 P2-11 的 `test-all.sh` 被标 STALE。之后并行派卡时，各卡在独立 git worktree 中运行门禁，或 `test-all.sh` 支持「只比对本卡文件集合」的源码一致性检查。
- **认证提示去重**（P2-02b-1a 复审，2026-12-13，归属 P2-02b-2）：同 epoch 超过 256 个历史认证提示后旧 ID 再现的去重策略与测试
- **平台关闭路径**（P2-02b-1a 复审，2026-12-13，归属 P2-05 / P2-06）：macOS `TerminalConnectionDriver` / iOS `MobileTerminalSessionController` 关闭时保持事件消费直到宿主最终裁定；旁观者被拒时保留页面与持久化记录
- **测试基础设施**（P2-02b-1a 复审，2026-12-13，归属 P2-08）：统一事件等待的 EOF 失败处理、整体 deadline、失败清理与任务退出验证（`ConnectionPTYReplayBoundaryTests:335`、`ConnectionPTYSessionsTests:237`、`AirTTYAttachmentSocketTestHelpers:60–88`）
- **回归用例**（P2-02b-1a 复审，2026-12-13，归属 P2-08）：resize 单独半关闭失败与连续 write 失败拆成独立用例
- **2b-1a 结果文件测试名校正**（P2-02b-1a 返工 2 复审，2026-12-13，归属 P2-08）：`P2-02.result.md` 部分 Go 测试名与实际合并 / 拆分后的名称不一致；`TestPTYClause6RealProcessExitSendsPTYFrameExitBeforeClose` 实为 fake 夹具，真实进程证据另列 `TestHostedOpenSSHPTYAskpassDetachAndControlMaster`
- **replayBoundary 入队屏障精度**（同上，归属 P2-08）：`ConnectionPTYReplayBoundaryTests.swift:327–366` 以累计入队次数作条件，会混入 SSE 与本地反馈，改为按具体事件或代次识别

- **AgentBroker 事件环测试偶发失败**（P2-02b-1a 返工 3 MAS 首跑，2026-12-13，归属 P3 Agent 层卡）：`TestAgentBrokerEventsRingPaginationTruncationAndControlTokenAuth`（`mesh/.../agent_broker_control_test.go:497`）一次未观察到预期截断，同源码重跑通过；先确定性复现再修
- **`testDetectAllRunsParallelHandlesEnvNodeShebangAndConfigDirs` 偶发读到空版本号**（P2-02b-1a 返工 4 SwiftPM，2026-12-13，归属 P3 Agent 层卡）：单独重跑通过，先确定性复现再修
- （P2-09 审查 S8-2，2026-12-14）客户端缓存 hello 后，若本机 netd 控制实例在 hello 与带凭据请求之间被旧版本替换，请求体可能写给不支持 `conn.credentialSplit` 的实例。本机同用户进程、无已发布版本，暂不处理；发布前评估「凭据请求绑定实例标识」。
- （2b-1b-i 交付记录，2026-12-14）P2-04 测试宿主 `TerminalRenderIntegrationHost.swift:93` 定时器未 `resume()`，偶发 `SIGTRAP`；8 个连接层测试缺 `#if DEBUG`，全包 Release 测试编不过。
- （2b-1b-ii 定稿，2026-12-14，归 P2-05/06 派发前裁定）存档失败 / 容量受限是否需要持续向用户展示：当前 `saveCheckpoint()` 为 `async Void`、`TerminalSessionState` 无存档失败字段。P2-05/06 设计平台呈现时由 Claude 决定是否补共享反馈接口。

- **P2-09 / B.18-3 账号代次**（2026-12-15）：AuthGrant 的账号代次目前以 connsvc 观察到的 `Caller.UserID` 变化 + netd epoch 推进；同一账号重新登录不推进代次（旧授权不随重新登录撤销）。账号层落地后接入真实账号代次。
- **P2-09 / B.19-3 iOS accountScope**（2026-12-15）：iOS `accountScope` 恒为 "local"，账号层落地后接入（与 B.18-3 同批）。
- **P2-09 / 审查非阻断 N1 注册表注入**（2026-12-15）：`SSHTerminalSession+ConnectionTarget.swift:31–35`、`ConnectionController.swift:117–124` 经 `AirTTYConnectionPresentation.shared.bindingRegistry` 隐式取注册表；改为与 ConnectionService 一同注入终端 / SFTP / Fleet，Presentation 只负责交互展示。
- **P2-09 / 审查非阻断 N2 观察者生命周期**（2026-12-15；解绑与旧 Task 防护已移回返工 1，见 B.21 K9-9，此处只剩展示层清理）：`bindAuthorizationRegistry` 注册的退役观察者无取消令牌；`stopObserving` 应解除订阅并以观察代次防旧 Task 写新客户端状态。
- **P2-09 / 审查非阻断 N3 授权注册表有界**（2026-12-15；本轮按 B.21 K5-5 设上限与封闭，此处为长期运行下的授权域轮换）：`mesh/connsvc/auth_grant.go:55,140–156`、`AirTTYAuthGrant.swift:115–117` 撤销记录与 retired 集合无上限；设计有界存储并保留 epoch 内防重放。
- **P2-09 / 审查非阻断 N5 原始字段比较**（2026-12-15；决定凭据读取/保存/删除/分组的调用方已移回返工 1，见 B.21 K9-9，此处只剩展示比较）：`ServerDefinition.swift:193–200`、`SSHJumpChannel.swift:146–149` 的「是否同一认证目标」仍按原始字段比较，逐步改为 `wireEndpoint` 投影。
- **P2-09 / 返工 1 R2-W cp1a：iOS 自检套件接触真实配置**（2026-12-15）：`MobileIOSFeatureVerificationSuite` 多处 `FleetStore()` 使用默认配置目录与 `.shared` Keychain，会对真实数据建 Vault 并触发加载与 GC（新状态机下多实例过期 GC 已被拒绝，无删数据风险）。改为注入临时目录与独立 Keychain service。
- **P2-09 / 返工 1 R2-W cp1a：跳板悬空引用不入可信判定**（2026-12-15）：清单可信判定不含「`jumpChannelID` / `parentJumpChannelID` 指向不存在的跳板」，否则旧数据会永久阻断保存。当前处理：悬空引用由目标构造按「解析失败」拒绝连接（B.21 K1 / P0-6 解析失败场景）。若日后需要编辑器内提示修复，另开卡。
- **P2-09 / 返工 1 R1-W cp1：多问题挑战主机不可静默恢复**（2026-12-15）：多问题 keyboard-interactive 成功的身份按 B.21 K1-5 为「不可完整证明」，长期业务断线后只能新认证。属规格行为，P2-08 验收时评估 UX 文案。
- **P2-09 / 返工 1 R1-W cp1：agent 来源保守口径**（2026-12-15）：被接受公钥只要也由 agent 提供即按 agent 来源处理，跳板借用需新认证；若日后能区分文件来源与 agent 来源再放宽。
- **P2-09 / 返工 1 R1-W cp1：`ProbeReport.AvailableAuthMethods` 语义**（2026-12-15）：改为服务端 `AllowedMethods`（`none` 直接成功时为空）；Swift 展示若依赖旧语义，P2-08 复查。
- **P2-09 / 返工 1 R1-W cp1：既有未 gofmt 文件**（2026-12-15）：`connsvc/p2_09_askpass_scan_test.go`、`connsvc/p2_09_scanner_test.go`、`connsvc/openssh/p2_09_c1_hardening_test.go`、`connsvc/openssh/stderr_stream.go`。
- **P2-09 / 返工 1 R2-W cp1：编辑页基线过期只提示重开**（2026-12-15）：iOS 服务器 / 跳板编辑页在打开后记录被别处修改时拒绝保存并提示「请关闭后重新打开」，无原地重载。P2-08 UX 复查时决定是否加原地重载（须保留用户已输入内容）。

### P2-09 pull 方案 · 威胁模型升级（收尾时与用户讨论，2026-12-16）
- 现行（用户裁定）：同用户恶意本机进程不在防护范围，与 OpenSSH（ssh-agent / ControlMaster / `~/.ssh`）一致；保证 App 只为自己发起或参与的业务供材、连接复用限同账号域+复用域、入站 peer 永不取材与借用。见 `cards/P2-09-redesign-pull.md` §9。
- **2026-12-17 用户裁定：暂不升级，后面再升级**（出现多第三方工具共用 netd 等真实场景时再开卡）。待升级内容：netd 控制面校验调用方身份（macOS 代码签名 / audit token、iOS 进程内无需），CLI 共享连接的显式授权方式；P2-09 收尾时由 Claude 主动提出。

### SwiftTerm 间歇性 SIGTRAP：testRealPipelineWakeupSourcesGPURecoveryAnd60sAdaptiveIdle（2026-12-17 登记）
- `SwiftTermTests.TerminalRenderIntegrationThreadAndFairnessTests/testRealPipelineWakeupSourcesGPURecoveryAnd60sAdaptiveIdle` 在全量门禁中两次 xctest 以 signal 5（SIGTRAP）退出（`p2-09` worktree `.build/test-all/20261217-204044-19188`、`20261217-211307-91272`），其余运行通过。SwiftTerm 包在 P2-09 中未改动，且不依赖 SSHMonKit。需要按 apple-design / SwiftTerm 渲染卡复现（附崩溃栈）并修正 trap 来源；在此之前门禁遇到即重跑。
### 测试夹具：openssh 包共用测试 SSH 服务器 5 s 硬截止（已修，2026-12-17）
- `mesh/connsvc/openssh/known_hosts_test.go` 的连接截止在满负载 `-race` 下短于真实 ssh+askpass 启动，导致 `TestExplicitPasswordRejectsZeroQuestionKeyboardInteractive` 偶发失败；已放宽为 30 s 安全网（主代理修改，测试判定不依赖该时间）。

### P2-09 契约 v2 · fix1 复审遗留 P2（2026-12-17）——已由用户要求并入 fix2 一并修复，见 `dispatch/P2-09-pull-fix2-codex.md` 第 5–8 项
- 退役请求乱序（`ConnectionClient+Retire.swift` 独立 Task、`http_retire.go` 无发布序号）：最坏多一次认证。方向：每记录单调发布序号，快照与退役携带，旧序号拒绝。
- 迟到的 C1 target 重新签发快照（`AirTTYCredentialBinding.swift:101–115`、`+Snapshots.swift`）：最坏旧配置多用一次连接。同上序号机制。
- peer 路径同代终止返回 `sessionNotFound`（`netd/pty_inbound.go:213–218`、`connsvc_hooks.go:218–219`）触发自动新建：墓碑扩展到 peer 入站。
- OpenSSH `authMethod=password` 不可证明：已按契约裁定处理；若将来要求强制，需引擎改走 sshcore 或禁用该组合。

## P2-02b-1b-ii-F 遗留（2026-12-18，fix1 复审后 Claude 分级）
- **P2 · 存档登录资格公开入口**：`TerminalCheckpointStore.signIn(account:)` 为 public，仅凭账号字符串签发当前登录代次；可信装配限制只在注释。同进程信任域、当前无生产调用方（AGENTS 纪律 3：同进程组件间不做能力票据）。App 接入存档（P2-05/06）时由登录装配唯一持有调用，届时复核。
- **P2 · 事务中断残留工作目录**：R4.1（staging 已写、prepared 前）与 R4.7（已提交、部分清理备份）SIGKILL 后残留 `.airtty-work-*`，不进入已提交集合与容量账本，仅占磁盘。后续在启动恢复时按事务账本清理可证明无归属的工作目录。

## 产品方向 · AirTTY 副驾：地基与插件协议（2026-12-18 登记，讨论稿）
- 用户与 agy 讨论确定的产品灵魂：「副驾辅助用户提高效率」。副驾核心感知终端的输入与输出并给出建议（只建议、不执行），本地小模型 + 确定性规则，不调用外部模型；各项功能以 plugins 协议接入。方案草稿见 [design/copilot/PROPOSAL.md](design/copilot/PROPOSAL.md)（灵魂与插件协议）、[ARCHITECTURE.md](design/copilot/ARCHITECTURE.md)（运行架构）、[TRAINING.md](design/copilot/TRAINING.md)（模型训练方案）。
- 涉及新契约（感知事件、建议结构、插件接口、EventBus 扩展）与副驾核心归属（Go 还是 Swift，与 PLAN 2.1 方向不同），需 Claude 审查并出接口卡；最早在第 3 阶段 EventBus 之后立卡，不占用当前重构范围。

- **P2 · 测试脆弱**（2026-12-21，P2-02b-2 B1 门禁 `sshmon-wt/p2-02b2/.build/test-all/20261221-185244-12285`）：`TerminalSplitAndPasteSanitizationTests.testMetalRendererPreferenceTogglePersistenceAndCrossSessionSync` 偶发 `XCTAssertFalse` 失败——读写全局 `UserDefaults.standard` 并以 50 ms `RunLoop` 等待跨会话同步，同代码 mas 轨通过。该测试覆盖旧 Mac Metal 开关，按计划随 05C 删除旧渲染开关一并删除；05C 前若再现可先改为注入隔离 defaults。

- **P2 · 接口**（2026-12-21，P2-06A 复审）：`TerminalSplitTree` 缺原生 `replaceLeaf(_:with:)`，06A 在 App 内用公开 API 重建满树（保拓扑与比例，但重新生成全部 split ID，App 承担树遍历）。由 Claude 出 SSHMonCore 接口补充（保留节点身份），05C/06C 前处理，届时删除 App 内重建实现。 ✅ 2026-12-22 已补 Core API 并删除 App 重建实现（见 `phase-2-evidence/p2-split-replaceLeaf.md`）。

- **P2 · 存档契约**（2026-12-21，P2-02b-2 B2b 裁定）：终端存档只保存颜色值，不保存来源（主题默认 / OSC 显式覆盖）。B2b 起冷恢复后全部颜色视为主题默认，恢复前远端程序设置的 OSC 4/10/11/12 覆盖不跨冷恢复保留，直到程序重新发送。若需精确保留，另开存档契约卡（`CheckpointMetadata` 增加来源掩码）。

- **P2 · 测试卫生**（2026-12-21，P2-06A+B 复审）：iOS 隔离外观 `UserDefaults` 域在 Demo / Preview / 部分 06A 测试中不清理，会累积 plist。由创建方管理清理（测试 `defer` 删除域），不重新引入控制器保活句柄。

- **P2 · 性能**（2026-12-21，B2b 复审）：`TerminalGuardImageRelayout.swift:94–139,207–274` 图片重排原子提交在锁内仍有线性工作量（索引收集、逐图片提交、条带增删、重叠删除扫描行内图片），缺持锁耗时基准。P2-08 性能门补多图片配置提交的持锁时长基准。

- **P2 · 既有竞态**（2026-12-21，B2c 观察）：`Packages/SwiftTerm/Sources/SwiftTerm/LocalProcess.swift:430` `childStopped` 写与 `handleReadablePTY` 读 `running` 的数据竞争（TSan，`TerminalSyncAndViewportTests.testLocalProcessFlushesTrailingOutputBeforeProcessTerminated` 触发）。本机进程已由 netd 托管（P2-01），`LocalProcess` 是否仍有生产调用需先确认：无则随旧路径删除，有则单独修。
- **P2 · iOS**（2026-12-21，B2c 观察）：`Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalView+SelectionAndSearch.swift:465` 旧链接识别 `:\d{2,5}`，与 B2c 端口范围 `1…65535` 不一致；06C 接入新内核时统一（或随旧 iOS 视图删除）。

- **P2 · 本地 PTY 投递在写缓冲满时可能截断（Codex 2026-12-22，B1 投递复审）**：`App/macOS/Workbench/LocalPTYMasterIO.swift:98–121` `enqueueWrite` 在 1 MiB 待写缓冲将满时会先追加部分字节、再返回 false，Diff 批注可能只送出半条（截断括号粘贴结束符），重试会重复。触发条件是本地进程停止读取输入、积压超过 1 MiB，属于既有行为。修法：写入前确认整帧能容纳，否则零字节拒绝（内核已接受的直写部分另行处理）。

- **P2 · hostedPTYSessionID 在 PTY 被替换为非托管或无效 ID 时仍保留旧 ID**（Codex 06C-0 复审，2026-12-22）：`TerminalSessionEventHandler.swift:407–414` 在 `.replacedWithNewPTY` 时，如果新附着解析为 `.inProcess` / `.unknown`，或者新 PTY ID 无效，不会清空旧 ID。同一个 Core 在生命周期内不会从托管切到进程内（hosting 由目标和路由决定），所以定为 P2。**以后再评估**：出现同一会话可以改变托管方式的路径时。修法：确认被替换时，按新身份赋值，无效则置 `nil`。

- **P2 · 同会话重绑清掉切换清屏标志**（05C-A 观察，2026-12-22）：`Apple/Rendering/Scheduling/TerminalRenderSurfaceTypes.swift:398` 的 `applySourceRebind` 走同会话分支时，会把 `isClearingForSessionSwitch` 和 `needsPresentation` 置为 false。如果 A→B 切换后，B 正处于 DEC 2026 同步输出、还没有完整帧，紧接着又发生 B→B 重绑，可能短暂显示旧画面。窗口极窄，定为 P2。**以后再评估**：做 P2-08 渲染验收时，用像素隔离测试复现。

- **P2 · 粘贴策略两端各一份**（2026-12-22，05C-C / 06C-B 返工时发现）：Mac 的 `SSHShellView.sanitizePastedText` 加多行确认，和 iOS 的 `MobileTerminalPasteSanitizer` 加 `PendingMultilinePasteItem`，是两份实现。现在两端都已改为用 `deliver(to: 捕获的 target)`，所以不会投错进程，但清洗规则与多行判定仍可能分叉。**以后再评估**：06C-E 收尾时，考虑把清洗、多行判定和目标绑定收进 Core 的一个粘贴票据 API，两端共用。

- **P2 · Mac 隐式链接跨出快照边界时截断**（05C-C 复审，2026-12-22）：`SSHShellView+SemanticShellAndLinks.swift:242–269` 只拼接快照里的行。一个很长的 URL 如果超出当前可见区域，点击得到的是被截断的 URL。修法：链接命中时，向 Core 请求该逻辑行的完整文本（`screenText(range:)`）。
- **P2-07 范围补充 · Mac 终端滚动条**（05C-C 复审，2026-12-22）：`SSHShellView+Viewport.swift:33–39、73–75` 查找的 `NSScroller` 实际上并没有被创建。滚动条的显示与渐隐并入 P2-07 滚动统一卡，一起实现并测试。

- **P2 · 关闭帧不带期望的 shellGeneration**（confirm-target 审查，2026-12-22）：Core 已经在发出关闭之前校验附着身份，但换壳事件如果还卡在背压队列里没到 Core，关闭帧仍可能结束新 shell（`TerminalSessionLifecycle.swift:325–328、402–407`、`AirTTYPTYActivity.swift:433–434`）。要彻底解决，需要在 `pty.closeRequest` 帧里带上 `expectShellGeneration`，由宿主校验（Go 与 Swift 双方协议改动，契约由 Claude 改）。**以后再评估**：做 P2-08 端到端验收时，或者出现会自动重生 shell 的宿主时。
- **P2 · 不同 forget mode 的并发重试争用 failedRemoval**（同上）：`TerminalSessionLifecycle.swift:265–283、291–302`。

- **P2 · 远端吊销设备后，离线冷启动仍可查看本地历史**（06C-D 审查，2026-12-23）：`restoreSession` 用缓存的凭据离线成功，存档仍可读。离线时无法在本机强制执行吊销，因为数据已经在磁盘上。**重新评估的时机**：P2-09 的威胁模型升级时。
- **06D 范围 · 移除主机时一并忘记它的存档**（06C-D 审查）：现在已移除主机的存档在冷恢复时仍会恢复成标签，然后附着失败（`TerminalStore+ColdRestore.swift:155–168、403–407`）。Mac 端的 05D 也做同样处理。

- **P2（05C-D 审查，Claude 不采纳本卡修）**：共享内核 `DirectoryTracker` 只把回显的 `cd` 目标记为 `unverifiedCDTarget`，不再当成当前目录；没有 OSC 7、提示符里也不含路径时，SFTP 跟随目录的功能比旧 Mac 版少了。等 shell 集成自动注入的覆盖面评估完，再决定是否需要采用「cd 之后用提示符确认」的启发式。
- **05D 范围（05C-D 返工 1 裁定）**：Mac 后台会话列表（分离后的会话从这里重新接回）。冷恢复不再自动接回孤儿 PTY；`SSHTerminalSession+Lifecycle.swift:118` 的提示文案「请在后台会话列表核对」等列表上线后才成立。
- **05D 范围（P1，旧代码就有，05C-D 复审发现）**：在副工作台窗口新建本机终端时，`AppModel+WorkbenchSessions.swift:48` 会改写共享 `workbenchState`（即主窗口）的 `selectedSessionID`。根因是 `WorkbenchState` 把「会话注册表」和「主窗口的选中项」混在了一个对象里。05D 要把注册表拆出来，由 App 级对象独占；每个窗口只保留自己的选中状态。
- **P2（05C-D 复审 2 发现）**：Mac 上删除主分屏后，布局保存的标签 ID 仍是原来的主窗格；恢复时改成了存活窗格的 ID，导致原来的选中项丢失（`MacTerminalColdRestoreCoordinator.swift:155–157,273`）。

- ~~P1 · netd 没有单实例保护~~ → ✅ NETD-single-instance 合入 0ce4315e（launchd 托管 + state-dir 锁 + netd 自管升级）。

### ~~P1 · Mac「This Mac」一直显示「等待路由」~~ → ✅ P2-05D-2 合入 c16da7c9（删除本机 nil 快照路由来源）

### P2 · 本机终端右侧提示符位置不对（2026-12-23 体验发现）
- 新开本机终端时，zsh 的右侧提示符只显示了 `at HH:MM:SS`，而且位置在第 60 列附近，不在行尾。可能是首次尺寸协商前 shell 拿到的列数不对，或者渲染宽度和 PTY 列数不一致。并入 RENDER-freeze 之后的渲染体验检查。

### P2 · P2-0506D-0 审查留下的三项（Codex 只读审查，Claude 2026-12-23 分级）
- **迟到绑定重新拿到写入许可**：如果访问权在删除主机之前就已拿到，删除之后才 `bind`，登录仍然有效，就能再拿到保存许可（`TerminalCheckpointStore.swift:147-155`、`TerminalCheckpointPermits.swift:206-212`）。结构化的修法是：删除时让 authority 记下这个 serverID 已作废，以后它的绑定一律拒绝。这样「键不同即不复用」，而不是逐个时间窗口去检查。目前还没有找到平台上能触发这个路径的情形。
- **访客「结束」没有表达「Go 允许时」**：06D 接真实 terminate 时核实 Go 对访客自己开的会话是否允许结束。如果不允许，目录就要根据 info 字段去掉这个操作。
- **节点从 hostLists 消失后，删除失败的「重试」入口也随之消失**：存档没有丢，只是重试入口暂时看不到。05D-2 / 06D 接入时决定未验证节点上的 `pendingRemovals` 放在哪里显示。

### P1 · 同一主机的 SFTP 会话跨工作台窗口共享（P2-05D-1 只读审查，2026-12-23）
- 同一主机下的不同终端共用一个 `.host(id)` SFTP 会话，目录跟着全局「当前活动终端」走（`AppModel+WorkspaceSessions.swift:319-320,364-369`、`WorkbenchCompanionDrawerView.swift:174-176`）。B 窗口切换目录，A 窗口的文件面板也会跟着变。
- 编辑中的文档、草稿、上传冲突也是共享的（`SSHSFTPPane+InlinePromptsAndEditor.swift:300-301`、`SSHSFTPSession.swift:55-56`）。A 窗口关掉之后，B 窗口还能看到 A 的编辑状态。
- 需要单独开一张卡，先确定 SFTP 会话的所有者：连接按主机共享；浏览位置和编辑状态应该归展示它的窗口或面板。

### P2 · RENDER-freeze 只读审查留下的三项（Claude 2026-12-23 分级）
- **同步重入 bind 绕过物理图层隔离**（`TerminalSurfaceRenderAccess.swift:68-71,167-194`、`TerminalRenderSurface.swift:80-85`）：从会话 A 切到 B 时，邮箱先更新身份、再通知观察者。如果观察者同步重入调用 `bind(B)`，内层会当作同一会话直接复用 A 的图层，已经提交的 A 帧就可能显示到 B 上。这条路径早就存在，还没有确认 App 会这样重入。需要核实所有观察者；如果确实存在重入，就在所有者处把「通知观察者」移到绑定完成之后。
- **迟到的真实上屏留下旧快照**（`TerminalSubmissionRecordRing.swift:47-55`、`TerminalRenderSurfaceMailbox.swift:298-325`）：watchdog 超时后会重提这一帧，原来那帧随后才真实上屏，而重提的那帧又被丢弃。如果之后没有任何新输出，屏幕和快照就对不上。只在很窄的窗口里出现。
- **`TerminalRenderSurfaceTypes.swift:56-59` 的公开 `update` 在锁内执行调用方传入的闭包**：这违反 AGY-CODE-RULES 第 3 条，早就存在。新增的 `advanceBinding` 已经避开了这个问题，旧调用方应该逐步迁移过去，最后删除 `update`。
- **实机验收补一项**：在台前调度里，窗口被遮挡时运行 `seq 1 200000`，切回前台后画面应显示到最后一行，并且后续输入能正常刷新；遮挡期间渲染线程不应出现连续 1 秒的阻塞。

### P2 · 没有窗口时按 ⌘T，可能连到第一台远程服务器（P2-05D-1 收尾时 Claude 发现）
- `ApplicationDelegate+MainMenu.swift:24-33` 的 `fallbackMenuHostID()`：没有任何 key 窗口时，依次取全局 `selectedID`、`orderedDockServers.first`。结果是 ⌘T 新开的终端可能连到第一台远程服务器，而不是本机。不会执行任何命令，但不符合预期（Terminal / iTerm 的习惯是新开本机 shell）。
- 修法：没有窗口时，⌘T 固定打开「这台 Mac」，删掉这条回退链。与「等待路由」那条 P1 一起并入 05D-2。

### P2 · NETD-single-instance 只读审查留下的三项（Claude 2026-12-23 分级）
- **读不到进程内存映射时，旧构建会被一直复用**（`NetdImageIdentity.swift:31-34`、`MeshDaemonController+HotUpgrade.swift:64-73`）：同一用户下的进程一般都能读到映射，但在 MAS 沙箱里可能读不到。做 MAS 发布时，需要改用 hello 里的构建身份字段（netd 启动时计算 `executableSHA256`），或者另找判定依据。
- **锁最后释放，但没有证明所有状态写入都已结束**（`daemon.go:401-406,441-442`、`daemon_startup.go:246-257`）：启动同步用的 goroutine 没有纳入 `wg`，HTTP Shutdown 超时也被忽略，存在跨代写入的窗口。修法：所有写状态的 goroutine 都由 Daemon 的 wg 持有，Close 等它们全部退出之后再释放锁。
- **不同 `--state-dir` 可以争抢同一个默认 socket**（`main.go:129-149`、`control_unix.go:74-79`）：控制 socket 应该从 state-dir 派生出来，或者也受同一把锁保护。目前只有开发场景会这样用。

### P2 · P2-05D-2 / P2-06D 审查降级与遗留（Claude 2026-12-23 裁定）
- **确认结束后，宿主替换了 shell 代次**（06D 审查 P0 → P2）：对于未打开的行，确认只能看到本地缓存，Go 的 `PTYCtrlTerminateSession` 只按会话 ID 结束（`mesh/ptyhost/ctrl.go:93-111`）。用户确认的是「结束这个会话」，所以结束当前代次仍然符合用户意图。如果要严格绑定代次，需要在 ctrl 契约里加 `expectedGeneration`，由 Go 比对。
- **访客 PTY ID 与旧的删除失败记录冲突**（05D-2 审查 P0 → P2）：ID 由客户端随机生成（UUID，或 `mpty-` 加 96 位随机数），只有故意构造才会冲突，这不在同用户威胁模型之内。
- **移除主机期间登录状态变化，清理被静默跳过**（`AppModel+TerminalHostRemoval.swift:45-49`）：配置已经删除，但本机历史可能有残留，应改为「清理未完成」时保留可重试的记录。

### ~~P2 · NETD-single-instance 遗留（Claude 2026-12-23）~~ → ✅ NETD-notice-visibility 合入 43543ff7
- ~~「立即重启」横幅（pendingRestart / target=localNetd）目前只在组网页显示。05D-2 合入后，改为在工作台窗口全局可见。当 App 已更新而 netd 还在等待重启时，用户必须能在任意窗口看到原因。~~ → ✅ 已在 `NETD-notice-visibility`（合入 `43543ff7`，direct `20261226-143641-5633` / mas `20261226-145607-39064` PASS）统一经 `NetdNoticeCallout` 在 Workbench 顶部条、登录/2FA 弹窗与组网页全局呈现。

### P2 · 05D-2 / netd 最终审查遗留（Claude 2026-12-23）
- **删除失败行的角色**（05D-2 返工第 7 项，移出本卡）：Directory 为未验证宿主生成的 retryRemoval 行，`callerRole` 硬编码为 `.owner`。目前这类行只有 retryRemoval 一个动作，不会提权，但不符合 C14。修法：`TerminalRemovalFailure` 记录角色，需要 Claude 先修订接口；06D 合入后再做。
- **netd 程序文件被移走后又移回原 inode**：指纹不变，检测器不会把它当作「重新出现」。
- **建立 `--exit-with-parent` 管道与设置 CLOEXEC 分成了两步**：如果此时并发拉起其他进程，管道写端可能泄漏给对方，App 崩溃后 EOF 会延迟到达。
- 在 Xcode 界面里直接运行 App 测试会立即停止，因为没有 `TEST_RUNNER_AIRTTY_DATA_ROOT`。需要在 scheme 或 test plan 里配置一个按运行生成的临时根目录（注意 sun_path 长度）。

### P1 · 门禁偶发失败（同一类问题已出现 3 次，需要单独开卡统一处理，不要逐个修补）（Claude 2026-12-23，NETD-single-instance 门禁中发现，均与本卡改动无关）
- `AirTTYNetdKillTests.testRealNetdAuthenticatesConcurrentTerminalSFTPAndFleetOnce`：报错「leader cancellation reaches both followers」，3 秒超时（direct 20261223-163450-4557）。当时机器上还在并发跑另一张卡的模拟器和测试，空闲时重跑通过。3 秒等待在高负载下偏紧，需要改成等待事件，而不是等待时长。
- `AirTTYLocalPTYLaunchTypesTests.testPlainShellUnconfirmedExitDoesNotReturnForgottenWithoutCheckpointing`（`:749`）：脚本触发的 EOF 和 `forget(.terminating)` 之间存在竞态，偶尔返回 `terminationUnconfirmed(error: daemonUnavailable "PTY stream ended before close verdict")`，与期望的 `error: nil` 不一致（direct 20261223-165120-41247）。需要先确定产品语义：流在拿到判定之前结束，算哪一种结果。再在所有者处统一修正，或者让测试先确定性地等 EOF 处理完。门禁偶发会浪费整轮时间。
- `P209ProviderLifetimeTests.testMonitorUntilClose`：脚本 socket 报 `unavailable`，随后抛出 `CancellationError`（mas 20261223-171732-92416，P2-05D-2 门禁；本卡没有改 Connection 相关代码，direct 同一提交通过）。
- `TerminalRenderIntegrationDiagnosticsAndAccessibilityTests.testDiagnosticsModeSeparationPrivacyAndVisibleDebugHUDScreenshot`：报错 `"11" != "8"`（Debug HUD 不得延长空闲窗口或触发 GPU 提交）。失败出现在 direct 20261223-203857-73344（DATA-isolation 门禁），当时机器上还有另外 3 个代理在并发跑测试。RENDER-cadence 合入后的门禁曾经通过这条用例；它靠计数和计时来判断，需要纳入 GATE-determinism。
- `sshmon-netd TestReplacedExecutableExitsWithBinaryReplaced`：失败信息为 `daemon exit after SIGTERM: signal: terminated`，说明等待自升级检测超时，退出方式不是 exit 76（mas 20261223-222414-86929，RENDER-idle 门禁）。
- `SSHMonCoreTests.TerminalCheckpointTransactionCrashTests/testR4InterruptedCommitAndRecovery`：报告「started without a result: crash or interrupted run」，DATA-isolation direct 门禁两次、RENDER-idle mas 门禁一次都出现了，共 3 次，是复发最多的一条。**已查明（12-23 22:45）**：用例其实已经通过。测试打印的 stdout 末尾没有换行，XCTest 的结果行接在了同一行上；解析脚本只认行首的结果标记，于是把这条用例误报成「崩溃」。已在主线修复解析器（search）。
- `ConnectionPTYSessionsTests.testHandoffBarrierPreservesFIFOWithL2FullAndConcurrentWrites`：等待 5 秒超时（mas 20261223-223220-10323）。当时机器负载约 20（12 核），有 3 个代理同时在跑测试。 2026-12-27 NETD-login 的 Direct 全量运行 `20261227-122501-84637` 再遇此用例失败。第 383 行等待交接期间计到 1 次写入，随后收到 CancellationError。单独重跑 3/3 通过，同源码 MAS 通过。未改动源码的 Direct 独立全量重跑 `20261227-123814-25657` 通过，该例耗时 0.004 秒，见[三轮记录](phase-2-evidence/netd-login/gates.txt)。该用例使用脚本传输层，未改动其实现或断言，归入本项统一复核。
- **处理方式（Claude 2026-12-23）**：三例都是测试用时长或调度顺序代替确定事件。开一张「门禁确定性」卡（P2-08 之前做），统一审查 SSHMonKit 和 App 中基于时长等待的用例（`waitForCondition`、`AirTTYTestWait` 固定秒数），改为等待所有者发出的事件，或者使用受控时钟。同时给门禁增加「失败用例单独重跑三次」的诊断输出，只用于定位，不作为放行依据。

### 体验发现 12-23 晚（详见 phase-2-evidence/handson-20261223/FINDINGS.md）
- **H1 终端画面停住** → RENDER-cadence 卡（已派 Codex）。
- **P1 · DATA-isolation 收口卡**（P2-08 前）：App 测试从 12-08 起持续写入用户真实的 `~/Library/Application Support/AirTTY/`，直到 17 点左右数据根守卫随 netd 卡合入才停止。用户已同意清理：`workbench_bots.json` 中 544 个测试 Bot 已于 18:5x 删除，只保留用户自己的 1 个，备份为 `workbench_bots.json.backup-20261223-before-test-cleanup`。`history.sqlite3`、`workspace.sqlite`、`Snapshots` 同期也被测试写过，没法逐条区分，暂不处理。
  - 结构性收口：所有 Store 必须由 App 启动时唯一构造的数据根注入，删除隐式默认路径入口，测试默认使用内存存储。`UserDefaults.standard` 的直接写入（`AppAppearanceStore.swift:67`、`SSHSFTPSession.swift:37,47` 等）也纳入数据根；测试宿主与正式 App 共用偏好域 `com.airtty.mac`，测试可能改过用户的偏好。
  - 加静态检查，禁止新增 `UserDefaults.standard` 和 `FileManager` 默认 Application Support 路径。
- **P1 · MAC-parity 卡**（RENDER-cadence 之后做，因为搜索高亮会碰到渲染文件）：
  - H2 本机终端标签没有分屏：分屏只在 `SSHTerminalSession+SplitPanes.swift` 中接线。
  - H3 搜索不高亮匹配；搜索栏盖住前两行，当前匹配没有滚动到可见位置。
- **P2**：
  - H5 会话列表行像调试信息，活动会话的标题显示主机名，需要按 apple-design 打磨；
  - H6 历史横幅上的「新建 Shell」会新开一个标签，而不是在原位替换；
  - H7 工具栏菜单按钮的 AX 标签有误。
- **P2 · RENDER-cadence 复审遗留**（Codex 12-23）：
  - 刷新率降到 30 Hz 后，期限计时器仍沿用上次实测的 120 Hz 周期（`TerminalFrameScheduler.swift:150-156,349-365`）。
  - GPU 暂时失败时的退避最长 250 ms，故障恢复阶段做不到「2 个刷新周期 + 50ms」。
- **P2 · P2-07 失焦后松键丢失**（返工 1 独立复核，2026-12-24）：Mac 在 Kitty reportEvents 下按住已发往终端的键，切走焦点，再回到同一会话后松开。SSHShellView.swift:345 的 resignFirstResponder 会清空按键路由，远端可能收不到 release。后续需保证原会话收到配对的松开事件，同时避免把 release 送到其他会话。
- **P2 · netd 子进程继承 HOME**（DATA-isolation 复审，12-23）：`MeshDaemonController+NetdLifecycle.swift:314-329` 已显式传入状态目录和 socket，但子进程仍会继承 HOME，其他基于用户目录的路径没有从结构上隔离。可以考虑在覆盖根下同时设置 HOME，或者让 netd 拒绝读取任何未显式传入的用户目录。
- **P2 · 会话列表（SESSION-list 遗留，12-23）**：
  - 会话只在宿主上运行、本机没有打开标签时，标题只能显示「终端」。要显示前台命令名，需要 netd 在 PTY 会话信息里提供 foregroundCommand 字段（Go 契约）。
  - 会话列表的文案缺英文本地化（原有缺口）。
  - App 里其余只有图标的无边框菜单按钮，可能有同样的 VoiceOver 朗读问题（读成图标名），需要全面扫一遍。
  - 已结束的会话很多时（最坏情况下 40 个），列表很长。可以考虑把「已结束」默认折叠，或只显示最近 N 个。
- **P2 · 窗口不在屏幕上却仍被判为可渲染时，空闲状态下仍会重试（RENDER-idle 遗留，12-23）**：在锁屏、或窗口被 order out 但遮挡状态没有及时更新时，Metal 每一帧都回报 `presentedTime == 0`（确认丢帧）。B6 于是以最长 500ms 的退避间隔无限重试同一帧，每个窗格空闲时约每秒提交 2 次，违反「空闲零提交」。应由 `MacWindowRenderHost` 这个可见性所有者把窗口状态判为不可见；需要先实测锁屏和 order out 时遮挡通知能不能到达。
- ✅ **（BOT-sync 已修，12-23）P1 · Bot 命令完成同步只在新建 Bot 终端时安装（原有问题，SESSION-list 终审时发现，12-23）**：`attachBotCommandSyncHook(toLocal:/toRemote:)`（`App/macOS/Workbench/Bots/AppModel+WorkbenchBotIO.swift:64-97`）只在新建 Bot 终端的调用点挂接，而且是链式包裹现有闭包 `onCommandFinished`。冷恢复、分屏新窗格、原位替换后的窗格都没有挂接，命令完成后不会同步进 Bot 对话。主线上就是这样，不是 SESSION-list 引入的。
  - 结构修法：由 Bot 绑定的所有者在窗格加入已绑定的标签时统一订阅，按「窗格 → 标签 → Bot」换算，删除各调用点的挂接和闭包链。
  - 测试 `WorkbenchTabIdentityTests.swift:67` 目前是手动挂接，修好后改为验证真实路径。
  - 安排在 P2-08 之前，单独开一张小卡。
- ✅ **（TAB-identity 返工 1 已修，12-24：PTY 的启动标签属于窗格，改名为 `paneId`）P2 · netd 诊断标签 `"tabId"` 仍写窗格 ID**（TAB-identity 遗留，12-23）：发给 netd 的诊断字段应改为标签 UUID 或改名为 paneId；不影响功能。

### BOT-sync 遗留（2026-12-23）
- **P1 · 命令输出读取过期即丢**：`syncCompletedBlockFromCore`（`AppModel+WorkbenchBotIO.swift`）在主线程跳转后才调 `core.commandOutput(blockID:revision:)`；期间只要有新输出（例如下一条命令或提示符重绘），`TerminalStateGuard.extractCommandOutput` 就抛 `.stale`，`catch { return }` 静默丢弃这次同步。用户连续快速跑命令时 Bot 会漏记。结构性修法：由 core 在发出完成事件时（解析队列内、同一 revision）一并取出输出，完成事件直接携带摘要，删除 App 侧的二次读取与吞错。涉及 `SSHMonCore` 的 `TerminalCommandCompletion` 契约，需 Claude 接口卡。
- ✅ **（TAB-identity 返工 1 已修，12-24：两个函数已删除，`AppModel.requesters(boundTo:)` / `bot(requesting:)` 按「窗格 → 标签（本机或远端）→ Bot」解析）P2 · 远端分屏窗格的审批归属**：`WorkbenchAppState.paneIDs(boundTo:)` / `boundSessionID(forPane:)` 对远端只认标签主会话 ID，远端分屏窗格发出的审批不会归到 Bot（命令同步已按标签归属，不受影响）。

### TAB-identity 返工 1 遗留（2026-12-24）
- **P2 · Bot 归属在异步读取期间可能改绑**：`syncBotCommandCompletion`（`AppModel+WorkbenchBotIO.swift:62-68`）在同步阶段按标签查到 Bot，然后才异步读取命令输出；`syncCompletedBlockFromCore` 写入时又按标签查一次。在这两次查询之间，标签如果被解绑或改绑到别的 Bot，输出会记到新的 Bot 名下。窗口很窄，而且需要用户恰好在命令完成的那一刻改绑，定为 P2。**以后再评估**：与上面的「命令输出读取过期即丢」一起做；由 core 在完成事件里直接带上输出后，异步窗口就不存在了。
- **P2 · 布局清单仍接受旧写入**：`MacWorkspaceLayoutStore.swift:213-217` 只校验 schemaVersion == 2，所以类型化之前写下的清单也会照常读入。旧代码在 `TabRecord.tabID` 里写过窗格 ID，恢复后它会成为标签 ID。类型化之后，这只会让某个标签沿用一个曾经是窗格的 UUID；新类型之间不会再混用，也没有数据丢失。按「无正式用户」原则，可以直接把 schemaVersion 升到 3 并丢弃旧清单。**以后再评估**：下一次改布局清单的结构时一并处理。

### GATE-determinism 吊销清理复审遗留（2026-12-24，Claude 裁定 P2）
- **P2 启动时清扫已吊销账号的残留**：退出流程原有的 5 秒超时（`ApplicationDelegate.swift:359–363`）、崩溃或断电都可能打断吊销清理，使旧账号的检查点和布局留在本机。Codex 判为 P0；Claude 改判 P2：残留的是用户本机、本人旧账号的数据，不会交给他人，也不算数据丢失，且清理在吊销时就已开始，超过 5 秒只会出现在磁盘极端缓慢时。结构性解法是启动时以幂等方式清扫非当前账号的残留，不要去延长或取消退出超时。
- **P2 身份切换改为同步**：账号状态变化时直接完成身份切换，去掉异步观察窗口，`shutdown()` 就不需要先对一次账号。
- **P2 `waitForOutput(in:)` 不适用于偏移重定位场景**（GATE-determinism 送达等待复审，2026-12-24）：新 PTY、恢复或 `streamGap` 会让 `parsedOffset` 重新定位（`TerminalSessionEventHandler.swift:188,336–383`），这时只比较 `>=` 可能提前通过或一直等到超时。现有 23 处都不涉及重定位；以后跨越这些场景的测试要改用明确的状态等待。

### RENDER-rebind-sync 复审遗留（2026-12-24，Claude 裁定 P2）
- **P2 · 复制中途设备换代后可能停在同会话的旧内容**：复制过程中 GPU 设备换代时，候选帧被丢弃，`.content` 也被消耗掉，之后只会触发 `.surface`，旧帧的来源被改记成新代际（`TerminalRenderSurface.swift:364–378,464–471`、`TerminalSessionIsolation.swift:79–83`）。如果之后没有新输出，画面会一直停在这个会话稍旧的内容上。Codex 判为 P1。Claude 改判 P2，理由：只有在复制的那一瞬间恰好发生 GPU 切换（双显卡切换、显示器重新配置）才会出现；显示的是同一会话的内容，不会给错人；下一次有输出就会恢复。结构性修法：复制作废时不消耗本次的内容需求，让下一拍重新复制。
- 遮挡时仍可能退避重提交背景帧：这是原有机制，见上方 RENDER-idle 遗留里「窗口不在屏幕上却仍被判为可渲染」一条，不重复记。
- **P2 · TerminalRowModelReworkTests 第 284 行两侧都要 `XCTUnwrap`**（叠卡测试修正复核，2026-12-24）：`sSearch` 一侧找不到字形时，不相等断言仍可能通过。
- **P2 · MAS 本机面板的提示不一致**（叠卡 mas 门禁修正，2026-12-24）：在 MAS 版本里，新建本机面板时提示的是策略拒绝（`.policyDenied`）；冷恢复出来的本机面板走 `AirTTYLocalPTYSessionController.attachViaConnectionService` 中 `connectionService == nil` 的分支，提示的却是「本地连接服务尚未就绪」（`.daemonUnavailable`），而 MAS 版本根本没有本机终端。两处应统一成同一个结论，并告诉用户本机终端需要单独安装的组件（见 MAS 裁定 B）。

### 门禁偶发用例登记（2026-12-24 起；规则：同一用例第二次出现就开卡查根因）
- **出现 2 次（同族）· `MacDaemonLifecycleTests` App 与 netd 进程交接的时机** → **开卡查根因：DAEMON-handoff-timing**。两次都是单独重跑 3/3 通过：
  - 20261224-100509-54717：`testWithAppRelaunchesAChildThatExited76AtOnce`，多出 1.0 秒退避。
  - 20261224-115919-54879：`testChildWithSessionsStaysUntilIdleThenLaunchdTakesOver`，等「launchd 接管」超过 90 秒。
- **出现 1 次 · Go `mesh/conn TestProxyCommandStderrSanitizedBounded`**（mas 20261224-140335-99687；单独重跑 3/3 通过）：这次拿到的错误只是 `EOF`，没有附上 stderr。推测是 stdout 先读到 EOF，stderr 那边还没收集完，错误就已经返回了，也就是两个读取端之间的先后竞态。对用户的影响：ProxyCommand 失败时，诊断信息偶尔会缺少原因。不涉及泄密。
- **出现 1 次 · Go `TestReplacedExecutableExitsWithBinaryReplaced`、`TestPTYCtrlGrantMaxSessionsAndExpiryAndRingCap`**（render-rebind direct 20261224-090338-35028，该次运行因源码中途变化已作废；单独重跑均为 3/3 通过）。
- **出现 2 次 · SSHMonKit `testRealSocketHandoffUnderFullL2PreservesStrictFIFOForConcurrentWrites` / ConnectionPTYSessionsTests FIFO 交接**（mas 20261223-223220-10323、direct 20261224-085426-5065）：两次都发生在其他代理并行加压时。下次在机器空闲时再出现就开卡。
- **出现 2 次 → 待开卡查根因 · App `ObservationAndActivitySnapshotTests.testSidebarRowHoverPreviewsAndAllowsMovingIntoMonitoring`**（两次均单独重跑 3/3 通过）：
  - 20261224-194247-96426（P2-08a mas，与 direct 门禁并发）：`:408–409` 在固定 `Task.sleep(420ms)` 之后断言预览和抽屉仍然可见，用的是时长而不是事件，高负载下预览已被收起。属于 GATE-determinism 同族。
  - 20261226-075335-68909（`TERM-size` direct）：出现 AppKit `[NSCGS]` 事务告警，随后侧栏预览呈现等待 30s 超时。
- **出现 1 次 · App `MacSingleAuthMultiplexingTests.testSingleAuthMultiplexingOverOpenSSHFallbackEngine`**（P2-08a mas 20261224-194247-96426；单独重跑 3/3 通过）：test runner 中途退出（「exited with code 0 before finishing」）。日志里在这之前有 `SSHShellView` 被设为另一个窗口的 first responder 的 AppKit 报错，是否相关未查。
- **P2 · 「回到最新」计数的两处小重复**（P2-07 gatefix 第 2 轮审查，2026-12-24）：
  - 封顶数同时写在 `JumpToLatestHint.countCeiling` 和文案键 `"999+ 行新输出"` 里。
  - `.newLines(count:capped:)` 中的 `capped` 可以从 `count` 推导出来。这是 Claude 卡片里的设计，应改为只带 `count`，再由一个计算属性判断是否封顶。
- **P2 · 终端状态的观察粒度太粗**（P2-07 gatefix Codex 审查，2026-12-24）：
  - 标签提示 `TerminalTabChip.swift:290` 读 `tabActivitySubtitle`。经 `controllerDeviceName`、`isObserverReadOnly`（`SSHTerminalSession+StateForwarding.swift:110,121`）读的是整份 `core.state`，所以滚动（`TerminalScrollPublication.swift:53` 里的 `withMutation(\.state)`）也会让标签重算。
  - 这个问题早于 P2-07，不过同族的读取方很多。根治办法：在 Core 里按用途拆出细粒度的可观察投影（参照 `historyOutputCount` / `isHistoryOnly` 的做法），读取方只读自己那份。
  - 和 P2-08 的性能复测一起评估。
- **P2 · netd 恢复决策有两个来源**（DAEMON-handoff-timing 设计审查，Codex 对抗审查，2026-12-24；和 P3-00a 一起做）：
  - 真实 App 里，连接断开（`MeshDaemonController.swift:322–325`）和子进程退出（`MeshDaemonController+NetdLifecycle.swift:350–359`）各自调用 `scheduleDaemonRecovery`，谁先调用谁生效。所以 76 可能被当成崩溃，多退避 1 秒；反过来，连接断开也可能绕过崩溃退避。
  - Codex 建议的终态：由一个串行的生命周期协调器独占恢复决策。连接、退出、空闲、授权变化这些事件只提交事实，执行期间新到的事件留到下一轮处理。连接负责判断可达性，子进程的退出码决定重启时机。shutdown 是不可逆的终态。
  - P3-00a 会重做 netd 的重启语义，届时一起设计。
- **P2 · launchd 接管时，旧 socket 身份采样太晚**（DAEMON-handoff-timing Codex 审查，2026-12-24。Codex 判 P1，Claude 按「极窄窗口的既有竞态」降为 P2，与 P3-00a 生命周期协调器一起处理）：`MeshDaemonController+NetdLifecycle.swift:234–248` 在 launchd 探测失败之后才采集 `failedSocket`。如果这期间新 socket 已经发布，新实例会被当成旧实例，等待一直到超时。应在探测之前采样。
- **P2 · 真 netd 残留 socket 或正在关闭时拒绝连接**（同一审查）：`control_unix.go:61–79,96–100` 先监听、再 chmod 0600、再原子 rename。但旧实例残留的 socket，以及从关闭到 unlink 之间这段时间，仍然可能拒绝连接。建议启动前先记录旧 socket 的身份，用来过滤残留。正常的 76 升级路径不需要增加重试。
- **P2 · netd 发布握手要简化（下次改到这些测试时必须一起做）**（DAEMON-handoff-timing 返工 1，Codex 复核，2026-12-24）：
  - `AirTTYSocketPublicationHold.swift` 同时用了 DispatchSource、fifo 和退出码文件，写得太重，还有两处异常路径的问题：
    - 目录通知可能比退出码写入来得早，子进程提前退出时测试要等满 90 秒；
    - 取消是异步的，未执行完的 `look` 可能读到已经关闭的 fd。
  - 夹具在 `AirTTYNetdLifecycleTestSupport.swift:258–269` 用阻塞方式打开 gate，这段时间里收不到 stdin EOF。
  - 更好的做法：改用非阻塞 FIFO，直接复用 `SpawnedDaemonHandle.swift:66–81` 已有的退出事件，删掉退出码文件和目录监听。
  - 另外 `AirTTYNetdLifecycleTestSupport.swift:105–112,321–325`：kickstart 抛错时也会被记录，之后假客户端照样返回 8801，可能导致假通过。应答是否就绪要单独控制。
- **P2 · 崩溃后上次画面缺尾段**（2026-12-24，P2-08c）：随 App 模式下强杀 App，恢复的「上次画面 · 只读」缺少强杀前约 15 秒的输出，且无缺口提示（证据 `phase-2-evidence/p2-08/e2e-mac.md`）。查存档写入节奏，决定是缩短间隔还是提示「最后 N 秒可能缺失」。
- ✅ **（NETD-notice-visibility 已修，合入 `43543ff7`）P2 · 后台运行提示不可发现**（2026-12-24，P2-08c）：~~`NetdNoticeCallout` 只在 设置 → 组网与协作 中渲染（`MeshNetworkView.swift:203`），主窗口看不到「允许后台运行，退出 App 后也能保留本机会话」。~~ 已在 `NETD-notice-visibility`（合入 `43543ff7`，direct `20261226-143641-5633` / mas `20261226-145607-39064` PASS）通过 Workbench 顶栏 `.workbenchStrip` 与登录/2FA 弹窗统一呈现。
- **P2 · 同 `CFBundleVersion` 多副本并存时的 `SMAppService` 跨路径重绑**（2026-12-26，NETD-notice-visibility）：当同一台 Mac 同时存在两个同 `CFBundleIdentifier`/`CFBundleVersion` 的已签名 `.app` 副本且旧副本曾注册 `com.airtty.netd` 时，`kickstart -k` 会拉起旧副本的 `sshmon-netd`。现已通过 `restartNetd` 明确提示用户前往「系统设置 → 登录项」关闭旧副本，且 `kickstart` 返回 113（launchd 缺 job）时自动经 `SMAppService.register()` / `unregister()+register()` 重提；是否对「运行中且仍指向旧副本」场景执行跨路径 `SMAppService` 重绑，需实机核验不误撤登录项授权后再评估。
- **P1 · NETD-login · 更新或重建后后台任务持续启动失败，登录被阻断**（2026-12-27）。[故障机证据和隔离复现](phase-2-evidence/netd-login/README.md)。实机记录启动约束违规，随后 launchd 任务存在但持续 spawn failed，退出码 78，无控制 socket。[本卡实现与复测](cards/NETD-login.result.md)已覆盖连续失败时随 App 运行、同一 socket 恢复与真实错误分流。保留系统登记，不自动注销或强制重启。尚需在隔离 macOS 用户下验证完整签名包升级、系统重新授权及退出续接，并确认系统重试停止。
- **P2 · 标签标题被 TUI 文字污染**（2026-12-24，P2-08c）：运行 claude 时，标签和侧栏标题变成信任提示里的选项文字「No, exit Yes, I trust this folder」。标题推断应只取 shell 集成标记的命令行（OSC 133 B→C 之间），不应取全屏程序的屏幕内容。
- **P2 · 提示符跳转菜单无目标仍可点**（2026-12-24，MAC-host-binding Codex 审查）：`SSHShellView+ContextMenu.swift` 中「上 / 下一个提示符」在没有可跳转的提示符时仍然可以点击，属于零假按钮问题，早已存在。应在没有目标时禁用。
- **P2 · 撤销渲染后本机会话会重新绑定旧 core**（2026-12-24，MAC-host-binding 返工 1 Codex 复核 P1，Claude 改判 P2）：`LocalPTYSession.revokeRenderAccessAndUnbind` 执行 `host.detach()` 后，`controller.detach()` 会触发 `onStateChanged` → `syncTerminalDriverBinding`。此时 `controller.core` 仍在，于是又绑回旧 core（主线原代码同样存在）。唯一调用方是切换账号时的封存（`AppModel+TerminalColdRestore.swift:345-374`），它同时清空了 `localTabs` / `localSessions`，被重新绑定的 surface 已不再显示，因此不属于用户可见的「材料错给」。修法：撤销后由 controller 放弃 core，或让 session 进入终态，不再同步绑定；测试要等异步 detach 完成后再断言仍处于解绑状态。随 P3-00a 会话生命周期一起处理。
- **P2 · 关闭大 scrollback 会话后 malloc 页面不还给系统**（2026-12-24，PERF-memory 作废卡的副产物）：关闭带有 2 万行 × 140 列内容的会话后，约 73–81 MiB 的 malloc 页面仍计入 RSS，但对象本身已经释放，不是泄漏。PERF-memory 的「5 会话内存翻倍」是 08a 把基准顺序颠倒造成的假象：先滚动 10 万行，再采 5 会话样本。恢复阶段 0 的顺序后，内存不高于基线。如果以后长时间运行的 RSS 成了问题，先用 `malloc_zone_pressure_relief` 验证页面滞留这个假说，再评估要不要给每个 buffer 配一个 arena。候选实现保留在分支 `refactor/perf-memory`（`29ea4558`）。另外，`CheckpointLines` 解码出的行仍走 malloc，32 MiB 的编码上限约束不了解码后格子占用的内存（Codex P2）。
- **P2 · `brokerNodeID` 与审批决定的目标节点不一致**（2026-12-24，Codex 账号边界审查）：`PLAN.md:311,324,328` 同时规定独立的 `brokerNodeID`、远端 hook 回到本机 Broker，以及决定发往运行 Agent 的节点。远端零安装时两者不是同一节点。P3-00 定审批状态机时统一：决定一律发往实际 Broker，执行位置与资源归属另行携带。
- **作废 · ACCOUNT-seal-approvals**（2026-12-24）：前提错误——审批存放在 netd broker，App 侧封存后下一次轮询又拉回来；而本机代理审批属于本机，本来就不该随账号隐藏。分支 `refactor/account-seal-approvals`（`55cf9444`）保留作参考，不合入。真正的账号边界问题见卡 ACCOUNT-1（netd 登录生命周期）与 ACCOUNT-2（Mac 切号只封存账号数据）。
- **P0 · 关闭「允许远程打开终端」会杀掉全部本机终端**（2026-12-24，Codex 账号边界审查发现，Claude 核实）：`netd/daemon.go:555` 的 `terminateDisallowedBackends` 在关闭 `AllowHostPTY` 时调用 `ptyManager.CloseAll()`（`inbound_peer_registry.go:80`、`ptyhost/host.go:288-298`），本机 shell 与远端会话在同一个 ptyManager 里。根因是网络层能处置本机工作，归账号专项 ACC 里程碑 1（RemoteAccess 只撤销远端）结构性修复，不单独打补丁。项目尚无正式用户，暂列已知问题。
- **P0 · 登出后旧账号设备已附着的流仍有效**（2026-12-24）：见 `design/mesh-membership.md` 第 1 节问题 6，归 ACC 里程碑 1–2。

- **P2 · 冷恢复首次附着失败后重试只能旁观**（2026-12-24，Codex 复审 `dispatch/MAC-restore-control-r1-review-codex.last.md` P1-2，Claude 按影响降为 P2：多点一次「申请控制」即可）：`AirTTYPTYControlState.resume` 在传入 `confirmed`（哪怕尚未收到控制事件）时不再读存档租约；`AppModel+SessionManagement.swift:196-204`、`AirTTYLocalPTYSessionController.swift:383-387`。更好的规则：会话已收到控制事件时用会话自身状态，否则用匹配的存档。
- **P2 · 存档租约用旁表 `capturedLeaseByOrder` 关联提交**（Claude 审 diff）：更好的做法是提交结果带回已写存档的元数据，去掉旁表。
- **P2 · 换发租约后 2–30 秒内强退，存档里仍是旧租约**（现有存档节奏）：冷恢复降为旁观，需手动申请控制。
- **P2 · `TerminalSessionScope.stopSaving` 栅栏守卫与 `endLocked` 对齐**（2026-12-25，MAC-restore-control verifier #11 复审）：`TerminalSessionScope.swift:102` 推进 `fences[binding.identity]` 时未检查 `if pending[binding.identity] == nil`（`TerminalCheckpointAuthority.swift:167` 的 `endLocked` 已有该守卫）。当前单 Core-per-sessionID 的 Mac/iOS 流程安全，但理论并发兄弟 Core 删除 + `stopSaving` 竞态下可能把栅栏推过删除许可；后续清理时对齐 `endLocked`。
- **P2 · `TerminalSessionCore.protocolErrorFlag` 未再使用与过期注释清理**（2026-12-25，MAC-restore-control 返工 2 + verifier #11 复审）：协议错误已改由 `triggerProtocolError` 直接调用 `checkpointController.cancelTimers(permanently: true)` 结构性停写，`TerminalSessionCore.protocolErrorFlag` 已无读取方；另 `MacTerminalColdRestoreCoordinator.swift:310` 注释中残留旧词 `"observe"`，一并清理。

### 隔离与网络隐私专项审计（2026-12-25，Codex 两轮对抗收敛，详见 design/isolation-privacy-audit-20261225.md）
- **基线与核心结论**：审计基线 `7a330ee3`。全部 4 种模式下 B 上 AI 仅走 B 自身出站网络/VPN/代理（不改代理环境变量、不拷贝 A 环境或 AI 凭据），A/B 宿主 OS 网络配置未被修改；但对照「仅 A↔B TUN 绕过与零暴露」严格目标，核实以下 6 项缺口与阶段 3 约束：
- **P0-1 · 未登录 / 仅直连 SSH 时仍修改局域网路由端口映射并后台探测**（`mesh/netd/state.go:316-322`、`daemon.go:380,2328-2332,2450-2470,2556-2578,2601-2614`）：`EnablePortMap`/`EnablePublicSTUN` 默认 `true`，且未校验登录即发 PCP/NAT-PMP/UPnP、局域网 `SMLD` 组播与公共 STUN。→ **目标轨道：`ACC`**（`EnablePortMap` 默认 `false`，绑定至 `MeshRuntime`）。
- **P0-2 · OpenSSH 回退 `~/.ssh/config` 凭据委派与 `SetEnv` 泄露**（`mesh/connsvc/openssh/argv.go:199-210,279-335`、`mesh/conn/engine.go:174-175`）：未传 `-o GSSAPIDelegateCredentials=no`，且带 `SSHConfigAlias` 的新建未复用 `Script`/`Command`/`SFTP` 调用仍透传 `SetEnv`。→ **目标轨道：独立加固卡**。
- **P0-3 · 远端 `PEER_PTY` 的 `req.Env` 缺白名单且带守护进程指纹**（`mesh/ptyhost/env.go:14-75,119-198`、`mesh/netd/cmd/sshmon-netd/main.go:24`、`mesh/connsvc/stream_pty_peer.go:88`）：黑名单漏拦代理变量与 `SSH_AUTH_SOCK`，且 PTY 继承 `QUIC_GO_DISABLE_RECEIVE_BUFFER_WARNING`。→ **目标轨道：独立加固卡**（改严格类型化白名单并剥离守护进程指纹）。
- **P0-4 · Mesh 控制面与 B 本地 `c.sock` 泄露 A 的网络与设备身份（含中继模式）**（`mesh/netd/magicsock.go:1333-1415,1598-1628`、`daemon.go:1482,2870-2888`、`mesh/server/server.go:1011,1169-1176,1211-1229`、`signal.go:559-587`、`control_unix.go:52`）：即便走 Mesh 中继，信令仍经 `peers_snapshot`/`punch_start` 向 B 下发 A 的 `Endpoints`/`LANSubnets`/`Hostname`，B 同用户进程可经 `c.sock` 查询或访问默认开启的 `AllowHostMetrics`。→ **目标轨道：`ACC`（随机设备 ID + 显式能力同意） + 独立加固卡（Relay-Only 隐私中继模式）**。
- **P0-5 · TUN 绕过范围宽于 A↔B、桌面端默认开启且失败回落**（`mesh/connsvc/preferences.go:28-40`、`mesh/netd/conn_runtime.go:194-199`、`mesh/conn/bypass/bypass.go:36-42,920-986,1104-1173`、`planner.go:248-262`、`conn_preferences.go:8-26`、`magicsock.go:529-540`）：覆盖 SSH/Mesh/STUN/协调服及公共 DNS 兜底，且 fail-open 回退至 OS/TUN。→ **目标轨道：独立加固卡**（解耦主机 SSH 与全局 Mesh 绕过，公共 DNS 兜底/STUN 改为显式开启并区分严格出站）。
- **P1-1 · 远端终端双向查询自动应答与 OSC 52 写入默认放行**（`Terminal.swift:2114-2118`、`TerminalAppearanceStore.swift:88`、`TerminalSessionEventHandler.swift:91-96`）：OSC 52 写默认 `.allow`，自动回复 `XTVERSION`/`DA1-2`/`OSC 4,10-12`/`XTWINOPS` 等。→ **目标轨道：独立加固卡**（远端默认改 `.confirmToast`/`.block` 并集中收口查询应答策略）。
- **P1-2 · 阶段 3 提醒（`ReverseHookTunnel` vs `peerNetd`）**（`mesh/sshcore/reverse_hook_tunnel.go:140`、`P3-00-interface.md:1912-1957`）：当前零生产调用；阶段 3 零安装 `ssh` 路径启用 `ReverseHookTunnel` 时，须落实按次生效令牌、严格回环校验及 UI 显式披露 B→A hook 信道，并保持 `peerNetd` 为零跨宿主隧道基线。→ **目标轨道：`P3-03` / `P3-04`**。

### HARD-P0-1a · PortMapper 物理网络威胁模型边界（2026-12-26，Codex R3→R9 收口裁定，见 `dispatch/HARD-P0-1a-review9-codex.last.md`）
- **P2 · 无状态 UDP 步超时回退后的迟到提交（PCP 350ms / NAT-PMP 400ms 后路由器才落盘）**：`PortMapper` 在单步内已实现封闭收敛等待与尽力删除，并报告 `Uncertain=true, Succeeded=false`；一旦 PCP 超时回退至 NAT-PMP/UPnP 后，无状态 UDP 路由器在回退后才提交已超时请求无法跨步达成 2PC，当前由有限租约（30 分钟）与 `Uncertain` 诊断兜底，不在后台维持长寿命遗留 socket。
- **P2 · UPnP 路由器拒用 TCP keep-alive 时的亚秒级同网关 IP + 同 `localIP` 切网 TOCTOU**：`upnpDeletePortMapping` 与 `GetSpecificPortMappingEntry` 已在同一作用域 HTTP 客户端内启用单连接复用（`GET rootDesc.xml` → 可选 `GetSpecificPortMappingEntry` → `POST DeletePortMapping` 复用同一条绑定 `localIP` 的已验 UDN/controlURL/serviceType TCP 连接）；若路由器在 GET 与 POST 之间主动关闭 TCP 连接，同时客户端在亚秒级窗口内物理切换到另一台拥有完全相同网关 IP 与完全相同本机 `localIP` 的路由器，该跨连接物理 TOCTOU 超出本机 `PortMapper` 威胁模型。

### HARD-P0-5 · 严格出站策略（EgressPolicy）威胁模型与离线测试边界（2026-12-27，Codex R3→R6 收口裁定，见 `dispatch/HARD-P0-5-review6-codex.last.md`）
- **P2 · 并发偏好切换与已校验系统调用之间的亚毫秒级 Go 调度器抢占窗口**：在已落实 `egressGen` 代次围栏、`RotatePolicyGeneration` 立即取消按代 HTTP `context` 并关闭活跃 HTTP/2 流、解绑前预先发布 `qualified=false` 围栏、`regionCfgSeq` 登出序号门控及 `ConnKey`（含 `bypassOverride`）不可变隔离的前提下，进程内偏好并发写与已通过当前代校验即将进入内核 `sendto`/`connect` 之间的亚毫秒级 Go 调度器抢占 TOCTOU 不再继续逐点加细粒度锁，归入系统调用层物理边界。
- **P2 · 离线单元测试不路由真实物理 NIC `203.0.113.53:53` 与不拉起外部远端 SSH 服务**：`mesh/conn/bypass` 与 `mesh/connsvc` 单元测试通过生产 `lookupViaPhysicalDNSServerWithRuntime` + 精确 `bindControl(ifIdx, strict, EgressDNS)` 断言 + 本地 UDP 陷阱 + `EPERM` 零包泄漏，以及本地 TCP 断线 `Recover` + 本地 stub `openssh.MasterManager` 漂移拒绝验证确定性不变量；真实物理 NIC 路由与跨宿主 OpenSSH 联调归入真机/多机阶段验证。
- **P2 · 既有 `AgentDiscoveryTests` 在高负载宿主下偶发 5s 超时（非 ACC/HARD 变更范围）**：`Packages/SSHMonKit/Tests/SSHMonSSHMacTests/AgentDiscoveryTests.swift`（`testDetectAllRunsParallelHandlesEnvNodeShebangAndConfigDirs`）在 `/tmp` 下新建 5 个脚本并发 `exec`（含 `#!/usr/bin/env node` 四段链），宿主高负载（load > 20）时偶发超过 `perBinaryTimeoutSeconds: 5.0`（单独重跑通过，低负载全量门禁双轨通过）；后续可在不削弱并发验证前提下放宽测试超时或预热解释器。
