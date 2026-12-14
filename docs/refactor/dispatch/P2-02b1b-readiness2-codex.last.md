# P2-02b-1b 规格就绪审查

**结论：第 i 段需要立即补发修正。第 ii 段可以完成规格冻结，等第 i 段合入后派发。**

本次只读核对了主工作区 `34fc7cf` 的契约、派发卡、2b-1a 交接记录及已合入源码。未修改任何文件，未运行构建或测试，也未评价 agy 正在编写的未合入实现。

## 一、补定 1–7 正确性审查

判定依据是 P2-00 §2 最后的「2b-1a 阻断修复补定」优先于此前冲突条款，其余条款继续有效。

| 补定 | 结论 | 必须修正的内容 |
|---|---|---|
| 1 事件全集 | 需补充 | 路由变化、控制状态、拒绝反馈必须有实际消费语义 |
| 2 合并器边界 | 需修正 | 缺口本身更新解析偏移，首次附着与新开建立新基线 |
| 3 `replacedSession` | 需修正 | 分离可写代次与输出代次，处理同一 PTY 跨附着换代 |
| 4 输入计数与提示 | 无 | — |
| 5 关闭被拒 | 需修正 | `.ended` 不等于宿主确认进程退出 |
| 6 `detach()` | 需修正 | 明确排空范围，解决与 §2 的顺序冲突及 Fake 行为差异 |
| 7 重连信号 | 需修正 | `reconnectFailed` 不得覆盖连接状态 |

### 1. 补定 1：事件穷举正确，但存在遗漏的必需处理

冻结的 `AirTTYTerminalEvent` 确实是卡上列出的 14 个 case，没有遗漏枚举项。

问题是 `routeChanged` 只被列举，没有规定如何更新。`AirTTYTerminalAttachedInfo` 是不可变值，若只处理 `.attached`，后续 `reconnected` 会恢复过期路由。

另外，原卡第 1 节要求 `controlRole`、`inputNotice` 保持默认值，补定 1、4、5 又要求写入这些字段，两者冲突。

**改正规则**

- `.routeChanged(route)` 更新最近有效附着信息中的路由。当前为 `.attached` 时同步更新 `state.link`，处于 `.reconnecting` 时保留该状态并更新恢复用的附着信息。
- `.controlChanged` 保存实际 `role`、`writeMode`、控制方信息。未确认角色不得当作 controller。
- `.controlDenied(.write)` 与 `.controlDenied(.close)` 分别映射一次 `.denied(reason:)`，只有后者结算未决关闭。
- 补定 1、4、5 覆盖原卡「字段保持默认值」。第 i 段完成事件到状态的映射，2b-2 负责 Core 输入准入限制与按键编码，不重复产生输入提示。
- 回放只抑制输出产生的副作用，不抑制独立的控制、拒绝、路由和输入反馈事件。

