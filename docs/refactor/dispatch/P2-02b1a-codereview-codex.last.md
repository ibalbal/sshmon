# P2-02b-1a 实现审查

**结论：退回返工，暂不允许合入，也不建议冻结 Connection 接口。**

本轮审查基于独立 worktree `/Users/y/data/ios/sshmon-wt/p2-02b1a`，分支 `refactor/p2-02b1a`，HEAD `3d456fd`，共 76 个已修改文件、26 个未跟踪文件。

本次全程只读，未修改文件、未执行构建或测试。审查期间已有其他进程在运行门禁，我读取了其现有日志，并将日志结果与代码审查结论分开。

整体架构方向正确，之前两轮审卡提出的生产代次、回放切分、冷恢复、控制权元数据等问题已有实质性实现。但仍存在 **旧输入进入新 shell、旁观者权限变化、输入交接丢失、认证重复呈现、背压预算失效** 等风险。

以下路径使用缩写。

- `C/` = `Packages/SSHMonKit/Sources/SSHMonCore/Connection/`
- `T/` = `Packages/SSHMonKit/Tests/SSHMonCoreTests/`
- `G/` = `mesh/connsvc/`
- `H/` = `mesh/ptyhost/`
- `契约` = `docs/refactor/cards/P2-00-interface.md`
- `任务卡` = `docs/refactor/dispatch/P2-02b1a-agy.md`

---

# 一、阻断

## B1. 对端流内重新附着存在跨代输入漏洞

**严重程度最高。**

证据：

- `G/stream_pty_peer.go:138–180`，对端重附着并安装新 leg。
- `G/stream_pty_peer.go:344–364,375–409`，输入等待可用 leg 后直接发送。
- `H/attach.go:218–221`，新附着的 `ackedShellGen` 初始化为当前宿主代次。
- `C/AirTTYPTYActivity.swift:271–280`，`replayBoundary` 发现可写代次变化时仅更新状态、清除 pending。
- `G/stream_pty_generation_test.go:254–264,326–329`，测试已明确模拟同一流内 G1 → G2 的重新附着。

可发生以下时序：

```text
Swift 仍认为当前可写代次为 G1
旧 peer leg 断开
本地 bridge 已收到 G1 的输入，等待 acquireLeg()
远端换 shell，当前代次变成 G2
bridge 重新附着，宿主默认该附着已确认 G2
bridge 将缓存中的旧输入写入新 leg
G2 收到原本属于 G1 的命令
```

`WriteGeneration` 无法阻止这条路径，因为新附着已经把 G2 视为确认过的代次。

另外，Swift 在 `replayBoundary` 发现代次变化后没有向 Core 交付 `.shellReplaced`。在新 shell 尚无输出时，后续 Core 无法知道发生了替换。

**修改建议**

1. bridge 在跨 leg 迁移期间保留逻辑附着已确认的可写代次。
2. 新旧代次不同或尚未确认时，禁止将旧输入发送到新 leg，按 `inputDropped` 报告。
3. 明确流内重新附着发生换代时的通知、ACK 与输入放行顺序。涉及契约扩展的部分交 Claude 裁定。
4. 基于 `stream_pty_peer_migration_test.go:57–95` 增加真正的 G1 → G2 迁移测试，同时验证数据、关闭请求和 ACK 的归属。

对应契约 `150–157,161–163,729–731`。

---

## B2. `canWrite` 没有覆盖实际写入与断线排队路径

证据：

- `C/AirTTYTerminalEvent.swift:42–45`，正确实现了 `canWrite`。
- `C/AirTTYPTYActivity.swift:83–115`，普通写入、立即写入、断线入队没有检查 `canWrite`。
- `C/AirTTYPTYActivity.swift:169–181`，只有交接补发检查了权限。
- `C/AirTTYPTYActivity.swift:333–357`，最终发送前只校验代次，`ensureWritable()` 只检查 failure 和 stopped。
- `C/AirTTYTerminalAttachment.swift:99–120`，普通输入未检查交接状态和角色。

结果如下。

| 场景 | 当前行为 |
|---|---|
| exclusive observer 普通输入 | 仍然可能发送到宿主 |
| exclusive observer 立即写入 | 可能返回写入成功，随后宿主拒绝 |
| exclusive observer 断线输入 | 可以进入 pending |
| 后续重新获得 controller | 之前无权写入的输入可能被补发 |
| shared observer | 允许写入，符合契约 |

尤其是 `writeImmediately`，调用方可能据此清除尚未真正送达的命令草稿。

