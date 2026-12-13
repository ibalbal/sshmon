# P2-02b-1a 派发前审查

**审查结论：建议退回修订，暂不按原文派发。**

拆卡方向正确。把有序传输、Core 与存档、按键与控制权分成三张卡，可以有效降低重构风险。当前最大的问题是 **1a 承诺合入后冻结 Connection 接口，但仍有几项后续无法仅靠消费这些接口实现的语义**。

尤其需要先解决三个问题：

- SSHCore 在原流上恢复成功后，Core 如何退出「正在重新连接」。
- 宿主换 shell 后，如何确定积压输出和历史回放所属的真实代次。
- 有界背压下，如何保证输出、输入丢弃提示、控制事件和终态的顺序及可取消性。

本次依据当前工作区审查，包含尚未提交的 P2-11 实现。未修改任何文件，未执行会产生构建产物的测试。下文区分代码已经证明的问题与需要补测试验证的风险。

为方便阅读，以下路径使用缩写：

- `C/` = `Packages/SSHMonKit/Sources/SSHMonCore/Connection/`
- `T/` = `Packages/SSHMonKit/Tests/SSHMonCoreTests/`
- `ST/` = `Packages/SwiftTerm/Sources/SwiftTerm/`
- `契约` = `docs/refactor/cards/P2-00-interface.md`
- `握手契约` = `docs/refactor/cards/P2-11-interface.md`
- `本卡` = `docs/refactor/dispatch/P2-02b1a-codex.md`

---

# 一、阻断

## B1. 文件白名单不完整，P2-11 合入后无法按原文完成迁移

**证据**

本卡 `5–12` 行限定了文件范围，但至少遗漏以下文件。

| 遗漏文件 | 行号 | 原因 |
|---|---:|---|
| `C/AirTTYControlProtocol.swift` | 10–12 | Swift 必需能力基线 |
| `C/ConnectionClient.swift` | 54–66、332–336 | 握手完成后接管排队输入，协议错误决定是否释放旧队列 |
| `mesh/proto/control_protocol.go` | 44–54、85–87 | Go 控制面能力基线 |
| `mesh/connsvc/peer_control.go` | 186–209 | 对端 PTY 开流前的独立必需能力集合 |
| `mesh/connsvc/peer_control_test.go` | 114、137、180 | 对端能力缺失断言包含固定集合 |
| `mesh/conn/testdata/contract/pty-session-control.json` | 6 | P1 根目录 session 样本缺少新字段 |
| `mesh/conn/testdata/contract/p2-11/hello.response.json` | 8–13 | 正常握手样本 |
| `mesh/conn/testdata/contract/p2-11/hello.response.degraded.json` | 8–13 | 降级兼容握手样本 |
| `mesh/conn/testdata/contract/p2-11/peer.hello.response.json` | 1 | 对端握手样本 |
| `T/ConnectionPTYProtocolTests.swift` | 9–14、56–72、104–131 | 必填字段与未协商能力的反例 |
| `T/ConnectionControlNegotiationTests.swift` | 52–88、126–147、197–286 | 缺能力、换实例、重新协商 |
| `Packages/SSHMonKit/Tests/SSHMonSSHMacTests/MeshCoreTests+DaemonIPC.swift` | 319 | 硬编码了六项能力的 hello |
| `App/Tests/SSHMonAppTests/AirTTYTerminalConnectionTests.swift` | 355–372 | 使用伪造的 detach 偏移验证续接，和新契约冲突 |

其中根目录 golden 是确定会出问题的遗漏。`mesh/conn/contract_test.go:119,209–217` 对它进行严格解码和重新编码后的 JSON 等价性检查。增加非 `omitempty` 的 `ReplayUntil` 后，不更新该样本就无法保持往返等价。

Go 测试范围也应明确包括：

- `mesh/connsvc/stream_pty_ssh_test.go:374`，直接比较完整 `PTYSessionControlMessage`。
- `mesh/connsvc/stream_pty_openssh_test.go:120`。
- `mesh/connsvc/stream_pty_restore_test.go:265–323`。
- `mesh/connsvc/stream_pty_peer_migration_test.go:71–80`，现有测试预期重附着后直接收到 route。

**建议直接替换本卡白名单相关文字**

> 除原白名单外，允许修改 `mesh/proto/control_protocol.go`、`mesh/connsvc/peer_control.go` 及对应测试、`stream_pty_{ssh,openssh,restore,peer_migration}_test.go`，仅用于新能力登记、回放元数据与帧序断言。
>
> 契约样本另允许修改根目录 `pty-session-control.json`、`p2-11/hello.response.json`、`p2-11/hello.response.degraded.json`、`p2-11/peer.hello.response.json`。
>
> Swift 另允许修改 `AirTTYControlProtocol.swift`、`ConnectionClient.swift`（仅握手元数据校验与输入交接）、`ConnectionPTYProtocolTests.swift`、`ConnectionControlNegotiationTests.swift`、`SSHMonSSHMacTests/MeshCoreTests+DaemonIPC.swift` 的握手夹具，以及 `App/Tests/SSHMonAppTests/AirTTYTerminalConnectionTests.swift` 的续接偏移夹具。
>
> 允许在 Connection 与对应测试目录新增按职责划分的文件，新增文件必须属于本卡已有职责，不新增第二套实现或公共契约。结果文件列出实际文件清单及每项修改理由。

另外，`ConnectionControlNegotiationTests.swift` 当前已有 612 行，`FakeConnectionService.swift` 已有 493 行。要求所有文件不超过 500 行的同时，应明确允许职责拆分，否则执行方会被白名单卡住。

---

## B2. 冷恢复与旧测试的要求直接矛盾，偏移测试存在假绿风险

**证据**

本卡 `9` 行要求保留全部既有恢复语义断言，仅机械迁移；`31–32` 行却明确改变了两项行为。

