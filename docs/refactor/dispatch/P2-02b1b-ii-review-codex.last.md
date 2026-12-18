# P2-02b-1b-ii 首轮审查

**裁定：REJECT，退回一轮修复。暂不合入。**

正常存档与冷恢复主链路成立，真实 netd 验收也有可信证据。但账号隔离、撤权竞态、关闭结果和存档提交一致性仍存在实质性问题。其中两条可以直接造成其他账号存档被删除或已退出账号的存档重新出现。

本次全程只读，未修改文件、未执行构建或测试。审查覆盖未提交补丁及新增文件，并核验了已有测试产物。

## 一、审查基线

| 项目 | 核验结果 |
|---|---|
| Worktree | `/Users/y/data/ios/sshmon-wt/p2-02b1b-ii` |
| HEAD | `e2bf104`，包含 `1bd457e` |
| 源码范围 | 43 个 Swift 文件，含 14 个未跟踪文件 |
| 契约 | 主工作区 P2-00 §2、§3、§6、§13.8、§13.9 及最新用户裁定 |
| 源码一致性 | 当前源码快照与最终 direct 门禁 `source-end.txt` 完全一致 |
| 验收摘要 | 原始 `summary.txt` 与归档逐字节一致 |

以下生产代码行号均相对于 `Packages/SSHMonKit/Sources/SSHMonCore/Terminal/`，测试相对于 `Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/`。

## 二、阻断项

### B1｜严重：归属校验失败后仍能删除其他账号存档

**位置**

- `TerminalSessionLifecycle.swift:74–93,116–120`
- `TerminalCheckpointStore.swift:172–174`
- `TerminalCheckpointCoordinator.swift:254–260`

恢复阶段正确检查了账号、宿主、UUID 和显式 PTY，但是 `forget()` 的删除路径只传递 UUID。

**复现场景**

1. 账号 A 保存会话 X。
2. 账号 B 使用相同 UUID 和 A 的存档构造 Core。
3. 恢复被正确拒绝，进入 `.ended(policyDenied)`。
4. 用户关闭该失败标签，平台调用 `forget(terminating: false)`。
5. Store 直接删除 A 的文件，同时使该 UUID 下的旧保存任务失效。

现有 `TerminalColdRestoreAuthorizationTests.swift:47–92` 只检查恢复失败后的磁盘状态，没有继续执行关闭操作。

**修复要求**

增加带归属条件的内部删除操作，在协调器同一临界区检查账号、宿主、会话及有效代次，再决定是否删除及失效。不能通过缺失上下文、恢复失败或过期 Core 删除其他归属的文件。

补测错误账号、错误宿主、无可信上下文、同 UUID 已被新账号占用后执行 `forget(false)`。

依据为派发卡 §4.2、§7、§9.2 和契约 §13.9.1。

### B2｜严重：账号退出后，旧定时保存可以复活存档

**位置**

- `TerminalSessionCheckpointController.swift:150–156,191–200,237–245,359–381`
- `TerminalCheckpointCoordinator.swift:89–104,254–267`
- `TerminalSessionCore.swift:166–169`

当前 ticket 仅在真正捕获周期快照时取得。Core 没有将原始账号授权代次绑定到整个保存生命周期。

**复现场景**

```text
owner 收到输出，安排静默 2 秒保存
→ 1 秒时 removeAll(accountID: A)
→ 磁盘已清空，账号代次递增
→ 原定时器到期
→ 旧 Core 取得新代次 ticket
→ 旧画面重新落盘
```

无需任何新输出即可触发。旧 Core 后续显式保存、最终 detach 保存也存在重新取得有效 ticket 的问题。

现有 `TerminalCheckpointStoreConcurrencyTests.swift:245–349` 手工预先签发 ticket，绕过了这个实际调度窗口。

**修复要求**

- Core 初始化时绑定可信账号生命周期代次。
- 周期保存首次排队时绑定会话失效代次。
- 账号失效后，旧 Core 不得通过定时、显式、重附着或最终保存重新获得资格。
- 失效同时取消定时器及待处理的 dirty 请求。
- 使用手动时钟补测上述场景，包含尚无磁盘文件的账号及其他账号不受影响。

依据为派发卡 §4.2、§6、§9.2 和契约 §13.9.1。

### B3｜严重：权限撤销与最终 rename 没有统一串行化

**位置**

