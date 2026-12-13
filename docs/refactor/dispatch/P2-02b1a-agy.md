你是 agy（AirTTY 重构的执行代理），执行 **P2-02b-1a：连接层有序事件、回放边界、代次定界与分层背压**（P2-02b 拆分的第一张；之后是 2b-1b Core 本体与存档、2b-2 按键与控制权）。用 swarm 并行：主 agent 先定共享事件类型与顺序规则，子 agent 按下文归属分工，文件不交叉。

**开始前确认**：P2-11 已审查通过并提交（`git log` 记下哈希），`docs/refactor/cards/ACTIVE.md` 已释放 P2-11 的文件；先核对 P2-11 实际落地的能力表、协商入口、协议错误与测试夹具。若 P2-11 尚未提交，停下写进 progress。

**本卡合入后冻结**：`TerminalPTYTransport`、终端有序事件、偏移与代次语义、附着元数据及 Core 所依赖的行为（契约 §2「2b-1a 派发前补定 · 接口冻结范围」）。交付标准：**2b-1b 与 2b-2 只消费本卡冻结的接口，就能完整实现恢复、存档、控制权与输入保护，无需回头改 Connection，也无需猜测任何连接状态。**

## 执行方说明
- **工作目录是独立 worktree `/Users/y/data/ios/sshmon-wt/p2-02b1a`（分支 `refactor/p2-02b1a`，基于 P2-11 已提交的 HEAD）**，所有改动、构建、门禁都在这里进行，不要进入主工作区 `/Users/y/data/ios/sshmon`（P2-04 正在那里改 SwiftTerm）。P2-11 已提交（5f0f9dc…0aacec2），ACTIVE 已释放。
- 不 commit、不 push，不改其他卡的文件和状态。构建目录 `.build/p2-02b1a*`。真实 socket、`./scripts/test-all.sh` 在沙箱外运行；不设外部 netd 夹具目录。
- 契约缺口（输入安全、真实偏移、shell 代次、恢复状态、控制权、存档权限、wire 格式）写进 progress「质询」并**暂停对应项**，继续无依赖部分；未经 Claude 裁定不得自行扩展公共契约。

## 先读
1. 契约 `docs/refactor/cards/P2-00-interface.md`：§1 规则 3（分层预算）与规则 5（屏障、唯一偏移修正）、**§2 全部（含「2b-1a 派发前补定」，本卡依据）**、§6.2（存档权限）、§8.1「回放终点」、§8.3、§8.4。
2. `docs/refactor/cards/P2-11-interface.md` A.5–A.8。
3. `mesh/conn/WIRE.md` PTY 控制帧一节；`mesh/frame/cursor.go`（`OutputCursor`，Swift 规则须与它一致）；`mesh/ptyhost/{route,pump,attach,attach_leg,attach_input,arbitration}.go`。
4. 审查记录：`docs/refactor/dispatch/P2-02b1a-review-codex.last.md`（逐条说明了现状与证据）。

## 唯一行为矩阵（保留现有 `AirTTYTerminalAttachment.Phase`、`run()` 与 `LinkEdges`；不新建恢复协调器、连接状态枚举或重试调度器）

| 当前阶段 | 结果 | 唯一行为 |
| --- | --- | --- |
| 首次 `.restore` | `sessionNotFound` | `ended(sessionNotFound)`，不新开、不二次认证 |
| 首次 `.restore` | `daemonUnavailable` | 等待恢复，继续原 restore（仍属首次打开） |
| 已成功附着 | `daemonUnavailable` | 等待恢复，用 L2 已交付偏移续接 |
| 运行中续接 | `sessionNotFound` | 新开一次，`replacedSession == true`，旧输入丢弃（Q44/Q46） |
| SSHCore 原流断线 | SSE reconnecting | `reconnecting`，不重新 `openPTY` |
| SSHCore 原流恢复 | SSE connected | `reconnected`，不重发 `attached` |
| 任意阶段 | `upgradeRequired` | 原样终结（含等待 `.up` 的附着），停止自动重试 |
| 任意阶段 | 主机身份或认证不可重试错误 | 终结，禁止自动新开 |

首次意图只在第一次成功附着前有效；之后的断线一律走 Q44/Q46。

## 子任务与文件归属（swarm）

