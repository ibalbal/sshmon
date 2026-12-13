# P2-02b-1a 返工 1 复审

## 最终裁定：**REJECT**

**暂不可合入，不可冻结 Connection 接口。**

本轮有实质性改进，尤其是 Go 宿主代次继承、bridge 跨代输入过滤、认证呈现测试、原子容量预留和真实 socket 故障测试。但仍存在输入提前放行、旁观者续接升权、关闭结果误判、背压成本低报等阻断问题。

本次全程只读，未修改任何文件，未重新执行构建或测试。已核对现有门禁证据与当前源码指纹，两者一致。

| 审查基准 | 核实结果 |
|---|---|
| Worktree | `sshmon-wt/p2-02b1a` |
| 分支及 HEAD | `refactor/p2-02b1a`，`3d456fd` |
| 契约 | 与主工作区逐字节一致 |
| 未暂存源码差异 SHA-256 | `904f501b…0036c3`，与门禁一致 |
| 未跟踪源码 | 30 个，SHA-256 `d8637c6f…3586a4`，与门禁一致 |
| direct | **PASS** |
| MAS | **FAIL**，唯一失败与 P2-10 既有基线一致 |

下文使用路径缩写。

- `C/` = `Packages/SSHMonKit/Sources/SSHMonCore/Connection/`
- `T/` = `Packages/SSHMonKit/Tests/SSHMonCoreTests/`
- `G/` = `mesh/connsvc/`
- `H/` = `mesh/ptyhost/`
- `E/` = `docs/refactor/phase-2-evidence/`
- 契约 = `docs/refactor/cards/P2-00-interface.md`

---

# 一、首轮 B1–B8 复审

| 编号 | 裁定 | 主要依据 |
|---|---|---|
| B1 跨代输入 | **部分** | Go 继承和过滤已落地，Swift ACK 早于事件交付，迁移测试缺 bridge 内部到达屏障 |
| B2 写权限 | **部分** | 常规路径已校验，等待前权限及 P1 直接调用反馈仍有缺口 |
| B3 输入交接 | **部分** | 有旧 pending 时建立屏障，空队列或旧输入被丢弃时仍能提前写入 |
| B4 背压预算 | **部分** | 严格峰值断言和原子预留已恢复，超大控制事件成本被截断 |
| B5 认证去重 | **部分** | 真实呈现、响应头前屏障均已修复，同 epoch 去重记录存在淘汰边界 |
| B6 旁观者与关闭 | **部分** | 同 bridge 换链已修复，跨 handle 续接、拒绝必交付和关闭结果仍有阻断 |
| B7 升级终态 | **部分** | 三阶段升级处理已接通，但强制终止会丢弃 L1 已接纳事件 |
| B8 验收证据 | **已修好** | 按返工卡要求 direct PASS，MAS 已补跑并如实披露基线失败 |

## B1. 跨代输入 —— 部分，仍阻断

### 已修好的部分

Go 端确实建立了逻辑附着的已确认代次。

| 环节 | 证据 |
|---|---|
| 初始记录与重新附着分别处理，重新附着不覆盖已确认代次 | `G/stream_pty_peer_state.go:11–30` |
| 重附着请求携带 `AckedShellGeneration` | `G/stream_pty_peer.go:243–259` |
| 宿主校验并继承请求中的代次 | `H/attach.go:207–209,224–234` |
| 输入在等待 leg 前记录代次，获得 leg 后重新校验 | `G/stream_pty_peer_state.go:195–232` |
| 未确认代次的输入由宿主丢弃 | `H/attach_input.go:74–88` |
| ACK 严格过滤及确认代次递增 | `G/stream_pty_peer_state.go:175–186` |

宿主测试还覆盖了 G3 收到携带 G1 确认代次的重新附着，验证 ACK G2 仍不能解锁 G3。

证据为 `H/input_safety_test.go:255–297`。

### 仍然阻断：Swift ACK 顺序违反契约

契约第 170 行要求先交付 `.shellReplaced`、完成 Q40，再发送 ACK。

实际执行顺序如下。

