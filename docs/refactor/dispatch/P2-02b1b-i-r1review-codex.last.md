# P2-02b-1b-i 返工 1 复审

**裁定：REJECT（不可合入）。**

B1（Core 侧）、B2、B5、B8 未闭合，另发现正常终态提前抑制实时副作用的问题。Q1、Q2 按 Claude 裁定另卡处理，不计入本次阻断。

以下行号均指指定 worktree 的未提交源码。为简洁起见，`TerminalSession*.swift` 和 `TerminalOutput*.swift` 默认位于 `Packages/SSHMonKit/Sources/SSHMonCore/Terminal/`。

## 1. 上轮阻断项及结构问题

### 1.1 B1–B9、B11

| 项目 | 裁定 | 源码核查与测试时序 |
|---|---|---|
| B1 · Core 写入安全 | **未闭合** | `TerminalSessionParserDriver.swift:229–247` 仍逐笔向无界 `parserQueue` 提交捕获输入数据的闭包。`TerminalSessionTransportWriter.swift:177–194` 满环时静默拒绝。首写阻塞、换代、Q44、失权恢复及协议错误释放的 RED→GREEN 时序成立，但未解决输入丢失。 |
| B2 · 回放提示隔离 | **未闭合** | `TerminalSessionProbes.swift:77–89,107–116,132–157`、`TerminalSessionScreenReader.swift:227–240` 按整行代次掩蔽。同一行无关字符更新仍会补发旧提示，跨回放边界形成的真实审批也可能漏报。SGR、异行更新、完整重绘时序成立。 |
| B3 · 并发关闭裁定 | 闭合 | `TerminalSessionCore.swift:218–259,429–456` 优先合并已有关闭请求，分离期间不会覆盖已有结果。退出、超时、拒绝场景均有覆盖。 |
| B4 · 分离期间副作用 | 闭合 | `TerminalSessionEventHandler.swift:47–50,73–115` 逐事件重新准入。`TerminalSessionRework1Tests.swift:280–300` 确实阻塞首个回调，启动分离后才释放，并验证剩余副作用和尾部文本。另有正常终态回归，见第 2 节。 |
| B5 · 屏障背压 | **未闭合** | `TerminalSessionTransportWriter.swift:373–379` 生产路径没有传入控制事件成本，`TerminalOutputCoalescer.swift:178–192` 默认计费为零。64 项上限及取消有效，但实际载荷仍能突破 L3 字节预算。 |
| B6 · DEC 2026 最终帧 | 闭合 | `TerminalSessionEventHandler.swift:375–405` 终态主动解除同步输出门控并排空事件。`TerminalSessionRework1Tests.swift:347–365` 确实覆盖未闭合 DEC 紧接正常退出及错误终态，并检查最终帧内容。 |
| B7 · 尺寸来源 | 闭合 | `TerminalSessionParserDriver.swift:258–287`、`TerminalSessionEventHandler.swift:108–114` 区分本地与远端来源。`:369–403` 两条回归测试确实验证本地单次发送及回放 132 列恢复至 80 列。 |
| B8 · 帧合并与反馈 | **未闭合** | `TerminalSessionCore.swift:146–151,385–390,429–432` 每条反馈独立投递主队列，积压无界，已投递但未消费的反馈超过 64 条时直接删除最早项。关闭拒绝仍直接修改可观察状态。普通状态合并及重复两次拒绝测试成立。 |
| B9 · 零持续轮询 | 闭合 | `TerminalSessionProbes.swift:180–212` 排除不可结算状态并去重已消费期限。`TerminalSessionRework1Tests.swift:434–445` 真实安装标准插件和计数器，推进 60 × 250 ms。既有 `TerminalSessionCoreTests.swift:128–139,158–198` 补充迟滞及尾帧验证。 |
| B11 · 证据真实性 | 闭合 | 真实日志来源、专用解析队列断言、异步等待器登记顺序均已修正。真实语料和归档门禁核验结果见下文。 |

### 1.2 第 2 节结构问题