- `TerminalCheckpointCoordinator.swift:178–184,195–223`
- `TerminalSessionCheckpointController.swift:120–129,162–169,336–342`
- `TerminalSessionParserDriver.swift:408–413`

`finalizeCommit()` 持有目录锁，但 `isStillEligible()` 通过另一把锁读取资格后立即释放。权限变化不受目录锁约束。

因此存在以下交错。

```text
提交线程通过最终资格校验
→ 进入容量计算或 rename 前
→ 解析线程完成 owner → guest，或切换 PTY
→ 提交线程继续 rename
→ 已撤销资格的快照落盘
```

另一个确定问题是对象释放时只设置 `shutdown`，最终资格闭包没有检查该字段，已经进入后台提交的周期保存仍可能成功。

**修复要求**

让权限撤销、PTY 身份切换、永久关闭与最终资格检查及原子提交具有统一的串行顺序。禁止仅在 rename 前再增加一次独立布尔检查。

补测最终提交临界区内的降权、PTY 替换、对象释放，以及降权后重新取得 owner 的场景。必须检查磁盘实际内容。

依据为派发卡 §4.1、§5.2、§9.2。

### B4｜严重：恢复发布和损坏存档回退存在撤权窗口

**位置**

- `TerminalSessionEventHandler.swift:413–448`
- `TerminalSessionFeedback.swift:118–126`
- `TerminalSessionCore.swift:223–228,405–425`
- `TerminalSessionRestoration.swift:82–118`

存在两个独立窗口。

**正常恢复**：解析线程最后一次校验 token 后，将 `.restored` 排入 MainActor。此后如果账号被撤销，MainActor 仍会无条件应用旧标题、目录、偏移和恢复状态。后续检查发生在实际发布之后。

**损坏存档**：`restoreState` 抛错后，等待 `removeIfMatching()` 的过程中发生账号退出。返回后只检查 `isRestoreCancelled`，没有重新检查授权 token，仍可能使用原 PTY 执行 `.restore(0)`，或进入 `.new`。

**修复要求**

- 恢复发布携带原授权凭据，在 MainActor 实际应用前复核。
- 撤销时不能发布旧 `.restored`，不能留下可读取的旧画面或元数据。
- 所有恢复分支在异步等待后、启动 transport 前重新验证授权。
- 使用确定性屏障覆盖解析完成至主线程应用之间，以及损坏档清理期间的 `removeAll`。

依据为派发卡 §2.2、§4.2、§8.3 和契约 §13.9.1。

### B5｜高：恢复准备与历史只读模式存在生命周期和输入门漏洞

**位置**

- `TerminalSessionRestoration.swift:27–37,132–176`
- `TerminalSessionCore.swift:241–246,271–295`
- `TerminalSessionInputGate.swift:55–67,216–220,249–267`
- `TerminalSessionParserDriver.swift:99–101,266–276`
- `TerminalSessionStreamReader.swift:12–15`

三个场景需要处理。

1. `.historyOnly` Core 已构造、尚未 `start()` 时执行不同尺寸的 `resize()`，输入门仍是初始开放状态，可以调用 `transport.resize()`。
2. 带待恢复存档的自动模式在 `start()` 前执行 `send`、`paste`，同样可能进入现有写入队列。
3. 恢复任务虽然使用 `[weak self]`，但 `guard let self` 后跨整个异步恢复过程强持有 Core。恢复期间平台释放最后一个引用，`deinit` 无法及时取消恢复，仍可能迟到启动 transport。Reader 也在检查任务取消之前调用了 `start`。

这里第 1 项可直接通过 Fake 的调用记录验证。生产 attachment 在 idle 时可能没有实际远端 handle，但 Core 已违反只读调用边界。

**修复要求**

从构造阶段建立恢复准备门或历史只读门，历史模式仅允许本地布局调整。恢复任务不能跨整个等待过程强持有 Core，启动前必须处理取消。

增加构造后尚未启动的输入、粘贴、尺寸测试，以及解析被阻塞时释放最后一个 Core 引用的测试。

依据为派发卡 §2.1、§2.2 和契约 §13.9.2。此项不要求提前实施 2b-2 的控制权规则。

### B6｜高：保存状态与磁盘结果可能不一致，违反裁定 A

**位置**

- `TerminalSessionCheckpointController.swift:237–265,312–333`
- `TerminalCheckpointCoordinator.swift:389–393`