**修改建议**

统一在 `AirTTYPTYActivity` 的输入路径校验角色、代次和交接状态，覆盖入队、立即发送、补发及等待写入通道后的再次校验。

保留 shared observer 的写权限。exclusive observer 不得排队，也不得返回假成功。

对应契约 `161–162`。

---

## B3. 输入交接存在 actor 重入窗口，可能乱序或静默丢弃

### B3.1 新输入可能超过旧队列

证据：

- `C/AirTTYTerminalAttachment.swift:276–290`，在等待旧输入转发结束前已经替换 `handle`。
- 同文件 `304–321`，随后经历多个可能挂起的 L2 入队，最后才 `releaseAdoptedInput()`。
- 同文件 `99–100`，普通写入直接使用当前 `handle`。
- `C/AirTTYPTYActivity.swift:160–172`，staged input 没有形成普通输入的放行屏障。

在 L2 满的情况下，新 handle 已经可以接收普通输入，但旧排队输入还没有补发。

用户可能先收到刚按下的回车，再收到断线期间排队的命令。

### B3.2 新 handle 提前结束可能吞掉旧输入

证据：

- `C/AirTTYClientPTY.swift:126–137`，构造时立即启动读任务。
- 同文件 `341–352`，先结束旧输入归属，再向新 activity 转交 pending。
- `C/AirTTYPTYActivity.swift:160–176,226–238`，新流提前结束会清除 staged input 并结束 notices；迟到的 discarded 可能被写进已经结束的流。

还有一个顺序问题：

`C/AirTTYPTYActivity.swift:179–181` 才判断新角色无权写入，此时新 `attached` 已经发出。旧输入归属判定没有完全在附着交接之前完成。

**修改建议**

- 在现有输入状态内建立明确的交接屏障。
- 新 handle 在交接完成前不得抢先发送新输入。
- 旧队列必须存在唯一的最终处置结果，成功补发或明确丢弃。
- 新流立即 exit、error、EOF 时，也必须保证 discarded 恰好一次。
- 增加交接期间 L2 满、并发写入、新流立即退出的确定性测试。

对应契约 `162–165`。

---

## B4. 多生产者背压没有真正实现原子预留，字节预算已经被实测突破

证据：

- `C/AirTTYStreamBuffer.swift:57–62`，容量判断只检查当前字节数。
- 同文件 `79–108`，没有检查 `bufferedBytes + item.cost <= maxBytes`。
- 同文件 `146–159`，有容量时一次唤醒全部容量等待者。
- 同文件 `219–255`，`waitForCapacity()` 返回 Bool，没有为调用方预留事件槽位。
- 同文件 `273–315`，普通 enqueue 不计入 `reservedBytes`。
- `C/AirTTYTerminalAttachment.swift:338–345`，等待容量、从 L1 取事件、写入 L2 是三个分离操作。

例如，L2 剩一个位置，输出生产者通过 `waitForCapacity()` 后，SSE 生产者先占用了这个位置。输出生产者仍可从 L1 取出下一项，之后才挂起等待 L2。

这违反了契约要求的逐层停止取数。

### 已有门禁日志直接证明预算超限

`.build/test-all/20261213-160105-88442/logs/swift-sshmonkit.log:480`

| 指标 | 契约上限 | 实测 buffered 峰值 | 超出 |
|---|---:|---:|---:|
| L1 | 1,048,576 B | 1,095,184 B | 46,608 B |
| L2 | 262,144 B | 281,104 B | 18,960 B |

测试仍然通过，因为：

`T/ConnectionPTYBackpressureTests.swift:208–210,310–313` 将 L2 的允许值设成了：

```swift
l2MaxBytes + maxOutputSegmentBytes
```

契约允许额外在途事件，但明确区分已缓冲预算和在途预算。这里已经计入 `peakBufferedBytes`。

**修改建议**

1. 让获取容量产生可消费、可取消的预留。
2. 已缓冲项必须计入完整成本后才能入队。
3. 将已经读取、尚未进入预算的帧或事件单独计入在途指标。
4. 只唤醒实际可获得容量的生产者。
5. 恢复严格的 `peakBufferedBytes <= maxBytes` 断言，另外验证允许的在途额度。
6. 增加 SSE、输入反馈、PTY 输出共同争抢最后一个槽位的测试。

对应契约 `56–65,163`，任务卡 `51,55,64`。

**这是本轮明确发现的放宽验收条件问题。**

---