| 旧测试 | 当前断言 | 新契约 |
|---|---|---|
| `T/AirTTYTerminalAttachmentTests.swift:26–42` | 冷启动找不到会话，自动再开一次，`[resume, nil]` | 首次 `.restore` 必须结束，禁止新开 |
| 同文件 `51–75` | 收到 `"before"` 六字节，却要求续接偏移 320 | 按真实交付偏移续接 |
| 同文件 `225–234` | 人工指定 detach 偏移 123 | 按 L2 交付结果续接 |
| `App/Tests/SSHMonAppTests/AirTTYTerminalConnectionTests.swift:361–371` | 没有交付对应字节也要求续接 123 | 同上 |

`Testing/FakePTYHandle.swift:165–174` 允许直接返回 `scriptedDetachOffset`。如果保持这些断言，最容易出现的结果是实现仍然信任旧的接收偏移，而测试继续全绿。

另有一个非常好的现成用例可以增强：

`T/ConnectionPTYSessionsTests.swift:90–115` 请求偏移 1，实际 `replayFrom` 为 8192，却没有检查 `streamGap`。

**建议替换第 9 行末尾及第 31–32 行**

> 保留所有未被 P2-00 新契约明确取代的成功、失败、输入排队、顺序与恢复断言。被明确取代的旧断言必须逐项迁移，在结果中列出旧行为、新行为及契约依据。
>
> 冷启动 `.restore` 遇 `sessionNotFound` 时，断言只请求一次、只产生一次 `ended(sessionNotFound)`、无新 shell、无第二次认证。运行中附着成功后遇同一错误，仍验证 Q44/Q46 的新开行为与旧输入丢弃。
>
> 偏移测试必须通过真实交付的带偏移输出建立预期值。至少一例故意令 `detach()` 返回的已接收偏移大于 L2 已交付偏移，断言续接不会越过尚未交付的输出。不得通过修改预期值或 fake 自行返回目标值绕过验证。

---

## B3. 同一 PTY 流恢复成功缺少事件，Core 可能永久停在重连状态

这是本次发现的最重要的状态机缺口之一。

**证据**

- 契约 `119–123` 定义了 `reconnecting`、`daemonRestarting`、`reconnectFailed`、`ended`，没有同一流恢复成功事件。
- 契约 `196–197,217` 要求 Core 只通过 transport 事件更新 `link`。
- `P2-02b1b-codex.md:27` 再次禁止 Core 订阅 `ConnectionEventStore`。
- `mesh/connsvc/stream_pty_ssh_test.go:184–198` 已经证明真实生命周期是：

```text
SSE     reconnecting → connecting → connected
PTY     shellReplaced → route → data
```

这个过程中没有新的 `session` 帧，也没有新的 `openPTY()`。

当前 App 可以正常退出重连状态，是因为两个平台还在自行观察 SSE：

- `App/macOS/Terminal/Session/SSHTerminalSession+Connection.swift:173–195`
- `App/iOS/MobileTerminalSessionController.swift:315–338`

迁移到新 Core 并删除平台订阅后，契约缺口就会暴露。

也不能简单重新发送 `.attached`。macOS 的 `SSHTerminalSession+Connection.swift:160–170` 会建立新的 shell 启动准备状态，`TerminalConnectionDriver.swift:106–110` 会更新附着代次并重新订阅。

另外，`reconnectFailed` 在当前 `TerminalSessionState.Link` 中也没有对应落点。现有测试 `AirTTYTerminalAttachmentTests.swift:259–274` 明确要求手动重连命令失败后，原 PTY 仍可以继续运行。

**建议由 Claude 先补契约，再替换本卡第 33 行**

> `reconnecting` 与同流恢复成功均由 attachment 从现有 `ConnectionEventStore.session(sessionID)` 派生。由接口卡明确增加同流恢复成功事件，建议 `case reconnected`，表示当前附着恢复可用，不创建新附着、不开始新回放、不重复启动动作。
>
> 首个 route 产生的初始 `.connecting` 不视为断线；此前已连接或已进入重连后，再收到 `.connected` 时退出重连。相同重连状态去重，恢复后允许以后再次出现相同 attempt。按当前 handle 身份及 sessionID 过滤迟到状态。
>
> `reconnectFailed` 是用户主动重连操作失败的反馈，保留原附着及其有效连接状态；只有 `ended` 表示该事件流终结。Core 不自行订阅 SSE。
>
> 必测同流恢复、同流更换 shell、SSE 先到和控制帧先到、旧 handle 迟到、手动重连失败后继续输出、连续两次断线恢复。不得用 `.attached` 模拟同流恢复。

这里需要明确区分 `shellReplaced` 和连接恢复。换 shell 是进程身份变化，恢复是链路可用性变化，两者可能先后抵达。

---

## B4. 当前宿主协议无法保证每段输出的真实 `shellGeneration`

**证据**

契约 `104–107,491–492,505` 要求输出带产生这段字节的 shell 代次，存档使用已解析末段的真实代次。

但现有宿主行为是：

- `mesh/ptyhost/route.go:20–22,38–42` 换 shell 时保留原回放环，只增加当前代次。
- `mesh/ptyhost/pump.go:45–53,91–99` 优先发送 `shellReplaced`，随后才读取积压的环形缓冲字节。
- `mesh/ptyhost/attach.go:213–218,240–243` 新附着得到当前代次和偏移，未获得历史代次边界。

因此存在以下合法场景：

```text
shell 1 输出 100 KiB
客户端背压，尚未读完
宿主更换为 shell 2
客户端收到 shellReplaced(2)
客户端继续读取积压的 shell 1 输出
```

如果 Swift 在收到 `shellReplaced` 后统一把后续输出标记成代次 2，就可能错误标记旧输出。

离线期间发生换代后再冷恢复，同样无法仅靠当前 `session.shellGeneration` 还原历史输出的生产代次。

这和本卡第 `6` 行禁止改 ptyhost 回放算法、第 `28` 行要求正确标记所有输出存在实质冲突。

**建议新增前置裁定**

