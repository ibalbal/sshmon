## 1. 阻断项

**共 11 项。** 按主工作区 2026-12-14 修订后的派发卡、补定及冻结契约审查 worktree 未提交代码。以下行号均指该 worktree。

为简洁起见，`TerminalSession*.swift`、`TerminalOutputCoalescer.swift` 默认位于 `Packages/SSHMonKit/Sources/SSHMonCore/Terminal/`。

### B1 · P0 — Core 存在第二份无界输入队列，旧输入可能进入新 shell

**位置** `TerminalSessionParserDriver.swift:170–191`、`TerminalSessionTransportWriter.swift:9–10,27–39,66–75,143–159`。

**触发** 第一笔写入阻塞，第二笔输入、粘贴或自动应答滞留在 `parserQueue` 和默认无界的 `AsyncStream<Command>`。与此同时，独立消费者取走 `.shellReplaced` 或新 `.attached`、`.controlChanged`，Connection 完成代次确认或交接。解除阻塞后，旧输入才调用 `transport.write`，此时已按新 handle、新代次准入。同流换代时自动应答携带的 `sessionID` 也无法区分代次。

生产链路依据为 `Connection/AirTTYTerminalAttachment.swift:83–95,344–349,408–412`、`Connection/AirTTYPTYActivity.swift:107–122`。

**修改** 删除无界输入积压，Q40 排队只归 transport。输入与应答必须从提交时绑定附着身份、可写代次及失效条件，换代交付后不得发送旧请求。协议错误释放也不能被阻塞写入无限推迟。补首写阻塞后同流换代、Q44 新开、失权再恢复的确定性测试。冻结接口若无法提供必要的原子保证，按卡提出质询，禁止自行修改 Connection。

### B2 · P0 — 回放画面可在首次实时输出后补发审批、配额提示

**位置** `TerminalSessionParserDriver.swift:99–106,130–134,409–418`、`TerminalHints.swift:51–56,65–79`、`TerminalSessionReplayIsolationTests.swift:119–135`。

**触发** 回放画面留下审批文本或 `You've hit your limit · resets 4pm`。回放结束后只收到一个实时 SGR 序列，画面内容没有变化。`allowLiveProbes` 立即恢复，下一次 `probeTick` 扫描整个屏幕，将回放遗留文本识别成新提示。

现有测试首次 `.live` 主动清屏并重写全部提示，绕过了这个场景。

**修改** 保留提示来源或回放画面的识别基线，只有实时输出实际产生或重绘对应提示时才允许触发。补仅 SGR、其他行更新、原提示真实重绘三组测试，同时覆盖 `.synthetic` 和迟滞到期。

### B3 · P0 — 并发 `close()` 与 `detach()` 可以覆盖已确认裁定

**位置** `TerminalSessionCore.swift:247–260,277–286,453–466`。

**触发** A 调用 `close()` 等待宿主裁定，随后开始 `detach()`，B 再次调用 `close()`。B 进入 `isDetaching` 分支。收到 `.ended(130,nil)` 后，A 正确记录 `.confirmedHostExit(130)`，B 恢复执行却无条件覆盖成 `.attachmentEndedWithoutConfirmedExit(error:nil)`。实际终止错误也会被覆盖。

这直接影响第 ii 段 `forget(terminating:true)` 的删除依据。

**修改** 优先合并已有 `activeCloseBox`，所有等待者消费同一不可变裁定。分离期间没有新关闭请求的等待者不得改写已有结果。补上述交错及超时、拒绝分支测试。

### B4 · P0 — `detach()` 期间同一解析片仍能继续产生副作用

**位置** `TerminalSessionEventHandler.swift:39–44,57–81`、`TerminalSessionParserDriver.swift:326–334`、`TerminalSessionCore.swift:228–231`。

**触发** 同一片包含多个通知、剪贴板和 BEL 事件。第一个平台回调阻塞时启动 `detach()`，输入门已经关闭。恢复回调后，剩余事件仍使用片首缓存的 `allowSideEffects == true`，继续执行通知、剪贴板操作或累加响铃。

**修改** 每次外部副作用取得准入时重新检查与 `detach()` 共用的同步门，锁外执行回调。保持尾部字节解析和输入处置正常。补首个回调阻塞、分离、释放、验证剩余副作用为零的测试。

### B5 · P1 — 控制事件绕过 L3 背压，可无界增长

**位置** `TerminalOutputCoalescer.swift:60,77–82,113–116,215–224`、`TerminalSessionTransportWriter.swift:143–159`。