```text
收到 replayBoundary(G2)
→ discardPending()
→ resolvePendingHandoffAsDiscarded()
→ shellGeneration = G2
→ 发送 ACK(G2)
→ append(.shellReplaced(G2))
→ 提交 L1
→ 等待 L2 交付
```

证据：

- `C/AirTTYPTYActivity.swift:364–372`
- `C/AirTTYPTYActivity.swift:389–405`
- `C/AirTTYClientPTY.swift:269–283`

这意味着 L2 被背压阻塞时，上层仍处于 G1 的交互状态，宿主已经允许 G2 写入。此时用户发出的新输入会读取已更新的 `shellGeneration`，可能直接进入 G2。

另外，ACK 写失败时，`.shellReplaced` 甚至尚未加入返回事件。

这是本轮必须解决的输入安全问题。

### G1 → G2 迁移测试真实性

**真实宿主换代已经建立，但最关键的 bridge 等待窗口没有被完全证明。**

`G/stream_pty_peer_host_test.go:159–184,225–284` 确实执行了：

1. G1 实际写入成功。
2. 等待宿主旧 leg 完全移除。
3. 第二次 open 被 `allowLeg2` 卡住。
4. 客户端发送旧输入。
5. 调用真实 `sess.ReplaceShell()` 切换至 G2。
6. 放行第二次 open。
7. 验证 `inputDropped`、ACK 后恢复与关闭宿主。

但 `G/http_stream_test.go:37–47` 表明客户端使用 TCP。`WriteData()` 返回只能证明客户端完成写入，不能证明 bridge 已经执行到 `snapshotInputGen()` 并阻塞在 `acquireLeg()`。

另一项测试 `G/stream_pty_peer_migration_test.go:179–203` 确定了第一帧写阻塞，没有为第二帧进入代次快照建立独立屏障。

Swift 测试 `T/ConnectionPTYReplayBoundaryTests.swift:350–381` 先读取 ACK，再排空事件，无法发现当前生产代码的 ACK 提前问题。

**结论：Go 防跨代主体可保留，端到端输入安全尚不能冻结。**

---

## B2. 写权限 —— 部分，仍阻断

已实现统一的 `deliverInput`，并在等待前一笔 wire 写入完成后再次检查代次及权限。

证据为 `C/AirTTYPTYActivity.swift:120–146,446–463`。

真实 socket 测试覆盖了 exclusive 旁观者普通写、立即写、断线排队拒绝，以及 shared 旁观者允许写入。

证据为 `T/ConnectionPTYSessionsTests.swift:232–300`。

仍有两个缺口。

**① 首次权限检查发生得太晚。**

`C/AirTTYPTYActivity.swift:99–107,124–136` 在等待输入通道之前只记录代次，没有检查当时的 `canWrite`。

可发生：

```text
exclusive observer 发起输入
→ 等待 input lane
→ 收到 controller 升权通知
→ 获得 lane
→ 首次检查 canWrite，此时为 true
→ 原本无权提交的输入被发送
```

违反契约第 173 行。

**② P1 直接调用方仍会得到假成功。**

- `C/AirTTYClientPTY.swift:308` 丢弃 `activity.write()` 返回的 Bool。
- `C/AirTTYPTYActivity.swift:113` 将拒绝写入内部 `.controlDenied`。
- `C/AirTTYPTYHandshake.swift:179–184` 的公开输入事件投影过滤掉 `.controlDenied`。
- `C/AirTTYClientPTY.swift:75–77` 的公开输出只保留字节。

因此直接使用 `PTYHandle.write()` 的 exclusive observer 可能正常返回，而且没有可见的拒绝反馈。

---

## B3. 输入交接 —— 部分，仍阻断

有旧排队输入的正常交接已有明显改善。

- `C/AirTTYPTYHandshake.swift:341–375` 统一接管。
- `C/AirTTYPTYActivity.swift:163–213,247–286` 实现 FIFO 与放行。
- `C/AirTTYPTYActivity.swift:299–315` 处理新流提前结束时的暂存输入。
- `T/ConnectionPTYSessionsTests.swift:410–489` 覆盖立即 exit、error、EOF 和无权接管。

