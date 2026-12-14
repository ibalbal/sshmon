你是 Codex，执行 AirTTY 重构任务 **P2-02b-1b：`TerminalSessionCore` 本体、存档与冷恢复**（P2-02b 拆分的第二张；P2-02b-1a 已提交并冻结了 Connection 接口；之后是 2b-2 按键与控制权）。2a 已提交 702b0c8，P2-03 已提交 4e207a4。

**执行方说明**
- HEAD 为本卡的派发提交。不要 commit。
- 允许修改：
  - `Packages/SSHMonKit/Sources/SSHMonCore/Terminal/**`（2a 的公开 API 只按契约扩展）；
  - `Packages/SSHMonKit/Sources/SSHMonCore/Testing/FakeTerminalPTYTransport.swift`（只为测试脚本需要，不改 2b-1a 冻结的事件语义）；
  - `Packages/SSHMonKit/Package.swift`：`SSHMonCore` 依赖本地 `Packages/SwiftTerm`（契约 T3），以及测试或基准目标；
  - `Packages/SwiftTerm/**`：**只限**契约 §3.1 的 `resetParserState()` 与 `selectionSnapshot()` 两个接口及其测试；两个接口复用 P2-04 交接的解析事务与只读视口锁（选区查询不产生渲染通知；缺口重置不清屏、不重置视口或已提交终端模式），放在**独立的扩展文件**（如 `ST/Concurrency/TerminalStateGuard+Session.swift`），不改 P2-04 名下的 `TerminalStateGuard.swift`、`TerminalViewport.swift`、`TerminalRenderSource.swift`；
  - `Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/**`；可新增 release 可编译的基准测试目标或测试专用输入源（放在测试/基准目标内）；
  - `docs/refactor/cards/P2-02.progress.md`、`P2-02.result.md` 的「2b-1b」一节、`docs/refactor/phase-2-evidence/p2-02b1b-*`。
- **不得修改** `Packages/SSHMonKit/Sources/SSHMonCore/Connection/**`（接口已由 2b-1a 冻结；发现缺口写进「质询」并停在该项，不要自行改）、`App/**`、契约。
- 构建目录用 `.build/p2-02b1b*`。

## 先读
1. 契约 `docs/refactor/cards/P2-00-interface.md`：§1（三线程、规则 1–5，含 L3 与解析屏障）、§2（事件表，只读）、§3（控制权一条除外，由 2b-2 做）、§3.1（coalescer 段属性、`resetParserState` 范围、选区）、§4、§5.1、§6 全部（格式版本 2、上下文、迟到写入失效、显示保护、容量、四种动作、冷恢复流程）。
2. `docs/refactor/cards/P2-02.result.md` 的「2b-1a」交接；`P2-03.result.md` 的「给 P2-02b 与 P2-04 的交接」（解析驱动、DEC 2026 定时、事件映射表、`readContent` 边界）。
3. `docs/refactor/dispatch/cards-review-p2-next-codex.last.md` 第五节（阻断 4、5、6，应改 9、11）。

