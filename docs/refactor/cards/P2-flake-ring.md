# 小卡：netd 事件环截断测试偶发失败（agy，Go 侧，worktree sshmon-wt/p2-flake-ring）

## 现象
- 2026-12-22 的 mas 门禁中，`TestAgentBrokerEventsRingPaginationTruncationAndControlTokenAuth` 失败一次（`mesh/netd/agent_broker_control_test.go:497`，`expected truncated=true after ring wrap-around`）。
- 用 `go test -count=30 -run <该测试> ./netd/` 复现，频率约为 30–60 次失败 1 次。

## 要求
1. 先找到根因。失败意味着 `snapshotEvents`（`agent_broker_control.go:294–343`）看到的最旧 `streamSeq` 不大于 2，也就是有写入没有进环，或者环被别的路径改过。确认根因是测试本身（时间、去重、后台事件）还是生产代码的真实缺陷。
2. 如果是生产缺陷，修生产代码，补一条确定性的回归测试。如果是测试的问题，让测试变成确定性的：不能靠重试、sleep 或放宽断言来掩盖，按 `docs/refactor/cards/AGY-CODE-RULES.md` 执行。
3. 验收：`go test -count=300 -race -run <该测试> ./netd/` 0 失败；`go vet ./...` 和 `go test ./netd/` 全部通过。
4. 报告写在本文件末尾：根因（带文件和行号）、改了什么、命令输出摘要。

只改 `mesh/netd/` 下的文件。命令都在前台运行，加 `timeout 1200`。不要 kill，不要读 `.git`，不要运行 git。

---

## 执行报告（暂停 · 质询白名单外所有者文件）

### 0. 结论与方案对比（3–5 行）
- **卡内范围**：限定只改 `mesh/netd/`。
- **定位结论**：这是**生产代码缺陷**，不是测试问题；真正的所有者在白名单外的 `mesh/agent/broker.go`（唯一暴露的消费接口 `Broker.Subscribe` 是满即丢新的异步通道）。
- **推荐结构性方案**：在 `mesh/agent/broker.go` 的 `BrokerConfig` 增加可选同步非阻塞观察回调 `OnEvent func(proto.AgentEvent)`，由 `Broker.publish` 按规范发射顺序同步调用；`mesh/netd` 删除整个异步订阅泵与 `flush` 机制（`agentEventSubBuffer`、`sub`、`stopCh`、`doneCh`、`flushCh`、`runSubscriberPump`、`flush`），让内存事件环与审计环直接同步写入、零丢弃、保留最新 `N` 条。
- **代价与约束**：需扩大白名单修改 `mesh/agent/broker.go`（与 `mesh/agent/broker_test.go`），且 `OnEvent` 契约要求非阻塞、不回呼 `Broker`（`rt.recordEvent` 仅持 `rt.ringMu` 做 O(1) 切片写入、无 I/O、无锁反转）。按 `docs/refactor/cards/AGY-CODE-RULES.md` §1，先停下写质询，不做 `mesh/netd/` 内的变通补丁。

### 1. 根因（生产缺陷，带文件与行号）
1. **数据流与丢弃机制**：
   - `mesh/netd/agent_broker_control.go:26-28` 定义 `agentEventRingCapacity = 512`、`agentAuditRingCapacity = 256`、`agentEventSubBuffer = 512`。
   - `mesh/netd/agent_broker_control.go:119,136` 在 `newAgentBrokerRuntime` 中通过 `broker.Subscribe(agentEventSubBuffer)` 建立容量 512 的带缓冲通道，并启动异步协程 `go rt.runSubscriberPump()`（`agent_broker_control.go:205-237`）把通道事件搬入 `rt.events`（512 槽环）和 `rt.audit`（256 槽环）。
   - `mesh/agent/broker.go:399-410` 的 `Broker.publish`（由 `IngestEvent` L457、`WaitApproval` L569/L588、`Resolve` L712、`finishExpiredLocked` L751 在持 `b.mu` 时调用）对所有订阅者采用非阻塞 `select`：通道满即执行 `default:` 静默丢弃新事件并递增 `sub.dropped` / `b.totalDropped`。