**但交接屏障仍依赖旧输入非空。**

`C/AirTTYPTYHandshake.swift:355–365` 在不存在可转交 pending 时直接返回，只有实际转交字节时才调用 `stageAdoptedInput()`。

`C/AirTTYPTYActivity.swift:163–168` 只通过 `handoffState.isPending` 阻挡普通写入。

与此同时：

- `C/AirTTYTerminalAttachment.swift:342–346` 已提前安装新 handle。
- `:353–373` 随后才向 L2 交付 `attached`、`controlChanged` 并放行。
- `:86–90` 在 opening 阶段也允许普通写入。

因此，旧输入为空、旧代次不匹配被丢弃，或者 Q44 新开会话时，如果 L2 满，新输入可以在新附着尚未交付前直接写入。

这正是契约第 174 行要求禁止的行为。

测试也存在时序缺口。`T/AirTTYTerminalAttachmentControlTests.swift:384–410` 和 `T/ConnectionPTYSessionsTests.swift:366–399` 创建并发写 Task 后立即排空 L2，没有等待写任务实际进入交接屏障。它们可能在交接已结束后才真正执行。

---

## B4. 背压预算 —— 部分，仍阻断

### 原子预留与严格断言已恢复

这些改动有效。

- 可消费、可取消、析构释放的预留令牌，见 `C/AirTTYStreamBuffer.swift:9–22`。
- 槽位和字节统一准入，见 `:71–81,113–145`。
- 定向唤醒，见 `:184–192`。
- 等待取消及令牌归还，见 `:263–304,408–412`。
- L1 先预留再读帧，见 `C/AirTTYClientPTY.swift:231–250`。
- L2 先预留再从 L1 取数，见 `C/AirTTYTerminalAttachment.swift:388–397`。

`T/ConnectionPTYBackpressureTests.swift:187–192,281–286` 已恢复：

```swift
peakBufferedBytes <= maxBytes
```

额外在途额度放在 `peakInFlightBytes` 上独立断言。

三方争抢最后一个槽位的测试也是真实的。`T/ConnectionPTYBackpressureTests.swift:398–438` 明确验证 L2 的第 16 个槽位已被预留，SSE 和输入反馈等待，L1 的 `dequeueCount` 停在 16。

### 实测样本

来源为 `E/p2-02b1a-r1-spm-backpressure.log:22–26`。

| 场景 | L1 buffered 峰值 | L1 在途总峰值 | L2 buffered 峰值 | L2 在途总峰值 |
|---|---:|---:|---:|---:|
| 1 MiB + 回放 | 1,029,648 | 1,291,792 | 215,570 | 281,106 |
| 控制洪峰 | 26,797 | 26,797 | 1,652 | 1,652 |
| 极小事件 | 256 | 256 | 136 | 136 |
| 32 KiB | 1,048,576 | 1,048,576 | 262,144 | 262,144 |

以上样本的 buffered 指标均符合上限。

### 仍然阻断：超大控制事件截断计费

`C/AirTTYStreamFrame.swift:136–141`：

```swift
min(max(1, bytes), AirTTYStreamBudget.maxSingleEventBytes)
```

`C/AirTTYStreamBuffer.swift:68,315,336` 还会再次截断成本。

然而：

- `C/AirTTYStreamFrame.swift:4,9–15` 允许接收 1 MiB 帧。
- `C/AirTTYPTYFrameSplitter.swift:158–194` 完整保留拒绝原因。
- `C/AirTTYStreamFrame.swift:101–102` 对该原因编码后截断成本。

**400,000 字符的拒绝消息可以保留完整内容，却只计费 262,144 字节。**

更严重的是，`T/ConnectionPTYBackpressureTests.swift:458–462` 明确把这一行为写成了通过条件。

这是新的验收失真。虽然峰值断言恢复严格，统计输入已经被压低。

必须对超过单项预算的控制事件实施明确的协议错误处理，或者通过契约认可的方式限制实际内容，不能只截断账面成本。