> 在实现前由 Claude 明确 `AirTTYTerminalOutput.shellGeneration` 的精确定义。若维持 P2-00 当前「产生该段输出的 shell 代次」语义，宿主必须保存与真实输出偏移关联的代次边界，并在在线积压和跨代回放时提供足够信息。由独立宿主修订卡先完成，1a 消费其冻结结果。
>
> Swift 不得按收到 `shellReplaced` 的时间猜测历史字节所属代次。输入安全所依据的当前可写 shell 代次，与历史输出段的生产代次分别处理。
>
> 必测旧输出积压后换壳、离线期间换壳再附着、连续换壳、换壳后尚无新输出即存档，逐段验证偏移与代次，并证明旧输入未进入新 shell。

我倾向保留当前契约的真实代次语义。它直接影响恢复准确性与后续存档的可信度。

---

## B5. 有界队列当前是单生产者设计，不能直接承接多路事件

**证据**

`C/AirTTYStreamFrame.swift:32–39,62–89` 明确写明单生产者，内部只有一份：

```swift
private var producer: CheckedContinuation<Void, Never>?
```

而 `AirTTYTerminalAttachment` 现在至少有四个潜在发布来源：

| 来源 | 代码 |
|---|---|
| 输出与控制帧 | `AirTTYTerminalAttachment.swift:256–267` |
| 输入队列事件 | `AirTTYTerminalAttachment.swift:251–253` |
| 手动重连失败 | `AirTTYTerminalAttachment.swift:123–134` |
| 附着、断线、关闭、终态 | `AirTTYTerminalAttachment.swift:156–157,203–204,244–250,302–303` |

1a 还会增加 SSE 重连状态来源。

如果只是把这些 `publish.yield` 改成 `await buffer.append`：

1. 多个生产者可能覆盖同一个等待 continuation。
2. actor 在 `await` 期间可以重入，检查容量与实际入队之间可能失去原子性。
3. 同一 data 帧最多切出三段输出和一个 `replayEnded`，当前的 `buffered.count == capacity` 只检查一次，可能越过事件上限。
4. `inputDropped` 仍可能经过另一条无界通道越过前面的输出。

最后一点已有明确证据：

- `C/AirTTYClientPTY.swift:58–59` 创建独立的无界 `inputEvents`。
- `C/AirTTYPTYActivity.swift:191–195` 直接向该流发送 `.discarded`。
- `C/AirTTYTerminalAttachment.swift:251–265` 输入与输出分属不同任务。

仅仅规定「不再额外发送 inputDropped 事件」无法保证顺序。

**建议替换第 28–35 行中的队列与顺序要求**

> 所有源自同一 PTY wire 的 data、route、shellReplaced、inputDropped、presence_update、control_denied、overflow_reset、replayBoundary 由唯一读帧路径按帧序生成有序事件。宿主 inputDropped 在该序列中映射为一次 `.input(.discarded(bytes:))`，不得再经独立异步任务重复转发或越过此前输出。
>
> 保留唯一的 `AirTTYStreamBuffer` 实现。L1 的读帧与切分、L2 的多来源交付必须有明确的串行化规则。容量检查、预留、入队和取消不得因 actor 重入违反预算；不得覆盖等待 continuation，不得为每个事件创建等待中的 Task。
>
> L1 在读下一帧前取得容量，单帧切出的多个事件按序入队，尚未交付的切分结果计入该帧在途预算。L2 在向 L1 请求下一项之前取得容量。控制事件计事件数，输出按实际字节计费，明确其他可变长度负载的计费规则。
>
> 本地输入反馈和 SSE 状态按明确的附着身份合流；不声称跨 socket 存在天然全序。旧附着最后的输入处置通知必须先于替换附着，终态之后不再交付事件。

这样可以复用一套队列实现，也能避免新的无界缓存藏在旁路里。

---

## B6. `replayBoundary`、合成恢复中断和缺口之间仍有未定义的边界

### 6.1 `currentOffset == 0` 会被 Go 省略

`mesh/proto/models.go:811` 的字段是：

```go
CurrentOffset uint64 `json:"currentOffset,omitempty"`
```

本卡 `22` 行要求发送 `{"type":"replayBoundary","currentOffset":U}`。

当 `U == 0` 时，直接使用现有结构会省略字段。

这是真实可达场景。`mesh/connsvc/stream_pty_peer_migration_test.go:33–35,71–77` 已有零偏移换链用例。

### 6.2 旧回放尚未结束，又收到新边界

契约 `114,141–142,630` 规定每次回放结束应发送标记，但没有说明旧回放被再次换链中断时如何终结。

### 6.3 旧合成恢复序列可能污染新链路

- `mesh/frame/cursor.go:29–32,43–58` 中 `skip` 保存未消费的合成恢复字节。
- `mesh/connsvc/stream_pty_peer.go:128–151` 当前只有出现缺口时才重建 cursor。
- `C/AirTTYPTYActivity.swift:170–177,196–201` 同样保留 `recoveryBytes`。

如果旧链路声明五个恢复字节，仅交付两个就断线，新链路从相同真实偏移重新附着且没有缺口，剩余三个 `skip` 可能错误扣掉新链路的真实输出。

### 6.4 初始缺口和空回放顺序没有写完整

本卡 `28` 行要求空回放第一帧之前发 `replayEnded`，但没有明确与初始 `streamGap` 的相对次序。

**建议增加一个独立的事件顺序小节**

> 首次附着顺序为 `attached → streamGap? → replayEnded? → 后续帧事件`。仅当有效续接请求的 `replayFrom > resumeOffset` 时产生初始缺口；空回放也必须在缺口之后产生一次 `replayEnded`。刚好在 data 帧末尾到达回放终点时立即发出结束事件，不等待下一帧。
>
> 流内重附着顺序为 `overflow_reset? → replayBoundary → route → 后续数据`。`replayBoundary.currentOffset` 必填，包括显式的 0。采用局部显式编码，不全局修改其他 `PTYControlPayload` 的零值省略规则。
>
> 每次重新附着时，Go 和 Swift 同步清除属于旧链路、尚未消费的 synthetic skip，保留已确认的真实偏移；普通 route 更新不清除 skip。
>
> 由 Claude 在契约中裁定旧回放被新 boundary 中断、正常 exit 早于回放终点、恢复序列未完成即发生重附着时的结束事件次数、偏移和错误语义。不得伪造未交付输出已完成回放。
>
> 新增测试覆盖零偏移、终点刚好等于帧尾、连续空回放、旧回放中途换链、合成恢复中途无缺口换链、重复 overflow、非法倒退边界与 UInt64 溢出。