2. **测试为何偶发失败（以及为何在 `GOMAXPROCS=1` 下 100% 复现）**：
   - `mesh/netd/agent_broker_control_test.go:469-487` 调用 `d.AgentBroker()` 惰性初始化 `agentBrokerRuntime`（刚刚 `go rt.runSubscriberPump()`），随即在紧凑循环中同步写入 `total = agentEventRingCapacity + 20 = 532` 条事件。
   - `IngestEvent` 写入通道不阻塞，整个 532 次循环约耗时数百微秒。在循环结束前，设 `runSubscriberPump` 消费了 `k` 条事件：
     - **当 `k = 0` 或 `k = 1`**（`GOMAXPROCS=1` 下 100% 发生；默认多核调度下实测 11/100 发生）：前 512（或 513）条填满 `sub.ch`，**最新的 20（或 19）条事件（`ev-513..ev-532`）被 `Broker.publish` 丢弃**。随后 `GET /v1/agent/events?sinceSeq=1&limit=5` 调用 `rt.flush(r.Context())`（`agent_broker_control.go:840`），只能排空留在 `sub.ch` 中的 512 条旧事件。进入 `snapshotEvents`（`agent_broker_control.go:310-313`）时，`oldest := rt.events[rt.eventHead].streamSeq` 为 `1`（或 `2`），`oldest > sinceSeq+1`（`1 > 2` 或 `2 > 2`）为 **`false`** → `truncated=false` → 触发 `agent_broker_control_test.go:497: expected truncated=true after ring wrap-around`。
     - **当 `2 <= k < 20`**：`oldest = k+1 > 2`，`truncated=true`，但最新 `20-k` 条仍被丢弃，触发 `agent_broker_control_test.go:500` 的 `unexpected ring slice`（历史记录见 `docs/refactor/phase-1-evidence/p1-03f3-race.log:141` 的 `firstSeq=4 nextSeq=8` 及 `docs/refactor/BACKLOG.md:33`）。
3. **为何确认为真实生产缺陷（而非测试问题）**：
   - **语义倒置（丢新保旧）**：在「淘汰最旧、保留最新 512 条」的内存环前面套了一个「满则丢新」的异步通道，突发流量（如守护进程刚初始化 `ensureAgentBroker()` 后的首波事件、多会话并发 hook 爆发、GC/CPU 抢占导致泵协程短暂落后）会保留旧的 512 条、丢弃最新尾部事件。
   - **审批审计静默丢失与计数分裂**：`rt.audit` 依赖同一条 `rt.sub` 通道接收 `EventApprovalResolved`（`agent_broker_control.go:280-291`）。突发丢事件期间，`EventApprovalResolved` 会被丢出 `rt.audit`，但 `broker.Stats()` 中的 `AutoApproved/Approved/Denied/Expired` 已递增，`GET /v1/agent/audit` 返回的明细与计数永久失真。
   - **`truncated` 假阴性**：`snapshotEvents` 只判断环内 `oldest > sinceSeq+1`，对尾部被通道丢弃的事件返回 `truncated=false`，轮询客户端（如 `sinceSeq=1` 或 `sinceSeq=512`）无法察觉缺口。
   - **内部实现污染外部指标**：`netd` 自己的内存环作为 `broker.subscribers` 的一员，泵协程调度滞后会推高对外暴露的 `DroppedEventsTotal`（`agent_broker_control.go:689,847`）。