## B5. 认证去重测试掩盖了实际重复弹窗

证据：

- `T/AirTTYTerminalAttachmentAuthDedupTests.swift:87–111`，测试先用 `Set` 对 ID 去重。
- 同文件 `149–165`，最终只断言 `uniqueIDs`，没有断言实际呈现次数。
- `C/ConnectionEventStore.swift:311–315,377–389`，SSE 断线后保留旧状态，同 epoch 重连再次发布 `.up`。
- `C/AirTTYPromptPresenter.swift:46–55,75–79`，断线清除当前呈现，再连接后可以重新选中相同 foreground prompt。
- `App/Shared/InProcess/AirTTYConnectionPresentation.swift:82–96,109–114`，实际页面根据 `presentation.current` 决定 sheet 是否显示。

以下两种行为，在当前测试中得到完全相同的结果。

```text
正常：p-1
重复：p-1 → nil → p-1
```

第二种情况下，用户可能看到认证框消失后再次弹出，测试依然通过。

另外：

- `T/AirTTYTerminalAttachmentAuthDedupTests.swift:67–72,126–129`，输入发生在 session 和 route 已发送后，未证明输入真的处于排队状态。
- 同文件 `149–152`，新 epoch 只有空 snapshot，没有真正注入迟到的旧挑战。
- 同文件 `180–184,204–222`，声称暂停第二次 ticket 响应，但 `T/ConnectionScriptPrimitives.swift:214–221` 和 `T/ConnectionSocketScript.swift:223–229` 表明完整响应已先写出，再执行 `.wait`。

因此，手动重连与自动恢复同时发生的测试也没有可靠地建立目标时序。

**修改建议**

- 记录真实的 `nil → prompt`、不同 prompt 切换和自动回答次数，禁止通过集合去重后再验收。
- 对同 `(epoch, promptID)` 保留自动呈现记录，同时允许用户主动重新查看。
- 加入合法新挑战、旧 epoch 迟到、实际 queued 输入、取消和不可重试失败的完整正反例。
- 在响应头或 body 写入前建立屏障，同时断言新旧 session 的 reconnect 请求数。
- 如果修复需要修改 `AirTTYPromptPresenter`，按卡片范围先向 Claude 提出文件归属调整。

对应任务卡 `55,66,82`。

---

## B6. 旁观者迁移与关闭语义不可靠

### B6.1 旁观者换链可能自动成为 controller

证据：

- `G/stream_pty_peer.go:217–241`，关闭旧 leg 后始终使用普通 `PTYAttachAttach` 重新附着。
- `H/attach.go:305–306,321–325`，旧连接结束后会移除附着。
- `H/detach.go:12–16`，controller 离开后控制权清空。
- `H/attach_leg.go:59–71`，只有找到 `prevLeg` 才保留 observer，否则 controller 空缺时直接授予控制权。

`H/transport_fixes_test.go:96–112` 只覆盖旧 observer leg 仍然存在的热迁移。

如果 controller 已离开，旁观者随后断线，旧 leg 又已被清理，重新附着可能让旁观者意外取得控制权。

**修改建议**

保留迁移前的角色及角色变化。已知为 observer 的迁移使用明确的 observe 意图，增加旧 leg 完全移除之后再附着的测试。

### B6.2 关闭可能丢失拒绝结果

证据：

- `C/AirTTYTerminalAttachment.swift:144–152,175–178,362–363`，依据 L2 已交付的角色决定是否等待宿主拒绝。
- `C/AirTTYClientPTY.swift:295–320`，普通 close 直接关闭 wire 并 abort L1。
- `H/attach_input.go:135–146`，真正是否允许关闭由宿主决定。
- `H/arbitration.go:53–62,134–151`，拒绝事件进入有损 FIFO。
- `H/budget.go:20`，FIFO 上限为 32。

当宿主已将 controller 降级，但对应事件因背压仍在 L1 时，客户端可能直接发送 close、结束本地流，丢掉真正的 `controlDenied`。

即使客户端正确等待，宿主的拒绝消息也可能被后续控制洪峰挤掉。

**修改建议**

让关闭请求与最终处置由宿主结果决定，处理角色变化与 close 交错的情况。将必须交付的拒绝反馈从可覆盖的 presence 更新中区分出来，保证恰好一次。

还需覆盖宿主不读输入、重复 close、消费者提前退出时的释放行为。

对应契约 `161,165`。

---

## B7. `upgradeRequired` 没有覆盖所有阶段

证据：

