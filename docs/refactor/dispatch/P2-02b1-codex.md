你是 Codex，执行 AirTTY 重构任务 **P2-02b-1：`TerminalSessionCore` 本体、端到端背压与偏移事件、存档接线**（P2-02b 拆分的第一张，第二张 2b-2 在本卡合入后派发）。2a（插件、分屏树、外观、存档库、输出合并器背压）已提交为 702b0c8；P2-03（SwiftTerm 解析线程、短锁、渲染拷贝、存档编码）已提交为 4e207a4；P2-01（netd 托管与会话列表）已提交。

**执行方说明**
- HEAD 为本卡的派发提交。不要 commit。
- 允许修改：
  - `Packages/SSHMonKit/Sources/SSHMonCore/Terminal/**`（新文件为主；2a 的公开 API 只可按本卡要求扩展）；
  - `Packages/SSHMonKit/Sources/SSHMonCore/Connection/AirTTYTerminalAttachment.swift` 及新建的 `AirTTYTerminalEventChannel.swift`（只为第 2 项）；
  - `Packages/SSHMonKit/Sources/SSHMonCore/Testing/FakeTerminalPTYTransport.swift`；
  - `Packages/SSHMonKit/Package.swift`：`SSHMonCore` 依赖本地 `Packages/SwiftTerm`（契约 T3）；
  - `Packages/SwiftTerm/**`：只限第 3 项的 `resetParserState()`；
  - `Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/**`、SwiftTerm 对应测试；
  - `docs/refactor/cards/P2-02.progress.md`、`P2-02.result.md` 的「2b-1」一节、`docs/refactor/phase-2-evidence/p2-02b1-*`。
- **不得修改** `App/**`（迁移是 P2-05/P2-06 的事）和契约。唯一例外见第 2 项：App 中两处 `for await event in attachment.events` 因 `output` 负载变化所需的机械修改。契约有疑问写进 progress 的「质询」，按最合理的方式继续。
- 构建目录用 `.build/p2-02b1*`。

## 先读
1. 契约 `docs/refactor/cards/P2-00-interface.md`：§1（三线程与规则 1–5）、§2（含输出事件偏移与回放标记）、§3（含控制权、回放与缺口约束）、**§3.1（补充类型，本卡前新增）**、§4、§5.1、§6（含四种动作、归属、容量）、§8.1、§8.3（shell 代次、`inputDropped`）。
2. `docs/refactor/cards/P2-03.result.md` 的「给 P2-02b 与 P2-04 的交接」——解析驱动、DEC 2026 定时、事件映射表、`readContent` 边界都按它做。
3. `docs/refactor/cards/P2-02.result.md` 的「交给 2b」与 `P2-02.review.md`。