## 1 · `TerminalSessionCore`（契约 §3、§3.1）
- 公共 API 与 `TerminalSessionState` 按契约，`controlRole`、`inputNotice` 的映射与旁观限制留给 2b-2（字段先存在，保持默认值，不留空壳按钮或 TODO 分支）。`send(_:)` 本卡支持 `.bytes` 与 `.text`（`paste` 按 bracketed paste 模式包裹）；`.key` 由 2b-2 提供，本卡不暴露未实现的入口。
- **解析执行器**：每会话一个专用串行 `DispatchQueue`。`TerminalStateGuard` 会在锁外 `DispatchGroup.wait()`，**不得**在 Swift 并发协作线程池或主线程上调用 guard 的解析接口。
- 字节路径唯一：transport `events` → 扩展后的 `TerminalOutputCoalescer`（契约 §3.1 段属性）→ 解析队列 `feed(_:budget:)` 分片。批次处理器在本批解析完成后才返回，之后才释放预算。`parsedOffset` 按 `feed` 实际消费量推进，合成段不推进。
- 屏障：`streamGap`（之前的字节解析完 → `resetParserState()` → `restoreGap = true`）、`replayEnded`、`shellReplaced`、`ended`、最终存档，按契约 §1 规则 5 同序生效。
- 每片后 `drainEvents()`，按 P2-03 映射表处理：信号交给插件；`.send` 按序写回 transport；剪贴板、通知、尺寸变化由 Core 交平台（回调或状态，平台接线在 P2-05/06）。`kind != .live` 的输出不触发任何外部副作用（契约 §3「回放与缺口」），包括回放结束后到期的迟滞 `probeTick`。
- 插件在解析队列上两片之间运行，统一按 `screenProbeInterval` 节流（最多 4 Hz），`probeTick` 由一次性定时器驱动，**输出停止后的尾帧与迟滞到期也要投递**，不得轮询。读屏器用 `readContent` 借出、单次调用有效。
- 状态回主线程：插件输出合并后一次性发布到 `@MainActor` 的 `state`；同一帧内多次变化只发布一次。`link` 只由 transport 事件驱动（`attached`、`reconnecting`、`reconnected`、`daemonRestarting`、`reconnectFailed`、`ended`），Core 不订阅 `ConnectionEventStore`。`pendingInputBytes` 由 `.input` 事件映射，**Core 自己不排队**。
- 视口：`scroll` 与 `select(.clear/.range/.all)` 主线程短锁；`select(.word/.line)` 在两片之间用 `readContent` 算范围后短锁设置；`selectedText` 先 `selectionSnapshot()` 再在两片之间读内容；`search`、`screenText` 在两片之间执行，命中上限 10,000，经 `setSearchHighlights` 发布。
- `renderSource` 为 `nonisolated`，直接返回 `TerminalRenderSource(state:)`。

## 2 · SwiftTerm 两个接口（契约 §3.1）
- `resetParserState()`：覆盖 `CheckpointMetadata.ParserContinuation` 保存的全部未完成状态（ground、`_pars`、`_parsTxt`、`_collect`、`_osc`、`_apc`、活动 DCS handler、`readingBuffer.putbackBuffer`），不动画面与模式。不得直接调用现有 `parser.reset()`（它不清 `_parsTxt`）。
- `selectionSnapshot()`：短锁读视口选区。
- 测试：半截 CSI、OSC、DCS（DECRQSS）、APC、UTF-8 各自遇缺口后后续字节解析正确；**存档保存半截状态 → 恢复 → 再遇缺口**后解析正确；满缓冲裁行、备用屏切换时选区失效行为。

## 3 · 存档与冷恢复（契约 §6）
- `TerminalCheckpoint` 外层 `formatVersion = 2`，增加 `shellGeneration`、`accountID`、`hostNodeID`；旧版本文件直接丢弃。`streamOffset` 写已完成解析的偏移，`shellGeneration` 取已解析末段的代次。SwiftTerm 不透明状态版本不动。
- 写入：两片之间调用一次 `serializeState()`（已压缩，不再压缩），同时取偏移与元数据；后台只做封装与原子写盘；失败记录错误码、保留上一份有效存档、不影响会话。时机：输出停止 2 s；持续输出每 30 s；`detach()`；`saveCheckpoint()`。注入时钟，不得 sleep。
- `TerminalCheckpointContext`：`checkpointing == nil` 或 `.doNotPersist` 不写盘。
- `TerminalCheckpointStore`：容量 256 MiB、按最久未写入淘汰、`setDisplayed` 显示保护（全部受保护时放弃本次写入、保留上一份、记 `capacityExceeded`）、`removeAll(accountID:)`、初始化时清理遗留临时文件、**删除后迟到写入失效**。
- 四种动作按契约 §6.2 的表；已结束会话关闭标签页 = `forget(terminating: false)`。
- 冷恢复：`restoring:` 先 `restoreState`，成功后 `transport.start(.restore({ptySessionId, resumeOffset: streamOffset}))`，`link = .restored(checkpointDate:)`；收到 `attached` 时 `replayFrom > streamOffset` 由 `streamGap` 屏障处理；宿主 `shellGeneration` 与存档不同时保留画面、给一次「已建立新终端」提示；`ended(sessionNotFound)` 时保留画面、`link = .ended`。`restoreState` 抛错：丢弃存档；有 `ptySessionID` 时 `.restore({id, 0})`，不新开 shell；否则按新会话。无存档时按 `opening` 参数调用 `start`。