---

## B7. 初始控制权来源缺失，2b-2 无法可靠保证旁观者禁止输入

**证据**

- 契约 `117–129,207–215` 要求完整的控制角色、写入模式、控制者设备名。
- `mesh/ptyhost/attach.go:118–128` 的开流响应已经有 `Role`、`WriteMode`、`ControllerDeviceName`。
- `mesh/ptyhost/attach.go:261–263` 只有多附着或发生控制者降级时才自动发送 presence。
- `mesh/ptyhost/attach_leg.go:59–67` 换链时可以保留 observer 身份。
- `mesh/connsvc/stream_pty.go:92–99` 当前首部只发送 session 和 route。
- `mesh/ptyhost/arbitration.go:105–145` 的 presence 和 denied 均含当前角色信息。

因此，等待 `presence_update` 并不能保证每个附着都有初始控制权。

还有一个更细的风险。`C/AirTTYClientPTY.swift:226–249` 在新 handle 建立后就可能转移并补发排队输入。若此时尚不知道新附着的控制权，等到 2b-2 在 Core 里禁止输入已经太晚。

**建议补入本卡，线协议形式由 Claude 裁定**

> 每次首次附着和流内重新附着必须从宿主开流响应取得该附着的完整初始控制状态。优先复用现有 `presence_update` 结构，不根据是否收到后续广播推断 controller，保证控制状态在允许写入及补发排队输入前已确定。
>
> `controlChanged` 使用 `yourRole`、`writeMode`、`controllerDeviceName`，不得通过设备名称或列表顺序推断角色。`control_denied` 如携带更新后的角色，先同步有效角色，再交付一次拒绝提示。
>
> 输入转移除同一 PTY、同一代次外，还须满足契约裁定的写入权限。未知角色和角色切换期间不得将旧队列发往未经确认的新附着。
>
> 1a 交付可信控制事件与传输层输入安全；2b-2 负责用户输入限制、状态映射和一次性提示。测试覆盖单附着、多附着、旁观者换链、控制权移交、拒绝以及回放中角色变化。

此项需要同时明确 `shared` 写入模式和 `.observer` 的关系。Go 当前 `mesh/ptyhost/attach_input.go:67` 允许 shared 模式写入，而 P2-00 §3 对 observer 的客户端限制更严格。应由契约明确客户端采用哪条规则。

---

# 二、应改

## M1. P2-11 的衔接应写成明确行为，防止产生第二套握手状态机

本卡 `24` 行只有一句「按 P2-11 的规定处理」，对即将冻结的连接接口而言过于简略。

当前实现已经提供了完整能力：

| 现有职责 | 证据 |
|---|---|
| 并发 hello 合并 | `C/AirTTYControlNegotiator.swift:117–128` |
| 显式重新协商 | 同文件 `130–140` |
| 逐响应检查当前实例能力 | 同文件 `148–154` |
| 实例变化作废旧能力，避免重放请求 | 同文件 `167–200` |
| 首部与流内 PTY 控制帧验证 | `C/AirTTYClientPTY.swift:108–119,144–149` |
| 升级错误停止 SSE、重新协商后恢复 | `C/ConnectionEventStore.swift:226–245,291–301` |
| 等待中的 attachment 收到升级错误后结束 | `C/AirTTYTerminalAttachment.swift:322–338` |

**建议直接替换第 24 行**

> `pty.replayUntil` 纳入 `proto.ControlCapabilities()`、`AirTTYProtocolHandshake.baseline` 和 `openPeerControl` 的 `PEER_PTY` 必需集合，`PEER_PTY_CTRL` 保留原能力要求。每次 peer 换链继续通过现有 `openPeerControl` 验证当前连接。
>
> 所有 session 与 replayBoundary 帧继续使用该 wire 对应的 `negotiator.capabilities(for:)` 校验。已协商但缺字段、值非法或收到旧实例控制帧，均按非重试协议错误处理；缺能力返回 `upgradeRequired`，不得猜测或补默认值。
>
> Attachment 不直接发 hello，不持有独立能力缓存，不调用 `renegotiate()`。只有 `daemonUnavailable` 进入 Q44 等待；升级错误原样终结，包括正在等待 `.up` 的附着。`localNetd` 的显式重新协商由 P2-07 平台入口调用，`app` 目标不发请求，`peerNetd` 仅影响该次操作。不得自动复活已结束的附件。

还需要把握手契约 A.5–A.8 加入本卡 `15–18` 行「先读」。

---

## M2. 统一生产与测试的有序输出接口，避免继续按具体类型分叉

**证据**

`C/AirTTYTerminalAttachment.swift:256–267` 当前存在明显的两条路径：

```swift
if let client = handle as? AirTTYClientPTY {
    // terminalOutput
} else {
    // handle.output
}
```

这会导致 fake 可以通过完全不同的字节路径绕开真实事件语义。

不过，直接删除 `PTYHandle.output: AsyncStream<Data>` 又会扩大迁移范围。

以下调用方尚在直接消费原始 `Data`：

| 文件 | 行号 |
|---|---:|
| `T/ConnectionNetdIntegrationTests.swift` | 80 |
| `T/ConnectionStreamTerminationTests.swift` | 40 |
| `T/FakeConnectionServiceTests.swift` | 209、229 |
| `T/ConnectionClientSocketTests.swift` | 312 |
| `App/Tests/SSHMonAppTests/AirTTYConcurrentAuthenticationScenario.swift` | 303 |
| `App/Tests/SSHMonAppTests/AirTTYMASRemoteProbe.swift` | 36 |
| `App/Tests/SSHMonAppTests/MacAppStoreSandboxComplianceTests.swift` | 378 |