- `C/AirTTYTerminalAttachmentObservers.swift:23–31`，协议错误进入 trigger 流。
- `C/AirTTYTerminalAttachment.swift:212–215,234–240`，只有进入等待恢复路径后才消费 `edges.next()`。
- 同文件 `127–139`，手动 reconnect 的所有错误都转换为 `.reconnectFailed`。
- `T/AirTTYTerminalAttachmentTests.swift:339–357`，只验证等待恢复期间发生升级错误。

如果已经附着的 PTY 正阻塞等待数据，此时其他请求或 SSE 收到全局 `upgradeRequired`，attachment 可能一直等待原 PTY 读取结束。

手动重连收到升级错误也可能被当成普通操作失败。

**修改建议**

让现有附着循环在 opening、attached、waiting 三个阶段均能处理终止性协议状态，解除当前读取等待，按原错误只交付一次 `.ended`。无需增加第二个重连循环。

补充真实 socket 的已附着升级、等待升级、手动重连升级测试。

对应任务卡 `22–29,49`。

---

## B8. 门禁与交付证据尚未闭合

证据：

- `docs/refactor/cards/P2-02.progress.md:105–107` 仍明确标记待收尾。
- `docs/refactor/cards/P2-02.result.md` 未出现 2b-1a 交付章节。
- 未发现 `docs/refactor/phase-2-evidence/p2-02b1a-*` 对应完整证据。
- `.build/test-all/20261213-160105-88442/meta.txt:1–10` 是 direct 全量任务，审查时尚无最终 summary。

已经看到的实际日志如下。

| 项目 | 已有结果 |
|---|---|
| Go test | 1791 passed，0 failed，1 skipped |
| Go race | 889 passed，0 failed |
| SSHMonKit | 596 executed，1 skipped，0 failures |
| unwired hooks | PASS |
| 本卡专用 TSan | 未见完整证据 |
| direct 全量门禁 | 审查时未结束 |
| MAS 全量门禁 | 未见最终证据 |

来源为上述构建目录的 `logs/go-test.log:1`、`logs/go-race.log:1`、`logs/swift-sshmonkit.log:1643–1646`、`logs/unwired-hooks.log:1`。

另外，现有全量门禁的 race 范围未包含本卡单独要求的 `./frame/...`，需要单独提供该项证据。

按任务卡 `69–90`，当前不能作验收通过处理。

---

# 二、应改

## M1. 控制事件计费不符合契约，存在无界旁路

证据：

- `C/AirTTYStreamFrame.swift:73–114`，多个控制事件统一估算为 32 字节。
- `C/AirTTYClientPTY.swift:240–253`，L1 计算实际 wire 大小，但多个派生事件采用平均分摊。
- `C/AirTTYTerminalAttachment.swift:62–68`，L2 再次使用估算成本。
- `C/AirTTYClientPTY.swift:109–110`，输入反馈使用默认无界 `AsyncStream`。
- `C/ConnectionEventStore.swift:159–167,187–195`，完整状态订阅和 activity 观察仍无界。
- `C/AirTTYTerminalAttachmentObservers.swift:17–31`，LinkEdges 的 trigger 流同样无界。

`latestSession()` 已采用 `.bufferingNewest(1)`，这一部分正确，但其他生产路径仍可能在 L2 阻塞期间积压。

**建议**：让控制事件携带统一的计费成本，明确单项可接纳上限。对可合并状态使用有界最新值，对不能丢弃的输入反馈实施背压或等价的有界累计规则。

---

## M2. Swift 未来代次边界数组没有上限

证据：

- `C/AirTTYPTYFrameSplitter.swift:21–23,47–71`，持续追加未来的 `outputGeneration` 边界。
- 同文件 `237–242`，使用 `removeFirst()` 逐项删除。
- `C/AirTTYPTYActivity.swift:268–270`，收到这些帧后返回空事件，不计入 L1 缓冲。

持续收到未来边界、没有对应数据时，内存可持续增长。大量边界逐项移除还可能产生平方级处理成本。

**建议**：限制可接受的待生效边界数量和跨度，异常序列按协议错误终止；采用游标或有界结构消费边界。优先利用宿主已经按代次切块的事实简化实现。

---

## M3. 宿主实际 ACK 解码路径与 golden 验证路径不一致

证据：

- `H/attach_input.go:37–41`，实际收到控制帧后按通用 `PTYControlPayload` 解码。
- `H/arbitration.go:154–159,244–258`，另行提取代次并处理。
- `mesh/proto/pty_control.go:155–194`，已实现专用严格 ACK 解码器。
- `mesh/conn/WIRE.md:187–189`，规定专用 payload 分派。