## 4 · 测试与验收
以 `FakeTerminalPTYTransport` + 真实 SwiftTerm 为主，另有真实 netd 链路：
- 输出上屏、插件状态（标题、目录、活动、审批、配额）、OSC 133、备用屏、DEC 2026 超时后取帧、`.send` 应答回写、`shellReplaced` 与重连信号、`pendingInputBytes`。
- **回放副作用**：用真实 SwiftTerm 控制序列（DA/DSR 查询、OSC 52、OSC 9/777 通知、BEL、审批与配额提示文本）与记录型平台回调，断言回放与合成段期间应答、剪贴板、通知、响铃、审批与配额提示均为零；切回实时后各恰好触发一次；覆盖回放结束后延迟到期的 `probeTick`。
- 存档：2 s / 30 s / detach 时机；恢复后画面一致；`replayFrom` 缺口；会话不存在；存档损坏但会话仍在（不新开 shell）；**连续两次恢复**偏移与画面正确；shell 代次不同时提示。
- 归属与保留：切换账号后不显示旧存档；`removeAll(accountID:)`；`.doNotPersist` 不落盘；四种动作的存档结果；容量淘汰与显示保护；遗留临时文件被清理；**删除与写盘并发**时不复活。
- **真实 netd 集成链路**（至少一条，使用 P2-10 构建的夹具与生产 `AirTTYTerminalAttachment`）：连续两次冷恢复；回放缓冲溢出（`overflow_reset`）后再强退并恢复——记录每次请求偏移、实际回放区间、解析偏移、存档偏移、代次与最终画面。
- **主线程不阻塞与吞吐**（release）：测试专用输入源放在测试或基准目标内（不为生产构建开放 DEBUG 替身），给出 release 构建命令、过滤器、固定语料及其 SHA-256。50 MiB 真实日志，吞吐从第一字节进入传输链路计到最后一段解析完成、最终偏移与状态发布为止，同时断言累计解析字节数、最终偏移与已知画面内容；主线程心跳独立计时，记录样本数、最大间隔（≤ 100 ms）与总耗时；吞吐 ≥ 3.42 MiB/s。原始输出写到 `docs/refactor/phase-2-evidence/p2-02b1b-throughput.txt`。
- TSan：Core 中并发相关的子集。
- 命令：
  - `swift test --disable-sandbox --package-path Packages/SSHMonKit --scratch-path .build/p2-02b1b-spm`
  - `swift test --disable-sandbox --package-path Packages/SwiftTerm --scratch-path .build/p2-02b1b-swiftterm`
  - TSan 与 release 基准命令（写进结果）
  - `./scripts/check-unwired-hooks.sh`
  - `./scripts/test-all.sh`

## 硬性要求
- Swift 6 严格并发；每个 Swift 文件不超过 500 行，按职责拆分，禁止 `+Part2` 式机械拆分。
- 不得轮询，不得用 `sleep` 等待，不得用 `try?` 吞掉决定结局的错误。不新增依赖，不 commit。
- 不在 Core 里新增第二份输入排队、第二个重连循环、第二条字节路径或第二个合并器。
- 本卡的 Core 在 2b-2 合入（旁观输入限制）之前不得接入生产平台。