**触发** 暂停解析队列，连续交付 `.controlDenied`、`.routeChanged` 等事件。所有屏障闭包都进入 `structuredEntries`，但不计入 `inFlightBytes`。消费者持续从 L2 取数，控制事件及其载荷可无限累积。

**修改** 为屏障提供有界准入和可取消等待，或等待屏障执行完成再继续取数。保留不可丢反馈及事件顺序。补解析暂停、纯控制洪峰、恢复排空、取消解除等待的测试。

### B6 · P1 — DEC 2026 未结束时收到终态，最终画面永久不可取

**位置** `TerminalSessionEventHandler.swift:284–295`、`TerminalSessionParserDriver.swift:388–399`、`SwiftTerm/Concurrency/TerminalRenderSource.swift:230–233`。

**触发** 收到 `CSI ?2026h` 和尾部输出，150 ms 内进程退出或断链。`finishSession` 取消定时器，过期处理又拒绝 `isEnded` 状态。受 guard 管理的终端不会自行解除同步输出门控，后续 `copyFrame` 持续返回 `false`。

**修改** 在终态解析屏障完成最终同步输出提交，或保留仅负责解除渲染门控的一次性到期处理。排空相应解析事件且禁止新增外部副作用。补正常退出、错误终态直接跟在未闭合 DEC 2026 后的最终帧断言。

### B7 · P1 — 尺寸事件来源混淆，产生重复 resize 和错误存档尺寸

**位置** `TerminalSessionParserDriver.swift:199–232`、`TerminalSessionEventHandler.swift:74–81`、`SwiftTerm/Terminal.swift:4604–4609,5815,5861`。

**触发**

- 已有实时输出后，本地主动 resize。代码在分派 `.sizeChanged` 前清除 `suppressNextSizeChangedEvent`，导致本地变化又被当作远端变化回调平台，并重复调用 transport resize。
- 初始 80 列，回放 `CSI ?3h` 令实际终端变成 132 列。内部尺寸缓存仍是 80，随后显式 resize 回 80 被去重吞掉。第 ii 段读出的存档尺寸也会错误。

**修改** 分开维护真实解析尺寸、未决本地请求和外部通知。所有来源均更新真实尺寸，只有实时远端变化触发平台回调，本地请求只发送一次。补上述两个场景。

### B8 · P1 — 主线程发布绕过帧合并，一次性反馈也可能丢失

**位置** `TerminalSessionEventHandler.swift:155–170,189–203,269`、`TerminalSessionParserDriver.swift:433–452`、`TerminalSessionCore.swift:142–148,410–442`。

**触发** 同一帧内交替出现标题更新、输入反馈和控制变化，`flushImmediately()` 反复取消帧定时器并提交完整快照。反过来，连续两次相同的 `.denied` 在 UI 清除前到达，第二次又会被 `state != nextState` 去重，内部 generation 没有向观察者交付。

`TerminalSessionCoreTests.swift:400–427` 只测连续标题，且 `TerminalSessionTestHelpers.swift:487–493` 会调用强制刷新的测试入口，不能证明实际帧定时发布。

**修改** 普通状态统一走每帧一次的合并发布。一次性反馈与关闭裁定使用独立、有界、按序交付机制。终态等待最终发布完成。测试应在不强刷状态的情况下证明帧前零发布、帧后一次发布、重复同值反馈各交付一次。

### B9 · P1 — 一次性探测定时器实际退化为持续轮询

**位置** `TerminalSessionProbes.swift:108–131,149–155`、`TerminalSessionParserDriver.swift:409–418`、`ActivityDetector+Signals.swift:220–231`。

**触发** 最后一帧停在 AI busy 文本，或 OSC 133 C 后命令持续运行且没有新输出。`.aiBusy`、`.batchCommand + .runningCommand` 持续满足调度条件，已经过期的 `quietMonitorDeadline` 每次被重新夹到 `now`，随后按 250 ms 重挂，形成永久 4 Hz 读屏。

现有零轮询测试 `TerminalSessionCoreTests.swift:158–198` 只安装计数插件，没有安装触发该问题的 `ActivityDetector`。

**修改** 只为确有待结算的状态安排截止时间。同一截止时间消费后，没有新信号或新期限就不得重挂。用标准插件加计数器验证静止 busy、长命令、尾帧及迟滞到期。

### B10 · P1 — 异步选区可能选中错误内容，软折行复制会改变文本

**位置** `TerminalSessionCore.swift:338–350`、`TerminalSessionParserDriver.swift:238–252`、`TerminalSessionTextAndSearch.swift:77–105`。

**触发**