### 2. 为何不能在 `mesh/netd/` 内做变通（已排查的伪修复）
- **调大 `agentEventSubBuffer`（如 512 → 4096）**：典型参数补丁。突发超过新缓冲区大小（或在 `GOMAXPROCS=1` 下突发 `buf+20`）时，丢新保旧、审计丢失、`truncated` 假阴性 100% 复现。
- **启动同步握手（`readyCh` 等 `runSubscriberPump` 启动后再返回）**：在 `GOMAXPROCS=1` 下同样 100% 失败，因为主协程 532 次非阻塞 `IngestEvent` 约 0.5 ms 完成，不会主动让出 CPU，通道照样溢出。
- **在测试循环内插 `rt.flush` / `runtime.Gosched` / sleep / 重试**：掩盖真实生产缺陷，违反卡要求 #2 与 `AGY-CODE-RULES.md` §2。
- **在 `handleHookPostEvent` 等 netd 入口双写 `rt.recordEvent`**：漏掉 `d.AgentBroker().IngestEvent`、直接挂在 `hookMux` 的 `POST /v1/approvals/wait`（`agent_broker_control.go:133`）、以及 `Broker` 内部在 `WaitApproval`/`Resolve`/`finishExpiredLocked` 自己生成的审批事件，且造成双路径重复状态（违反 `AGY-CODE-RULES.md` §1、§2）。
- **仅在 `snapshotEvents` 检测 `sub.Dropped() > 0` 并置 `truncated=true`**：丢弃的最新事件依然找不回来（`resp.Events[0].Seq` 仍为 1 或 2 而非 21，L500 仍失败，审计环仍丢条目）。

### 3. 质询（请求扩大白名单）
按 `docs/refactor/cards/AGY-CODE-RULES.md` §1（「结构性修复需要改白名单外的文件时：停下，在报告『质询』里写明需要改哪个文件、为什么，不要用变通手段绕过」），申请将本卡白名单扩大至以下文件：

| 文件 | 归属 | 申请修改原因与具体设计 |
| --- | --- | --- |
| `mesh/agent/broker.go` | **白名单外**（事件发射唯一所有者） | 1. 在 `BrokerConfig`（L55–68）增加可选字段 `OnEvent func(proto.AgentEvent)`（注释明确：同步、非阻塞、不得回呼 `Broker`），在 `Broker` 保存为不可变字段 `onEvent`。<br>2. 在 `Broker.publish(ev)`（L399–410，已持 `b.mu`）开头同步调用 `if b.onEvent != nil { b.onEvent(cloneAgentEvent(ev)) }`，再照旧非阻塞扇出给外部 `b.subscribers`（保持 `TestBrokerSlowSubscriberNeverBlocks` 语义不变）。<br>3. 锁序验证：`b.mu -> rt.ringMu`（与 `b.mu -> b.subMu`、`rt.transcriptMu -> rt.ringMu` 无环）；`rt.recordEvent` 仅持 `rt.ringMu` 做 O(1) 写入，永不回呼 `Broker`。 |
| `mesh/agent/broker_test.go` | **白名单外**（对应单测） | 新增确定性测试：验证 `BrokerConfig.OnEvent` 在 `IngestEvent`、`WaitApproval`（Tier A）、`Resolve`、`PendingApprovals` 过期等全路径下按规范顺序同步收到全部事件，且即使外部 `Subscribe(1)` 满队列丢弃事件，`OnEvent` 仍零丢弃。 |
| `mesh/netd/agent_broker_control.go` | 白名单内 | `newAgentBrokerRuntime` 先初始化 `rt`（分配 `events`/`audit` 环），传入 `OnEvent: rt.recordEvent` 构造 `agent.NewBroker`；**彻底删除** `agentEventSubBuffer`、`rt.sub`、`rt.stopCh`、`rt.doneCh`、`rt.flushCh`、`runSubscriberPump()`、`flush(ctx)`，以及 `close()`、`handleControlAgentEvents`、`handleControlAgentAudit` 中对它们的引用（净删约 65 行，零后台泵协程、零启动竞争）。 |
| `mesh/netd/m5_control.go` | 白名单内 | 删除 `snapshotM5Transcript`（L249–251）中不再需要的 `agentRT.flush(ctx)` 调用（事件写入 `Broker` 时已同步入环）。 |
| `mesh/netd/agent_broker_control_test.go` | 白名单内 | 保留原用例不变（`TestAgentBrokerEventsRingPaginationTruncationAndControlTokenAuth` 立即变为确定性通过），并新增确定性回归测试：在 `runtime.GOMAXPROCS(1)` 下突发写入 `agentEventRingCapacity*4` 条事件及 Tier A 自动审批（产生 `EventApprovalResolved`），断言 `DroppedEventsTotal == 0`、`truncated == true`、环内精确保留最新 512 条、审计环完整无丢弃。 |