---

## B5. 认证去重 —— 部分，核心场景已修好

本轮认证部分的主要返工成立。

| 核查项 | 证据 | 结果 |
|---|---|---|
| 记录真实 `nil → prompt` | `T/AirTTYPromptPresenterTests.swift:353–385` | 通过 |
| 区分自动呈现、手动查看、直接切换 | 同文件 `377–394` | 通过 |
| 同 epoch SSE 重连不重弹 | `T/AirTTYTerminalAttachmentAuthDedupTests.swift:104–125` | 通过 |
| 合法新挑战及切换 | 同文件 `133–145,176–184` | 通过 |
| 真正注入迟到旧 epoch 挑战 | 同文件 `151–171` | 通过 |
| 真实排队输入不回答认证 | 同文件 `211–233` | 通过 |
| 手动重连与恢复交错 | 同文件 `289–308,344–348` | 通过 |
| 取消、不可重试失败 | 同文件 `354–408` | 通过 |
| ticket 屏障先于 HTTP 响应头 | `T/ConnectionSocketScript.swift:244–255` | 通过 |

尤其是响应头屏障，当前代码确实先执行 `beforeResponse`，随后才构造并写出响应头。首轮的假屏障问题已消除。

剩余边界为 `C/AirTTYPromptPresenter.swift:37,90–94,114–140` 的历史记录上限 256。已消失的提示被淘汰后，如果在同一 epoch、仍有前台请求归属的情况下再次出现，仍可能重弹。

`T/AirTTYPromptPresenterTests.swift:275–299` 测试了淘汰，但复用旧 ID 前先切换了 epoch。

**此边界建议进入 BACKLOG，不单独阻断本轮。**

---

## B6. 旁观者迁移与关闭 —— 部分，仍阻断

### B6.1 同一 bridge 的 observer 换链已修好

`G/stream_pty_peer_state.go:33–56,76–83,187–189` 跟踪角色变化。

`G/stream_pty_peer.go:243–257` 在已知 observer 时明确使用 `PTYAttachObserve`。

`G/stream_pty_peer_host_test.go:287–297,400–450` 覆盖初始旁观者和被降级的 controller，并等待原 controller、旧 observer leg 完全离开。

这一部分通过。

### B6.2 跨 handle 续接仍可能自动升权

这是另一条真实生产路径。

- `C/AirTTYTerminalAttachment.swift:284–288` 重新构造续接请求。
- `C/ConnectionWireTypes.swift:45–57` 续接参数只有会话 ID 和偏移。
- `G/stream_pty_peer.go:69–80,94` 新建 bridge，没有继承旧角色。
- `G/stream_pty_peer.go:243–257` 未知角色使用普通 attach。
- `H/attach_leg.go:59–71` 没有旧 leg 且 controller 空缺时自动授予 controller。

因此：

```text
observer → App/netd 通道断开
→ 原 controller 离开
→ 旧 observer leg 清理
→ Swift 重新 openPTY
→ 新 bridge 使用普通 attach
→ observer 自动成为 controller
```

本机托管的 `G/stream_pty_hosted.go:187–203` 同样只恢复偏移。

契约第 171 行明确覆盖迁移和续接，这个问题必须在冻结接口前解决。

### B6.3 拒绝仍非必交付

`H/arbitration.go:38–48,61–80` 已将 presence 与拒绝分开，但拒绝队列自身仍是有损队列。

`H/budget.go:20` 上限为 32，超过后会覆盖旧拒绝。当队列全部为关闭拒绝时，仍会覆盖最早的关闭拒绝。

`H/close_feedback_test.go:45–87` 主要验证 presence 洪峰前后的一条关闭拒绝，未覆盖拒绝队列自身溢出。

此外，换链时旧 leg 上尚未送达的拒绝仍可能丢失：

- `G/stream_pty_peer_transport.go:99–105` 主动升级会中断旧链读取。
- `G/stream_pty_peer.go:228–240` 等待写结束后关闭旧 leg。
- `G/stream_pty_peer.go:145–160` 重新附着成功后没有恢复待交付的关闭裁定。
- `C/AirTTYTerminalAttachment.swift:158–161,410–411` 未收到拒绝时保留关闭标志。