目前严格解码器能让契约测试通过，但实际宿主没有走同一条路径。

**建议**：按 `type` 分派后让生产 ACK 使用专用 payload，补充真实输入帧的缺字段、非法值、未知字段及过期 ACK 测试。

---

## M4. 写入、resize 失败的读端结局测试存在假绿

证据：

- `C/AirTTYTerminalAttachment.swift:117–125`，保留 `try?`。
- `C/AirTTYPTYActivity.swift:333–351`，写失败只是重新抛错。
- `C/ConnectionTransport.swift:92–99,164–174`，底层发送失败未必会主动解除另一方向的读取。
- `T/AirTTYTerminalAttachmentTests.swift:379–391`，先注入写、resize 错误，然后手动调用 `interruptTransport(broken)`，直接制造测试所期待的读端结局。

该测试只能证明收到读端错误后会结束，不能证明写失败能够得到正确的唯一读端结局。

**建议**：使用真实 socket 半关闭、连续输入、resize 与迟到结构化 error 建立测试，检查最终错误归属、读取解除、重试次数及终态次数。

---

## M5. 新旧输入接管算法仍然并存

证据：

- `C/ConnectionClient.swift:75–112`，通过 `forAttachment` 选择两条处理路径。
- `C/AirTTYClientPTY.swift:341–381`，`adopt()` 和 `attach()` 分别实现查找旧 handle、登记新 handle、判定代次、转交输入。
- `C/AirTTYPTYActivity.swift:91–115,169–201`，普通输入与补发重复实现队列容量和发送规则。

保留 P1 `openPTY` 的兼容行为有契约依据，但当前存在两份容易逐渐分化的输入接管实现。

**建议**：统一为一次接管和一次放行。P1 直接调用方立即放行，attachment 在交付首部后放行。不同的通知归属由接管结果表达。

---

## M6. 续接时缺少跨 handle 的单调性校验

证据：

- `C/ConnectionClient.swift:92–112`，握手后直接构建并接管 handle。
- `C/AirTTYTerminalAttachment.swift:269–302`，校验范围只包括代次大于零、回放终点不小于起点。
- `C/AirTTYPTYFrameSplitter.swift:20–35`，每个新 handle 重新初始化代次比较状态。

同一有效托管会话续接时，如果返回更早的 `replayFrom` 或倒退的可写代次，目前没有完整的跨 handle 拒绝逻辑。

**建议**：仅在确认是同一托管会话时，校验续接请求偏移、当前可写代次等不可倒退的事实。新会话则重新建立基准。历史输出代次低于当前可写代次仍应允许。

---

## M7. 锁外写入的核心实现正确，但关键竞态测试不完整

证据：

- `H/attach_input.go:77–101`，锁内取得 writeGen，锁外调用 `WriteGeneration`。
- `G/stream_pty_reconnect.go:158–164`，原子读取一次 leg，比较其代次后写入同一个 leg。
- `H/input_safety_test.go:45–63`，先读取换代通知，再发送旧输入。
- `G/stream_pty_generation_test.go:121–136`，同样先收完换代通知、route 和新输出，再发送 stale input。

目前实现中，没有发现 `WriteGeneration` 校验旧 leg 后重新读取新 leg 的错误，也没有发现新增的明显 Go 锁顺序反转。

但任务卡指定的两个窗口仍需专门覆盖。

1. 宿主已换代，`shellReplaced` 因输出背压尚未到达客户端。
2. `inputData` 已读取 writeGen 并释放 `s.mu`，实际写入前完成换代。

**建议**：分别在输出写入和 `WriteGeneration` 调用前设确定性屏障，验证旧输入未进入新 shell、丢弃字节数正确、ACK 后恢复。

---

## M8. 部分测试的等待与失败清理不满足硬性要求

证据：

- `T/AirTTYTerminalAttachmentClosingTests.swift:162–173,226–229`，关闭和 `readFrame` 等关键操作没有统一 deadline。
- `H/generation_test.go:155–176,186–205`，裸等待 `paused`、`release`、`newPushed`，中间断言失败可能无法释放后台任务。
- `T/ConnectionClientSocketTests.swift:203`，仍存在 25 ms sleep 证明读取未完成。

最后一项属于既有 SFTP 测试遗留，未发现本卡新增 PTY 测试使用同类 sleep 轮询。

