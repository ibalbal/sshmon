**需改，暂不建议派发。** 新卡已吸收上一轮大部分建议，但 B4 仍有实质性竞态，B6、B7 与后续卡存在契约冲突。按现版本实现，尚不足以冻结 Connection 接口。

以下行号均以当前工作区为准。「契约」指 `P2-00-interface.md`，「本卡」指 `P2-02b1a-agy.md`。

## 一、B1–B7、M1–M9 逐项复核

| 项目 | 结论 | 复核结果 |
|---|---|---|
| B1 文件白名单 | 需改 | 上轮列出的遗漏已补，新增方案又引入文件遗漏及归属交叉，见第四节 |
| B2 冷恢复与偏移测试 | 通过 | 行 56–58 已完整吸收 |
| B3 同流恢复 | 需改 | 新事件正确，重复 connected、Core 与插件映射尚未闭合 |
| B4 真实输出代次 | **阻断** | 方案可实现，但旧输出入环竞态、边界裁剪、输入安全尚未解决 |
| B5 多生产者背压 | 需改 | 队列规则基本正确，旁路缓存与大事件预算仍有缺口 |
| B6 回放状态机 | 需改 | 中断规则合理，旧条款、overflow 与正常终态仍冲突 |
| B7 初始控制权 | **阻断** | 来源正确，shared 语义、输入交接顺序与现有实现冲突 |
| M1 P2-11 衔接 | 通过 | 行 3、13、27、47–48 与 A.5–A.8 基本一致 |
| M2 统一输出接口 | 需改 | 已统一有序输出，遗漏 P1 `inputEvents` 兼容约束 |
| M3 三种偏移 | 需改 | 负责人已明确，§1 旧文及无输出时的基准仍需修订 |
| M4 关闭与取消 | 需改 | 已区分主要路径，缺 detach 排空责任及 close 被拒语义 |
| M5 不重复认证 | 通过 | 行 65 已有独立验收，建议补必要认证成功正例 |
| M6 真实背压测试 | 通过 | 行 40、54、63 已吸收，另补夹具调用方归属 |
| M7 冻结与存档权限 | 需改 | 冻结范围正确，可信身份来源尚未指定 |
| M8 平台体验边界 | 通过 | 行 42、80–81 已正确划分 |
| M9 门禁证据 | 通过 | 命令与过滤器齐全，建议结果显式列真实进程用例 |

## 二、B4 专项审查

### B4.1 阻断：旧 shell 最后一批字节可能尚未入环

证据：

- `stream_pty_reconnect.go:57–63,222–235` 使用 `io.Pipe` 合并 stdout/stderr，等待复制完成。
- `ptyhost/session.go:119–125,150–194` 先 Read，再单独加锁入环，期间可能等待 controller 释放空间。
- `stream_pty_ssh_open.go:203–207` 换壳后立即安装新 leg。
- `ptyhost/route.go:32–40` 在锁内增加代次。

`io.Pipe.Write` 返回只能证明旧数据已被 Read，不能证明已写入回放环。

合法时序：

```text
旧 shell 最后 4 KiB 已 Read，尚未入环
ShellReplaced 记录 atOffset = 10000
旧 4 KiB 入环，实际占用 [10000,14096)
新 shell 开始输出
```

这会把旧输出标成新代次。仅给 `ShellReplaced` 加锁不能解决。

**需改：**「ptyhost 在回放环旁记录代次边界」→

> SSHCore 输出生产与换代必须建立明确顺序。旧 leg 已读取但尚未提交的全部真实字节归属于旧代次，完成提交后才能确定新代次起点。可采用入环完成确认或携带生产代次的有序交接。不得仅在 `ShellReplaced()` 时读取 `totalBytes`。新增确定性测试，在 Read 完成、入环前暂停并触发换壳。

### B4.2 环裁剪与连续换壳

`pump.go:45–53` 当前逐代递增发送通知；`ring.go:86–115` 覆盖数据时没有边界维护；`attach_leg.go:76–101` 实际回放起点还可能向前对齐。

**需改：**「随环裁剪，有界」→

> 环始终保留覆盖当前 baseOffset 的有效代次及其后边界。按实际 replay cursor 生成首项 `{offset: replayFrom, generation: 覆盖该偏移的代次}`，不能直接过滤掉所有早于 replayFrom 的边界。边界快照与 cursor、currentOffset、当前代次在同一锁内取得。
>
> 同一偏移连续换壳且中间无真实输出时，历史段表只保留最后有效代次。在线尚未发送的换代通知独立处理，禁止依据已裁掉的历史边界推算。明确是否允许合并连续无输出的换代通知。