| Agent | 职责 | 文件 |
| --- | --- | --- |
| 主 agent | **先**把共享声明（`AirTTYTerminalEvent` 新分支、`AirTTYTerminalOutput`、`AirTTYAttachAccessScope`、控制状态）从 `AirTTYTerminalAttachment.swift` 抽到独立文件并冻结，之后该原文件交 S2 独占；契约 golden、`.reconnected` 的机械同步、集成、门禁、结果 | 新共享声明文件、`ConnectionWireTypes.swift`、`PTYControlWireTypes.swift`、`Terminal/TerminalPTYTransport.swift`、`Terminal/TerminalSignal.swift`（`TerminalLinkSignal.reconnected`）、`Terminal/ActivityDetector+Plugin.swift` 与 `Terminal/TerminalSessionPlugin.swift`（仅穷尽 switch 补分支）、`mesh/conn/WIRE.md`、`mesh/conn/testdata/contract/**`（新增 p2 golden：`pty.control.outputGeneration.json`、`pty.control.ackShellGeneration.json`、`pty.control.replayBoundary.json`；更新 `p2/pty.control.shellReplaced.json`、`p2/pty.control.session.replay.json`、根目录 `pty-session-control.json`、`p2-11/hello.response.json`、`p2-11/hello.response.degraded.json`、`p2-11/peer.hello.response.json`）、`mesh/conn/pty_contract_test.go`、`ConnectionGoldenRoundTripTests.swift`、`ConnectionContractTestHelpers.swift`、`ConnectionUnknownFieldTests.swift`、`docs/refactor/cards/P2-02.{progress,result}.md`「2b-1a」、`docs/refactor/phase-2-evidence/p2-02b1a-*` |
| G · Go 回放与代次 | `replayUntil`、`replayBoundary`（含显式 0 与当前代次）、ptyhost 按生产代次入环与有序交接、带内 `outputGeneration`、宿主输入代次校验与 `ackShellGeneration`、初始控制状态进 `session`/`replayBoundary`、`accessScope` 从已鉴权 `Caller` 经开流响应传出、重新附着清除旧 `skip`、能力登记 | `mesh/conn/wire_stream.go`、`mesh/conn/wire_pty.go`、`mesh/proto/{models,stream_open,control_protocol}.go`、`mesh/connsvc/{stream_pty,stream_pty_hosted,stream_pty_peer,stream_pty_reconnect,stream_pty_ssh_open,peer_control}.go` 及测试（含 `stream_pty_{ssh,openssh,restore,peer_migration,peer,generation}_test.go`、`stream_regression_test.go`、`peer_control_test.go`）、`mesh/ptyhost/{session,ring,route,pump,attach,attach_leg,attach_input,arbitration,create}.go` 及测试（仅限代次记录、有序交接、输入代次校验、控制状态与身份输出；回放算法本身不改）、`mesh/frame/cursor.go`（仅清除旧链路 skip） |
| S1 · Swift 读帧与切分 | `AirTTYPTYActivity` 唯一偏移修正与多点切分（合成结束、回放终点、`outputGeneration` 边界，单段 ≤ 64 KiB）、`replayEnded` 规则、`inputDropped` 进有序序列（`PTYHandle.inputEvents` 的 P1 契约保留）、收到 `shellReplaced` 完成 Q40 处置后发 `ackShellGeneration`、控制状态与 `controlDenied` 顺序、`ConnectionClient` 拆分「接管 handle」与「放行补发」；`AirTTYClientPTY` 唯一读帧路径进 L1；扩展内部 `AirTTYPTYHandshake` 提供不可变首部元数据与有序事件流；`AirTTYControlProtocol.swift` 能力基线登记 `pty.replayUntil` | `AirTTYPTYActivity.swift`、`AirTTYClientPTY.swift`、`AirTTYControlProtocol.swift`、`ConnectionClient.swift`（仅握手元数据校验与输入交接）、`ConnectionService.swift`（`PTYHandle.output` 改为同一 L1 的惰性字节投影，与有序流互斥消费）；对应测试 `ConnectionPTYSessionsTests.swift`、`ConnectionPTYInputTests.swift`、`ConnectionPTYProtocolTests.swift`、新增 `ConnectionPTYReplayBoundaryTests.swift` |
| S2 · Swift 附着与有界交付 | `AirTTYStreamBuffer` 多生产者与按字节计费；`AirTTYTerminalAttachment`（`start(_:)`、行为矩阵、`reconnecting`/`reconnected` 派生、附着交接顺序、L2 已交付偏移续接、关闭语义、`accessScope`）；SSE 派生状态有界合并；删除按 `AirTTYClientPTY` 具体类型分叉的输出路径 | `AirTTYStreamFrame.swift`、`AirTTYTerminalAttachment.swift`（主 agent 抽出共享声明后独占，可按职责拆新文件）、`ConnectionEventStore.swift`（仅 `session()` 订阅交付改为有界最新状态）、`Testing/{FakeTerminalPTYTransport,FakePTYHandle,FakeConnectionService}.swift`（可按职责拆分）；测试 `AirTTYTerminalAttachmentTests.swift`、`Terminal/TerminalOutputBackpressureTests.swift`、`Terminal/FakeTerminalPTYTransportTests.swift`、新增 `ConnectionPTYBackpressureTests.swift` |
| T · 测试夹具与回归 | `ConnectionSocketScript`（读完请求立即记录、响应完成另设屏障、分批写帧、主动注入 EOF、脚本错误传播给测试、删除 `connectionTestEventually` 轮询并迁移全部调用方）；握手夹具迁移 | `ConnectionSocketScript.swift`、`ConnectionEventSocketTests.swift`、`ConnectionClientSocketTests.swift`、`ConnectionControlNegotiationTests.swift`（可拆分）、`SSHMonSSHMacTests/MeshCoreTests+DaemonIPC.swift` 握手夹具、`App/Tests/SSHMonAppTests/AirTTYTerminalConnectionTests.swift` 续接偏移夹具 |