**建议**：统一采用可解除阻塞的屏障和失败保护，确保中途失败也会关闭 socket、释放 gate、等待任务退出。

---

# 三、任务卡验收 1–11 逐项核对

这里的「覆盖」表示静态审查找到了相应实现与测试，不代表已完成最终门禁验收。

| 验收 | 结论 | 证据与缺口 |
|---|---|---|
| 1. 旧断言迁移 | 基本覆盖 | `T/AirTTYTerminalAttachmentTests.swift:10–108,246–266`、`App/Tests/SSHMonAppTests/AirTTYTerminalConnectionTests.swift:361–377`。迁移依据合理，缺结果文件逐条对照 |
| 2. 冷恢复 | 覆盖 | `T/AirTTYTerminalAttachmentRecoveryTests.swift:10–104`。真实 socket 验证冷恢复终结及运行中重新新开 |
| 3. 偏移 | **部分覆盖** | `T/AirTTYTerminalAttachmentRecoveryTests.swift:108–163`，真实用例实际接收与交付均为 5000，SYNC 是合成数据。只有 fake 明确制造更大的 detach 偏移。缺真实 L1 超前于 L2 的证明 |
| 4. 回放与合成 | 基本覆盖 | `T/ConnectionPTYReplayBoundaryTests.swift:8–269`、`T/ConnectionPTYFrameSplittingTests.swift:67–88`。覆盖跨帧、空回放、替换、终止、overflow、合成中断、溢出等 |
| 5. 代次 | **部分覆盖** | `H/generation_test.go:145–225,301`、`G/stream_pty_generation_test.go:103–196`。缺实际通知背压、锁外写竞态、peer 跨代迁移旧输入 |
| 6. 同流恢复 | 部分覆盖 | `T/AirTTYTerminalAttachmentRecoveryTests.swift:168–250,292–302`。两次恢复及两种帧序有测试；迟到状态仅使用不同 sessionID，未等旧 SSE 确实被处理 |
| 7. 控制权与交接 | **部分覆盖** | `T/AirTTYTerminalAttachmentControlTests.swift:10–212`。缺实际旁观者断链后重新附着、普通写入权限、并发交接 FIFO、关闭降级竞态 |
| 8. 背压 | **不通过** | `T/ConnectionPTYBackpressureTests.swift:68–77,172–181,307–313,366–370`。预算断言放宽，缺多生产者争抢和精确读取停止证明 |
| 9. 关闭 | **部分覆盖** | `T/AirTTYTerminalAttachmentClosingTests.swift:11–229`。主要只填满 L2，主动关闭仅 24×512 B；提前退出成功路径执行 `break`，没有真正 cancel；缺宿主保留及资源释放验证 |
| 10. 不重复认证 | **不通过** | `T/AirTTYTerminalAttachmentAuthDedupTests.swift:58–165,170–223`。集合掩盖重弹，缺合法新挑战、真实旧 epoch 迟到、真正暂停 ticket 的并发验证 |
| 11. golden | 覆盖 | `mesh/conn/pty_contract_test.go:14–165`、`T/ConnectionGoldenRoundTripTests.swift:79–91,148–153`、`T/ConnectionPTYContractGoldenTests.swift:80–134`。数量及新增字段检查符合派发卡 |

### 对测试真实性的补充判断

**确实使用了真实 socket。**

`T/ConnectionSocketScript.swift:161–190,194–231` 创建真实 `socketpair`，并在响应前记录请求，具备分批写入能力。`357–385` 也增加了脚本错误传播和任务退出处理。

没有发现整套测试通过替代队列伪造生产路径的情况。

**偏移测试的迁移总体合理。**

`T/AirTTYTerminalAttachmentTests.swift:74–76,98` 通过实际交付 `"before"` 建立偏移 6，同时让 fake 的 detach 返回 320。这个设计能验证 attachment 没有信任错误的 detach 偏移。

App 测试也改成先等待实际输出，再构造更高的 detach 偏移。没有证据表明这两处是在直接伪造目标偏移。

真正需要退回的是 B4、B5、M4 所列的验收失真，以及尚未覆盖的并发窗口。

---

# 四、已正确落实的契约项

这些部分建议保留，返工不需要整体推翻。