可能导致附着仍然存活，却无法再次请求关闭。

### B6.4 新阻断：关闭失败被当成正常结束

`C/AirTTYTerminalAttachment.swift:255–261` 将存在关闭请求时的任何 `daemonUnavailable` 转换为无错误结束。

但 `C/AirTTYConnectionHTTP.swift:137–138` 同时把 socket 不可用和意外 EOF 映射为该错误。

此外，`C/AirTTYClientPTY.swift:332–358` 在 250 ms 写超时后关闭 wire，attachment 随后可能直接进入本地正常结束。

`T/AirTTYTerminalAttachmentClosingTests.swift:273–293` 甚至在宿主完全不读取、关闭帧可能尚未写出的情况下，明确断言：

```swift
.ended(exitCode: nil, error: nil)
```

这只能证明客户端成功解除阻塞，不能证明宿主已结束进程。

还存在任意 `controlDenied` 清除关闭请求标志的问题，见 `C/AirTTYPTYActivity.swift:421–425`、`C/AirTTYTerminalAttachment.swift:410–411`、`G/stream_pty_peer_state.go:51–55`。

写入拒绝和关闭拒绝没有可靠关联，不能据此确认关闭请求的最终处置。

---

## B7. 升级终态 —— 部分，仍阻断

三个目标场景已经落实。

- `C/AirTTYTerminalAttachmentObservers.swift:25–39` 全程观察协议错误。
- `C/AirTTYTerminalAttachment.swift:132–146` 手动重连升级直接终结。
- `C/AirTTYTerminalAttachment.swift:219–240,275–280` 打开前订阅并覆盖恢复等待。
- `T/AirTTYTerminalAttachmentClosingTests.swift:369–412,415–449,452–484` 三项真实 socket 测试。

但出现了新的交付问题。

当 L2 满、L1 已接纳输出或拒绝事件，此时收到全局升级错误：

1. `C/AirTTYTerminalAttachment.swift:183–199` 取消转发并结束 L2。
2. `C/AirTTYClientPTY.swift:365–370` 调用 `buffer.abort()`。
3. `C/AirTTYStreamBuffer.swift:445–451` 清空 L1。

消费者没有主动放弃消费，已接纳的 L1 事件却被删除。

这与契约第 165 行的上游错误先排空已接纳事件、再交付唯一终态存在冲突。当前升级测试只证明静默读取能够解除，未证明满队列下的数据保证。

---

## B8. 门禁与交付证据 —— 已修好

按原卡第 74 行和返工卡的验收措辞，direct 要求 PASS，随后补跑 MAS。本轮已满足该项交付要求。

| 检查 | 结果 | 证据 |
|---|---|---|
| Go vet、全量 test | PASS | `E/p2-02b1a-r1-go.log:3–43` |
| 指定 Go race | PASS，7 包 | 同文件 `45–54` |
| 独立 frame race | PASS，4 项 | 同文件 `104–115` |
| SSHMonKit | 621 通过，1 跳过 | `E/p2-02b1a-r1-spm-backpressure.log:3–19` |
| TSan | 150 通过，0 告警 | `E/p2-02b1a-r1-tsan.log:3–6` |
| 未接线检查 | PASS | `E/p2-02b1a-r1-spm-backpressure.log:28–33` |
| direct 全量 | **PASS**，6 项真实进程用例全部通过 | `E/p2-02b1a-r1-test-all-direct.summary.txt:10,289–294` |
| MAS 全量 | **FAIL**，3 项真实进程用例全部通过 | `E/p2-02b1a-r1-test-all-mas.summary.txt:10,290–292,314–315` |

MAS 唯一失败为：

`MacOSOptimizationRegressionTests/testDaemonStderrWritesOver64KBWithoutPipeDeadlockAndReadsFailureDiagnosticFromOffset`

与 `E/p2-10-mas-app.summary.txt:93–94` 一致，不作为本卡新增阻断。

