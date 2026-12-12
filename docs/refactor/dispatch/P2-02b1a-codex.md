你是 Codex，执行 AirTTY 重构任务 **P2-02b-1a：连接层有序事件、回放边界与分层背压**（P2-02b 拆分的第一张；之后是 2b-1b Core 本体与存档、2b-2 按键与控制权）。2a 已提交 702b0c8，P2-03 已提交 4e207a4，P2-01 已提交 a22fe89…6d8c2d7，P2-11（协议版本与能力握手）已提交。本卡合入后 **Connection 接口冻结**，2b-1b 只消费它。

**执行方说明**
- HEAD 为本卡的派发提交。不要 commit。
- 允许修改：
  - Go：`mesh/conn/wire_stream.go`、`mesh/conn/WIRE.md`、`mesh/conn/testdata/contract/p2/**`、`mesh/conn/pty_contract_test.go`；`mesh/proto/` 中 PTY 控制类型常量（`replayBoundary`）；`mesh/connsvc/stream_pty.go`（`writePTYStart`）、`stream_pty_hosted.go`、`stream_pty_peer.go` 及其测试；只为取值需要时读 `mesh/ptyhost/**`，**不改 ptyhost 的回放算法**；能力表登记处（P2-11 新增的位置）只加 `pty.replayUntil` 一项。
  - Swift `Packages/SSHMonKit/Sources/SSHMonCore/Connection/`：`AirTTYClientPTY.swift`、`AirTTYPTYActivity.swift`、`AirTTYTerminalAttachment.swift`、`AirTTYStreamFrame.swift`（`AirTTYStreamBuffer` 按字节计费）、`ConnectionWireTypes.swift`、`PTYControlWireTypes.swift`、`ConnectionService.swift`（仅 `PTYHandle` 为交付带属性输出所需的最小改动）。
  - `Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalPTYTransport.swift`、`Packages/SSHMonKit/Sources/SSHMonCore/Testing/FakeTerminalPTYTransport.swift`、`FakePTYHandle.swift`、`FakeConnectionService.swift`（同步新事件与 `start(_:)`）。
  - 测试：`Packages/SSHMonKit/Tests/SSHMonCoreTests/` 下 `AirTTYTerminalAttachmentTests.swift`、`ConnectionPTYSessionsTests.swift`、`ConnectionPTYInputTests.swift`、`ConnectionSocketScript.swift`、`ConnectionClientSocketTests.swift`、`ConnectionGoldenRoundTripTests.swift`、`ConnectionContractTestHelpers.swift`、`ConnectionUnknownFieldTests.swift`、`Terminal/TerminalOutputBackpressureTests.swift`、`Terminal/FakeTerminalPTYTransportTests.swift`；可新增 `ConnectionPTYReplayBoundaryTests.swift`、`ConnectionPTYBackpressureTests.swift`。**保留所有既有的成功、失败、顺序、输入排队与恢复语义断言**，只因事件形状变化做机械迁移。
  - App（唯一允许的 App 改动）：`App/macOS/Terminal/Session/TerminalConnectionDriver.swift`、`App/iOS/MobileTerminalSessionController.swift` 中与事件负载、新增枚举分支、`start(_:)` 签名、构造参数去掉 `resume` 直接相关的机械适配。新增分支逐个显式处理（可显式忽略并注明「P2-05/06 接入」），**不得用笼统的 `default` 吞掉新事件**，不新增 UI，不迁移平台架构。逐处列进结果。
  - `docs/refactor/cards/P2-02.progress.md`、`P2-02.result.md` 的「2b-1a」一节、`docs/refactor/phase-2-evidence/p2-02b1a-*`。
- **不得修改** `Packages/SSHMonKit/Sources/SSHMonCore/Terminal/` 中除 `TerminalPTYTransport.swift` 外的文件、`Packages/SwiftTerm/**`、契约。契约有疑问写进 progress 的「质询」，按最合理的方式继续。
- 构建目录用 `.build/p2-02b1a*`。

## 先读
1. 契约 `docs/refactor/cards/P2-00-interface.md`：§1 规则 3（分层预算表）与规则 5（屏障、唯一偏移修正）、**§2 全部**（输出 `kind`、事件表、`start(_:)`、首次打开与运行中重连、切分规则、`overflow_reset` 顺序、宿主丢弃、连接状态）、§8.1「回放终点」、§8.3、§8.4。凡标「卡片审阅后补，2026-12-12」的都是本卡要落实的。
2. `mesh/conn/WIRE.md` 中 PTY 控制帧一节、`mesh/frame/cursor.go`（`OutputCursor`，Swift 规则须与它一致）。
3. `docs/refactor/dispatch/cards-review-p2-next-codex.last.md` 第五节（阻断 1、2、3、5，应改 8、10）——本卡由这些问题而来。

## 1 · Go：回放终点
- `conn.PTYSessionControlMessage` 增加 `ReplayUntil`；`writePTYStart` 增加参数。本机、OpenSSH、SSHCore 托管路径（`stream_pty_hosted.go`）取 `StreamOpenResponse.CurrentOffset`；对端初次打开取对端响应的 `CurrentOffset`，并保证 `replayFrom ≤ replayUntil`。
- 对端流内重新附着（`stream_pty_peer.go` 的 `resumePeerPTY` 之后）：有缺口先发现有的 `overflow_reset`，再发 `{"type":"replayBoundary","currentOffset":U}`，再转发数据。无缺口时同样发 `replayBoundary`。
- WIRE.md 与 golden（契约 §8.4 列出的三项）；Go 契约测试的文件集断言同步。
- 在 P2-11 的能力表登记 `pty.replayUntil`；对方缺该能力时按 P2-11 的规定处理，不猜边界。
- 测试：本机新建（空回放）、本机续接（有回放、有缺口）、OpenSSH 与 SSHCore 托管各一例、对端初次打开、对端流内重新附着（有缺口与无缺口）——断言帧序列与 `replayFrom`/`replayUntil` 值。