## 结果（写进 `P2-02.result.md` 的「2b-1b」）
1. 新增与修改的类型，各注明契约小节；删除的符号。
2. 线程与锁的走向：哪段代码在哪个队列、持什么锁。
3. 测试命令与输出摘要、吞吐与主线程心跳实测、真实 netd 链路记录。
4. 交给 2b-2：`send` 入口与事件映射处如何接入按键编码、`.progress`、控制权。交给 P2-04/P2-05/P2-06：coalescer 同步路径、App 中待删的同类实现、平台需接的回调（剪贴板、通知、尺寸、`saveCheckpoint`、`forget`、`setDisplayed`、退出账号时 `removeAll`）、`TerminalCheckpointContext` 的来源。
5. 质询与未完成项。

## 2b-1a 补定后的增补（2026-12-13）
- 消费 `reconnected`（恢复最近有效 attached 状态）与输出段 `shellGeneration`（带内 `outputGeneration` 定界）。存档代次取最后已解析真实段的代次：合成段不改变；换 shell 后尚无新输出时保留旧代次——增加实际存档测试。
- 回放副作用按每段 `kind` 隔离，不依赖 `replayEnded` 必然出现（被取代或被 `ended` 终止的回放段不发）。
- `detach()` 前先排空已接纳事件并完成最终存档。
- 存档权限只看 `attached.accessScope`；`nil` 不写盘。

- 门禁（P2-04 质询 Q1，2026-12-13）：SSHMonKit 依赖 SwiftTerm 后，`scripts/test-all.sh` 的 `step_swift_sshmonkit` 去掉已弃用的 `--build-system native`（native 后端不编译 `Shaders.metal` 资源）；`EXTERNAL_TOOLCHAINS_DIR` 已由脚本自动解析。

## 规格就绪补定（Claude，2026-12-13，2b-1a 合入 f7ee8c1 后；Codex 就绪审查因额度中断，由 Claude 完成）
**前置**：本卡的 SwiftTerm 部分复用 P2-04 的解析事务与只读视口锁，**P2-04 合入后才能派发**；派发时以合入后的 HEAD 为基线，在独立 worktree 执行。

与冻结接口（`AirTTYTerminalEvent.swift`、`TerminalPTYTransport.swift`）逐项对齐：
1. **事件全集**：Core 必须显式处理 `attached`、`output`、`streamGap(resumeAt:)`、`replayEnded(at:)`、`shellReplaced(generation:)`、`routeChanged`、`controlChanged`、`controlDenied(reason:kind:)`、`reconnecting(attempt:retryInSeconds:)`、`reconnected`、`input`、`daemonRestarting`、`reconnectFailed`、`ended(exitCode:error:)`，`switch` 不得有 `default`。`controlChanged` 与 `controlDenied(kind: .write)` 在本卡只存入状态字段、不做呈现（2b-2 做）；`controlDenied(kind: .close)` 见第 5 条。
2. **合并器边界**：`TerminalOutputCoalescer` 只合并 `kind` 相同、`shellGeneration` 相同、`offsets` 首尾相接的相邻段；任一不同即切段。合成段（`.synthetic`）不推进 `parsedOffset`，其后的真实段从自己的 `offsets.lowerBound` 起算；`parsedOffset` 与已解析末段 `offsets.upperBound` 之间出现跳跃只可能由 `streamGap` 引起，否则按协议错误记录并终结会话。
3. **`attached.replacedSession == true`**（运行中续接时宿主已新开）：等同换 shell——保留画面、给一次「已建立新终端」提示、`parsedOffset` 与存档的 `ptySessionID` / `streamOffset` / `shellGeneration` 按新 `attached` 重置；不得把旧会话的偏移带到新会话。
4. **`pendingInputBytes` 与提示**：`.queued(totalBytes:)` 设为该值；`.flushed` / `.discarded` 减去对应字节（不低于 0）；`.queueFull(rejectedBytes:)` 不改计数、只产生一次 `inputNotice = .queueFull(bytes:)`；`.discarded(bytes:)` 产生一次 `inputNotice = .discarded(bytes:)`。Core 自己不排队、不重发。
5. **关闭被拒**：`forget(terminating: true)` 调 `transport.close()` 后，若收到 `controlDenied(kind: .close)`，会话保持、存档保留、产生一次 `inputNotice = .denied(reason:)`，四种动作表中「终止并删除」不执行删除；收到 `ended` 才算终止完成。
6. **`detach()` 顺序**：`Core.detach()` → `transport.detach()` → 继续消费事件直到唯一 `.ended`（transport 会先交付已接纳输出与输入处置）→ 解析完所有已接纳输出 → 最终存档 → 返回。消费期间不发起新写入、不触发外部副作用以外的新动作。
7. **重连信号**：`reconnecting` → `link = .reconnecting(attempt:retryIn:)`；`reconnected` → 回到最近一次 `attached` 的状态（不重置画面、不重新写入初始化序列）；`daemonRestarting` 与 `reconnectFailed` 各自一个 `link` 状态，后者保留画面。
8. **存档权限**：只看最近一次 `attached.accessScope`：`.owner` 写盘，`.guest` 与 `nil` 不写盘（不因为本地有旧存档而写）。