**我建议采用更小的接口改动。**

现有内部 `AirTTYPTYHandshake` 已被生产 handle 和 fake 共同实现，适合继续承载附件所需的额外能力。

**建议增加卡文**

> 扩展现有内部 `AirTTYPTYHandshake`，使生产 handle 与 `FakePTYHandle` 都提供不可变首部元数据及同语义的有序事件流。Attachment 统一消费该内部接口，删除按 `AirTTYClientPTY` 具体类型选择输出路径的分支。
>
> 公开 `PTYHandle.output` 保留 P1 原始 Data 语义，作为同一 L1 的惰性字节投影，与有序流互斥消费，不另建队列、不复制存储、不允许同时读取。保留 `inputEvents` 对既有直接调用方的契约，但不得使 attachment 的线序事件重复交付。
>
> 删除旧 `initialResume`、无参 transport `start()`、旧 `output(Data)` 事件和 attachment 的裸 Data 回退路径。结果中列出全部迁移调用方及保留的投影接口。

这符合「统一实现、迁移调用方、删除旧实现」，同时避免把整个 P1 公共接口重构塞进 1a。

---

## M3. 明确三种偏移的所有权，消除「二选一」带来的实现分歧

**证据**

契约 `67` 行写的是存档与续接只使用已完成解析的偏移；`140` 行又明确运行中续接采用 L2 已交付偏移。

两条规则可以同时成立，但必须写清适用范围。

当前 `C/AirTTYClientPTY.swift:181–184,205–208` 的 `detach()` 返回 activity 已计数的偏移。`AirTTYTerminalAttachment.swift:214–217` 直接将它作为续接偏移。

建议固定以下职责。

| 偏移 | 唯一负责人 | 用途 |
|---|---|---|
| 真实流接收偏移 | `AirTTYPTYActivity` | data 切分、overflow 修正、P1 detach |
| L2 已交付偏移 | `AirTTYTerminalAttachment` | 同一 Core 存活期间的断线续接 |
| 已解析偏移 | 1b 的 `TerminalSessionCore` | 存档、冷启动恢复 |

**建议替换第 32 行**

> 运行中续接以 L2 已成功接纳的真实输出末尾为准。优先采用旧 handle 的已接纳事件先按序交付完、再开始下一次附着的方案。Attachment 只记录已交付事件明确携带的偏移边界，不使用 `bytes.count` 重新累计，不重复执行 overflow 或 synthetic 修正。
>
> 明确初始 replayFrom、streamGap 已交付但尚无后续真实字节、纯 synthetic、换 session、再次 daemonUnavailable 时的续接基准。P1 `detach()` 的已接收偏移不得单独决定 attachment 的续接请求。
>
> 存档和冷恢复只使用 1b 解析队列已完成的偏移；不得要求 Core 向 attachment 增加逐字节确认协议。

特别应测试在 `streamGap` 后立刻断线的情形，避免重复报告同一缺口。

---

## M4. 明确取消、主动关闭、detach、自然结束的差别

**证据**

- 本卡 `35` 行将满队列、关闭、取消、消费者退出概括为「不丢、不重、无死锁」。
- `C/AirTTYTerminalAttachment.swift:141–165` 当前会先发布终态，再执行 handle 的关闭。
- `C/AirTTYStreamFrame.swift:52–59` 使用 `AsyncStream(unfolding:onCancel:)`。
- `C/AirTTYClientPTY.swift:188–209` 已经存在关闭写入超时保护。
- 契约 `140,535–545` 对 close、forget、detach 的数据保留规则存在差别。

如果消费者永久停止读取，要求生产者等待全部事件交付，同时又要求 `close()` 无条件完成，这两个目标无法同时保证。

此外，普通 `for await` 中的 `break` 并不等价于取消整个任务，不能把它当作可靠的关闭通知。

**建议替换相关硬性要求**

> 正常读完与上游错误须先交付已接纳的有序事件，再交付唯一终态；不得因队列满跳过旧输出。断线续接必须保留 L2 已交付事件。
>
> `detach()` 保留宿主进程，明确最终存档的消费与排空责任；`close()` 结束宿主进程；`forget` 按 §6.2 处理。主动放弃消费时允许放弃契约明确允许丢弃的未消费内容，不得无限等待消费者。
>
> 为 `AsyncStream(unfolding:)` 明确取消及消费者提前退出协议。调用方提前退出必须显式执行相应的 detach 或 close，取消处理幂等。订阅等待、容量等待、socket 读写、输入转发和 SSE 观察任务均可解除。
>
> 满队列测试分别覆盖自然 exit、结构化 error、裸 EOF、主动 close、detach、取消、消费者提前退出及重复关闭。断言终态次数、资源释放、是否保留宿主及其数据保证。

---

## M5. 「不重复认证」需要专门验收，现有 `openPTY` 次数不够

**证据**

- `C/AirTTYTerminalAttachment.swift:172–185` 已经区分首次、自动恢复、用户主动恢复的请求上下文。
- `C/ConnectionClient.swift:145–156` 注册认证请求并关联 ticket。
- `C/ConnectionEventStore.swift:395–418` 管理前后台来源变化。
- `C/AirTTYPromptPresenter.swift:45–79` 按 epoch 和 promptID 管理提示。
- `mesh/connsvc/stream_pty_restore_test.go:192–235` 已有重新附着后等待认证、取消不再启动 shell 的真实用例。
- `T/ConnectionPTYInputTests.swift:97–124` 已验证排队输入不能被当作认证答案。

P2-11 的一次 hello、一次 PTY ticket、一次用户认证是三个不同的计数。只检查 `openPTY()` 次数无法证明用户没有收到重复认证提示。

**建议增加验收**