## 1 · `TerminalSessionCore`（契约 §3、§3.1）
- 公共 API 与 `TerminalSessionState` 全部字段按契约，补齐 2a 留下的 `link`、`restoreGap`、`bellCount`、`scroll`、`pendingInputBytes`。
- **解析执行器**：每个会话一个专用串行 `DispatchQueue`。`TerminalStateGuard` 会在锁外 `DispatchGroup.wait()`，**不得**在 Swift 并发协作线程池或主线程上调用 guard 的解析接口。
- 字节路径唯一：transport → `TerminalOutputCoalescer`（异步接口：`waitForCapacity` / `enqueueWithBackpressure`）→ 解析队列 `feed(_:budget:)` 分片。批次处理器在本批解析完成后才返回。
- 每片后 `drainEvents()`，按 P2-03 映射表处理：信号交给插件；`.send` 按序写回 transport；剪贴板、通知、尺寸变化由 Core 交平台（以回调或状态暴露，平台接线在 P2-05/06）。
- 插件在解析队列上两片之间运行，统一按 `screenProbeInterval` 节流（最多 4 Hz），`probeTick` 由一次性定时器驱动，**输出停止后的尾帧与迟滞到期也要投递**，不得轮询。读屏器用 `readContent` 借出、单次调用有效。
- 状态回主线程：插件输出合并后一次性发布到 `@MainActor` 的 `state`；同一帧内多次变化只发布一次。
- 输入：本卡 `send(_:)` 支持 `.bytes` 原样写入与 `.text`（UTF-8，`paste` 按 bracketed paste 模式包裹）；`.key` 的按模式编码由 2b-2 提供，本卡对 `.key` 先不实现公开入口（不得留空壳按钮或 TODO 分支，接口在 2b-2 一并加）。写入 transport；`TerminalInputKind` 信号同步交给插件。`pendingInputBytes` 由 transport 的 `AirTTYPTYInputEvent` 映射，**Core 自己不排队**。
- 回放与缺口（契约 §1 规则 5、§3）：`isReplay` 的输出照常上屏，但不回写 `.send` 应答、不处理 OSC 52、不发通知、不累加响铃、插件不发审批或配额提示。`streamGap` 先等之前的字节解析完，再 `resetParserState()`，置 `restoreGap`。`parsedOffset` 只按实际解析的字节推进，存档和续接都用它。
- 视口：`scroll`、`select` 在主线程直接调 guard 的视口接口。`selectedText`、`search`、`screenText` 在解析队列两片之间用 `readContent` 执行，搜索命中上限 10,000，经 `setSearchHighlights` 发布。
- `renderSource` 为 `nonisolated`，直接返回 `TerminalRenderSource(state:)`。

## 2 · 端到端背压（契约 §1 规则 3、§3.1）
- 新建 `AirTTYTerminalEventChannel`：有界单消费者 `AsyncSequence`，容量 16 个事件；生产方 `send` 在满时挂起，消费方取走后恢复；不丢事件，保持顺序；迭代器 `next()` 不抛错，使 App 现有 `for await` 不改即可编译。终止时唤醒双方。
- `AirTTYTerminalAttachment.events` 改用它；`forwardOutput` 每读一块 `PTYHandle.output` 都 `await` 投递，消费方不取就不再读 handle。`TerminalPTYTransport` 协议与 `FakeTerminalPTYTransport` 同步修改。
- 同一次改造中，按契约 §2 把输出事件换成 `AirTTYTerminalOutput`（偏移范围 + `isReplay`），新增 `streamGap`、`replayEnded`、`controlChanged`、`inputDropped`。偏移、`replayFrom`、`overflow_reset` 的换算只在 attachment 里做一次（复用 `AirTTYPTYActivity` 现有的偏移修正，不另写一份）。App 中两处 `for await` 若因 `output` 负载类型变化需改，只做取 `.bytes` 的机械修改并逐条列出（这是本卡唯一允许的 App 改动）。
- 测试：消费方停止时，attachment 不再从假 handle 读取；在途字节（channel + coalescer）不超过 2 MiB + 16 个块。

## 3 · SwiftTerm 补充（契约 §3.1，只此一项）
- `TerminalStateGuard.resetParserState()`：丢弃未完成的 CSI、OSC、DCS、APC 与半截 UTF-8，不动画面与模式；测试半截序列遇缺口后，后续字节解析正确。