## 2 · Swift：有序事件与切分
- `AirTTYPTYActivity` 是**唯一**的线上偏移修正处：按 `replayUntil` 与剩余 `recoveryBytes` 把每个 data 帧切成至多三段（合成 / 回放 / 实时），产出带 `kind`、真实偏移区间、`shellGeneration` 的 `AirTTYTerminalOutput`；跨回放终点时在两段之间产生 `replayEnded(at:)`；空回放在第一帧之前产生一次 `replayEnded`；`replayBoundary` 再开一段回放。`overflow_reset` 按契约 §2 的顺序产生 `streamGap` 与合成段。
- `AirTTYClientPTY` 读帧处把上述有序结果放进 L1；`route` 控制帧 → `routeChanged`；`presence_update` 等 → `controlChanged(AirTTYPTYControlState)`；`control_denied` → `controlDenied(reason:)`；`shellReplaced` → `shellReplaced(generation:)`。`inputDropped` 仍只经 `.input(.discarded)`，**不另发事件**（P2-01 已实现，补一条「每次宿主丢弃恰好一次提示」的测试）。
- `AirTTYTerminalAttachment`：
  - 构造参数去掉 `resume`；`start(_ intent: AirTTYTerminalOpenIntent)`。`.restore` 首次打开收到 `sessionNotFound` → `ended(error: sessionNotFound)`，**不新开**；附着成功后的断线续接保持 P1 Q44/Q46（会话不存在就新开，`replacedSession == true`）。
  - 运行中续接偏移 = 已交付到 L2 的真实输出末尾偏移。旧 handle 中已计数未交付的字节先交付完，或不计入续接偏移——二选一，在结果中写明并测试。
  - `reconnecting(attempt:retryInSeconds:)` 由现有 `ConnectionEventStore.session(sessionID)` 派生，只取当前附着的 `sessionID`，相同状态去重；不新建 SSE，不新增重连循环。
  - `events` 改为基于 `AirTTYStreamBuffer` 的按需 `AsyncStream`（L2）：消费方不取，attachment 不再从 L1 取。
- `AirTTYStreamBuffer` 增加按字节计费（契约 §1 规则 3：L1 256 事件且 ≤ 1 MiB，L2 16 事件且 ≤ 256 KiB；未满时各允许再收一项）。满通道时 `close`、`detach`、取消、上游错误、消费者提前退出都要唤醒双方，无死锁、不丢、不重复。

## 3 · 测试与验收
- **真实 socket 驱动**（`ConnectionSocketScript` 或真实 netd 夹具），生产 `AirTTYClientPTY` + `AirTTYTerminalAttachment`：
  - 回放边界：回放跨帧、帧跨越回放终点被切开、空回放恰好一次 `replayEnded`、`replayBoundary` 再开一段、回放中出现 `overflow_reset` 且 `baseOffset ≥ replayUntil`；
  - 合成字节：恢复序列跨两帧、与真实输出同帧、恢复中断后再次 `overflow_reset`；断言合成段偏移区间为空、真实偏移连续无重叠；
  - 背压：消费方停止取 `events` 后，依次证明 L2、L1 停止取数、socket 不再读；记录各层最大事件数与字节数（写进证据）；恢复后逐字节比对完整输出；
  - 续接：运行中断线续接偏移正确、已接收未交付的字节不丢不重；`.restore` 遇 `sessionNotFound` 结束、运行中遇 `sessionNotFound` 新开（两条测试分开，断言 `openPTY` 次数与 `resume` 参数）。
- 契约：新增 golden 的 Go 与 Swift 往返；Swift 的总数与分类断言同步。
- 命令（`./scripts/test-all.sh` 为 P2-10 升级后的门禁）：
  - `cd mesh && go vet ./... && go test -count=1 ./... && go test -race -count=1 ./connsvc/... ./conn/... ./ptyhost/...`
  - `swift test --disable-sandbox --package-path Packages/SSHMonKit --scratch-path .build/p2-02b1a-spm`
  - TSan：`swift test --disable-sandbox --sanitize=thread --package-path Packages/SSHMonKit --scratch-path .build/p2-02b1a-tsan --filter 'AirTTYTerminalAttachment|ConnectionPTY'`
  - `./scripts/check-unwired-hooks.sh`
  - `./scripts/test-all.sh`（真实 netd 必跑用例须实际执行并通过）

## 硬性要求
- Swift 6 严格并发；每个 Swift 文件不超过 500 行，按职责拆分，禁止 `+Part2` 式机械拆分。
- 不得轮询，不得用 `sleep` 等待，不得用 `try?` 吞掉决定结局的错误。不新增依赖，不 commit。
- 不新增第二个有界队列实现、第二处偏移累计、第二个重连循环或第二条 SSE。

## 结果（写进 `P2-02.result.md` 的「2b-1a」）
1. 新增与修改的类型、帧、golden，各注明契约小节；删除的符号（例如 attachment 的 `initialResume`、旧 `output(Data)`）。
2. 各层预算实测（最大事件数、字节数）与背压测试输出摘要。
3. 测试命令与输出摘要（含 TSan、test-all summary 路径）。
4. App 两个文件的逐处改动清单。
5. 交给 2b-1b 的接口说明：事件序列的保证（顺序、`replayEnded` 次数、合成段偏移规则、续接偏移口径）；交给 2b-2：`controlChanged`/`controlDenied`/`.input(.discarded)` 的来源。
6. 质询与未完成项。