### 4. 改动文件清单
- `FLAKE-CARD.md`（仅追加本诊断与质询报告）
- Go 源码改动：**0 个文件**（已按规则停止，等待白名单裁定）。

### 5. 删除符号与 `rg` 校验
- 当前尚未改动源码，无已删除符号。
- 获批实施后计划删除符号：`agentEventSubBuffer`、`runSubscriberPump`、`flushCh`、`(*agentBrokerRuntime).flush`；实施后以 `grep -rnE "agentEventSubBuffer|runSubscriberPump|flushCh" mesh/`（或 `rg`）验证零命中。

### 6. RED / GREEN 命令与结果摘要
- **RED 1（多核默认调度，100 次复现）**：
  - 命令：`cd /Users/y/data/ios/sshmon-wt/p2-flake-ring/mesh && timeout 1200 /opt/homebrew/opt/go@1.25/bin/go test -count=100 -run '^TestAgentBrokerEventsRingPaginationTruncationAndControlTokenAuth$' ./netd/`
  - 结果：**FAIL（11/100 失败）**，全部报错：`agent_broker_control_test.go:497: expected truncated=true after ring wrap-around`（耗时 1.386s）。
- **RED 2（单核确定性复现 `GOMAXPROCS=1`，5 次）**：
  - 命令：`cd /Users/y/data/ios/sshmon-wt/p2-flake-ring/mesh && GOMAXPROCS=1 timeout 1200 /opt/homebrew/opt/go@1.25/bin/go test -count=5 -run '^TestAgentBrokerEventsRingPaginationTruncationAndControlTokenAuth$' ./netd/`
  - 结果：**FAIL（5/5 必现，100%）**，全部报错：`agent_broker_control_test.go:497: expected truncated=true after ring wrap-around`（耗时 0.441s）。
- **RED 3（单核 `-race` 确认无数据竞争，3 次）**：
  - 命令：`cd /Users/y/data/ios/sshmon-wt/p2-flake-ring/mesh && GOMAXPROCS=1 timeout 1200 /opt/homebrew/opt/go@1.25/bin/go test -count=3 -race -run '^TestAgentBrokerEventsRingPaginationTruncationAndControlTokenAuth$' ./netd/`
  - 结果：**FAIL（3/3 必现，无 race detector 报错）**，全部报错：`agent_broker_control_test.go:497: expected truncated=true after ring wrap-around`（耗时 0.728s）。
- **GREEN**：尚未执行（等待白名单裁定后实施修复并跑完 `-count=300 -race`、`go vet ./...`、`go test ./netd/` 与 `GOMAXPROCS=1` 回归测试）。

### 7. 自查（`AGY-CODE-RULES.md` 第 2 节逐条确认无命中）
本次未提交任何代码变更，并针对已设计的目标方案逐条核对第 2 节：
- **绕过所有权**（关联对象 / 全局单例 / 静态缓存 / 反射 / swizzle）：无命中；修改归于唯一所有者 `agent.Broker`，无全局状态。
- **豁免与特例**（单场景布尔标志 / 环境变量分支 / 测试生产分支）：无命中；`BrokerConfig.OnEvent` 为通用同步观察者配置，无测试特例。
- **事后对账**（`didSet` / `reconcile` / 标志修补双份状态）：无命中；删除异步泵与 `flush` 事后追赶逻辑，改为写入时同步更新唯一内存环。
- **可选依赖 + 回退 / 新旧路径并存**：无命中；`netd` 全面迁移到 `OnEvent`，彻底删除旧 `rt.sub` / `runSubscriberPump` / `flush` 路径，不保留兼容开关。
- **吞错**（忽略错误 / 错误转空结果）：无命中；消除满通道静默丢弃。
- **暂态拼凑**（多游标/标志拼中间状态）：无命中；删除 `flushCh` 同步拼凑。
- **测试补丁**（`sleep` / `yield` / 重试 / 放宽断言）：无命中；拒绝调大 buffer 或在测试内 `flush`，回归测试用 `GOMAXPROCS=1` 确定性验证。