还需规定数组编码上限。`frame/jsonline.go:12` 的开流首部限制为 64 KiB，`frame/pty.go:16` 单帧限制为 1 MiB。随环裁剪不能保证 JSON 一定装得下。

### B4.3 `atOffset` 倒退、回放终点与重启

**需改：**「边界倒退、代次倒退按非重试协议错误」→

> 同一有效 PTY 流内，`atOffset < 当前真实接收偏移` 为协议错误，不回标已交付字节。允许 `atOffset == 当前偏移`，允许同偏移代次递增。换链时废弃旧链路未消费的代次边界，以新快照重建。
>
> `replayBoundary` 同时携带当前 `shellGeneration`。非空回放只列 `[from, until)` 内的输出代次，抵达 until 后使用当前代次，涵盖换壳后尚无新输出的情形。
>
> 单调性仅限同一有效宿主会话。ptyhost 重启导致原会话消失时，冷恢复结束，运行中按 Q44 新开，清空旧边界、偏移和排队输入。不得沿用旧代次比较基准。

注意历史回放代次低于当前可写代次本身合法，不能误判为代次倒退。

### B4.4 Wire 字段名冲突

**需改：**契约 §8.3 行 725 的 `{"type":"shellReplaced","generation":G,"atOffset":O}` →

> `{"type":"shellReplaced","shellGeneration":G,"atOffset":O}`，两字段必填，`atOffset` 显式编码 0。`replayGenerations` 数组元素才使用 `generation`。

现有 `proto/models.go:799`、`PTYControlWireTypes.swift` 和 golden 均使用 `shellGeneration`。

### B4.5 输入安全仍缺最后一道保证

`attach_input.go:62–72` 检查角色后直接写 PTY，`stream_pty_reconnect.go:64–69` 写入时读取当前 leg。客户端尚未收到换壳通知的旧输入仍可能写入新 leg。背压会扩大这一窗口。

**需改：**「仍立即发送（输入安全需要尽早知道）」→

> 换代通知优先发送。宿主对输入另有代次校验，输入只能写入所绑定的 shell leg。换代前已在途、尚未确认新代次的输入不得落入新 shell，拒绝后按 `inputDropped` 反馈。测试覆盖换代通知因输出背压而延迟、旧输入同时到达。

这需要 Claude 补定输入代次或确认机制，不能只靠 Swift 收到通知后清队列。

### B4.6 更简单的方案

**建议优先考虑**保留宿主环旁的代次记录，输出时由 Go 按代次切块，在输出代次变化前发送独立 `outputGeneration` 控制帧。`shellReplaced` 继续优先通知当前可写代次。

这样可以删除 `replayGenerations` 大数组与 Swift 多边界管理，回放、实时、overflow 统一由宿主输出游标决定代次。仍须解决 B4.1 的生产顺序和 B4.5 的输入安全。

若保留 Claude 原方案，也可以实现，但必须补齐上述约束。

## 三、1b / 2b-2 消费契约

### B3 同流恢复

**需改：**契约行 149「此前已连接或已在重连，再收到 connected 才发 reconnected」→

> 仅从已进入重连的状态转换到 connected 时发一次 reconnected。初始 connected、重复 connected、仅 route 更新不发。Core 恢复最近有效的 attached 状态，reconnectFailed 只产生操作反馈。

同步修订契约行 235、304 和 `P2-02b1b-codex.md:27`，目前均遗漏 `reconnected`。

### B6 回放中断

**裁定方向通过。** 新边界取代旧回放、`ended` 中断回放均不发虚假的 `replayEnded`，1b 按输出 `kind` 隔离副作用即可。

**需改：**契约行 114、142–143、578、648 的「每次附着恰好一次」「至多三段」「直到 replayEnded」→

> 每个完整结束的回放段恰好发一次 replayEnded。被替换、终止的段不发。副作用由每段 kind 独立决定，不依赖必然配对的开始与结束事件。单帧按全部有效边界切分。
>
> 明确 overflow 跨越旧回放终点是否属于正常完成，尤其是换链前的 `overflow_reset → replayBoundary`，不得先按旧规则误发一次结束。正常 exit 早于声明终点须明确属于协议错误还是允许中断。空回放含流内换链均立即结束。

另补：合成段不更新存档代次。换壳尚无新输出时，存档保留最后已解析真实段代次；1b 增加该实际存档测试。