- 双击或三击计算完成后、主线程提交选区前发生满缓冲裁行、重排或备用屏切换。当前只验证用户选择次数，旧坐标可能落在新内容上。
- 连续 81 个字符在 80 列终端软折行，复制结果被插入换行，折行边界的有效空格也可能丢失。

**修改** 选区提交使用历史行锚点和缓冲区、重排代次验证，失效结果拒绝提交。复制按逻辑行拼接，保留硬换行和有效空格。补裁行、切屏、软折行与硬换行对照测试。若冻结的 SwiftTerm 只读接口不足，按卡提交质询。

### B11 · P1 — 验收证据不能证明所声称的行为

**位置及修改**

| 文件:行 | 问题 | 必须修改 |
|---|---|---|
| `Benchmarks/TerminalSessionBench/main.swift:205–238,308,383`、`P2-02.result.md:526–542` | 50 MiB 语料由 64 条人工生成的模板循环拼接，末尾补点。报告称真实日志，SHA-256 仅计算输出 | 使用固定真实日志语料，可复用 P2-03 的 `p1-06-test-all.log`，固定摘要并重新执行 release 基准 |
| `SwiftTerm/Tests/SwiftTermTests/TerminalSessionGuardExtensionTests.swift:44–63,265–297,303–317` | 多个 `@MainActor` 测试直接执行 `feed`、`readContent`、`resetParserState`，违反解析执行器约束 | 解析相关操作全部移到专用串行队列，主线程只执行视口操作，增加队列身份断言 |
| `TerminalSessionCloseAndDetachTests.swift:171–175,206–213` | 先 `fulfill()` 再保存 continuation，释放方可能提前取到 nil，随后永久等待 | 先完成等待器登记再发信号，使用不会丢失提前释放的确定性同步机制 |

现有证据中的 **26.93 MiB/s、185 个心跳样本、最大间隔 15.04 ms** 只能证明当前合成语料的表现。没有发现足以认定执行日志造假的依据。

## 2. 设计与可维护性

仅列影响后续接入的结构问题。

| 位置 | 对后续卡的影响 | 要求 |
|---|---|---|
| `TerminalSessionParserDriver.swift:91–135`、`TerminalOutputCoalescer.swift:467–491` | 整批同步循环消费到底，虽然逐片释放 guard 锁，但同一解析队列上的存档和定时任务无法真正插入片间 | 按 P2-03 交接第 51 行实现片间调度，同时保留整批预算和后续屏障的等待关系 |
| `TerminalSessionEventHandler.swift:224–269` | 首次 `.attached` 无条件重置 `parsedOffset` 和 `parsedShellGeneration`，第 ii 段直接接入恢复状态会覆盖存档基线 | 明确区分首次新建、已恢复首次附着、同 PTY 续接、新 PTY 替换，集中处理身份与偏移基线 |
| `TerminalSessionCore.swift:247–287,445–466` | `close()` 丢弃等待返回值，后续 `forget(true)` 若依赖可变的 `lastCloseOutcome`，可能读取其他请求的结果 | 内部关闭操作返回本次请求的不可变裁定，公开 `close()` 保持冻结签名 |
| `TerminalSessionEventHandler.swift:34–88`、`TerminalSessionProbes.swift:60–104` | 副作用准入散落在事件、定时器、writer 和插件中，2b-2 加入控制权判断后容易出现不同入口采用不同规则 | 统一输入与自动应答准入，明确输出来源、附着身份、代次和分离状态的责任边界 |

其余非阻断事项归 BACKLOG。本次遵守只读要求，未写入文件。

## 3. 裁定

**REJECT（不可合入）。**

唯一一轮返工清单为 **B1–B11 全部修复**，并在对应修改中处理上述四处接入结构问题。不得扩大到存档实现、按键编码、旁观权限功能或私改冻结 Connection 接口。

复审必须提供新增确定性回归测试、两包测试及 TSan、真实日志 release 基准、`check-unwired-hooks.sh` 和修订后源码的 direct 全量门禁 PASS。

以下已核对部分无需推倒重做：

- 生产输出字节路径唯一，真实段按 `feed` 实际消费量推进偏移，合成段不推进。
- 正常输出与屏障的相对顺序正确，`streamGap` 立即推进偏移，`replayEnded` 不修正偏移。
- 可写代次与已解析输出代次分离，新 PTY 输出代次重置正确。
- `reconnectFailed` 保留原连接状态、画面和输入计数。
- `resetParserState()` 覆盖冻结契约列出的未完成状态。
- 生产 Core 的解析 guard 调用使用独立串行解析队列。
- 已归档 direct 门禁确为 PASS，现有 TSan 记录无失败。

本次为静态只读审查，未修改任何文件，未重新运行构建或测试。