### 8. 未完成项
- 待 Claude 裁定是否允许扩大白名单修改 `mesh/agent/broker.go` 与 `mesh/agent/broker_test.go`（或由 Claude 先下发 `BrokerConfig.OnEvent` 接口卡）；获批后即可落地修复并完成全部验收命令。

---

## Claude 裁定（2026-12-22）
**采纳**你的根因分析和 `OnEvent` 同步记录方案，白名单扩大到 `mesh/agent/broker.go`、`mesh/agent/broker_test.go`。

我已核实：内存环的语义是「淘汰最旧」，前面却套了一层「通道满了就丢新事件」的异步订阅，两者正好相反。这是生产代码的缺陷，审计记录会悄悄丢失，`truncated` 会出现假阴性。在 netd 里做的几种变通（调大缓冲、启动握手、在测试里 flush）都绕不开它，你的排查是对的。

**在你的方案上补一条（不让新旧机制并存）**：我查过，netd 是 `Broker.Subscribe` 唯一的生产调用方。改成 `OnEvent` 之后，异步订阅机制在生产中就没有使用者了，必须一并删除：
- `mesh/agent/broker.go`：删除 `Subscribe`、`Subscription` 类型及其方法、`BrokerConfig.SubscriberBuffer`、`subscribers` / `subMu` / `totalDropped`、`publish` 中的扇出逻辑，以及 `BrokerStats.DroppedEventsTotal`。
- `mesh/netd/agent_broker_control.go`：删除 `DroppedEventsTotal` 的两个 JSON 字段（`:588`、`:609`）和赋值（`:689`、`:847`）。字段删除后丢弃量恒为 0，不再有意义。
- `Packages/SSHMonKit/Sources/SSHMonCore/Agent/AgentProtocolModels.swift`：删除可选字段 `droppedEventsTotal`，以及 `init` 中对应的参数。这是 Claude 的契约改动，本卡代为执行，并获准编辑这个文件。
- `mesh/agent/broker_test.go`：只为订阅机制写的测试（例如 `TestBrokerSlowSubscriberNeverBlocks`）随机制一起删除。改成验证 `OnEvent` 在所有路径上同步、零丢弃、顺序正确。

`OnEvent` 的契约写进注释：在持有 `b.mu` 时同步调用；回调必须非阻塞，并且不得回调 `Broker`。

**验收**（全部通过才算完成）：
- `go test -count=300 -race -run <原测试> ./netd/`，0 失败；`GOMAXPROCS=1` 下同样 0 失败。
- `go vet ./...` 和 `go test ./...`（`mesh/` 下）通过。
- `swift test --package-path Packages/SSHMonKit --filter Agent` 通过。
- 用 `grep` 扫描，`Subscribe(`、`SubscriberBuffer`、`DroppedEventsTotal`、`droppedEventsTotal`、`runSubscriberPump`、`flushCh` 在 `mesh/` 和 `Packages/` 中零命中（测试文件也不允许出现）。

在报告末尾追加「实施」一节：改了哪些文件、删了哪些符号、命令输出摘要。

---

## 实施（2026-12-22）

按 Claude 裁定完成 `OnEvent` 同步记录方案落地，并彻底移除异步 `Subscribe` 机制与 `DroppedEventsTotal` / `droppedEventsTotal` 字段。

### 1. 改动文件清单