依据：[契约 §2、§3](docs/refactor/cards/P2-00-interface.md#L161)、[AirTTYTerminalEvent.swift](Packages/SSHMonKit/Sources/SSHMonCore/Connection/AirTTYTerminalEvent.swift#L74)。

### 2. 补定 2：必须明确 `streamGap` 直接推进解析偏移

当前文字容易实现成「遇到缺口只重置 parser，等下一段真实输出再改偏移」。

这会产生实际错误。例如已解析至 100，收到 `streamGap(1000)` 和合成恢复序列，尚未收到真实输出就存档。若存档仍写 100，下次恢复又从错误位置请求。

**改正规则**

| 事件 | 解析队列上的偏移处理 |
|---|---|
| 首次新建附着 | 建立 `replayFrom` 基线，允许非零 |
| 从有效存档恢复 | 初值为存档 `streamOffset` |
| 同一 PTY 续接 | 保留已解析偏移，等待显式缺口 |
| `streamGap(resumeAt: R)` | 前序字节解析完成后，重置 parser，立即设置 `parsedOffset = R` |
| `.synthetic` | 正常解析，偏移不变 |
| `.live` / `.replay` | 检查真实段起点连续，按每片实际消费量推进 |
| `replayEnded` | 只作屏障，不自行修改偏移 |
| `replacedSession` | 等前序解析完成后建立新 PTY 的 `replayFrom` 基线 |

同一 PTY 内，真实段起点与当前偏移不符且没有显式缺口，才按协议错误处理。不得用 `attached.replayFrom` 提前跨过尚未处理的缺口。

协议错误终止本地消费时须释放 transport，不能调用 `close()` 误杀托管进程。

依据：[契约 §1 规则 5](docs/refactor/cards/P2-00-interface.md#L67)、[AirTTYPTYFrameSplitter.swift:95–110](Packages/SSHMonKit/Sources/SSHMonCore/Connection/AirTTYPTYFrameSplitter.swift#L95)、[AirTTYTerminalAttachment.swift:331–353](Packages/SSHMonKit/Sources/SSHMonCore/Connection/AirTTYTerminalAttachment.swift#L331)。

### 3. 补定 3：新 PTY、可写代次、输出代次必须分别处理

`attached.shellGeneration` 是附着时宿主当前的可写代次。输出段的 `shellGeneration` 才是产生这些字节的代次。

两者可以不同，尤其是跨代历史回放。

此外，运行中重新附着同一 PTY 时，`replacedSession == false`，但宿主可能已经换过 shell。当前 attachment 不保证这种情况另发一次 `.shellReplaced`。

**改正规则**

- 每次 `.attached` 均按解析顺序处理身份切换，不能越过旧附着已交付、尚未解析的输出。
- `replacedSession == true` 时保留画面，丢弃旧 PTY 未完成的解析状态，重建 PTY 身份、偏移和代次比较基线，产生一次换 shell 提示。
- 同一 PTY 重新附着时，若新 `attached.shellGeneration` 高于此前已确认可写代次，也产生一次换 shell 信号和提示。
- `.shellReplaced(generation:)` 更新可写代次，不推进偏移，不覆盖最后已解析真实段的代次。
- 存档代次单独维护。新 PTY 尚无真实输出时不继承旧 PTY 的输出代次。建议明确规定为 `nil`，收到首段真实输出后写入实际生产代次。
- 同一 PTY 的历史回放代次低于当前可写代次合法。不得因此误报协议错误或重复发换 shell 提示。

依据：[契约 §2 代次补定](docs/refactor/cards/P2-00-interface.md#L149)、[AirTTYTerminalAttachmentObservers.swift:251–305](Packages/SSHMonKit/Sources/SSHMonCore/Connection/AirTTYTerminalAttachmentObservers.swift#L251)、[AirTTYPTYActivity.swift:401–416](Packages/SSHMonKit/Sources/SSHMonCore/Connection/AirTTYPTYActivity.swift#L401)。

### 4. 补定 4：无

按冻结的四种输入反馈做现有映射即可。保留不低于零的减法，并且不要在 Core 中另外处理一次宿主 `inputDropped`。

### 5. 补定 5：`.ended` 只能证明附着结束

这是最影响第 ii 段数据保留的错误。

生产 attachment 在以下情况下均可能产生 `.ended`。

| 结局 | 能否确认进程退出 |
|---|---|
| `.ended(exitCode: 0, error: nil)` | 能 |
| `.ended(exitCode: 130, error: nil)` | 能 |
| `.ended(exitCode: nil, error: timedOut)` | 不能 |
| `.ended(exitCode: nil, error: daemonUnavailable)` | 不能 |
| `.ended(exitCode: nil, error: sessionNotFound)` | 不能用作关闭成功依据 |
| 主动分离的 `.ended(nil, nil)` | 不能 |

`AirTTYClientPTY` 对真实 `PTYFrameExit` 解码的是非可选 `Int32`。关闭超时、发送失败、未取得裁定的 EOF 则走错误终结。

**改正规则**

- 第 i 段实现 `close()` 的真实未决状态与裁定处理。`forget(terminating:)` 留到第 ii 段。
- `transport.close()` 返回只代表请求调用结束。
- `.controlDenied(kind: .close)` 清除未决关闭，保留附着，提示一次，允许再次关闭。
- `.controlDenied(kind: .write)` 不得清除未决关闭。
- 只有 `.ended(exitCode: .some, error: nil)` 确认宿主进程退出，退出码不要求为 0。
- 其他 `.ended` 保留实际错误并结束附着，不推断宿主已退出，不允许据此删除存档。
- 重复关闭合并，不新增第二个关闭定时器或重试循环。

依据：[契约 §2 阻断修复第 6 条](docs/refactor/cards/P2-00-interface.md#L217)、[AirTTYTerminalAttachment+Termination.swift:104–183](Packages/SSHMonKit/Sources/SSHMonCore/Connection/AirTTYTerminalAttachment+Termination.swift#L104)、[AirTTYClientPTY.swift:275–279](Packages/SSHMonKit/Sources/SSHMonCore/Connection/AirTTYClientPTY.swift#L275)。

### 6. 补定 6：排空顺序与保证范围需要重新写定

存在两处事实冲突。

- 契约 §2 第 165 行要求 Core 先排空、完成最终存档，再调用 `transport.detach()`。补定 6 写成先 `transport.detach()`。
- 已合入的 `stopExplicitly(.detach)` 会停止上游转发。它保证收尾反馈和 L2 终态，不保证所有已经进入 L1、尚未交付到 L2 的输出都继续交给 Core。

此外，当前 Fake 的 `detach()`、`close()` 直接调用 `finish()`，会清除剩余脚本并返回 EOF，无法验证补定 5、6。

**建议 Claude 明确用下面这条替代冲突文字，保持 Connection 冻结。**

1. `Core.detach()` 禁止新输入和自动应答，停止新增副作用，保留唯一事件消费者。
2. 调用 `transport.detach()` 停止上游，继续消费 L2 至唯一 `.ended`，包括最后的输入处置。
3. 已交付 Core 的全部输出和屏障在 L3 顺序解析完毕；第 ii 段在此处完成最终存档并等待写入结局。
4. `Core.detach()` 最后返回。未交付 Core 的 L1 数据依靠宿主从已解析偏移重放。
5. 不得取消唯一消费者来代替排空，不得把 `transport.detach()` 返回当作排空完成。
6. Fake 增加可脚本化的分离尾事件与关闭裁定，覆盖真实行为。

这样需要 Claude 明确修订 §2 第 165 行的旧顺序。否则第 i 段面对两套互相冲突的要求。

依据：[AirTTYTerminalAttachment+Termination.swift:250–275](Packages/SSHMonKit/Sources/SSHMonCore/Connection/AirTTYTerminalAttachment+Termination.swift#L250)、[AirTTYTerminalAttachment.swift:400–416](Packages/SSHMonKit/Sources/SSHMonCore/Connection/AirTTYTerminalAttachment.swift#L400)、[FakeTerminalPTYTransport.swift:60–68](Packages/SSHMonKit/Sources/SSHMonCore/Testing/FakeTerminalPTYTransport.swift#L60)、[2b-1a 返工 6](docs/refactor/cards/P2-02.result.md#L421)。

### 7. 补定 7：`reconnectFailed` 不是独立的持久连接状态

冻结契约明确要求手动重连失败保留原附着及连接状态。`TerminalSessionState.Link` 的定义也没有 `.reconnectFailed`。

**改正规则**

- `.reconnecting` 更新 `link`，向插件发送 `.reconnecting`。
- `.reconnected` 恢复最近有效的 `.attached`，包含其后收到的路由变化，向插件发送 `.reconnected`。
- `.daemonRestarting` 更新对应连接状态。
- `.reconnectFailed(error)` 产生一次可观察错误反馈，原 `link`、画面、附着信息、输入计数保持不变，不发送 `.ended`。
- `.ended` 才结束事件流。

错误反馈可以使用已有平台事件出口，不要自行扩展冻结的 `Link` 枚举。

依据：[契约 §2 第 149 行](docs/refactor/cards/P2-00-interface.md#L149)、[§3 状态定义](docs/refactor/cards/P2-00-interface.md#L307)、[AirTTYTerminalAttachment.swift:117–133](Packages/SSHMonKit/Sources/SSHMonCore/Connection/AirTTYTerminalAttachment.swift#L117)。

---

## 二、第 ii 段规格就绪

以下是原卡第 3 节与补定 8 最容易被实现错误的地方。标为「补定」的内容是本次建议 Claude 在派发前写实的规则。

### 1. 存档权限是多个条件的交集

补定 8 的「只看最近一次 `attached.accessScope`」容易被理解为 `.owner` 可以覆盖敏感策略。

应写成以下判定。

```swift
canPersist =
    verifiedContextExists
    && context.policy == .persist
    && latestAttached.accessScope == .owner
    && !persistenceInvalidated
```

| 上下文 | 最近附着权限 | 写盘 |
|---|---|---|
| `nil` | 任意 | 否 |
| `.doNotPersist` | 任意 | 否 |
| `.persist` | 尚无附着 | 否 |
| `.persist` | `nil` | 否 |
| `.persist` | `.guest` | 否 |
| `.persist` | `.owner` | 是 |

- `accessScope` 是判断本次附着权属的唯一来源。
- `role`、`writeMode`、路由、设备名、托管列表的 `opener` 均不能替代它。
- owner 旁观者可以存档，guest controller 不可以。
- 权限变化后，旧权限下尚未提交的保存必须失效。
- 禁止写盘不自动等于删除旧存档，删除按生命周期单独处理。

依据：[契约 §6.2](docs/refactor/cards/P2-00-interface.md#L652)。

### 2. 恢复授权与写入授权分开

**恢复前必须检查四个身份。**

| 身份 | 来源 |
|---|---|
| 客户端会话 UUID | `TerminalSessionCore.id` |
| 账号 | 可信 `TerminalCheckpointContext.accountID` |
| 宿主节点 | 可信 `TerminalCheckpointContext.hostNodeID` |
| 托管 PTY | 存档 `ptySessionID`，以及调用方明确指定的恢复目标 |

当前实现者最容易犯的错误是只比账号，或者将连接的 `attached.sessionID` 写成托管 `ptySessionID`。

确定规则：

- `checkpoint.sessionID == Core.id`。平台恢复时显式传回原 UUID。
- 账号、宿主均验证通过后才可安装 SwiftTerm 状态、标题、目录、画面与 scrollback。
- 调用方另有明确 `.restore` 目标时，PTY 身份也必须一致。
- 无可信上下文、未验证账号、任一身份不匹配，不能显示或使用该存档中的恢复参数。
- `.doNotPersist(.sensitive)` 等禁止写盘策略下，已有存档仍按 §6.2 校验。不能拿 `.owner` 补足缺失的当前账号证明。
- 归属不符不删除别人的文件。实际退出账号由 `removeAll(accountID:)` 负责。
- **补定**：拒绝不匹配的 `restoring:` 时，不得因 `opening` 默认值为 `.new` 而静默创建 shell。由平台重新选择合法打开目标。

### 3. 冷恢复必须有完整决策表

| 输入 | 恢复画面 | transport 行为 |
|---|---|---|
| 无存档 | 否 | 严格使用 `opening` |
| 有效托管存档 | 是 | `.restore(id, streamOffset)` |
| 有效非托管存档 | 是 | 不启动 transport，进入 `.ended` |
| 外层合法、内层损坏、有 PTY ID | 否 | 删除坏存档，`.restore(id, 0)` |
| 外层合法、内层损坏、无 PTY ID | 否 | 删除坏存档，按无存档处理 |
| 外层版本不符 | 否 | Store 丢弃，调用方按无存档处理 |
| 外层损坏，无法取得可信元数据 | 否 | 不使用损坏数据中的身份 |
| 归属不符 | 否 | 禁止按该存档打开 |
| `.restore` 返回 `sessionNotFound` | 保留已恢复画面 | `.ended`，禁止 `.new` |
| `.restore` 返回其他错误 | 保留已恢复画面 | 保留真实结局，由 transport 负责已有恢复策略 |

原卡遗漏了**有效非托管存档**这一分支。它和「损坏且没有 PTY ID」的处理不同。

另一个容易漏掉的冻结字段是 `attachIntent`。新建冷恢复参数使用：

```swift
AirTTYPTYResume(
    ptySessionID: id,
    resumeOffset: offset,
    attachIntent: .observe,
    controlLease: nil
)
```

不得将 `controlLease` 写入存档，也不得从旧状态推断 `.auto`。

现有 [ConnectionWireTypes.swift:53–69](Packages/SSHMonKit/Sources/SSHMonCore/Connection/ConnectionWireTypes.swift#L53) 正好提供这个默认行为。运行中重新附着的 lease 判断仍由 Connection 完成。

### 4. `restoreState()` 本身会改变 guard 的事件与渲染状态

P2-04 已合入后的 guard 并非简单反序列化容器。

- `restoreState` 解码后通过 guard 写事务安装状态，更新缓冲区、调色板、图片和渲染版本。
- 恢复时可能重新开启 DEC 2026。
- 恢复不会伪造一次备用屏切换事件。
- `serializeState()` 内部已经调用 `readContent` 并采集视口。
- guard 的解析操作可能执行 `DispatchGroup.wait()`。

因此必须：

1. 在第 i 段同一专用解析队列调用 `guard.restoreState`。
2. 不额外套 `withLock` 或 `readContent`。
3. 恢复成功后调用 `drainEvents()`，按恢复来源处理，禁止外部副作用。
4. 重新读取 `synchronizedOutputDeadline`，复用第 i 段的一次性超时驱动。即使随后没有输出或立即进入存档终态，画面也必须可以解除门控。
5. 恢复实际尺寸、scroll、标题、目录与解析偏移，再发布 `.restored`，随后启动 transport。
6. 不用一条合成输出、重新输入历史文本或第二个 guard 来重建恢复画面。

依据：[SwiftTerm/Checkpoint/TerminalCheckpoint.swift:220–240](Packages/SwiftTerm/Sources/SwiftTerm/Checkpoint/TerminalCheckpoint.swift#L220)、[CheckpointMetadata.swift:244–313](Packages/SwiftTerm/Sources/SwiftTerm/Checkpoint/CheckpointMetadata.swift#L244)、[P2-03 交接](docs/refactor/cards/P2-03.result.md#L44)。

### 5. 快照必须是同一个解析时点

一次保存捕获的完整内容应包括：

```text
SwiftTerm opaque state
Core.id
ptySessionID
parsedOffset
lastParsedRealGeneration
accountID / hostNodeID
cols / rows
title / workingDirectory
savedAt
保存顺序及失效凭据
```

禁止从已经节流发布到主线程的 `state` 回读标题、目录、尺寸或偏移。它们可能落后于实际解析状态。

必须分别处理：

- 同一 PTY 无缺口续接，保留未完成 UTF-8 和控制序列。
- `streamGap` 重置未完成状态，同时推进偏移。
- `.synthetic` 不改变偏移与输出代次。
- 换 shell 后尚无真实新输出，保留旧输出代次。
- 新 PTY 不继承旧 PTY 的输出代次与偏移。
- 非托管存档 `ptySessionID`、`shellGeneration` 均为 `nil`。

额外注意，SwiftTerm 的 `_pars` 初始状态是 `[0]`。恢复校验要求参数数组非空，缺口重置不能把它置为 `[]`，否则会出现「重置后能继续解析，但刚保存的存档不能恢复」。

依据：[EscapeSequenceParser.swift:594–603](Packages/SwiftTerm/Sources/SwiftTerm/EscapeSequenceParser.swift#L594)、[CheckpointMetadata.swift:223–235](Packages/SwiftTerm/Sources/SwiftTerm/Checkpoint/CheckpointMetadata.swift#L223)。

### 6. 异步保存至少有三种不同竞态

仅让 `TerminalCheckpointStore` 成为 actor 并不够。

| 竞态 | 必须保证 |
|---|---|
| 保存 A 较早捕获，保存 B 较晚捕获，A 最后到达 Store | A 不得覆盖已经提交的 B |
| 保存已在解析队列排队，随后 `remove` / `forget` | 保存抵达 Store 后不得复活文件 |
| 后台封装或临时文件写到一半，随后账号退出或权限失效 | 提交前重新检查资格，不得写回 |

**补定规则**

- 保存任务在首次排队时就绑定会话失效代次、账号失效代次和保存顺序。
- 失效机制必须覆盖尚未进入 Store 的任务。
- `removeAll(accountID:)` 即使该账号当前没有文件，也必须使该账号已有待保存任务失效。
- `forget` 永久禁止这个 Core 实例再发起保存。
- 最终资格检查与原子替换必须串行完成，中间不可存在允许删除插入的挂起点。
- 旧任务失效时只能清理自己的临时文件。
- 同一目录使用共享的 Store 协调写入与失效。不得由每个 Core 自行创建互不知情的 Store。
- 保存错误不降低已提交存档的有效性，不让旧任务覆盖后续成功结果。

当前 [TerminalCheckpointStore.swift:23–57](Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalCheckpointStore.swift#L23) 只有同步封装与同目录 `rename`，没有这些跨任务保证。

### 7. 容量按实际文件计算，不能先删旧文件再判断

- 默认总容量 `256 << 20`。
- 单份 SwiftTerm 不透明状态上限 32 MiB。外层头部和元数据也计入 Store 总容量。
- 替换时使用 `现有总量 - 同 UUID 旧文件大小 + 新文件大小`。
- 读取、列举、显示不得刷新最近写入时间。
- 候选按最久未成功写入优先，排除受保护会话和本次替换目标。
- 先算完整淘汰计划。没有可行方案时返回 `capacityExceeded`，不能先删一部分再发现仍然不够。
- `setDisplayed` 只决定容量保护，不代表标签页是否存在，不影响显式删除。
- 初始化仅清理本 Store 格式的遗留隐藏临时文件 `.<UUID>.tmp`，保留既有测试中的 `other.tmp` 等无关文件。
- 保留同目录原子替换、目录 `0700`、文件 `0600`、双端排除备份与 iOS 文件保护。
- 保留既有短写故障注入能力。

版本升级时还需同步修改当前 `TerminalCheckpointStoreTests` 中的 `[0, 1]` 头部断言和 `newer[9] = 2`。后者在升级后将不再代表不兼容版本。

### 8. 定时保存需要两个独立条件

建议冻结以下可确定性验证的行为。

- 首次解析输出后进入 dirty 状态。
- 最后一次输出后 2 秒保存。
- 持续输出时，从本轮首次 dirty 或上一次周期快照起算，最迟 30 秒保存。后续输出只推迟静默期限，不能推迟周期期限。
- 同一时刻两个条件命中时合并一次。
- 成功捕获后仍有更新，不得误清 dirty 状态。
- `saveCheckpoint()` 为显式保存屏障，调用方等待本次保存成功、失败或明确失效。
- `detach()` 为最终保存屏障。
- 使用注入的单调时钟控制调度，`savedAt` 单独使用可注入日期。
- 不依赖 App 被杀时一定收到退出回调。

### 9. 四种动作中，关闭与忘记不能共用删除路径

| 动作 | transport | 存档 |
|---|---|---|
| `saveCheckpoint()` | 保持 | 尽力保存 |
| `detach()` | 分离，保留托管会话 | 排空后最终保存 |
| `close()` / 自然退出 | 请求或确认结束 | 标签页存在时保留 |
| `forget(false)` | 活跃时分离，已结束时无需再次关闭 | 立即失效并删除 |
| `forget(true)` | 请求关闭，等待裁定 | 仅确认退出后删除 |
| `forget(true)` 被拒 | 保持附着 | 保留 |
| `forget(true)` 关闭结果未知 | 保留真实终态错误 | 保留 |

已结束标签页关闭，由平台调用 `forget(false)`。

无标签页的列表结束操作由 P2-05/06 在确认进程结束后删除对应存档。本卡没有平台标签页注册表，禁止使用 `setDisplayed(false)` 推断「没有标签页」。

### 10. 真实 netd 必须区分两种溢出

这是原卡验收最容易出现假通过的地方。

**离线落后**

宿主在重新附着时计算新的 `replayFrom`，attachment 交付 `streamGap`。这条路径不一定发流内 `overflow_reset`。

**在线旁观者落后**

宿主游标已经落后于回放环，才走实际 `overflow_reset → recoveryBytes → 真实输出`。

当前 Go 实现对 controller 施加背压，对落后的 observer 允许覆盖回放环。单独暂停 controller 消费无法可靠制造所需的溢出。

依据：[attach_leg.go:101–119](mesh/ptyhost/attach_leg.go#L101)、[session.go:187–219](mesh/ptyhost/session.go#L187)、[pump.go:191–250](mesh/ptyhost/pump.go#L191)。

**确定测试方案**

1. 使用源码构建的真实 netd 和本机托管 PTY。
2. 保留持续消费的 controller，另建 `.observe` 附着作为被测 Core。
3. 使用确定性屏障暂停 observer，controller 驱动固定编号的大量输出，直到已证明回放环覆盖 observer 的游标。
4. 恢复消费，验证实际收到 `streamGap` 和 `.synthetic`，记录恢复序列及后续真实输出。
5. 提交存档，再强退被测客户端进程，不调用正常 `detach()`。
6. 以独立新客户端重新加载磁盘存档，恢复同一 PTY，验证最终画面与偏移。

已有 `connection-ssh.go` 的交互 shell 只处理 4096 字节输入，不能直接依靠它生成足量输出。可以使用真实本机托管 PTY，避免修改冻结的 Go 与 Connection 文件。

---

## 三、第 ii 段对第 i 段的接口依赖

第 i 段必须交付下面这些真实能力，具体内部符号由 agy 自定。

| 第 i 段须具备 | 第 ii 段如何使用 |
|---|---|
| 唯一专用解析串行队列和 guard | 在片间执行序列化和恢复 |
| 解析工作能够插入两片之间 | 定时、显式、最终保存屏障 |
| 真实的 `parsedOffset` | 存档与恢复游标 |
| 最后已解析真实输出代次 | 存档 `shellGeneration` |
| 最近附着元数据、当前可写代次 | PTY 身份、权限、换代比较 |
| 解析队列持有的插件结果及实际尺寸 | 同时点快照 |
| 已实现的 `start` 与首次 intent 传递路径 | 恢复完成后再启动唯一 transport |
| 事件来源与外部副作用隔离 | 存档恢复期间复用 |
| DEC 2026 的事件排空及超时驱动 | 恢复状态后重新装定时器 |
| `detach` 的消费、解析完成信号 | 第 ii 段插入最终保存 |
| `close` 的未决、拒绝、宿主退出、错误结局 | `forget(true)` 的删除判定 |
| 可控 Fake、解析及消费屏障 | 确定性竞态测试 |

**第 i 段不得预留以下空壳**

- 空实现的 `saveCheckpoint()`、`forget(terminating:)`。
- 接收但忽略 `restoring:`、`checkpointing:`、`checkpoints:` 的初始化参数。
- 空的存档代理、默认无操作的保存回调、虚假的保存成功状态。
- 为第 ii 段新增另一个解析器、合并器、事件订阅或 transport 消费者。
- 仅为通过补定 5 测试而提前实现半套 `forget`。

第 i 段对补定 5 的验收应测试 `close()` 的裁定状态机。删除与否在第 ii 段通过真实磁盘结果验收。

---

## 四、第 ii 段确定性验收清单

以下测试名称为建议，验收以对应行为断言为准。

### A. 格式、快照与恢复

| 建议测试名 | 必须证明 |
|---|---|
| `testCheckpointV2RoundTripPreservesIdentityAndUInt64Offset` | v2 全字段往返，含超过 `Int64.max` 的偏移 |
| `testV1AndUnknownVersionsAreDiscarded` | 旧版本及未来版本不加载、不迁移 |
| `testCheckpointCapturesOneParsedSliceBoundary` | 暂停半批解析，快照与实际消费偏移一致 |
| `testCheckpointUsesParserMetadataBeforeMainActorPublication` | 主线程尚未发布时仍保存正确标题、目录和尺寸 |
| `testRestorePublishesScreenBeforeTransportStart` | transport 启动前已恢复画面、历史和 `.restored` |
| `testRestorePreservesPartialParserContinuation` | 半截 UTF-8、CSI、OSC、DCS 在无缺口恢复后正确续完 |
| `testRestoredDEC2026ExpiresWithoutFurtherOutput` | 无新输出时也能解除门控并取帧 |
| `testRestoreDoesNotEmitExternalSideEffects` | 恢复、回放、合成及迟到探测均不产生外部副作用 |

### B. 偏移、代次与首次打开

| 建议测试名 | 必须证明 |
|---|---|
| `testGapAdvancesCheckpointOffsetWithoutRealOutput` | 缺口后尚无真实输出即保存，偏移等于 `resumeAt` |
| `testSyntheticRecoveryChangesNeitherOffsetNorGeneration` | 合成序列跨片，偏移和代次均不变 |
| `testCheckpointTracksProducingGenerationAcrossReplay` | 历史回放低于可写代次仍保存真实生产代次 |
| `testShellReplacementWithoutOutputKeepsCheckpointGeneration` | 换代后无新输出，实际磁盘仍为旧代次 |
| `testReplacedSessionDropsPreviousPTYBaseline` | 新 PTY 不继承原偏移、身份或输出代次 |
| `testColdRestoreRequestsObserveWithoutLease` | 精确检查恢复 intent 和无 lease |
| `testMissingHostedSessionEndsWithoutNewShell` | 保留画面，启动一次，不新开 |
| `testCorruptOpaqueStateFallsBackToSamePTYAtZero` | 删除坏存档，按原 PTY 从 0 请求 |
| `testValidUnmanagedCheckpointNeverStartsTransport` | 有效非托管存档只显示终态 |
| `testNoCheckpointHonorsExplicitOpeningIntent` | `.new`、指定 `.restore` 均严格传递 |
| `testColdGenerationMismatchProducesOneNotice` | 代次不同时只产生一次换 shell 提示 |
| `testTwoConsecutiveColdRestoresPreserveExactOutput` | 两次恢复无重复字节、无跳跃、画面一致 |

### C. 权限、调度与保留

| 建议测试名 | 必须证明 |
|---|---|
| `testCheckpointPolicyAndAccessScopeMatrix` | 覆盖所有上下文、权限组合及 owner observer |
| `testRejectsForeignAccountHostAndSessionBeforeDisplay` | 账号、宿主、UUID、PTY 分别不匹配时零泄露 |
| `testScopeDowngradeInvalidatesPendingSave` | owner 转 guest/nil 后旧任务不能提交 |
| `testQuietAndContinuousCheckpointDeadlines` | 虚拟时钟验证 2 秒、30 秒及同时到期 |
| `testBackgroundSaveAwaitsItsOwnCommit` | 显式保存等待实际结果 |
| `testDetachDrainsThenCommitsFinalCheckpoint` | 尾部输出、输入处置、终态、最终写盘顺序正确 |
| `testCloseAndNaturalExitRetainCheckpointUntilForget` | 两种结束都保留，关闭已结束标签后删除 |
| `testForgetWithoutTerminationDetachesAndPreventsResurrection` | 不请求关闭，删除后不复活 |
| `testForgetTerminatingDeletesOnlyOnConfirmedExit` | 退出码 0 与非零均正确处理 |
| `testCloseDenialAndUncertainOutcomeKeepCheckpoint` | 拒绝、超时、EOF、断链均不误删 |

### D. Store 与真实链路

| 建议测试名 | 必须证明 |
|---|---|
| `testCapacityEvictsOldestWriteNotOldestRead` | 读取不影响淘汰顺序 |
| `testProtectedCapacityFailurePreservesPreviousBytes` | 空间不足报 `capacityExceeded`，旧文件逐字节不变 |
| `testReplacementChargesOnlyNetGrowth` | 替换不重复计算原文件 |
| `testInitializationRemovesOnlyOwnedStagingFiles` | 清理遗留临时文件，保留无关文件 |
| `testPartialWriteAndEncodingFailurePreservePreviousCheckpoint` | 编码、短写失败均保留旧档 |
| `testOlderSaveCannotOverwriteNewerCommit` | 故意逆序完成，最新结果获胜 |
| `testRemoveInvalidatesSaveQueuedBeforeStoreEntry` | 尚未进入 Store 的旧任务也失效 |
| `testRemoveAllInvalidatesInFlightWritesForOnlyThatAccount` | 删除与提交并发，不影响其他账号 |
| `testCheckpointFileProtectionAndBackupExclusion` | 文件权限、备份排除、iOS 保护 |
| `testRealNetdTwoColdRestoresKeepSameHostedPTY` | 真实托管身份与连续两次磁盘恢复 |
| `testRealNetdDetachedReplayGapResumesAtAdvertisedOffset` | 实际回放起点抬高，缺口处理正确 |
| `testRealNetdObserverOverflowCrashAndColdRestore` | 真实合成恢复序列、强退、再次冷恢复全链路成立 |

---

# 五、可直接派发给 agy 的第 ii 段完整卡

以下派发文已经包含前述修正规则。建议 Claude 先确认其中对旧 `detach` 顺序、新 PTY 无真实输出代次及身份不匹配处理的补定。

---

## P2-02b-1b-ii · 存档与冷恢复

你是 AirTTY 重构执行代理 agy，在独立 worktree `/Users/y/data/ios/sshmon-wt/p2-02b1b` 执行 **P2-02b-1b 第 ii 段，存档与冷恢复**。

### 0. 前置与范围

第 i 段必须已审查通过并合入，基线为包含其实现的派发 HEAD。开始前核对 `cards/ACTIVE.md`，确认第 i 段已释放相关文件。主工作区只读。

先读：

1. `docs/refactor/PLAN.md`、`TASKS.md`。
2. `docs/refactor/cards/P2-00-interface.md` §1、§2 全部补定、§3、§3.1、§6。
3. `docs/refactor/dispatch/P2-02b1b-codex.md` 第 3、4 节及末尾补定。
4. `docs/refactor/cards/P2-02.result.md` 中 2b-1a 与 2b-1b-i 交接。
5. `docs/refactor/cards/P2-03.result.md` 的解析、存档、DEC 2026 交接。
6. 已合入的 `TerminalSessionCore`、`TerminalCheckpoint*`、`TerminalPTYTransport`、`AirTTYTerminalAttachment`、SwiftTerm `Concurrency` 和 `Checkpoint` 实现。

允许修改：

- `Packages/SSHMonKit/Sources/SSHMonCore/Terminal/**`
- `Packages/SSHMonKit/Sources/SSHMonCore/Testing/FakeTerminalPTYTransport.swift`，仅限确定性脚本与测试支持。
- `Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/**`
- `Packages/SSHMonKit/Package.swift`，仅限确有需要的测试或独立测试客户端目标。
- `docs/refactor/cards/P2-02.progress.md`
- `docs/refactor/cards/P2-02.result.md` 新节「2b-1b-ii」。
- `docs/refactor/phase-2-evidence/p2-02b1b-ii-*`

不得修改 `Connection/**`、`App/**`、`mesh/**`、`Packages/SwiftTerm/**`、冻结契约及其他任务的测试。不得修改系统网络配置。

不 commit、不 push、不建分支。构建目录 `.build/p2-02b1b*`。只用 Gemini 4 Neon（XHigh），最多 3 个子 agent，按文件归属拆分，不监控子 agent。共享类型由主代理先确定。

本段不做 2b-2 的按键编码、OSC 9;4、控制权输入限制，不接入生产 App。

### 1. Core 接线

按契约 §3 补齐初始化参数及真实入口。

```swift
checkpoints: TerminalCheckpointStore
checkpointing: TerminalCheckpointContext?
restoring checkpoint: TerminalCheckpoint? = nil
opening intent: AirTTYTerminalOpenIntent = .new

public func saveCheckpoint() async
public func forget(terminating: Bool) async
```

复用第 i 段唯一的 transport 消费者、coalescer、专用解析队列、`TerminalStateGuard`、解析屏障、插件、渲染源和 DEC 2026 驱动。

禁止新增第二条字节路径、第二个 guard、第二个合并器、第二份输入队列、第二条重连循环。

第 i 段缺少必要能力时写进结果「质询」，不得绕过冻结接口。

### 2. 存档格式

扩展现有 `TerminalCheckpoint`，外层 `formatVersion: UInt16 = 2`。

增加：

```swift
public let shellGeneration: UInt64?
public let accountID: String
public let hostNodeID: String
```

保留现有 `AirTTYCP`、大端版本号和元数据长度、二进制 plist、原始不透明状态布局。同步修改编码、解码、初始化与既有测试。

版本不符直接丢弃，不迁移。外层损坏不加载，不使用未经校验的身份恢复。SwiftTerm 内层版本保持不变。

`sessionID` 必须是 Core UUID。`ptySessionID` 取附着的托管身份，禁止使用连接 `sessionID` 代替。

非托管存档的 `ptySessionID` 和 `shellGeneration` 均为 nil。

### 3. 解析时点与偏移

所有快照在同一专用解析队列两片之间执行。

每次直接调用一次 `try guard.serializeState()`，不嵌套 `withLock`、`readContent`，不二次压缩。

同时捕获已解析偏移、真实输出代次、实际尺寸、解析侧标题与目录、托管身份、上下文、保存日期及失效凭据。不得从异步发布后的主线程状态拼装。

后台只接收不可变快照，执行外层封装和原子写盘。

偏移规则：

- 真实输出按 `feed` 返回的实际消费字节推进。
- 缺口在同序屏障上调用 `resetParserState()`，立即将偏移设置为 `resumeAt`，设置 `restoreGap`。
- 合成输出正常解析，不推进偏移、不更新存档代次。
- `replayEnded` 不修正偏移。
- 存档代次取最后已解析真实段，历史回放代次低于可写代次合法。
- 同一 PTY 换 shell 后没有新真实输出，保留原输出代次。
- 新 PTY 重建偏移与身份，首段真实输出以前，存档输出代次为 nil。
- 旧 PTY 已交付输出全部解析完成后才能切换新 PTY 身份。旧解析时代的迟到保存不得覆盖新身份。

序列化失败记录错误码，保留上一份有效存档和偏移，不影响终端继续工作。

### 4. 权限与上下文

实现契约 §6.2 的 `TerminalCheckpointContext` 和完整 `Policy`、`Reason`。

只有可信账号及宿主上下文存在、策略 `.persist`、最近有效 `attached.accessScope == .owner` 且保存资格未失效时允许写盘。

以下情况禁止写盘：

- `checkpointing == nil`
- 任意 `.doNotPersist`
- 尚未取得有效附着
- `.guest`
- `accessScope == nil`
- 已忘记、账号资格失效或保存任务已过期

不得按路由、设备名、labels、opener、controller/observer 推断存档权限。

权限变化使旧资格下未提交的任务失效。禁止写盘不自行删除旧存档。

恢复前检查 Core UUID、可信当前账号、宿主节点及明确指定的 PTY 目标。未验证或不匹配时禁止安装画面、标题、目录、scrollback 或使用该存档恢复参数，禁止静默新开 shell。

归属不符不能删除其他账号文件。`.doNotPersist` 下已有存档仍按契约进行恢复身份校验。

### 5. 保存时机

实现可注入的单调时钟和日期来源。不得依靠真实等待完成测试。

- 输出解析停止 2 秒，保存一次。
- 持续输出每 30 秒保存一次，持续输入不得无限推迟。
- 两个截止条件同时满足只保存一次。
- `saveCheckpoint()` 立即安排片间保存，等待本次实际结果。
- `detach()` 在事件和解析排空后安排最终保存，等待实际结果。
- 未提交的较早快照不能覆盖较晚成功快照。
- 无新的 dirty 状态时不得由定时器重复保存。
- 失败保留旧档，不轮询重试。

平台进入后台和退出时调用 `saveCheckpoint()` 的接线交给 P2-05/06。

### 6. Store

扩展现有 `TerminalCheckpointStore`，保持 actor 与既有公开方法，补齐：

```swift
public init(directory: URL, capacity: Int = 256 << 20)
public func removeAll(accountID: String) async
public func setDisplayed(_ sessionID: UUID, _ displayed: Bool) async
```

保留短写注入测试能力。

**容量**

- 默认总量 256 MiB，按有效存档实际文件大小计算，包含外层元数据。
- 替换扣除同 UUID 旧文件大小。
- 以最旧成功写入优先淘汰，读取不刷新顺序。
- 保护正在显示的会话及本次替换目标。
- 先计算完整可行方案。空间不足返回 `capacityExceeded`，原有效存档及其他候选保持不变。
- 显示保护不阻止显式删除。

**并发与失效**

- 在保存首次排队时绑定会话和账号失效代次及保存顺序。
- `remove`、`removeAll`、`forget` 必须使此前排队及正在执行的保存失效，包括尚未进入 Store 的任务。
- 账号尚无文件时，`removeAll` 仍要使该账号旧任务失效。
- `forget` 后该 Core 不得重新保存。
- 最终资格检查与同目录原子替换串行执行，检查与替换之间不得挂起。
- 同一目录共享 Store 协调失效和提交。
- 覆盖旧任务晚到、删除与临时文件写入并发、权限降级、账号退出和保存逆序完成。

**文件与错误**

- 初始化清理本 Store 遗留的 `.<UUID>.tmp`，不得误删无关文件。
- 保留目录 0700、文件 0600、同目录临时文件和原子 `rename`。
- macOS/iOS 均设置 `isExcludedFromBackup`，iOS 保持 `.completeUntilFirstUserAuthentication`。
- 错误只记录操作与错误码，不记录终端内容、标题、目录、身份凭据或原始文件数据。
- 失败保留旧有效文件并清理本次临时文件。

### 7. 生命周期

| 动作 | 确定行为 |
|---|---|
| 暂时离开 | `saveCheckpoint()`，不结束托管进程 |
| `detach()` | 停止新输入，调用 transport 分离，保留唯一消费者至 `.ended`，排空 L3，最终保存后返回 |
| `close()` / 自然退出 | 标签页仍在时保留存档 |
| `forget(false)` | 立即使保存失效并删除，活跃时分离，已结束不再发关闭 |
| `forget(true)` | 合并未决关闭，等宿主确认退出后删除 |

关闭被拒清除未决请求，保持附着及存档，产生一次 `.denied`。

只有 `.ended(exitCode: .some, error: nil)` 确认宿主进程退出。超时、EOF、断链、`sessionNotFound`、`.ended(nil,nil)` 不得作为关闭成功依据。

普通写入拒绝不结算关闭。不得自行重试关闭或新开 shell。

`detach()` 必须保留已经交付到 L2 的输出和输入处置，不能取消唯一消费者。未交付的上游输出依靠宿主从存档偏移重放。此处以本条明确的顺序替代 §2 较早的分离顺序。

已结束会话关闭标签页由平台调用 `forget(false)`。无标签页的列表结束由平台处理，不使用 `setDisplayed(false)` 推断标签页不存在。

### 8. 冷恢复

恢复必须在 transport 首次启动前完成，不提前发出任何打开请求。

1. 无存档时严格按 `opening` 执行一次 `start`。
2. 有存档时先验证身份，通过后在解析队列调用 `try guard.restoreState(checkpoint.state)`。
3. 成功后排空恢复产生的 guard 事件，重新检查 DEC 2026 截止时间，复用一次性超时驱动。
4. 恢复尺寸、scroll、解析偏移、输出代次、标题和目录。先发布 `.restored(checkpointDate:)`，再启动 transport。
5. 有效托管存档使用原 PTY ID 和 `streamOffset`，新构造的冷恢复请求使用 `.observe`、`controlLease: nil`。不得持久化 lease。
6. 有效非托管存档保留画面并进入 `.ended`，不启动 transport。
7. 内层 `restoreState` 抛错时删除坏存档。有可信 PTY ID 则 `.restore(id, 0)`，不可新开。无 PTY ID 按无存档处理。
8. `sessionNotFound` 保留已恢复画面并进入 `.ended`，不得自动 `.new`。
9. `replayFrom > streamOffset` 时等待 Connection 已交付的 `streamGap` 屏障，不提前调整偏移，不重复触发提示。
10. 同一 PTY 代次与存档有效输出代次不同时保留画面，发一次「已建立新终端」提示，不以可写代次覆盖存档输出代次。
11. 恢复、回放、合成输出及其迟到探测不得触发自动应答、剪贴板、通知、响铃、审批或配额提示。
12. 保存的未完成解析状态在无缺口时必须延续；有缺口时按第 i 段实现完整重置。

运行中断线恢复全部由原 attachment 执行。Core 不调用 `openPTY`、不订阅另一个 SSE、不根据会话列表自行计算偏移。

App 启动枚举、`ptySessions.list()`、按 labels 重建布局、显示保护登记、账号退出接线交给 P2-05/06。

### 9. 验收

使用 Fake、真实 SwiftTerm、可注入时钟及确定性同步屏障。不得以 `sleep`、轮询、固定延时或概率循环证明正确性。

必须覆盖：

- v2 格式全字段往返、旧版本清理、损坏、实际文件权限、备份排除。
- 片间暂停时的偏移与元数据一致性，主线程状态尚未发布时也正确。
- 静默 2 秒、持续 30 秒、显式保存和 detach 最终保存。
- 主屏、备用屏、scrollback、模式、标题、目录、半截 UTF-8 与控制序列。
- DEC 2026 存档恢复后无输出也能取得画面。
- 缺口后尚无真实输出立即保存，合成段跨片，换代无输出，跨代回放，新 PTY 身份重置。
- 冷恢复全部决策分支，真实 `.restore` 参数及调用次数。
- 账号、宿主、客户端会话、托管身份校验及权限矩阵。
- 四种动作、关闭拒绝、关闭超时与未知结局。
- 容量保护、替换净增长、临时文件、短写、编码失败。
- 排队保存失效、进行中保存失效、逆序提交、账号间隔离。
- 连续两次磁盘冷恢复。

**真实 netd 链路**

使用 P2-10 同源构建夹具、生产 `ConnectionClient`、`AirTTYTerminalAttachment`、Core 与真实 Store。

至少完成以下三项：

1. 同一托管 PTY 连续两次冷恢复，证明进程身份、输出和画面连续。
2. 离线期间超过回放环，恢复得到实际抬高的 `replayFrom` 与缺口。
3. 在线 observer 落后产生真实 `overflow_reset` 和 `.synthetic`，存档后强退独立被测客户端，再从磁盘恢复。保持 netd 和托管进程存活。

第三项使用持续消费的 controller 驱动确定性大输出，暂停 observer 后再释放，不能以普通离线缺口替代真实合成恢复序列。不能以正常 `detach()` 替代强退。

每次记录 PTY 身份、请求偏移、实际 `[replayFrom, replayUntil)`、缺口、合成字节数、真实输出区间、解析偏移、磁盘偏移、输出代次、宿主代次和最终画面断言。

### 10. 命令与交付

```sh
swift test --disable-sandbox \
  --package-path Packages/SSHMonKit \
  --scratch-path .build/p2-02b1b-ii-spm

swift test --disable-sandbox \
  --package-path Packages/SwiftTerm \
  --scratch-path .build/p2-02b1b-ii-swiftterm

swift test --disable-sandbox \
  --package-path Packages/SSHMonKit \
  --scratch-path .build/p2-02b1b-ii-tsan \
  --sanitize thread \
  --filter 'TerminalCheckpoint|TerminalColdRestore|TerminalSessionCore'

./scripts/check-unwired-hooks.sh

./scripts/test-all.sh
```

TSan 过滤器按实际测试名调整，必须记录并证明相关并发用例确实执行。

真实 netd 定向测试使用本次源码构建的夹具。完整 direct 门禁必须独立取得 `PASS`，不得注入外部夹具环境变量。记录 `.build/test-all/<时间戳>/summary.txt` 及真实进程用例结果。

Swift 6 严格并发，单文件不超过 500 行。不得引入额外依赖、轮询、无界任务队列或用 `try?` 吞掉决定结局的错误。

结果写入 `docs/refactor/cards/P2-02.result.md` 的「2b-1b-ii」：

1. 基线、变更文件、分工、类型与对应契约条款。
2. 删除及迁移的旧符号和测试断言。
3. 恢复状态机、解析快照时点、写入失效与原子提交顺序。
4. 确定性测试、TSan、真实 netd 链路的命令、结果和证据路径。
5. 交给 P2-05/06 的上下文来源、恢复入口、显示保护、账号退出和生命周期接线。
6. 质询与未完成项。

证据统一保存到 `docs/refactor/phase-2-evidence/p2-02b1b-ii-*`。没有证据的项目不得标为完成。

---

**最终裁定建议**

- **第 i 段进行中修正：是。** 补定 **1、2、3、5、6、7** 应立即补发，补定 4 保持原文。
- **第 ii 段规格：上述派发文可作为修订稿。** 其中分离顺序、新 PTY 尚无真实输出时的代次、归属校验失败时禁止默认新开，是本次提出的明确裁定，须由 Claude 纳入派发依据。
- **Connection 无需解冻。** 已合入接口足以完成本段，真实溢出和强退测试可以在测试目标内完成。