| 结构项 | 裁定 | 核查依据 |
|---|---|---|
| #1 片间调度 | 闭合 | `TerminalSessionParserDriver.swift:121–198`、`TerminalOutputCoalescer.swift:373–441`。剩余片重新调度，整批完成前保留预算并阻挡后续屏障。 |
| #2 四类附着基线 | 闭合 | `TerminalSessionEventHandler.swift:266–361`。恢复首次附着保留存档偏移和输出代次，同 PTY 续接及新 PTY 替换分别处理。`TerminalSessionRework1ExtraTests.swift:255–362` 覆盖恢复、缺口与替换。 |
| #3 不可变关闭结果 | 闭合 | `TerminalSessionCore.swift:14–29,218–259`。`closeInternal()` 返回本次请求的裁定，公开签名保持不变。 |
| #4 统一输入与自动应答准入 | 闭合 | `TerminalSessionInputGate.swift:203–237`、`TerminalSessionTransportWriter.swift:131–144`。统一使用附着、代次、撤权及分离状态校验。Q1 原子交接另卡处理。B1 的积压和静默丢弃仍单独阻断。 |

### 1.3 RED→GREEN 证据判断

归档 `p2-02b1b-i-r1-red.log:38–104` 确有 **15 条测试失败、34 条断言失败**，对应测试在 `r1-spm.txt` 和 `r1-tsan.txt` 均通过。具备真实的行为回归证据，但以下证明范围有限。

- **B1**：`TerminalSessionRework1ExtraTests.swift:63–105` 确实阻塞首写后发送 300 笔输入，却只要求最终发送数量不超过 129，未检查剩余输入的处置和反馈。该测试允许静默丢失。
- **B2**：`TerminalSessionRework1Tests.swift:231–247` 推进了手动时钟，没有断言迟滞期限确实存在及对应 `probeTick` 实际执行。
- **B3**：`:253–275` 的 RED 确实命中原覆盖问题，但第二次 `close()` 使用 `hopMainActor()` 推进，未显式确认等待者已经加入关闭请求。
- **B5**：`:305–342` 真实暂停了解析，使用 0.3 秒倒置期望验证洪峰。`TerminalOutputBackpressureTests.swift:296–340` 确实验证了等待登记后的取消与失效，但使用手工传入的成本，未验证生产事件计费。
- **B8**：`TerminalSessionRework1ExtraTests.swift:194–248` 使用不强刷的等待入口，帧前零发布、帧后一次发布和两次同值拒绝均成立，未覆盖反馈溢出。
- **结构 #1**：`:451–477` 的片间查询确实在覆盖文本前执行。由于 SwiftTerm 同时采用时间和字节预算，不能据此断言必然恰好四片、查询必然位于第二片与第三片之间。

**验收归档已核实**：当前 worktree 源码快照与 direct 门禁起始快照一致，包括未跟踪源码内容摘要。归档 summary 与原始 summary 相同，结论为 PASS，12/12 步及 6/6 必跑真实进程用例通过。两包测试、对应 TSan 和 unwired 日志均无失败。

独立重算真实日志与拼装后 50 MiB 的 SHA-256，均与报告一致。归档 Release 实测为 **52.94 MiB/s，94 个心跳样本，最大间隔 13.97 ms**。

非阻断证据表述差异：`Benchmarks/TerminalSessionBench/main.swift:231–255` 宣告固定值并校验的是源日志摘要，拼装体摘要由程序计算输出。本次独立重算确认拼装体正确。

## 2. 本轮新增正确性、并发与数据丢失问题

### P0 · 满环静默丢失用户输入

`TerminalSessionTransportWriter.swift:177–194` 中，满环拒绝和成功入环均返回 `nil`。调用方无法区分结果，也没有产生 `.queueFull` 或 `.discarded`。

首写阻塞后连续发送 300 个单字节输入，128 个进入环，其余 **172 个直接消失**。已有写入阻塞时再粘贴超过 64 KiB 的文本，整笔也会被拒绝。

进一步，`TerminalSessionParserDriver.swift:233–246` 仍会向插件报告 `.userInput`，可能使活动状态显示用户已提交命令，实际输入却没有送达。

`TerminalSessionTransportWriter.swift:71–91,213–219` 清理失效请求同样没有反馈。上述问题均发生在 Core 内，不属于 Q1。

### P0 · 回放提示仍可能误报或漏报