| 文件 | 变更摘要 |
| --- | --- |
| `mesh/agent/broker.go` | 在 `BrokerConfig`（L65–68）新增 `OnEvent func(proto.AgentEvent)` 并写入契约注释（持 `b.mu` 同步调用、必须非阻塞且不得回调 `Broker`）；`Broker.publish`（L335–339）直接同步调用 `b.onEvent(cloneAgentEvent(ev))`；删除 `defaultBrokerSubBuffer`、`BrokerConfig.SubscriberBuffer`、`BrokerStats.DroppedEventsTotal`、`Subscription` 类型及其方法、`Broker.Subscribe`、`removeSubscriber`、`subMu`/`nextSubID`/`subscribers`/`totalDropped` 字段与扇出逻辑（净减 73 行）。 |
| `mesh/agent/broker_test.go` | 全部单测迁移至 `BrokerConfig.OnEvent`；删除专测异步丢事件的 `TestBrokerSlowSubscriberNeverBlocks`；新增 `TestBrokerOnEventSynchronousZeroDropAllPaths`，验证 `IngestEvent` 2000 条突发、Tier A 自动审批、Tier B `Resolve`、以及假时钟驱动的 `PendingApprovals` 过期扫描四条路径均同步、有序、零丢弃且克隆隔离。 |
| `mesh/netd/agent_broker_control.go` | `newAgentBrokerRuntime`（L83–122）先分配事件环与审计环，再将 `OnEvent: rt.recordEvent` 传入 `agent.NewBroker`；彻底删除 `agentEventSubBuffer`、`sub`、`stopCh`、`doneCh`、`flushCh`、`runSubscriberPump()`、`flush(ctx)`，删除 `close()` / `handleControlAgentEvents` / `handleControlAgentAudit` 中的泵关闭与刷新调用，并删除 `agentBrokerStatusResponse` 与 `agentEventsResponse` 中的 `DroppedEventsTotal` 字段及赋值（净减 75 行）。 |
| `mesh/netd/m5_control.go` | 删除 `snapshotM5Transcript`（L245）中已不需要的 `agentRT.flush(ctx)` 调用及未使用的 `ctx` 参数。 |
| `mesh/netd/agent_broker_control_test.go` | 保留原用例 `TestAgentBrokerEventsRingPaginationTruncationAndControlTokenAuth` 不变；新增确定性回归测试 `TestAgentBrokerSyncRingNoDropUnderSingleCoreBurst`（`runtime.GOMAXPROCS(1)` 下突发 2048 条事件 + 32 次 Tier A 自动审批，验证 `Truncated=true`、环内精确保留最新 512 条、审计环 32 条零丢弃，且 `/v1/agent/events` 与 `/v1/agent/status` JSON 字段数符合精简后契约）。 |
| `mesh/cmd/airtty-hook-bridge/adapter_dispatch_test.go` | 迁移测试调用方（`startAutoResolveBroker` 与 `non_blocking_event_ingest`）从已删除的 `broker.Subscribe` 改用 `BrokerConfig.OnEvent`（不回调 `Broker`，通过缓冲通道通知独立测试协程调用 `Resolve`），保证 `go test ./...` 通过且 `mesh/` 内 `Subscribe(` 零命中。 |
| `mesh/cmd/airtty-hook-bridge/main_test.go` | 迁移 `TestHookBridgeNonBlockingEventIngestAndRedaction` 从 `broker.Subscribe` 改用 `BrokerConfig.OnEvent`。 |
| `Packages/SSHMonKit/Sources/SSHMonCore/Agent/AgentProtocolModels.swift` | 删除 `AgentBrokerStatus` 与 `AgentEventsResponse` 中的可选属性 `droppedEventsTotal` 及对应 `init` 参数。 |
| `FLAKE-CARD.md` | 追加本「实施」报告。 |

### 2. 删除符号与 `grep` 零命中校验

- **已删除 Go 符号**：
  - `mesh/agent/broker.go`：`defaultBrokerSubBuffer`、`BrokerConfig.SubscriberBuffer`、`BrokerStats.DroppedEventsTotal`、`Subscription`、`(*Subscription).Events`、`(*Subscription).Dropped`、`(*Subscription).Close`、`(*Broker).Subscribe`、`(*Broker).removeSubscriber`、`Broker.subscriberBuffer`、`Broker.subMu`、`Broker.nextSubID`、`Broker.subscribers`、`Broker.totalDropped`
  - `mesh/agent/broker_test.go`：`TestBrokerSlowSubscriberNeverBlocks`
  - `mesh/netd/agent_broker_control.go`：`agentEventSubBuffer`、`agentBrokerRuntime.sub`、`agentBrokerRuntime.stopCh`、`agentBrokerRuntime.doneCh`、`agentBrokerRuntime.flushCh`、`(*agentBrokerRuntime).runSubscriberPump`、`(*agentBrokerRuntime).flush`、`agentBrokerStatusResponse.DroppedEventsTotal`、`agentEventsResponse.DroppedEventsTotal`