磁盘按照最后成功提交的 `saveOrder` 判断是否允许写入，状态按照最后一次结算的 `saveOrder` 判断是否接受结果。两者对失败的处理不同。

**复现场景**

```text
保存 A 已捕获，暂停在 beforeCommit
→ 新输出产生，保存 B
→ B 编码失败，状态结算 order=2，failure=.encoding
→ 放行 A
→ A 合法提交成功
→ applyOutcome 因 order=1 小于 2 丢弃成功结果
```

此时磁盘已有 A，`lastSavedAt` 仍为 `nil` 或更早的时间。用户看到的最近成功保存时间错误。

**修复要求**

分别维护最后实际成功提交和最新保存尝试的结算顺序，或者明确使被替代的旧提交失效。保证磁盘实际成功时间正确，同时较早画面的成功不得清除较新画面的失败状态。

补测旧成功晚于新失败、旧失败晚于新成功，以及保存后撤权再结算。

依据为契约 §13.8.1。

### B7｜高：删除失败时丢失真实宿主结局及保存状态

**位置**

- `TerminalSessionLifecycle.swift:74–93,114–124,209–214`
- `TerminalSessionCheckpointController.swift:438–445`
- `docs/refactor/cards/P2-02.result.md:805`

有两处确定的状态错误。

- 宿主自然退出并已确认退出码时，平台按裁定 D 调用 `forget(false)`。如果删除失败，当前代码固定返回 `.removalFailed(hostExitConfirmed: false)`，丢失已有的确认退出事实。
- 已进入终态后撤销存档资格，`applyRevocationOnParserQueue` 的发布被 `!isEnded` 拦截。若删除失败而标签保留，公开状态可能始终为 `.enabled + .io`，继续展示已经不可能恢复的保存告警。

此外，结果文件把「已结束」与「只读」统一交接为关闭时调用 `forget(false)`，与 §13.8.2 的未知宿主保护冲突。历史只读本身不能证明远端已退出。

**修复要求**

根据真实不可变宿主结局填写 `hostExitConfirmed`，终态后仍须完成资格状态发布。修正平台交接说明，未知归宿的只读历史只有在用户明确选择忘记时才删除。

补测自然退出后删除失败、失败状态下确认退出再删除失败，以及只读未知宿主关闭。

### B8｜高：容量淘汰失败或提交中途强退后可能永久超限

**位置**

- `TerminalCheckpointCoordinator.swift:195–249,400–441`

完整淘汰方案的预计算是正确的，但执行顺序为先替换目标，再逐个删除淘汰项。

当淘汰文件删除失败时，代码只记录错误，最终仍返回 `.committed`。如果在 rename 之后、淘汰完成之前 SIGKILL，重新创建 Store 仅扫描目录，不修复已超限的状态。

**复现场景**

容量只能容纳两份存档，已有 A、B。写 C 时计划淘汰 A，C 成功 rename，删除 A 返回 `EACCES`。磁盘现在有三份有效存档，Core 却报告保存成功。

**修复要求**

实现可恢复的容量提交过程，确保淘汰失败不得虚报完整提交成功，启动时能够识别并收敛中断状态。保留显示保护、原目标保护及失败时旧档完整性。

使用现有 `removeFile` 注入淘汰失败，增加提交中断后重建 Store 的确定性测试。

依据为派发卡 §9.1、§9.3 和契约 §6.2、§13.8.1。

### B9｜高：跨片合成恢复序列的存档一致性尚未闭合

**位置**

- `TerminalSessionParserDriver.swift:164–198`
- `TerminalSessionCheckpointController.swift:292–308`
- `TerminalCheckpointDriverTests.swift:320–334`
- `Connection/AirTTYPTYFrameSplitter.swift:215–236`
- `mesh/ptyhost/budget.go:29–32`

`.synthetic` 不推进真实偏移及代次，这部分正确。但它会改变 SwiftTerm 的解析续态，当前允许任意解析片之间保存。

若一个合成控制序列分段交付，第一段停在 `ESC [`，此时保存并强退，存档会包含半截合成 CSI。下次按真实偏移恢复时，宿主不会按真实输出偏移重新提供这段合成序列的剩余字节，后续真实字符可能被错误解释为 CSI 的结束字符。

矩阵第 43 行声称已经验证跨片，实际测试只注入了一个很短的 `"\r\nSYNTHETIC-OK"`，然后等待全部解析完成再保存。