## 4 · 存档接线（契约 §6.1–§6.3）
- `TerminalCheckpoint` 元数据增加 `shellGeneration`、`accountID`、`hostNodeID`（2a 的格式版本号随之递增，旧文件直接丢弃）；`streamOffset` 写已完成解析的偏移。
- 四种动作按契约 §6.2 的表：`detach()` 写最终存档；`close()` 后标签页仍在时保留、关闭标签页时删除；`forget(terminating:)` 立即删除。
- 通过共享附着到别人机器的会话不存档。恢复前校验 `accountID`，不符不恢复；`TerminalCheckpointStore` 增加 `removeAll(accountID:)`、总量 256 MiB 按最久未写入淘汰、初始化时清理遗留临时文件。
- 写入时机：输出停止 2 s；持续输出每 30 s；`detach()`；`saveCheckpoint()`（平台在后台/退出时调用）。在同一解析边界取 `serializeState()` 与已解析的 `streamOffset`，压缩与写盘在后台，失败记录错误码，不影响会话。
- `restoring:`：启动 transport 之前 `restoreState`，`link = .restored(checkpointDate:)`；续接用 `resume = {ptySessionId, resumeOffset: streamOffset}`；`replayFrom > streamOffset` 时 `resetParserState()` 并置 `restoreGap`；宿主 `shellGeneration` 与存档不同时保留画面、给一次「已建立新终端」提示；会话已不存在时保留画面、`link = .ended`。
- `restoreState` 抛错（版本不符、损坏）时丢弃存档，按新会话启动，不崩溃。

## 5 · 测试与验收
以 `FakeTerminalPTYTransport` + 真实 SwiftTerm 为主：
- 输出上屏、插件状态（标题、目录、活动、审批、配额）、OSC 133、备用屏、DEC 2026 超时后取帧、`.send` 应答回写、`shellReplaced` 与重连信号、`pendingInputBytes`。
- 存档：2 s / 30 s / detach 时机（注入时钟，不得 sleep）；恢复后画面一致；`replayFrom` 缺口；会话不存在；存档损坏。
- 恢复鲁棒性：**连续两次恢复**偏移与画面正确；**回放缓冲溢出（`overflow_reset`）后再强退**再恢复，偏移正确、缺口有提示；**半截控制序列遇缺口**后解析正确；**回放期间不回写应答**、不触发剪贴板与通知；shell 代次不同时给提示。
- 归属与保留：切换账号后不显示旧存档；`removeAll(accountID:)`；共享附着的会话不落盘；四种动作的存档结果；容量淘汰；遗留临时文件被清理。
- **主线程不阻塞（阶段 2 硬指标的提前证据）**：50 MiB 真实日志经假传输灌入，主线程心跳最大间隔 ≤ 100 ms，吞吐 ≥ 3.42 MiB/s；记录到 `docs/refactor/phase-2-evidence/p2-02b1-throughput.txt`（release 构建）。
- TSan：Core 测试中并发相关的子集。
- 命令：
  - `swift test --disable-sandbox --package-path Packages/SSHMonKit --scratch-path .build/p2-02b1-spm`
  - `swift test --disable-sandbox --package-path Packages/SwiftTerm --scratch-path .build/p2-02b1-swiftterm`
  - `./scripts/check-unwired-hooks.sh`
  - `./scripts/test-all.sh`（P2-01 返工后自动从源码构建 netd 夹具；证明 App 未受影响）

## 硬性要求
- Swift 6 严格并发；每个 Swift 文件不超过 500 行，按职责拆分，禁止 `+Part2` 式机械拆分。
- 不得轮询，不得用 `sleep` 等待，不得用 `try?` 吞掉决定结局的错误。不新增依赖，不 commit。
- 不在 Core 里新增第二份输入排队、第二个重连循环或第二条字节路径。

## 结果（写进 `P2-02.result.md` 的「2b-1」）
1. 新增与修改的类型，各注明契约小节。
2. 线程与锁的走向：哪段代码在哪个队列、持什么锁。
3. 测试命令与输出摘要、吞吐与主线程心跳实测。
4. 交给 P2-04/P2-05/P2-06 的清单：coalescer 同步路径、App 中待删的同类实现、平台需接的回调（剪贴板、通知、尺寸、`saveCheckpoint`、`forget`、退出账号时 `removeAll`）。`FakePTYSessionService` 已由 P2-01 返工移到 `Testing/`。
5. 质询与未完成项。

6. 给 2b-2 的交接：`send` 入口、事件映射处如何接入按键编码、`.progress`、控制权。