两份归档 summary 均与 `.build/test-all/` 下的原始 summary 一致。

---

# 二、首轮 M1–M8 逐项复审

| 编号 | 裁定 | 文件及证据 |
|---|---|---|
| M1 控制计费与无界旁路 | **部分** | `C/AirTTYPTYHandshake.swift:42–95` 输入反馈有界，`C/ConnectionEventStore.swift:159–189` SSE 观察有界，`C/AirTTYTerminalAttachmentObservers.swift:15–20` 触发状态有界。但 `C/AirTTYStreamFrame.swift:136–141` 截断真实成本，见 B4 |
| M2 未来代次边界 | **已修好** | `C/AirTTYPTYFrameSplitter.swift:9–11,53–92,259–273` 限制 64 个边界、4 MiB 跨度，采用游标与低频压缩。测试 `T/ConnectionPTYFrameSplittingTests.swift:341,420` |
| M3 ACK 严格解码 | **已修好** | `H/attach_input.go:37–38`、`H/arbitration.go:176–189,283–297` 生产流使用专用解码器，`mesh/proto/pty_control.go:161–193`。`H/input_safety_test.go:317–361` 覆盖缺字段、非法值、未知字段、过期及未来 ACK |
| M4 写入及 resize 失败 | **已修好** | `C/AirTTYTerminalAttachment.swift:101–129` 不再使用 `try?`，`C/AirTTYPTYActivity.swift:337–355,467–475` 有界解除读取，`T/AirTTYTerminalAttachmentTests.swift:380–452` 使用真实 SHUT_WR、EPIPE 和迟到结构化错误 |
| M5 两套输入接管 | **已修好** | `C/ConnectionClient.swift:92–111` 两类调用方共享 `C/AirTTYPTYHandshake.swift:341–375` 的一次 adopt 和 release。旧接管算法已删除，B3 属于统一实现本身的屏障缺陷 |
| M6 跨 handle 单调性 | **已修好** | `C/AirTTYPTYHandshake.swift:303–335`、`C/AirTTYTerminalAttachmentObservers.swift:143–196` 实现续接偏移与可写代次校验。真实 socket 负例及历史代次正例见 `T/ConnectionPTYProtocolTests.swift:26–100` |
| M7 两个关键输入竞态 | **已修好** | `H/input_race_test.go:34–87` 阻塞输出后换代并发送旧输入，`:104–163` 在锁外写入入口暂停、完成换代、释放并验证 ACK 恢复 |
| M8 测试等待与清理 | **部分** | 原 25 ms sleep 已删除，`T/ConnectionClientSocketTests.swift:195–224` 使用 recv 屏障。但部分新增事件循环未处理 EOF，仍有无限等待风险 |

### M8 剩余具体问题

`T/ConnectionPTYReplayBoundaryTests.swift:335–338`：

```swift
while !queuedSeen {
    let event = try await puller.next(...)
    if event == ... { queuedSeen = true }
}
```

`T/ConnectionPTYSessionsTests.swift:237–250` 具有相同问题。

`T/AirTTYAttachmentSocketTestHelpers.swift:60–64,83–88` 的单次 `next()` 有 deadline，但结束后的迭代器可以不断立即返回 `nil`，外层循环不会超时。

同时，部分测试使用 `return XCTFail(...)` 提前返回，可能绕开后续 `detach()` 与 `server.stop()`。

该项建议纳入测试基础设施 BACKLOG。

---

# 三、本轮新增或暴露的阻断

首轮未提交独立快照，因此无法对所有差异精确区分首轮遗留与返工新增。以下问题可直接定位到返工引入的处理机制。