- **已删除 Swift 符号**：
  - `Packages/SSHMonKit/Sources/SSHMonCore/Agent/AgentProtocolModels.swift`：`AgentBrokerStatus.droppedEventsTotal`、`AgentEventsResponse.droppedEventsTotal`（及对应 `init` 形参）
- **`grep` 校验命令与输出**：
  1. `timeout 1200 grep -rnE "Subscribe\(|DroppedEventsTotal|droppedEventsTotal|runSubscriberPump|flushCh|agentEventSubBuffer|defaultBrokerSubBuffer" mesh Packages`
     - 结果：**exit 1（零命中，无任何输出）**。
  2. `timeout 1200 grep -rn "SubscriberBuffer" mesh Packages`
     - 结果：`mesh/agent`、`mesh/netd`、`mesh/cmd`、`Packages/SSHMonKit/Sources/SSHMonCore/Agent` **均零命中**。仅余范围外、与 `agent.Broker` 无关的会话生命周期通道缓冲字段：
       - `mesh/conn/lifecycle.go:18,25,79`、`mesh/conn/lifecycle_events.go:119`、`mesh/conn/lifecycle_test.go:354,468`（`conn.LifecycleConfig.SubscriberBuffer`）
       - `Packages/SSHMonKit/Sources/SSHMonCore/Connection/ConnectionWireTypes.swift:25`（`promptSubscriberBuffer`）

### 3. RED / GREEN 与验收命令输出摘要

| 阶段 | 命令 | 结果摘要 |
| --- | --- | --- |
| RED（新增回归测试，修复前） | `cd /Users/y/data/ios/sshmon-wt/p2-flake-ring/mesh && timeout 1200 /opt/homebrew/opt/go@1.25/bin/go test -v -count=1 -run '^TestAgentBrokerSyncRingNoDropUnderSingleCoreBurst$' ./netd/` | **FAIL**：`agent_broker_control_test.go:740: expected truncated=true after single-core burst wrap-around`（0.03s） |
| GREEN（新增回归测试 `-race`） | `cd /Users/y/data/ios/sshmon-wt/p2-flake-ring/mesh && timeout 1200 /opt/homebrew/opt/go@1.25/bin/go test -v -race -count=1 -run '^TestAgentBrokerSyncRingNoDropUnderSingleCoreBurst$' ./netd/` | **PASS**：`TestAgentBrokerSyncRingNoDropUnderSingleCoreBurst (0.15s)`，`ok sshmon/mesh/netd 1.837s` |
| 验收 1（原用例 300x `-race`） | `cd /Users/y/data/ios/sshmon-wt/p2-flake-ring/mesh && timeout 1200 /opt/homebrew/opt/go@1.25/bin/go test -count=300 -race -run '^TestAgentBrokerEventsRingPaginationTruncationAndControlTokenAuth$' ./netd/` | **PASS（300/300，0 失败）**：`ok sshmon/mesh/netd 4.662s` |
| 验收 2（原用例 `GOMAXPROCS=1` 300x `-race`） | `cd /Users/y/data/ios/sshmon-wt/p2-flake-ring/mesh && GOMAXPROCS=1 timeout 1200 /opt/homebrew/opt/go@1.25/bin/go test -count=300 -race -run '^TestAgentBrokerEventsRingPaginationTruncationAndControlTokenAuth$' ./netd/` | **PASS（300/300，0 失败）**：`ok sshmon/mesh/netd 6.574s` |
| 验收 3（`agent` 与 `airtty-hook-bridge` `-race`） | `cd /Users/y/data/ios/sshmon-wt/p2-flake-ring/mesh && timeout 1200 /opt/homebrew/opt/go@1.25/bin/go test -race ./agent/ ./cmd/airtty-hook-bridge/` | **PASS**：`ok sshmon/mesh/agent 4.945s`，`ok sshmon/mesh/cmd/airtty-hook-bridge 2.279s` |
| 验收 4（`go vet ./...`） | `cd /Users/y/data/ios/sshmon-wt/p2-flake-ring/mesh && timeout 1200 /opt/homebrew/opt/go@1.25/bin/go vet ./...` | **PASS**：exit 0，无任何警告或错误 |
| 验收 5（`go test ./...`） | `cd /Users/y/data/ios/sshmon-wt/p2-flake-ring/mesh && timeout 1200 /opt/homebrew/opt/go@1.25/bin/go test ./...` | **PASS**：exit 0，全部 30 个含测试包 `ok`（含 `sshmon/mesh` 4.505s、`sshmon/mesh/agent` 7.229s、`sshmon/mesh/cmd/airtty-hook-bridge` 1.760s、`sshmon/mesh/netd` 56.358s） |
| 验收 6（Swift Agent 单测） | `cd /Users/y/data/ios/sshmon-wt/p2-flake-ring && EXTERNAL_TOOLCHAINS_DIR=/private/var/run/com.apple.security.cryptexd/mnt/com.apple.MobileAsset.MetalToolchain-v27.2.47.0.fs7MLf CLANG_MODULE_CACHE_PATH=/Users/y/data/ios/sshmon-wt/p2-flake-ring/.build/spm-module-cache SWIFTPM_MODULECACHE_OVERRIDE=/Users/y/data/ios/sshmon-wt/p2-flake-ring/.build/spm-module-cache timeout 1200 swift test --disable-sandbox --package-path Packages/SSHMonKit --scratch-path /Users/y/data/ios/sshmon-wt/p2-flake-ring/.build/spm-sshmonkit --filter Agent` | **PASS**：exit 0，共执行 22 个测试（`SSHMonSSHMacTests` 8 个含 `AgentBrokerIPCClientTests` 2 个 + `SSHMonCoreTests` 14 个含 `AgentProtocolModelsTests` 3 个），0 失败 |