**修复要求**

保证合成恢复片段中途产生的快照能够从其真实偏移独立恢复，不得将无法续完的合成解析状态带入下一次冷恢复。使用真实恢复控制序列跨段，在中间片间保存，再建 Core 验证后续真实文本、偏移和代次。

不得重算 Connection 的 `recoveryBytes`，不得引入第二个解析器。若冻结接口无法表达所需边界，按派发规则提交契约质询。

依据为派发卡 §5.2、§10C 和契约 §2 的合成段跨帧规则。

## 三、已经成立的实现

以下部分建议保留，返工无需推倒重写。

| 审查项 | 结论 |
|---|---|
| v2 外层格式 | 通过。大端版本和长度、binary plist、完整 UInt64、UUID 校验、状态长度及旧版本丢弃均已实现 |
| 单文件原子替换 | 通过正常及已覆盖的短写、rename 失败路径。同目录临时文件与替换方式正确 |
| 解析快照 | 通过。使用唯一解析队列的片间快照，同步取得解析偏移、代次、尺寸及插件元数据 |
| 冷恢复发布顺序 | 正常路径通过。MainActor 应用 `.restored` 后才启动 transport，有实际确认回调 |
| 冷恢复身份 | 正常路径通过。使用真实 PTY ID、`.observe`、`controlLease: nil` |
| 缺口处理 | 通过。保留存档偏移直到有序 `streamGap`，随后重置解析续态并立即采用 `resumeAt` |
| 代次 | 通过。已解析输出代次与可写代次分离，零字节、历史回放、无输出换代均有处理 |
| 历史只读 | 正常启动后通过。支持滚动、复制、搜索及本地布局，禁止主动连接和写入 |
| 托管资格 | 正常矩阵通过。owner observer 允许，guest controller 禁止，in-process 清除持久化 PTY 和代次，unknown 禁止保存 |
| 关闭拒绝 | 正常路径通过。复用不可变 `closeInternal()` 结果，没有读取可变 `lastCloseOutcome` 决定删除 |
| 单一路径 | 通过。未发现新增 transport 消费者、guard、解析器、合并器、输入队列或重连循环 |
| 禁止项 | 未发现新增 `try?` 吞决定性错误、固定睡眠、生产轮询或保留旧构造器的兼容分支 |

裁定 C 的前后台标签附着策略、裁定 E 的分屏数量与平台交互归属 05C/06C，本卡未接入 App 符合范围要求。

## 四、测试与证据审查

### 1. 门禁可信度

| 证据 | 实际核验 |
|---|---|
| 71 项矩阵 | 71 个唯一测试方法均在 SPM、TSan 日志中找到通过记录 |
| SSHMonKit | 816 executed，814 passed，2 skipped，0 failed |
| SwiftTerm | 205 executed，198 passed，7 skipped，0 failed |
| TSan | 215 executed，214 passed，1 skipped，0 failed，包含 R1–R3 |
| Release Bench | 编译通过 |
| direct | 12/12 步骤通过，6/6 必跑真实用例通过 |
| 源码对应性 | 最终门禁源码快照与当前补丁一致 |

最终验收目录为 `.build/test-all/20261214-124418-35469/`。

**RED-first 无法认证。** 未找到该段实现前的失败日志、预期失败断言或可核验的先红后绿记录。当前证据能证明最后测试通过。派发卡没有把 RED-first 单列为硬门禁，此项单独列为非阻断。

### 2. R1–R3 真实 netd

| 场景 | 核验结果 |
|---|---|
| R1 连续冷恢复 | 可信。同一 PTY 与 PID，两个恢复偏移分别为 335、904，两次均有非空离线回放，最终偏移 1473 |
| R2 离线缺口 | 可信。请求 386，实际从 755852 回放，收到一次缺口，下一次从 1804625 无缺口续接 |
| R3 在线溢出与强退 | 可信。独立 observer 子进程、真实 19 字节 synthetic、SIGKILL(9)、宿主存活、磁盘重载偏移 4250713、最终偏移 4250964 |

R1、R2 使用同一测试进程中的独立客户端、Core 和磁盘重载路径，符合派发卡要求。R3 确实使用了独立被测进程，没有用正常 detach 冒充强退。

**R3 的证明范围需要更正。**