> 验证首次打开保留调用方 `requestContext`，自动恢复使用 `.background`，用户主动重连使用 `.foreground`，三者保持同一 owner。不得通过关闭 interactive 规避必要认证。
>
> 使用真实 socket 脚本交错模拟 SSE snapshot 重放、相同 prompt 再次出现、链路恢复与手动重连同时发生、认证取消、认证失败、旧 epoch 迟到。分别统计 hello、ticket、101、不同 prompt 身份、用户可见提示及 respond 次数。
>
> 同一 `(epoch, promptID)` 不重复呈现或自动回答；取消和不可重试认证失败不新开 shell、不自动重试。无须重新认证的成功续接不产生认证请求，需要重新认证时允许一次合法的新挑战。排队输入永不用于回答认证。

这也为 P2-09 的凭据拆分保留清晰边界。`P2-11-interface.md:154–160` 已明确新开与重新认证时才向凭据来源取材料。

---

## M6. 控制层背压应覆盖真实读操作，测试夹具目前会吞掉脚本失败

**证据**

`T/ConnectionSocketScript.swift` 的确使用真实 Unix socket：

```swift
socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors)
```

位于 `151–155` 行，这个选择很好。

但当前夹具有三处问题：

| 位置 | 风险 |
|---|---|
| `12–20` | `connectionTestEventually` 每 2 ms 轮询 |
| `166–180` | 完整写完响应后才记录 request，大输出时可能与背压测试相互等待 |
| `181–183` | `catch` 只关闭 socket，脚本错误可能被误判为预期断线 |
| `198–208` | 等 request 的调用需要明确的失败解除路径 |

另有 `C/AirTTYHTTPClient.swift:234–244,373–375` 表明读帧与底层 socket 读取存在不同层次。仅检查事件总数或服务端写阻塞，不足以证明客户端已经停止读 socket。

**建议替换第 38–42 行的背压验收**

> 测试至少通过真实 `socketpair` 驱动生产 `ConnectionClient → AirTTYClientPTY → AirTTYTerminalAttachment`。脚本在读取完整请求后立即记录请求，响应完成另设可等待屏障，支持分批写帧和主动注入 EOF。脚本任务产生的非预期错误必须传播给测试。
>
> 在 `AirTTYStreamBuffer` 和生产读帧路径设置测试可观察的容量等待、入队、出队、读取开始及完成计数，必要时允许为底层 socket 增加仅测试可用的观测入口。不得实现测试专用替代队列。
>
> 分别用极小事件、32 KiB 常规数据、1 MiB 最大帧、跨回放终点帧、纯控制事件洪峰验证事件数和字节上限。通过明确屏障证明 L2 满后不再从 L1 取、L1 满后不再启动下一次读帧；区分已发起的在途读取与新读取。
>
> 暂停后恢复，逐字节比对输出，逐事件比对控制顺序、偏移、代次及终态。禁止 sleep、轮询、Task.yield 循环和以固定等待窗口证明「未发生」。deadline 只用于失败保护，超时时必须能解除阻塞并等待测试任务退出。

建议参考已有的 `Terminal/TerminalOutputCoalescer.swift:65–82,105–131`，它已经有基于挂起观察器的测试同步方式。

---

## M7. 明确 Connection 接口冻结的范围，以及存档权限来源

**证据**

本卡第 `1` 行写「Connection 接口冻结」，但是：

- `TASKS.md:52` 明确 P2-09 在 1a 之后执行。
- `cards/P2-09.md:4,24–25` 将修改 `AirTTYTerminalAttachment`、`ConnectionService`、fake 和平台构造入口。
- 契约 `521–533,547–554` 要求连接层提供访客判定，平台提供账号、宿主及存档策略。
- `C/AirTTYTerminalAttachment.swift:9–17` 当前附着信息中没有访客身份。
- `C/PTYSessionService.swift:23–50` 的 `opener.kind` 表示会话开启者，不能直接等同于当前附着方的身份。

这里如果不提前交接，1b 很可能在禁止修改 Connection 的情况下自行推断共享权限。

**建议替换开头冻结声明**

> 本卡合入后冻结 `TerminalPTYTransport`、终端有序事件、偏移语义、附着元数据和 Core 所依赖的行为。P2-09 仍可按自己的契约调整目标、凭据来源及构造入口，不得改变 1a 已冻结的传输行为。
>
> 在冻结前列明 §6.2 所需的当前账号、宿主节点、共享访客身份、敏感标记各自由谁提供，特别说明如何从可信打开上下文确定当前附着方的访客身份。无法验证时不得持久化。Core 不通过路由、设备名或 labels 猜测授权。
>
> 1a 不实现存档写盘和 UI。所需连接层信息若尚缺公开来源，交 Claude 补接口后再冻结。

---

## M8. 不能将旧 App 机械适配的效果当作最终用户体验验收

**目前实际会发生什么**

| 场景 | 现有行为与风险 | 最终应达到的效果 |
|---|---|---|
| SSH 暂时断线 | 平台自行观察 SSE | 保持画面，明确正在重连 |
| netd 重启 | Attachment 发出 `.daemonRestarting` | 保留历史和输入排队反馈 |
| 同一会话恢复 | 新附着或原流恢复 | 画面连续，历史阅读位置不移动 |
| shell 被替换 | 部分路径仅忽略事件 | 保留画面，明确提示新终端，旧输入不补发 |
| 冷恢复会话不存在 | 新契约结束该附着 | 保留最后画面，提供明确的新建入口 |
| 回放有缺口 | 新事件可能被 App 显式忽略 | 保留已恢复内容，提示一次缺口 |
| 大量输出 | 旧平台仍有同步消费路径 | 内存有界，交互不中断，视口不跳动 |

**证据**

- `App/macOS/Terminal/Session/TerminalConnectionDriver.swift:111–116` 直接消费字节，忽略 shell replacement。
- `App/macOS/Terminal/Session/SSHTerminalSession+OutputAndActivity.swift:256–270` 任意首块输出都可能触发 shell 启动准备。
- `App/iOS/MobileTerminalSessionController.swift:194–216` 使用旧 coalescer，每个非输出事件都会同步 flush。
- 同文件 `292–308` 在 ended 时删除持久化记录并进入失败或退出状态。
- `Terminal/TerminalOutputCoalescer.swift:135–151` 同步路径在主线程不等待高水位。
- 契约 `216,552–563` 的回放副作用隔离、存档先显示后附着尚由后续卡负责。