- App 生产代码只允许 `App/macOS/Terminal/Session/TerminalConnectionDriver.swift`、`App/iOS/MobileTerminalSessionController.swift` 的机械适配（主 agent 负责）：macOS 用 `.new`；iOS 有持久化记录用 `.restore`，无记录用 `.new`。新增分支逐个显式处理（可显式忽略并注明「P2-05/06 接入」），不得用笼统 `default`；**新增的可忽略事件不得触发同步 flush、重置终端、重建视图、强制滚到底或重复 shell 启动**。逐处列进结果。
- 不得修改：`Packages/SSHMonKit/Sources/SSHMonCore/Terminal/` 中除上表主 agent 列出的四个文件外的文件、`Packages/SwiftTerm/**`（P2-04 占用）、契约。
- 允许为单一职责新增文件；结果列出实际文件清单与每项理由。

## 要点（细节以契约 §2 为准）
1. **Go**：`PTYSessionControlMessage` 增加 `ReplayUntil`、`Control`，开流响应增加 `accessScope`；本机、OpenSSH、SSHCore 托管取 `StreamOpenResponse.CurrentOffset`；对端初次打开取对端响应，保证 `replayFrom ≤ replayUntil`；对端流内重新附着按 `overflow_reset? → replayBoundary → route → 数据` 发送。`pty.replayUntil` 与 `pty.outputGeneration`（含 `ackShellGeneration`）两项能力登记进 `proto.ControlCapabilities()`、`AirTTYProtocolHandshake.baseline` 与 `openPeerControl` 的 `PEER_PTY` 必需集合（`PEER_PTY_CTRL` 保留原要求）。
2. **P2-11 衔接**：session 与 replayBoundary 帧继续用该 wire 的 `negotiator.capabilities(for:)` 校验；已协商但缺字段、值非法、旧实例控制帧按非重试协议错误；缺能力返回 `upgradeRequired`，不猜、不补默认值。Attachment 不发 hello、不持有能力缓存、不调用 `renegotiate()`。
3. **代次**：输出段代次只按宿主带内 `outputGeneration` 定界，绝不按 `shellReplaced` 到达时间猜；ptyhost 按生产代次入环、新代次第一个字节入环时记录边界、旧 leg 已读字节先入环；当前可写代次只用于输入安全，宿主在收到附着的 `ackShellGeneration` 前丢弃该附着输入并发 `inputDropped`。
4. **有序与背压**：唯一读帧路径；输出事件单段 ≤ 64 KiB、控制事件按编码字节计费；`inputDropped` 映射为恰好一次 `.input(.discarded)`；`AirTTYStreamBuffer` 唯一实现（多生产者、原子预留、不覆盖 continuation、不为每事件建等待任务）；L1 256 事件且 ≤ 1 MiB、L2 16 事件且 ≤ 256 KiB（契约 §1 规则 3）。
5. **删除**：attachment 的 `initialResume` 与构造参数 `resume`、无参 `start()`、旧 `output(Data)` 事件、attachment 的裸 Data 回退分支、`open()` 中无条件捕获 `sessionNotFound` 新开的旧路径。逐个列出。