### 4. 自查（`AGY-CODE-RULES.md` 第 2 节逐条确认无命中）

- **绕过所有权**（关联对象 / 全局单例 / 静态缓存 / 反射 / swizzle）：无命中；唯一事件发射所有者 `agent.Broker` 同步回调 `OnEvent`，无新增全局状态。
- **豁免与特例**（单场景布尔参数/标志 / 环境变量分支 / 测试专用生产分支）：无命中；生产代码无测试分支或豁免标志。
- **事后对账**（`didSet` / `reconcile` / 追赶刷新）：无命中；已删除 `runSubscriberPump` 与 `flush` 追赶路径，写入时直接更新内存环。
- **可选依赖 + 回退 / 新旧路径并存**：无命中；已彻底删除 `Subscribe` / `Subscription` 异步路径与 `DroppedEventsTotal` / `droppedEventsTotal`，无过渡开关。
- **吞错**（`try?` / 空 catch / 静默丢弃）：无命中；已消除通道满即静默丢弃事件的逻辑。
- **暂态拼凑**（多游标/标志拼中间状态）：无命中；已删除 `flushCh` / `stopCh` / `doneCh` 同步拼凑。
- **测试补丁**（`sleep` / `yield` / 重试 / 放宽断言）：无命中；原测试未做任何放宽，新增 `TestBrokerOnEventSynchronousZeroDropAllPaths` 使用可控假时钟、`TestAgentBrokerSyncRingNoDropUnderSingleCoreBurst` 使用 `GOMAXPROCS(1)` 确定性验证，均零 `sleep`。

### 5. 未完成项与说明

- **未完成项**：无（全部裁定项与验收门禁均已通过）。
- **范围说明**：`mesh/cmd/airtty-hook-bridge/adapter_dispatch_test.go` 与 `mesh/cmd/airtty-hook-bridge/main_test.go` 虽不在初始单列清单内，但为 `Broker.Subscribe` 仅存的测试调用方；删除 `Broker.Subscribe` 后必须一并迁移，方能满足裁定中「`go test ./...` 通过」与「`Subscribe(` 在 `mesh/` 测试文件中零命中」两项硬验收。`mesh/conn/lifecycle*.go` 的 `SubscriberBuffer` 属于独立连接生命周期模块，未做改动。
