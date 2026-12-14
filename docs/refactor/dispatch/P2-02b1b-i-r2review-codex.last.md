## 1. Claude 裁定 1–6 复审

| 裁定 | 结论 | 实现与 RED→GREEN 时序核查 |
|---|---|---|
| 1. 满环与失效不得静默 | **未闭合** | `TerminalSessionAdmissionTests.swift:34–135` 确实挂起首写，提交 300 笔，验证实际写入及插件信号各 129 次、拒绝 172 B。超容粘贴、三种失效清理、解析积压共享预算均成立。但未启动即分离路径仍会丢反馈，见第 2 节。 |
| 2. 回放提示基线 | **未闭合** | `TerminalSessionBaselineTests.swift:50–94` 确实覆盖同行远列更新、跨边界补全审批、活动状态及迟滞到期，且确认第三次探测实际执行。跨界测试只断言提示状态，未独立统计触发次数。另有确定性误报和漏报，见第 2 节。 |
| 3. 终态前序副作用 | **闭合** | `TerminalSessionInputGate.swift:72–73,132–141,186–195` 分离两道门。`TerminalSessionDeliveryTests.swift:11–40` 暂停解析，等待生产读取循环读完 `.ended`，恢复后验证 BEL、OSC 9、OSC 52 各一次，自动应答未发送。时序成立。 |
| 4. 控制事件实际成本 | **闭合** | `TerminalSessionStreamReader.swift:23–37` 复用 `validatedBufferedByteCost()`。`TerminalOutputCoalescer.swift:84–86,187–202` 按整笔成本准入。`TerminalSessionBarrierBudgetTests.swift:9–101` 真实验证 13 类控制事件与输出合计 126,899 B、仅余 1 B 时阻塞 2 B 屏障，以及超限后的有序协议错误。 |
| 5. 有界反馈合并 | **闭合** | `TerminalSessionFeedback.swift:11–63,98–121` 按种类累计并合并主线程投递。`TerminalSessionDeliveryTests.swift:105–163` 验证帧前零投递、83 条反馈合并为三类、跨帧丢弃累计 18 B、最近拒绝原因及独立关闭裁定。时序成立。未启动终态遗漏单列于裁定 1。 |
| 6. 协议错误分离 | **闭合** | `TerminalSessionTransportWriter.swift:115–123`、`TerminalSessionEventHandler.swift:389–409`、`TerminalSessionCore.swift:183–201` 共用释放任务，释放完成后才发布终态。`TerminalSessionDeliveryTests.swift:43–75` 真实挂起释放，验证终态与公开分离均未提前完成，且仅调用一次底层分离。 |

**证据核验**：两份 RED 日志合计 19 例失败、46 处断言失败，全部同名用例均在 SPM 和 TSan 归档中通过。当前源码快照与 direct 门禁起始快照一致，包含未跟踪源码内容摘要。归档 summary 与原始文件一致，结论 PASS。

## 2. 正确性、并发及数据丢失问题

### P0 · 回放审批基线被临时忙碌状态清空

`TerminalHints.swift:17–21,127–135`、`TerminalScreenActivityProbe.swift:235–245`、`TerminalScreenActivityProbe+Patterns.swift:103–120`

确定性场景：

1. 回放留下 `Permission required`。
2. 实时追加 `\r\nesc to interrupt`，推进 250 ms。
3. 实时发送 `\rESC[2K` 清除第二行，再推进 250 ms。

第一行审批始终没有消失。第二步活动分类优先返回 `.aiBusy`，审批匹配集合因此变空，`visible` 被清空。第三步原审批重新被判定为新提示。

违反裁定 2 的基线移除条件。

### P0 · 不同审批菜单共用固定指纹，真实新审批漏报

`TerminalScreenActivityProbe+Patterns.swift:287–301`、`TerminalHints.swift:21–25,96–99,114–135`

回放完整菜单 `1. Yes, allow A\r\n2. No`，实时将第一项的 A 改为 B。

两次菜单均被转换为固定文本 `AI 工具执行待拍板`。实际选项文本已经改变，指纹却完全相同，新审批被基线吞掉。

另有同行双审批误报。回放 `Permission required    Approve command`，实时只擦除左栏。`TerminalHints.swift:21–25` 仅提取首个匹配字段，原右栏没有进入基线，随后被误判为新审批。

### P1 · 未启动会话提前分离，满环及清理反馈丢失

`TerminalSessionCore.swift:185–191,228–234,260–289`、`TerminalSessionInputGate.swift:41–55,206–210`、`TerminalSessionParserDriver.swift:349–358`

`send()`、`paste()` 允许在 `start()` 前调用，初始准入代次也相等。

若解析队列尚未处理输入，连续提交 65,536 B 和 1 B，随后在首帧前调用 `detach()` 或 `close()`：

- 首笔预留成功，第二笔记入 `.queueFull(bytes: 1)`。
- 关闭队列清理首笔，记入 `.discarded(bytes: 65536)`。
- 未启动结束路径永久取消帧定时器，仅发布本地终态，绕过 `TerminalSessionEventHandler.swift:402–409` 的反馈排空与最终发布。

两条反馈均无法保证送达。这是 Core 内部已接纳输入及拒绝反馈的处置问题。

### 非阻断

- 满环测试证明了预留槽与写环合计 128 项的上限，未单独证明拒绝瞬间已有 128 项全部完成编码。
- `TerminalSessionDeliveryTests.swift:68–72` 未独立断言解闸后释放完成与公开分离返回的瞬间先后，生产代码已有明确等待关系。
- 未发现其他新增的锁顺序、重复恢复等待者或重复分离阻断问题。

## 3. 最终裁定

**REJECT（不可合入）。**

阻断依据仅为裁定 1 的未启动终态反馈丢失，以及裁定 2 的审批基线误报、漏报。

Q1/Q2 不计入结论。本次为只读静态复审及归档证据核验，未修改文件，未重新运行构建或测试。