| 契约项 | 审查结论与证据 |
|---|---|
| `reconnected` 只在重连后发一次 | 正确。`C/AirTTYTerminalAttachmentObservers.swift:60–85`，初始和重复 connected 不触发，恢复后重置去重状态 |
| 当前 handle 过滤 | 基本正确。`C/AirTTYTerminalAttachment.swift:406–435` 同时检查 clientInstanceID 与 sessionID |
| 生产代次有序交接 | 正确。`G/stream_pty_reconnect.go:44–83,307–330`，`H/session.go:117–146`，生产字节携带生成代次，单读取循环依序入环 |
| `genBounds` 记录和裁剪 | 正确。`H/generation.go:31–101`、`H/ring.go:90–117`，保留覆盖 base 的有效代次 |
| 回放与实时统一输出代次 | 正确。`H/pump.go:91–117,163–214`，按生产代次边界切块并发送 `outputGeneration` |
| 宿主本地输入 ACK 校验 | 核心逻辑正确。`H/attach_input.go:77–101`、`H/arbitration.go:244–258`、`G/stream_pty_reconnect.go:158–164`。peer 换链仍有 B1 |
| 回放结束规则 | 基本正确。`C/AirTTYPTYFrameSplitter.swift:74–115,206–233`，完整段、空段、被替换段、overflow 结束均有处理 |
| 合成 skip 跨链清除 | 正确。`mesh/frame/cursor.go:29–38,63–69`、`G/stream_pty_peer.go:150–165`、`C/AirTTYPTYFrameSplitter.swift:101–105` |
| 初始 control | 正确。`H/attach.go:242–253`、`G/stream_pty.go:93–127`、`C/AirTTYTerminalAttachment.swift:304–319` |
| 64 KiB 输出切分 | 正确。`C/AirTTYPTYFrameSplitter.swift:176–234` |
| 三种偏移负责人 | 本卡职责基本正确。`C/AirTTYPTYActivity.swift:38`、`C/AirTTYTerminalAttachment.swift:244–246,351–366`，接收偏移和已交付偏移分离，解析偏移留给 1b |
| `inputDropped` 单次映射 | attachment 生产路径正确。`C/AirTTYPTYActivity.swift:294–301`、`C/ConnectionClient.swift:97–110` |
| P2-11 能力登记 | 正确。`mesh/proto/control_protocol.go:85–90`、`G/peer_control.go:190–205`、`C/AirTTYControlProtocol.swift:10–13` |
| 冷恢复和运行中恢复分离 | 正确。`C/AirTTYTerminalAttachment.swift:187–211,369–386` |

## 关于 `accessScope` 的专项结论

**可信来源成立，不会一律返回空。**

实际调用链如下。

| 身份 | 权威来源 |
|---|---|
| 本机 | `mesh/netd/agent_local_pty_control.go:52–59`，明确设置 `Local: true` |
| 同账号 peer | `mesh/netd/daemon.go:955–972` 核验账号、公钥及共享状态，`mesh/netd/pty_inbound.go:42–46` 填入 Caller |
| 共享访客 | `mesh/netd/pty_inbound.go:27–40`，使用授权票据中的 owner、grant、share 和 grantee |
| 身份不可判定 | `H/generation.go:105–122` 返回空，客户端得到 nil |

`mesh/netd/pty_inbound.go:206–214` 在重附着前执行授权，`H/caller.go:37–47,65–79` 校验身份及授权归属。

`callerAccessScopeLocked` 的职责是将已经验证过的 Caller 分类。其 `s.hostUserID == ""` 条件依赖上游同账号验证，目前能追溯到这一验证来源。

测试 `H/input_safety_test.go:141–199` 也覆盖了本机、同账号、访客和无法识别的身份。

这部分不列为阻断。

---

# 五、「不打补丁」删除清单

| 旧实现 | 结论 |
|---|---|
| `initialResume` | 已删除 |
| attachment 构造参数 `resume` | 已删除 |
| attachment 无参 `start()` | 已删除 |
| 旧 `AirTTYTerminalEvent.output(Data)` | 已删除 |
| attachment 裸 Data 回退输出路径 | 已删除 |
| 无条件捕获 `sessionNotFound` 新开 | 已删除，现由 `hasEverAttached` 限制 |
| `connectionTestEventually` | 已删除 |
| 第二套 L1/L2 队列类型 | 未发现 |
| 第二个重连循环 | 未发现 |
| 第二条 SSE 网络订阅 | 未发现 |
| attachment 自行握手、能力缓存 | 未发现 |
| 第二处生产偏移累计 | 未发现 |
| 新旧输入接管算法 | **仍有重复，见 M5** |