**拆分（待用户确认）**：按「每段可单独合入」切两段，各自一次交付、一次审查：
- **2b-1b-i 会话核心**：第 1 节（字节路径、屏障、副作用隔离、插件与探测、状态发布、视口与搜索）+ 第 2 节（SwiftTerm 两个接口）+ 上面补定 1–7；验收：第 4 节中与存档无关的项、回放副作用、主线程不阻塞与吞吐、TSan。
- **2b-1b-ii 存档与冷恢复**：第 3 节 + 补定 8；验收：存档、归属与保留、真实 netd 集成链路。

## 补定修订（Claude 2026-12-14，采纳 Codex 复核 `dispatch/P2-02b1b-readiness2-codex.last.md` 第一节）
补定 **1、2、3、5、6、7 以该文第一节各条「改正规则」为准**（替代上文对应条），补定 4 不变。要点：
- 1：`routeChanged` 更新最近有效附着信息的路由；`controlChanged` 存实际角色；`controlDenied(.write/.close)` 各映射一次 `.denied(reason:)`，只有 `.close` 结算未决关闭；补定 1、4、5 覆盖原卡「字段保持默认值」；回放只抑制输出副作用，不抑制控制、拒绝、路由、输入反馈。
- 2：`streamGap(resumeAt: R)` 在前序解析完后重置 parser 并**立即** `parsedOffset = R`；首次新建附着以 `replayFrom` 为基线；同一 PTY 续接保留偏移；`replacedSession` 建新基线。协议错误终止消费时释放 transport（`detach`），不得 `close()`。
- 3：每个 `.attached` 按解析顺序生效；可写代次（`attached.shellGeneration`、`.shellReplaced`）与最后已解析真实段的输出代次分开维护；同一 PTY 重附着且可写代次升高也提示一次换 shell；新 PTY 尚无真实输出时输出代次为 `nil`；历史回放代次低于可写代次合法。
- 5：第 i 段实现 `close()` 的未决状态与裁定；只有 `.ended(exitCode: .some, error: nil)` 确认宿主退出；其他 `.ended` 只结束附着、保留错误；`.controlDenied(.write)` 不清未决关闭；重复关闭合并。`forget` 属第 ii 段。
- 6：顺序见契约 §2「关闭语义」（已修订）：停新输入与副作用 → `transport.detach()` → 消费至唯一 `.ended` → 解析完 →（第 ii 段：最终存档）→ 返回。`FakeTerminalPTYTransport` 增加可脚本化的分离尾事件与关闭裁定，不得在 `detach()`/`close()` 中直接清空脚本。
- 7：`reconnectFailed` 产生一次可观察错误反馈，`link`、画面、附着信息、输入计数不变，不结束；不扩展冻结的 `Link` 枚举。