| 优先级 | 阻断 | 需要闭合的条件 |
|---|---|---|
| P0 | ACK 早于 `.shellReplaced` 交付 | 在换代完成交付和 Q40 处置前，不得放行新代次输入 |
| P0 | 无旧 pending 时交接屏障失效 | 新 handle 无条件进入未放行状态，和是否存在旧输入解耦 |
| P0 | 输入等待期间获得权限后发送原无权输入 | 发起时与实际发送前都校验权限，P1 调用方能观察拒绝 |
| P0 | 跨 handle 续接丢失 observer 意图 | 覆盖 App/netd 断链后的新 bridge 与本机托管续接 |
| P0 | 关闭传输错误被报告为正常结束 | 宿主裁定、发送失败、断链和结果未知必须可区分 |
| P0 | 关闭拒绝在换链或拒绝洪峰下丢失 | 关闭请求与结果可靠关联，未决结果不能随 leg 消失 |
| P1 | 超大控制事件截断计费 | 真实编码成本超过预算时拒绝接纳，不允许低报成本 |
| P1 | 升级终态清空 L1 | 停止新读取后，已接纳事件按序交付，再交付唯一终态 |

另有一个需要与恢复实现一起核查的风险。`C/ConnectionEventStore.swift:159–165` 将状态订阅改成 `.bufferingNewest(16)`，而 `C/AirTTYTerminalAttachmentObservers.swift:31–44` 依靠连续观察到 `.down → .up` 识别恢复。消费者调度延迟、状态洪峰覆盖 `.down` 时，可能错过唯一恢复触发。建议补确定性测试，避免以最新状态缓冲承载不可遗漏的边沿。

---

# 四、「不打补丁」与测试真实性复核

| 检查 | 结论 |
|---|---|
| 新旧输入接管并存 | 已消除 |
| 第二套 L1/L2 队列 | 未发现 |
| 第二个重连循环 | 未发现 |
| 第二条 SSE 网络订阅 | 未发现 |
| 第二套握手和能力缓存 | 未发现 |
| 旧 `initialResume`、旧裸 Data 回退 | 未发现恢复 |
| `try? await ...write/resize` 吞错 | 生产 Connection 目录未发现 |
| `peakBufferedBytes` 放宽断言 | 已删除 |
| 超大控制成本低报 | **新增问题，测试主动认可截断** |
| 认证 ID 集合去重后验收 | 已删除 |
| 固定 25 ms 等待证明未发生 | 已删除 |
| 新增 sleep 轮询测试 | 未发现同类固定睡眠测试 |
| 无整体 deadline 的循环 | **仍存在，见 M8** |

生产路径新增的 150 ms 写失败读宽限和 250 ms 关闭写超时，见 `C/AirTTYPTYActivity.swift:27,337–345`、`C/AirTTYClientPTY.swift:29,332–358`。两者属于生产超时机制。需要纠正的是关闭超时后的结果语义，以及避免把超时当成宿主已经同意关闭的证据。

---

# 五、建议的非阻断 BACKLOG

即使本轮 REJECT，以下项目也无需扩大阻断修复范围。

| 建议归属 | 条目 |
|---|---|
| P2-02b-2 | 补同 epoch 超过 256 个历史认证提示后旧 ID 再现的去重策略与测试 |
| P2-05 / P2-06 | 平台关闭时保持事件消费直到宿主最终裁定，旁观者拒绝时保留页面与持久化记录 |
| P2-08 | 统一事件等待的 EOF 失败处理、整体 deadline、失败清理及任务退出验证 |
| P2-08 | 将 resize 单独半关闭失败与连续 write 失败拆成独立回归用例 |
| P2-10 / MAS 门禁维护 | 修复 MAS 轨道外部 netd 启动测试的条件编译归属问题 |

---

## 六、交付决定

**REJECT，不批准冻结。**

按照唯一一轮返工的约束，不建议再派一轮包含全部 B/M/O 项的综合返工。

建议只拆出三组阻断修复：

1. **输入安全与交接**：B1、B2、B3。
2. **角色与关闭裁定**：B6，包括跨 handle 续接及未决关闭结果。
3. **硬预算与终态交付**：B4/M1、B7。

其中跨 handle 旁观者意图、关闭请求与拒绝结果的关联，可能需要 Claude 先补定契约。当前这些行为尚无法由后续 `TerminalSessionCore` 单方面保证，因此不应提前向 P2-02b-1b、P2-02b-2 宣布 Connection 接口冻结。