存在三条独立路径。

1. **同一行无关更新导致误报。** 回放留下 `You've hit your limit`，实时仅发送 `ESC[1;70HX`。`SwiftTerm/BufferLine.swift:51–53,203–209` 推进行代次，整行解除掩蔽，`TerminalHints.swift:54–56` 再次匹配原有配额文本。
2. **真实审批跨边界时漏报。** 回放只有 `1. Yes`，实时输出追加 `2. No`，此时才首次形成完整菜单。旧行仍被掩蔽，`TerminalScreenActivityProbe+Patterns.swift:281–285` 无法同时识别两个选项。
3. **活动插件绕过掩蔽。** `TerminalSessionProbes.swift:112–116` 仅对 `ApprovalHint` 和 `QuotaHint` 使用过滤视图。`ActivityDetector+Plugin.swift:158–167` 仍能读取完整旧审批画面，继而通过 `ActivityDetector+Signals.swift:130–149` 将活动状态设为等待审批。

### P1 · 正常终态抢在有序解析屏障之前抑制副作用

涉及 `TerminalSessionTransportWriter.swift:366–379`、`TerminalSessionInputGate.swift:60–75,133–142`、`TerminalSessionEventHandler.swift:47–49,86–114`。

暂停解析队列，依次交付 `.live(BEL + OSC 9 + OSC 52)`、`.ended(0,nil)`，再恢复解析。用户全程没有调用 `detach()`。

读取 `.ended` 时输入门已被关闭，而实时副作用也依赖同一门。前序实时输出虽然正常解析，响铃、通知及剪贴板回调却会被吞掉。结果取决于读流与解析的相对速度，违反终态屏障顺序。

### P1 · 控制事件和反馈仍存在预算绕过

- **L3 字节预算。** 生产屏障成本始终为零。暂停解析后，64 个各约 128 KiB 的合法 `.controlChanged` 事件即可持有约 8 MiB 载荷，账面控制字节为零。`Connection/AirTTYStreamFrame.swift:106–115,142–147` 已有实际编码成本计算。当前行为违反 `P2-00-interface.md:62–64,175`。
- **一次性反馈丢失。** 先交付一次 `.discarded(bytes: 7)`，再连续交付 64 条拒绝，UI 尚未消费时首条已被 `TerminalSessionCore.swift:385–390` 删除。序号只能证明发生过缺失，无法恢复丢弃原因与字节数。主线程阻塞时，每事件一个 `main.async` 还会形成另一层无界积压。

### P1 · 协议错误分离可能早于实际释放返回

`TerminalSessionInputGate.swift:239–258` 的唯一认领机制有效，未发现用户分离与协议错误重复调用 `transport.detach()`。

但 `TerminalSessionTransportWriter.swift:236–246` 仅启动独立任务，`TerminalSessionEventHandler.swift:399–404` 随即发布终态。若挂起该任务中的 `transport.detach()`，此时调用公开 `TerminalSessionCore.detach()`，`:193–211` 可以因已经结束而直接返回。

只有测试使用的 `writer.drain()` 在 `:303–305` 等待该任务。现有协议错误测试证明了**释放能够启动**，没有证明公开分离返回时释放已经完成。

### 未发现阻断问题的并发路径

- **屏障等待取消**：`TerminalOutputCoalescer.swift:214–237,309–325` 在锁内登记、移除等待者，锁外恢复，覆盖取消及失效。未发现重复恢复或遗失唤醒。
- **片间调度与 `waitUntilDrained()`**：`:98–115,373–441` 的同步完成、异步完成及代次保护能够衔接，未发现正常路径内部死锁。`TerminalOutputBackpressureTests.swift:381–387,406–408` 未确认排空等待者已经挂起才执行完成或重置，属于非阻断测试覆盖不足。

## 3. 最终裁定

**REJECT（不可合入）。**

阻断依据仅为本次限定范围内的 B1、B2、B5、B8 未闭合，以及正常终态提前抑制副作用、协议错误分离完成时序问题。

Q1 写入代次、Q2 选区锚点及软折行均按裁定另卡处理，不计入本次结论。

本次为只读静态复审及归档证据核验，未修改任何文件，未重新运行构建或测试。