- `TerminalCheckpointNetdIntegrationTests.swift:434–459` 在确认保存完成后才发送 SIGKILL。该证据证明已提交存档的强退恢复，未覆盖写入或淘汰中途强退。
- `Tests/Fixtures/TerminalCheckpointClient/main.swift:165–189` 记录的是缺口前后真实输出边界。`P2-02.result.md:792` 将 `601011 → 3201841` 描述为 synthetic 处理前后偏移，口径错误。缺口负责推进到 `3201841`，合成段自身应保持 `3201841 → 3201841`。
- `main.swift:369–374` 只设置暂停标志，没有等待 observer 实际进入暂停或 L2 容量等待。真实溢出结果可信，但派发卡 §11 要求的背压过程证据仍应补齐。

### 3. 测试确实测到的行为与遗漏

已有测试中，片间快照恢复后补齐剩余字节、启动前检查真实帧、半截 UTF-8/CSI/OSC/DCS/APC 延续，以及关闭拒绝后的合法再次保存，都属于有效行为测试。

需要补齐的主要是跨组件竞态。当前 Store 测试多数从已经发出的 ticket 开始，取消恢复测试则在启动后立即取消，未真正暂停于解析、发布和最终提交的关键窗口。

零字节段测试实际存在于 `TerminalCheckpointDriverTests.swift:374–390`，矩阵第 45 行的方法映射应修正。

## 五、非阻断项

1. **恢复快照长期占用内存。** `TerminalSessionCore.swift:73,163` 使用 `let restoringCheckpoint` 持有完整存档直到 Core 释放。单份不透明状态上限 32 MiB，分屏场景应在恢复决策完成后释放。

2. **显式保存缺少有界合并。** `TerminalSessionCheckpointController.swift:245–267` 每次请求创建独立捕获和后台任务，`TerminalSessionFeedback.swift:94,114` 的完成回调数组可以持续增长。建议相同 dirty 序号共享提交和结算，保留所有等待者的完成保证。

3. **Store 初始扫描成本偏高。** `TerminalCheckpointCoordinator.swift:400–441` 在初始化期间逐份读取并解码完整存档，还持有注册表锁。建议扫描阶段只读取必要元数据，避免多会话冷启动时阻塞主线程。

4. **代码可维护性。** Controller 同时承担资格、时钟、捕获、提交、状态结算和生命周期撤销，存在大量单行多语句。建议按资格状态机、保存调度、提交结算划分职责，保留唯一实现。

5. **TSan 子进程证据不完整。** `TerminalCheckpointNetdFixture.swift:352–369,382–391` 将独立客户端 stderr 单独重定向，在成功路径清理目录。主日志零告警不能独立证明被强退子进程没有告警，应归档并检查其 stderr。

6. **测试断言精度。** `TerminalCheckpointNetdIntegrationTests.swift:49–53` 的编号验证检查每个编号出现一次，没有检查顺序。iOS 文件保护断言也尚无 iOS 运行时执行证据。

## 六、可直接派发的返工清单

建议本轮限定为以下四组，禁止扩大到 Connection、SwiftTerm 或 App 的生产迁移。

| 分组 | 修复范围 | 必须新增的确定性验收 |
|---|---|---|
| A．Store 与资格 | B1、B2、B3、B8 | 跨账号关闭不误删、静默定时器注销不复活、最终提交与降权交错、释放后迟到写入、淘汰失败与中断重建 |
| B．冷恢复与生命周期 | B4、B5、B7 | 发布前撤权、损坏档回退前撤权、启动前输入和远端 resize、恢复中释放 Core、确认退出后删除失败 |
| C．快照与保存状态 | B6、B9 | 成功失败逆序结算、跨片 synthetic 中途保存再恢复、磁盘时间及失败状态一致性 |
| D．证据与维护 | 矩阵、R3、结果文件、非阻断项 | 实际暂停及容量等待、合成段前后解析偏移、子进程 TSan stderr、编号顺序、纠正平台交接语义 |

返工时先保留新增回归测试在当前补丁上的失败证据，再实施修复。完成后重新执行 SSHMonKit、SwiftTerm、定向 TSan、真实 netd R1–R3、Release Bench 编译、未接线检查及独立 direct 全量门禁。

**最终结论：REJECT。** 现有主链路可以保留。优先修复 B1–B4 的账号及授权隔离问题，再完成其余一致性与生命周期修复。现有绿色门禁不能豁免这些尚未覆盖的竞态。