## 测试与验收（真实 socket，确定性同步）
测试通过真实 `socketpair` 驱动生产 `ConnectionClient → AirTTYClientPTY → AirTTYTerminalAttachment`。在 `AirTTYStreamBuffer` 与生产读帧路径设测试可观察的容量等待、入队、出队、读取开始与完成计数（必要时仅测试可用的观测入口），**不得实现测试专用替代队列**。禁止 sleep、轮询、`Task.yield` 循环、用固定等待窗口证明「未发生」；deadline 只作失败保护，超时须解除阻塞并等测试任务退出。

1. **旧断言迁移**：保留所有未被契约明确取代的成功、失败、输入排队、顺序与恢复断言；被取代的（`AirTTYTerminalAttachmentTests.swift:26–42`、`51–75`、`225–234`，`AirTTYTerminalConnectionTests.swift:361–371`）逐项迁移，结果列旧行为、新行为与契约依据。
2. **冷恢复**：`.restore` 遇 `sessionNotFound` 只请求一次、只一次 `ended(sessionNotFound)`、无新 shell、无第二次认证；运行中遇同一错误仍按 Q44/Q46 新开并丢弃旧输入。
3. **偏移**：预期值由真实交付的带偏移输出建立；至少一例让 `detach()` 返回的接收偏移大于 L2 已交付偏移，断言续接不越过未交付输出；`streamGap` 后立即断线不重复报告缺口；`ConnectionPTYSessionsTests.swift:90–115` 增加 `streamGap` 断言。不得改预期值或让 fake 直接返回目标值。
4. **回放与合成**：回放跨帧、帧跨越回放终点、帧恰好结束在终点、空回放（含连续空回放）、零偏移 `replayBoundary`、旧回放中途被新边界取代、恢复序列跨两帧、与真实输出同帧、恢复中途无缺口换链（旧 skip 被清除）、重复 `overflow_reset`、边界倒退与 UInt64 溢出（协议错误）。断言合成段偏移区间为空、真实偏移连续无重叠、`replayEnded` 次数。
5. **代次**：Go 侧在「旧 leg Read 完成、入环前」暂停并触发换 shell，证明旧字节仍标旧代次；旧输出积压后换 shell、离线期间换 shell 再附着、同偏移连续换 shell、换 shell 后尚无新输出、环裁剪掉早期边界后附着、`outputGeneration` 倒退（协议错误）、ptyhost 重启；逐段验证偏移与代次。输入安全：换代通知被输出背压延迟时旧输入同时到达，宿主丢弃并发 `inputDropped`，旧输入未进入新 shell；`ackShellGeneration` 之后输入恢复。
6. **同流恢复**：同流恢复、同流换 shell、SSE 先到与控制帧先到、旧 handle 迟到、手动重连失败后继续输出、连续两次断线恢复；不得用 `.attached` 模拟。
7. **控制权与交接**：单附着、多附着、exclusive 与 shared 两种旁观者、旁观者换链、控制权移交、拒绝、回放中角色变化；交接顺序为旧附着事件结束与旧输入归属判定 → 新 `attached` → `controlChanged` → 补发；角色未知或新角色无权写入时不补发（丢弃并提示一次）；旁观者 `close()` 被拒时一次 `controlDenied`、附着保持。`accessScope` 覆盖 owner、guest、nil 三种。
8. **背压**：极小事件、32 KiB 常规数据、1 MiB 最大帧、跨回放终点帧、纯控制事件洪峰；用屏障证明 L2 满后不再从 L1 取、L1 满后不再启动下一次读帧（区分已发起的在途读取与新读取）；恢复后逐字节比对输出、逐事件比对控制顺序、偏移、代次与终态；各层最大事件数与字节数写进证据。
9. **关闭**：满队列下自然 exit、结构化 error、裸 EOF、主动 close、detach、取消、消费者提前退出、重复关闭、1 MiB 帧在 L2 256 KiB 预算下按 ≤ 64 KiB 切分交付不卡死；断言终态次数、资源释放、宿主是否保留及数据保证。
10. **不重复认证**：不得关闭 interactive 规避必要认证；需要重新认证时合法新挑战恰好呈现一次。首次打开保留调用方 `requestContext`，自动恢复用 `.background`，用户重连用 `.foreground`，同一 owner；真实 socket 脚本交错模拟 SSE snapshot 重放、相同 prompt 再次出现、恢复与手动重连同时发生、认证取消、认证失败、旧 epoch 迟到；分别统计 hello、ticket、101、prompt 身份、用户可见提示、respond 次数。同一 `(epoch, promptID)` 不重复呈现或自动回答；取消与不可重试失败不新开、不重试；无须认证的续接不产生认证请求；排队输入永不用于回答认证。
11. **golden**：新增 3 项（`outputGeneration`、`ackShellGeneration`、`replayBoundary`），总数 114→117、非空 100→103、`p2/` 11→14，根目录 76、null 14、`p2-11/` 10 不变；Go 与 Swift 同时验证文件集合、类型分派、必填字段与语义往返，不放宽已有数量断言；负例只破坏目标字段。