P1 原有的 `PTYHandle.output` 字节接口仍然存在，符合卡片的兼容要求。`C/AirTTYClientPTY.swift:46–79` 已改为同一 L1 的惰性投影，与有序事件消费互斥。

不过，以下旧包装入口只剩测试用途，建议一并清理。

- `H/route.go:23–34` 的 `ShellReplaced` / `ReplaceShell`。
- `H/session.go:172–178` 的 `bufferPTYOutput`。
- `H/ring.go:86–90` 的 `appendRingLocked`。

尤其是后两者仍能按当前可写代次给输出打标签，未来容易被误用。

---

# 六、App 机械适配

**本卡允许的两个生产文件改动均符合机械适配要求。**

### macOS

`App/macOS/Terminal/Session/TerminalConnectionDriver.swift:59–65,105–125`

- 使用 `.new`。
- 输出消费 `segment.bytes`。
- 新事件显式枚举，无笼统 `default`。
- 新增忽略分支没有同步 flush、重建终端、强制滚底或重复执行 shell 初始化。

### iOS

`App/iOS/MobileTerminalSessionController.swift:184–195,207–228,316–319`

- 有持久化记录使用 `.restore`，否则 `.new`。
- 在进入 `MainActor.run` 和 `flushSynchronously()` 之前分流新增事件。
- 新增忽略分支没有触发终端重置或滚动操作。

### 需要交给后续平台卡的体验风险

`TerminalConnectionDriver.swift:165–180` 和 `MobileTerminalSessionController.swift:385–392` 仍然先取消事件消费、清理 attachment，再调用 close。

当用户是旁观者时，后续真实的 `controlDenied` 可能已经没有页面消费，甚至 iOS 已删除持久化记录。

本卡允许暂时忽略新增事件，因此不据此要求扩大 App 文件改动范围，但必须在 P2-05/06 的交接清单中明确记录。

---

# 七、可选优化

## O1. 将身份分类从代次文件移出

`H/generation.go:103–123` 中的 `callerAccessScopeLocked` 与代次边界管理没有直接关系。建议移入 `caller.go` 或独立的附着元数据文件。

## O2. 统一容量常量

`C/AirTTYStreamFrame.swift:32–38` 和 `C/AirTTYPTYFrameSplitter.swift:9` 分别声明了 64 KiB 输出上限。建议统一引用 `AirTTYStreamBudget.maxOutputSegmentBytes`，避免测试常量与生产常量漂移。

## O3. 改善代次边界裁剪成本

`H/generation.go:57–75` 每次裁剪使用 `copy` 移动整个剩余数组。当前有界性成立，后续可使用头部索引和低频压缩，减少频繁换 shell 场景的复制。

## O4. 文件职责与规模

本次修改及新增的 Go、Swift 文件均未超过 500 行。

较大的几个文件为：

| 文件 | 行数 |
|---|---:|
| `ConnectionEventStore.swift` | 496 |
| `ConnectionPTYInputTests.swift` | 495 |
| `ConnectionGoldenRoundTripTests.swift` | 485 |
| `stream_pty_ssh_test.go` | 473 |
| `stream_pty_peer.go` | 464 |
| `AirTTYTerminalAttachment.swift` | 455 |
| `AirTTYStreamBuffer.swift` | 437 |

`AirTTYPTYFrameSplitter`、`AirTTYPTYHandshake`、`AirTTYTerminalAttachmentObservers` 的拆分具备明确职责，没有发现 `+Part2` 式机械拆分。

---

# 八、建议返工顺序

| 优先级 | 返工内容 |
|---|---|
| P0 | B1 对端换链跨代输入安全 |
| P0 | B2、B3 输入权限、交接 FIFO、输入丢失 |
| P0 | B6 旁观者迁移与关闭拒绝 |
| P0 | B4 多生产者原子预留和严格预算 |
| P0 | B5 认证真实去重及确定性测试 |
| P1 | B7 升级终态、M1–M8 |
| 验收 | 补齐 1–11 缺失用例、专用 race、TSan、direct/MAS 门禁及结果文件 |

**最终裁定：REJECT，需返工。**

本轮最值得保留的是 Go 的生产代次入环设计、统一输出游标、Swift 回放切分以及真实偏移负责人划分。

最需要解决的是输入安全和并发交接。只要旧命令仍可能进入替换后的 shell，旁观者仍可能在迁移后意外获得控制权，或者同一认证提示能够重复弹出，后续 Core 即使完全遵守当前接口，也无法独立保证用户体验和会话安全。因此暂不应向 2b-1b、2b-2 宣布接口冻结。