特别是 iOS，新增大量 `presence_update`、`routeChanged` 等非输出事件后，直接沿用现有分支可能导致频繁主线程同步刷新。

**建议替换 App 范围及增加交接要求**

> 两端仅做生产编译和既有行为所需的机械适配。macOS 使用 `.new`，iOS 有持久化记录时使用 `.restore`，无记录使用 `.new`。保留既有输入锁、认证上下文、输入提示和终态处理。
>
> 不得因新增的可忽略状态事件反复同步 flush、重置终端、重建视图、强制滚到底、重复执行 shell 启动逻辑。新增事件逐项明确旧平台的处理或延后归属。
>
> 本卡验收传输事件的完整性、顺序及背压；1b 验收真实解析、回放副作用隔离与存档恢复；2b-2 验收输入角色和提示；P2-05/06 验收真实平台恢复表现；P2-07/08 验收滚动和端到端可感知体验。未完成上述平台验证前不得宣称用户体验已通过。

**结论：当前卡无法单独保证「不空白、不跳动、不重复认证」。** 可以保证的是实现这些体验所依赖的传输条件。认证去重还需要在本卡增加专门测试。

---

## M9. 完善验收命令和证据要求

本卡 `45–49` 行的基础门禁方向正确，但当前 TSan 过滤器：

```sh
--filter 'AirTTYTerminalAttachment|ConnectionPTY'
```

会遗漏握手、SSE、socket 终止、直接连接和部分背压相关测试。

`ConnectionControlNegotiationTests.swift:197–286,288–370,432–478,508` 已经有非常值得保留的重新协商回归覆盖。

`scripts/lib/test_all_report.py:32–40` 规定了必须实际执行的真实进程用例，其中包括并发认证一次、真实 netd kill、PTY、SFTP 和监控。

**建议替换测试命令小节**

> TSan 至少覆盖本卡有序事件、背压、取消、输入转移、握手实例切换及 SSE 重建的并发路径。结果记录实际命中的测试名与测试数量，过滤器未命中视为失败。
>
> 运行完整 `./scripts/test-all.sh`，记录 summary 路径、源码版本、工作区差异、真实进程用例名称与结果。仅 PASS 可验收，PARTIAL、NOT-ACCEPTANCE、跳过必跑用例均不通过。不得设置外部 netd 夹具目录。
>
> direct 验收通过后补跑 MAS 轨道，验证进程内 cbridge 与共享握手实现。若两张卡并行改动工作区，应记录测试时的源码状态，区分本卡失败与其他并行变动。

建议 TSan 命令：

```sh
swift test --disable-sandbox --sanitize=thread \
  --package-path Packages/SSHMonKit \
  --scratch-path .build/p2-02b1a-tsan \
  --filter 'AirTTYTerminalAttachment|ConnectionPTY|ConnectionClientSocket|ConnectionControlNegotiation|ConnectionEventBackoff|ConnectionStreamTermination|TerminalOutputBackpressure|FakeTerminalPTYTransport'
```

另建议明确禁止新增吞错代码，而不是要求执行方顺带清理所有既有 `try?`。例如 `AirTTYTerminalAttachment.swift:113–120` 的写入及 resize 错误已有 Q41/Q46 的读端终态约定，应验证该约定成立。

---

# 三、可选

## O1. 将首次打开和运行中续接实现为一个循环、两个明确阶段

**证据**

`C/AirTTYTerminalAttachment.swift:44–51,168–222,272–290` 已有完整 phase 和唯一循环。现在的问题集中在 `open()` 无条件捕获 `sessionNotFound` 后新开。

无需增加另一套 restore coordinator。

**建议补入卡文**

> 保留现有 `AirTTYTerminalAttachment.Phase`、`run()` 与 `LinkEdges`。首次意图只在第一次成功附着前有效；即使期间发生 daemonUnavailable 并重试，仍属于首次打开。首次成功附着后，后续断线统一走 Q44/Q46，不能再根据原始 intent 决定是否新开。
>
> 不建立独立 restore 状态机、恢复协调器、连接状态枚举或重试调度器。将打开策略、事件映射与有界缓冲按现有类型职责实现。

建议把以下矩阵直接放入卡中，能减少很多执行方自由发挥。

| 当前阶段 | 结果 | 唯一行为 |
|---|---|---|
| 首次 `.restore` | `sessionNotFound` | ended，保留旧画面 |
| 首次 `.restore` | `daemonUnavailable` | 等待恢复，继续原 restore |
| 已成功附着 | `daemonUnavailable` | 等待恢复，使用 L2 偏移续接 |
| 运行中续接 | `sessionNotFound` | 新开一次，标记 replacedSession |
| SSHCore 原流断线 | SSE reconnecting | 不重新 openPTY |
| SSHCore 原流恢复 | SSE connected | 更新状态，不重新 attached |
| 任意阶段 | `upgradeRequired` | 传递升级错误，停止自动重试 |
| 任意阶段 | 主机身份或认证不可重试错误 | 终结，禁止自动新开 |

---

## O2. 明确 P2-04 与后续卡的文件边界

**判断：1a 与正在执行的 P2-04 没有直接文件冲突。**

- `cards/ACTIVE.md:5–6` 明确 P2-11 和 P2-04 的占用。
- `dispatch/P2-04-agy.md:32,37–38` 明确 P2-04 不碰 SSHMonKit，1a 不碰 SwiftTerm。
- `dispatch/P2-02b1b-codex.md:9` 已要求两个接口放独立扩展文件。
- `ST/Concurrency/TerminalStateGuard.swift:91–106` 现有锁入口可以提供实现基础。
- `ST/Concurrency/TerminalViewport.swift:64–67` 已有 `viewportSelection`。
- `ST/EscapeSequenceParser.swift:326–340,597–601`、`ST/Terminal.swift:1203,1267` 可定位解析残留状态。