命令：
- `cd mesh && go vet ./... && go test -count=1 ./... && go test -race -count=1 ./connsvc/... ./conn/... ./ptyhost/... ./frame/...`
- `swift test --disable-sandbox --package-path Packages/SSHMonKit --scratch-path .build/p2-02b1a-spm`
- TSan：`swift test --disable-sandbox --sanitize=thread --package-path Packages/SSHMonKit --scratch-path .build/p2-02b1a-tsan --filter 'AirTTYTerminalAttachment|ConnectionPTY|ConnectionClientSocket|ConnectionControlNegotiation|ConnectionEventBackoff|ConnectionStreamTermination|TerminalOutputBackpressure|FakeTerminalPTYTransport'`（记录实际命中的测试名与数量，未命中视为失败）
- `./scripts/check-unwired-hooks.sh`
- `./scripts/test-all.sh` 结论 **PASS**（PARTIAL、NOT-ACCEPTANCE、跳过必跑用例均不通过）；记录 summary 路径、源码版本与工作区差异（P2-04 并行改 SwiftTerm，区分本卡失败与并行变动）。direct 通过后补跑 `--track mas`。

## 硬性要求
- Swift 6 严格并发；单文件 ≤ 500 行，按职责拆分，禁止 `+Part2` 式机械拆分。
- 不得轮询、sleep 等待、用 `try?` 吞掉决定结局的错误（不要求清理既有 `try?`，但 `AirTTYTerminalAttachment.swift:113–120` 写入与 resize 错误的 Q41/Q46 读端终态约定要有测试）；不新增依赖。
- 不新增第二个有界队列、第二处偏移累计、第二个重连循环、第二条 SSE、第二套握手状态。

## 用户体验边界
本卡保证的是体验所需的传输条件：事件完整、有序、有界，状态可信。「不空白、不跳动」由 1b（解析、回放副作用隔离、存档恢复）、2b-2（输入角色与提示）、P2-05/06（平台恢复表现）、P2-07/08（滚动与端到端）验收；「不重复认证」本卡第 10 项直接验收。未完成平台验证前不得宣称用户体验已通过。

## 结果（写进 `P2-02.result.md` 的「2b-1a」）
1. 新增与修改的类型、帧、golden（各注明契约小节）；删除的符号逐个列出。
2. 各层预算实测（最大事件数、字节数）与背压测试输出摘要。
3. 测试命令与输出摘要（含 TSan 命中清单、test-all summary 路径、真实进程必跑用例名称与结果、MAS 轨道）。
4. App 两个文件的逐处改动清单。
5. 交给 2b-1b：事件序列保证（顺序、`replayEnded` 次数、合成段偏移、代次定界、续接偏移口径、`accessScope` 来源）；交给 2b-2：`controlChanged`/`controlDenied`/`.input(.discarded)` 的来源与时序。
6. 每个子 agent 改了哪些文件；质询与未完成项。