### B7 控制权与输入交接

**需改：**契约 §3 行 225、233 和 `P2-02b2-codex.md:21–28`「旁观时不写入」→

> Core 保留实际 role 和 writeMode，另派生 canWrite。已确认角色且 `controller || shared` 才允许输入。exclusive observer 拒绝，shared observer 允许，未知或切换中禁止补发。覆盖两种 observer 的 send、paste、自动应答及排队输入测试。

**需改：**契约行 158–159「controlChanged 早于转移」与「旧附着最后输入处置先于替换附着事件」→

> 先结束旧附着事件并完成旧输入归属判定，再交付新 attached、controlChanged，之后才能实际补发。成功补发的 flushed 归新附着，旧输入丢弃只报告一次。明确排队输入在新角色无权写入时的最终处置。

当前 `ConnectionClient.swift:54–66` 在返回 handle 前就调用 `attachments.attach`，`AirTTYClientPTY.swift:226–249` 随即补发。必须拆开接管与放行，否则顺序无法成立。

### 其他应改项

- **B5**「控制事件计事件数」→ 明确可变长度控制负载、SSE 与输入反馈旁路的容量；1 MiB 输出进入 256 KiB L2 时明确拆段或单项超额规则，禁止永久等待。
- **M2**「inputDropped 进有序序列」→ 保留直接使用 `PTYHandle.inputEvents` 的 P1 契约，attachment 不重复消费；覆盖 `ConnectionPTYInputTests.swift:226–237`。
- **M3** 契约行 67「存档与续接只使用已完成解析偏移」→ 存档与冷恢复使用解析偏移，运行中续接使用 L2 已交付偏移；初值 replayFrom，已交付 gap 更新为 resumeAt，纯 synthetic 不推进。
- **M4**「close 结束宿主进程」→ controller 可结束，observer 即使 shared 也可能被拒（`attach_input.go:121–133`）。明确拒绝反馈及 detach 时由 Core 排空已接纳事件后执行最终存档。
- **M7**「可信打开上下文」→ 指定本机、同账号 peer、共享访客的权威字段及传递路径。建议从已鉴权 `Caller` 经开流响应传递。补 owner、guest、nil 三种测试，禁止全部返回 nil 规避存档。
- **M5/M9** 补「不得关闭 interactive 规避认证；合法新挑战可呈现一次；结果列全量门禁真实进程用例名称及结果」。

## 四、swarm 文件归属

| 现有归属 | 建议调整 |
|---|---|
| 主 agent 定事件、S1 扩展 handshake、S2 修改 attachment | 三者实际位于 `AirTTYTerminalAttachment.swift:4–30`。主 agent 先独占抽出共享声明，冻结后交 S2 独占原文件，S1 只实现协议 |
| G 仅允许修改四个 ptyhost 文件 | 增加 `session.go`、`ring.go`、`arbitration.go`、`attach_input.go`、必要的 `create.go` 及对应测试 |
| G 的 connsvc 范围 | 增加 `stream_pty_reconnect.go`、`stream_pty_ssh_open.go`、`stream_pty_generation_test.go`、`stream_regression_test.go`，明确包含 `stream_pty_peer_test.go` |
| G 的 proto 范围 | 明列 `models.go`、`stream_open.go`、`control_protocol.go`；如需连接层控制常量，增加 `mesh/conn/wire_pty.go` |
| 主 agent 的 golden | 明列同步更新 `p2/pty.control.shellReplaced.json` 和 `p2/pty.control.session.replay.json` |
| T 删除轮询 | 增加 `ConnectionEventSocketTests.swift:163,205`，仍调用 `connectionTestEventually` |
| S2 多来源背压 | 必要时允许修改 `ConnectionEventStore.swift` 的订阅交付；其 `session()` 当前使用无界 AsyncStream |
| 禁改 Terminal 其他文件 | `TerminalLinkSignal` 位于 `TerminalSignal.swift`，`ActivityDetector+Plugin.swift` 有穷尽 switch，`TerminalSessionPlugin.swift` 有门控。明确全部交 1b，或放行给主 agent，不能同时要求本卡同步增加又禁止修改 |

当前 `ACTIVE.md` 仍显示 P2-11 占用中，本卡的前置检查正确，应保留。

**最终建议：先由 Claude 补定 B4 的生产顺序与输入安全、B7 的权限及交接顺序，再派发。** 其余修订可一次合并进契约与三张派发卡。

本次仅做静态只读审查，未修改文件，未运行构建或测试。