但有两个需要提前协调的语义问题。

第一，契约 `388` 要求 P2-04 将公开 `withLock` 作为会唤醒渲染的写事务。1b 的选区查询应使用只读视口锁，不能引发额外刷新。

第二，`P2-02b2-codex.md:13,43` 仍把旧按键编码删除交给 P2-04，与新版 P2-04 的范围冲突。2b-2 的 `.progress` 还会涉及 P2-04 正在占用的 `TerminalStateGuard.swift`、`TerminalEventCollector.swift`。

**建议增加交接文字**

> 1a 不修改 SwiftTerm、解析器、渲染器及 L3 coalescer。1b 仅在独立扩展文件实现 `resetParserState()`、`selectionSnapshot()`，复用 P2-04 交接的解析事务及只读视口锁，查询不产生渲染通知。缺口重置不清屏、不重置视口或已提交终端模式。
>
> 2b-2 修改 `TerminalParseEvent` 与 `TerminalEventCollector` 前须确认 P2-04 对应文件已释放。旧平台按键编码迁移与删除交由实际平台接线卡 P2-05/P2-06，修正旧的 P2-04 交接描述。

这部分不会阻止 1a 在 P2-11 完成后与 P2-04 并行。

---

## O3. 固定 golden 数量和分类，减少机械返工

**证据**

- `T/ConnectionContractTestHelpers.swift:165–166,215–227`
- `T/ConnectionGoldenRoundTripTests.swift:79–89,142–180`
- `mesh/conn/pty_contract_test.go:13–51,61–82`

按照当前工作区和本卡原定新增两个文件计算：

| 分类 | 当前 | 本卡完成后 |
|---|---:|---:|
| 总数 | 114 | 116 |
| 根目录 | 76 | 76 |
| null 占位 | 14 | 14 |
| 非 null | 100 | 102 |
| `p2/` | 11 | 13 |
| `p2-11/` | 10 | 10 |

若前述契约裁定增加其他样本，应据实调整。

**建议补入卡文**

> 本卡原定新增两个 golden，更新已有 session 与握手样本。按 P2-11 当前基线，总数 114→116，非空 100→102，根目录 76、null 14、p2-11 10 保持不变，p2 11→13。Go 与 Swift 同时验证文件集合、类型分派、必填字段及语义往返，不删除或放宽已有数量断言。
>
> 负例必须只缺少或破坏该用例所针对的字段，避免因共同缺少 replayUntil 使原有 shellGeneration、replayFrom 反例假绿。

---

## O4. 改名时同步修正派发依据和冻结流程

**证据**

- 本卡第 `1` 行仍写 Codex，且宣称 P2-11 已提交。
- `TASKS.md:46,55` 仍是 Codex 原分工以及 P2-11 返工收尾。
- `cards/ACTIVE.md:5` 显示 P2-11 仍占用本卡大量文件。
- 本卡 `12` 行允许契约有疑问时「按最合理的方式继续」。
- `PLAN.md:81` 要求高风险接口先审状态机与失败场景。

**建议替换派发说明**

> 你是 agy，执行 P2-02b-1a。开始前确认 P2-11 已审查通过、记录实际提交哈希，并确认 ACTIVE.md 已释放对应文件。先核对 P2-11 实际落地的能力表、协商入口、协议错误与测试夹具。
>
> 按 Go 回放协议、Swift 帧解析与 Activity、Attachment 与有界交付、测试夹具及回归用例拆分并行任务。共享事件类型与顺序规则由主 agent 先确定，文件不得交叉修改。
>
> 对涉及输入安全、真实偏移、shell 代次、恢复状态、控制权、存档权限及 wire 格式的契约缺口，记录至 progress「质询」，暂停对应项，继续无依赖部分。未经 Claude 裁定不得自行扩展公共契约。
>
> 不 commit、不 push，不修改其他卡的文件和状态。

---

# 四、推荐的最终职责划分

建议保留原来的三张卡，补齐前置契约后按以下边界执行。

| 职责 | 1a | 1b | 2b-2 | P2-05/06 |
|---|:---:|:---:|:---:|:---:|
| 握手能力与 wire 校验 | ✓ | | | |
| 接收偏移修正与切分 | ✓ | | | |
| L1/L2 有界交付 | ✓ | | | |
| 唯一附着与恢复循环 | ✓ | | | |
| 连接恢复成功事件 | ✓ | | | |
| 控制权与输入反馈来源 | ✓ | | | |
| L3 背压与解析屏障 | | ✓ | | |
| 已解析偏移与存档 | | ✓ | | |
| 回放副作用隔离 | | ✓ | | |
| SwiftTerm 两个扩展接口 | | ✓ | | |
| 按键、进度、旁观输入限制 | | | ✓ | |
| 实际平台迁移及旧路径删除 | | | | ✓ |
| 真实恢复画面和交互验证 | | 部分 | 部分 | ✓ |

P2-04 继续独立负责渲染内核，P2-07/08 负责最终滚动与整体体验验收。

---

# 五、最终建议

**现阶段不需要推翻现有架构，也不建议重新合并三张卡。**

派发前优先完成以下四件事：

1. **Claude 裁定契约缺口**，特别是同流恢复成功、跨代输出、控制权初始状态、回放中断。
2. **补齐白名单**，特别是 P2-11 的能力表、根 golden、握手夹具和旧偏移测试。
3. **冻结偏移与事件顺序规则**，明确多来源有界交付及取消行为，避免第二套状态机。
4. **增加真实 socket 的确定性验收**，覆盖满队列退出、认证去重、升级错误、跨链路合成恢复中断。

我认为 1a 最重要的交付标准是：**1b 和 2b-2 能够只消费它冻结的传输接口，完整实现恢复、存档、控制权和输入保护，全程无需回头修改 Connection，也无需自行猜测任何连接状态。**

当前版本距离这一标准还有上述阻断项。修订后再交给 agy，更有机会在一轮实现和审查内完成。