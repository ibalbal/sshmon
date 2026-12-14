# P2-02b-1b-ii · 存档与冷恢复派发定稿

**结论：第 i 段的整体结构已经足够支撑第 ii 段，无需为存档重新设计 Core，也无需额外解冻 Connection。** 有几处接入细节需要在第 ii 段首步补齐，尤其是恢复基线的安装时机、首次启动顺序、存档资格失效和最终存档屏障。

我核对了主工作区的契约、派发文、两轮审查，以及独立 worktree 中当前未提交的 Swift 实现。该 worktree 的 HEAD 为 `5990c15bd5355cec0054117e81380662ad64e7b9`，第 i 段仍在收尾，以下不将进行中的代码视为已验收实现。

本次全程只读，没有修改文件、执行构建或运行测试。

---

# 一、第 ii 段对第 i 段的依赖与接入点

以下 Swift 文件除特别注明外，均位于独立 worktree 的 `Packages/SSHMonKit/Sources/SSHMonCore/Terminal/`。

## 1. 已具备的接入点

| 文件 / 符号 | 当前能力 | 第 ii 段接入方式 |
|---|---|---|
| `TerminalSessionTypes.swift` · `TerminalSessionRestoredBaseline` | 保存 PTY 身份、偏移和输出代次 | 从验证通过且成功恢复的存档建立基线 |
| `TerminalSessionCore.swift` · 内部 `init(...restoredBaseline:)` | 可以向解析驱动注入恢复基线 | 复用现有基线类型，调整实际安装时机 |
| `TerminalSessionCore.swift` · `start()` | 唯一启动入口、幂等保护 | 在启动 reader 前完成冷恢复决策 |
| `TerminalSessionStreamReader.swift` · `runEventReader` | 唯一 `transport.start(intent)` 和事件消费者 | 接收冷恢复计算出的最终 intent |
| `TerminalSessionParserDriver.swift` · `parserQueue`、`stateGuard` | 专用解析队列与唯一 guard | 执行序列化、恢复、恢复后的事件排空 |
| 同文件 · `processNextBatchSlice()` | 每片解析完重新调度下一片 | 在片间插入快照，支持大批输出期间保存 |
| 同文件 · `parsedOffset`、`parsedShellGeneration`、`writableShellGeneration` | 解析游标与两种代次独立 | 前两项进入存档，后一项仅用于当前宿主和输入安全 |
| 同文件 · `currentParsedSize`、`state`、`currentPTYSessionID`、`lastAttachedInfo` | 解析侧尺寸、插件状态、身份与附着元数据 | 同一时点采集存档元数据和存档资格 |
| `TerminalSessionEventHandler.swift` · `classifyAttachTransition`、`handleAttached` | 四种附着基线分类 | 复用现有换代比较、偏移重置和提示逻辑 |
| 同文件 · `handleBarrierEvent` | `streamGap`、`replayEnded`、`shellReplaced`、`ended` 有序处理 | 在相应边界更新存档状态和资格 |
| 同文件 · `finishSession`、`publishEnd` | 排空、终态和 DEC 2026 收尾 | 为 `detach()` 接入最终保存 |
| `TerminalSessionCore.swift` · `closeInternal()` | 返回每次关闭请求的不可变裁定 | `forget(true)` 直接等待并判断该次裁定 |
| `TerminalSessionTypes.swift` · `TerminalCloseOutcome` | 区分确认退出、拒绝、未知结局 | 决定是否允许删除 |
| `TerminalSessionProbes.swift` · `captureHintBaseline` | 第一段实时输出前建立提示基线 | 存档恢复画面纳入同一套副作用隔离 |
| `TerminalSessionParserDriver.swift` · `syncDec2026Timer()`、`flushImmediately(completion:)` | 同步输出超时和状态发布 | 恢复后重新检查门控，确保 `.restored` 已发布再启动 |
| `TerminalSessionFeedback.swift` · `TerminalFeedbackBatch`、`TerminalFrameDelivery` | 有界反馈与合并发布 | 复用缺口、换代和拒绝反馈 |
| `TerminalSessionTypes.swift` · `TerminalSessionScheduling` | 注入单调时钟与一次性定时器 | 直接用于 2 秒 / 30 秒保存调度 |
| `Testing/FakeTerminalPTYTransport.swift` | 可脚本化输出、分离尾事件与关闭裁定 | 确定性生命周期测试 |
| `Tests/SSHMonCoreTests/Terminal/TerminalSessionTestHelpers.swift` | `ManualTerminalSessionScheduler`、`DemandLatch` 等 | 验证时限与消费顺序，无需真实等待 |

SwiftTerm 已具备 `TerminalStateGuard.serializeState()`、`restoreState(_:)`、`resetParserState()` 和同步输出超时接口，**本段不需要增加 SwiftTerm 接口**。

## 2. 还需要补齐的接入点

以下是实际源码与存档需求之间的差距。建议全部归第 ii 段首步，避免继续扩大第 i 段返工。

| 编号 | 当前差距 | 确定处理 |
|---|---|---|
| J1 | `TerminalSessionState.Link` 尚无 `.restored(checkpointDate:)` | 按已定契约补齐，更新 `isDisconnected` 等穷举分支 |
| J2 | 当前 `start()` 立即创建 reader 并启动 transport | 增加一次性的恢复准备过程，校验、恢复、发布完成后才启动 |
| J3 | 内部初始化目前把基线的 `shellGeneration` 同时填入已解析代次和可写代次 | 存档只能提供已解析代次。宿主首次有效附着前，可写代次保持未确认 |
| J4 | `restoredBaseline:` 在初始化时就安装，内层 `restoreState` 仍有失败可能 | 将安装集中到解析队列的恢复成功路径。失败不得留下旧偏移、旧代次或旧身份 |
| J5 | `ParseEventOrigin` 只有 `.remote` 和 `.localResize` | 增加内部恢复来源或同等隔离机制，恢复产生的事件不得触发外部动作 |
| J6 | 当前 `detach()` 等待终态和 reader 完成后返回 | 再等待本次最终保存得到真实结果。终态后仍须能从 guard 采集最终快照 |
| J7 | 只有时钟调度，缺少存档日期来源 | 复用 `TerminalSessionScheduling`，另注入 `savedAt` 的日期来源 |
| J8 | `TerminalCheckpointStore` 目前只有串行文件操作，缺少排队写入失效与提交顺序管理 | 增加会话、账号、存档资格的失效机制，覆盖尚未进入 Store 的任务 |
| J9 | `TitleResolver`、`DirectoryTracker` 各自保有内部状态 | 恢复元数据时保证插件后续行为与恢复后的 `state` 一致，避免首次普通输出意外清空标题或目录 |
| J10 | `TerminalFrameDelivery` 目前按“只有终态拥有 completion”设计 | 恢复发布也需要完成确认，防止下一帧覆盖 `.restored`，或吞掉恢复完成回调 |

还有一个文件范围问题需要提前处理。

当前 `Benchmarks/TerminalSessionBench/main.swift:343` 使用第 i 段的公开初始化器。第 ii 段补全契约初始化参数后，必须允许迁移该调用点，否则 release 基准可能无法编译。**建议只开放这一处基准调用的参数迁移。**

## 3. 第 i 段收尾与本段的边界

- 第 i 段必须先闭合 `P2-02b1b-i-r2-codex.md` 的六项要求，取得审查通过的可用基线。
- Q1 写入代次校验与 Q2 选区锚点按 Claude 已裁定的 `P2-02b1b-q12-agy.md` 独立实施，依赖 P2-09 合入。
- **第 ii 段不依赖 Q1/Q2 的功能完成**，但两张卡不得并行修改相同 Core 文件。派发时按 `ACTIVE.md` 确认归属，采用当时已经合入的接口。
- 第 i 段无需预留空的 `saveCheckpoint()`、`forget()`、存档代理或默认成功回调。

---

# 二、完整派发卡

以下正文可直接交给 agy。

---

# P2-02b-1b-ii · 终端存档与冷恢复

你是 AirTTY 重构执行代理 agy，负责 **P2-02b-1b 第 ii 段，终端存档与冷恢复**。

在独立 worktree `/Users/y/data/ios/sshmon-wt/p2-02b1b` 执行。主工作区只读。以 Claude 派发时包含第 i 段审查通过实现的 HEAD 为基线。

## 0. 前置条件与执行约束

先读以下文件。

1. `GEMINI.md`、`docs/refactor/PLAN.md`、`docs/refactor/TASKS.md`、`docs/refactor/cards/ACTIVE.md`。
2. `docs/refactor/cards/P2-00-interface.md` §1、§2 全部补定、§3、§3.1、§4、§6、§8.1 和末尾质询裁定。
3. `docs/refactor/dispatch/P2-02b1b-codex.md` 第 3、4 节及末尾「补定修订」。
4. `docs/refactor/dispatch/P2-02b1b-readiness2-codex.last.md` 第 一至四节。
5. `docs/refactor/dispatch/P2-02b1b-i-r2-codex.md`。
6. `docs/refactor/cards/P2-02.result.md` 中 2b-1a、第 i 段及其最终收尾记录。
7. `docs/refactor/cards/P2-03.result.md` 的解析、存档及 DEC 2026 交接。
8. 已合入的 Core、Store、Fake、Connection 有序事件和 SwiftTerm `Concurrency`、`Checkpoint` 实现。

确认第 i 段已通过审查并释放相关文件。若 Q1/Q2 或其他任务正在占用相同文件，记录冲突，停止冲突项，不覆盖。

**执行约束**

- 主代理及全部子 agent 只用 **Gemini 4 Neon (XHigh)**。
- **不要 monitor**，最多 3 个子 agent。
- 不 commit、不 push、不建分支。
- 遇系统弹窗或锁屏只记录，不等待。
- Swift 6 严格并发。每个 Swift 文件 ≤ 500 行，按职责拆分。
- 不新增依赖，不轮询，不用 `sleep` 等待，不用 `try?` 吞掉决定结局的错误。
- 不修改系统网络配置，不上传任何文件、日志、截图或存档。
- 构建目录使用 `.build/p2-02b1b-ii*`，全量门禁使用脚本自身的输出目录。

### 建议分工

| 执行方 | 独占文件 |
|---|---|
| 主代理 | 公共类型、Core 生命周期、恢复入口、共享状态、`Package.swift`、基准调用迁移、结果与总验收 |
| 子代理 A | `TerminalCheckpoint*` 格式、Store、容量、文件保护及对应测试 |
| 子代理 B | 解析片间保存、调度、权限失效、偏移和代次及对应测试 |
| 子代理 C | 冷恢复与生命周期测试、真实 netd 链路、独立被测客户端 |

主代理先固定共享内部类型和文件归属，再启动子任务。每个子 agent 回报实际修改的文件。禁止两名代理同时编辑同一文件。

## 1. 目标和范围

完成从真实解析状态到原子存档，再从磁盘恢复画面并续接原托管 PTY 的完整链路。

必须证明以下行为。

- App 重开时立即恢复上次终端画面和历史。
- 原托管进程仍在时，从已解析偏移精确续接。
- 原进程不存在时保留最后画面，不擅自打开第二个 shell。
- 回放出现缺口、shell 换代或宿主替换 PTY 时，偏移、身份和提示正确。
- 敏感会话、访客会话和无可信归属的会话不写盘。
- 忘记会话、退出账号后，迟到保存不得复活存档。
- 存档失败不打断当前终端。

### 允许修改

- `Packages/SSHMonKit/Sources/SSHMonCore/Terminal/**`
  - 限本段存档、恢复、生命周期及必要内部接线。
  - `TerminalPTYTransport.swift` 的冻结协议不改。
- `Packages/SSHMonKit/Sources/SSHMonCore/Testing/FakeTerminalPTYTransport.swift`
  - 仅增加确定性测试支持。
- `Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/**`
- `Packages/SSHMonKit/Package.swift`
  - 仅限本段测试及独立被测客户端目标。
- `Packages/SSHMonKit/Tests/Fixtures/TerminalCheckpointClient/**`
  - 必要时新增独立强退测试客户端，只供测试使用。
- `Packages/SSHMonKit/Benchmarks/TerminalSessionBench/main.swift`
  - 仅迁移 Core 初始化参数，保持基准方法和指标不变。
- `docs/refactor/cards/P2-02.progress.md`
- `docs/refactor/cards/P2-02.result.md` 新节「2b-1b-ii」。
- `docs/refactor/phase-2-evidence/p2-02b1b-ii-*`

### 禁止修改

- `App/**`
- `mesh/**`
- `Packages/SwiftTerm/**`
- `Packages/SSHMonKit/Sources/SSHMonCore/Connection/**`
- `Testing/FakeConnectionService.swift`
- 其他任务的源码、测试、脚本。
- 接口契约、派发文、任务总表及 `ACTIVE.md`。

本段不实施 Q1/Q2，不做 2b-2 的按键编码、OSC 9;4、控制权输入限制，不接入生产 App，不做平台界面。

不得新增第二个 guard、第二个解析器、第二个合并器、第二条 transport 消费路径、第二份输入队列或另一个重连循环。

契约不足时写入结果「质询」并停在该项，继续不受影响的工作。

## 2. 首步 · 补齐 Core 接线

按契约 §3、§3.1 补齐正式入口。

```swift
public init(
    id: UUID = UUID(),
    transport: any TerminalPTYTransport,
    appearance: TerminalAppearanceStore,
    checkpoints: TerminalCheckpointStore,
    checkpointing: TerminalCheckpointContext?,
    restoring checkpoint: TerminalCheckpoint? = nil,
    opening intent: AirTTYTerminalOpenIntent = .new,
    plugins: [any TerminalSessionPlugin] = TerminalSessionPlugins.standard,
    initialSize: TerminalSize,
    platformCallbacks: TerminalSessionPlatformCallbacks = .init()
)

public func saveCheckpoint() async
public func forget(terminating: Bool) async
```

保留第 i 段已接通的平台回调和内部时钟注入能力。

`TerminalSessionState.Link` 增加契约已有的状态。

```swift
case restored(checkpointDate: Date)
```

迁移全部现有调用方，删除被替代的初始化路径，不保留忽略参数的兼容实现。

### 2.1 复用第 i 段结构

- `TerminalSessionCore.start()` 保持唯一、幂等。
- `TerminalSessionTransportWriter.runEventReader` 继续负责唯一的 `transport.start(...)` 和事件消费。
- `TerminalSessionParserDriver.parserQueue` 继续负责所有解析、恢复和序列化操作。
- 复用 `TerminalSessionRestoredBaseline`、`pendingRestoredBaseline`、`classifyAttachTransition`。
- 复用 `closeInternal()`、`TerminalCloseOutcome`。
- 复用 `TerminalSessionScheduling`、现有 DEC 2026 驱动及提示基线。
- 恢复期间禁止把输入、粘贴、自动应答或重连请求提前提交给尚未完成恢复的 transport。

**恢复基线安装必须以 `restoreState()` 成功为条件。**

允许调整现有内部 `restoredBaseline:` 的传递方式，将实际安装集中到解析队列。禁止在身份校验或内层恢复完成前，把存档偏移、输出代次、标题等暴露为有效状态。

存档 `shellGeneration` 只初始化 `parsedShellGeneration`。首次有效附着前，`writableShellGeneration` 未确认，不从存档推断。

### 2.2 恢复发布顺序

必须保证如下顺序。

```text
验证归属
→ parserQueue 恢复 guard
→ 安装解析基线与元数据
→ drainEvents / DEC 2026
→ MainActor 应用 .restored
→ 启动唯一 transport
```

不得只把 `.restored` 放进待发布队列就启动 transport。必须有实际发布完成的确认，防止快速 `attached` 或 `ended` 覆盖恢复状态。

现有 `TerminalFrameDelivery` 如需支持恢复完成回调，保留其有界、合并、终态完成语义。

恢复准备期间发生 `detach()`、`close()`、`forget()` 或对象释放，必须正确结束等待，不得在取消后迟到启动 transport。

## 3. 存档格式

扩展现有 `TerminalCheckpoint`，外层版本升至 2。

```swift
public static let formatVersion: UInt16 = 2

public let shellGeneration: UInt64?
public let accountID: String
public let hostNodeID: String
```

保留现有字段和布局。

```text
AirTTYCP
| UInt16 大端版本
| UInt32 大端元数据长度
| binary plist 元数据
| SwiftTerm 不透明状态
```

同步更新初始化、编码、解码和测试。

- `sessionID` 等于 `TerminalSessionCore.id`。
- `ptySessionID` 取真实托管 PTY 身份。
- 禁止用连接 `attached.sessionID` 代替托管 PTY ID。
- 非托管会话的 `ptySessionID`、`shellGeneration` 均为 `nil`。
- 托管会话尚无真实输出时允许 `shellGeneration == nil`。
- `streamOffset` 保持 `UInt64` 精度。
- 不持久化凭据、控制租约、排队输入、控制角色和待发自动应答。
- 外层版本不符直接丢弃，不做迁移。
- 外层损坏、长度错误、文件 UUID 与元数据 UUID 不一致时不加载，不使用其中的身份。
- SwiftTerm 内层编码版本和 32 MiB 限制保持原样。
- 不重新压缩，不将空 `Data` 当成序列化失败的成功结果。

更新 `TerminalCheckpointStoreTests` 中旧版头部 `[0, 1]` 断言，以及 `newer[9] = 2` 的不兼容版本测试。新版分别验证 v1、v3 和损坏头部。

## 4. 存档权限与账号隔离

实现契约 §6.2 的 `TerminalCheckpointContext`，包含完整枚举。

```swift
public struct TerminalCheckpointContext: Sendable, Equatable {
    public let accountID: String
    public let hostNodeID: String
    public let policy: Policy

    public enum Policy: Sendable, Equatable {
        case persist
        case doNotPersist(Reason)

        public enum Reason: Sendable, Equatable {
            case unverifiedAccount
            case guestOfShare
            case sensitive
        }
    }
}
```

### 4.1 写盘资格取交集

```swift
canPersist =
    verifiedContextExists
    && context.policy == .persist
    && latestAttached.accessScope == .owner
    && !persistenceInvalidated
```

| 上下文 | 最近有效附着 | 允许写盘 |
|---|---|---|
| `nil` | 任意 | 否 |
| `.doNotPersist` 任意原因 | 任意 | 否 |
| `.persist` | 尚未附着 | 否 |
| `.persist` | `accessScope == nil` | 否 |
| `.persist` | `.guest` | 否 |
| `.persist` | `.owner` 且资格有效 | 是 |

仅 `attached.accessScope` 可以证明附着权属。

owner observer 可以存档。guest controller 不可以存档。不得根据路由、设备名称、角色、`writeMode`、`labels`、`opener` 推断权属。

权限降级时使旧资格下所有未提交保存失效。之后再次取得 `.owner` 也不得重新认可旧任务。

禁止写盘本身不删除既有存档。

### 4.2 恢复资格独立校验

安装任何画面和元数据之前，逐项校验：

1. `checkpoint.sessionID == Core.id`。
2. 当前账号已经验证且等于 `checkpoint.accountID`。
3. 可信宿主节点等于 `checkpoint.hostNodeID`。
4. 若 `opening` 明确指定恢复目标，目标 PTY ID 必须与存档一致。

`checkpointing == nil`、账号未验证、身份缺失或任一项不匹配时，禁止使用该存档。

`.doNotPersist(.sensitive)` 等禁止写盘的策略下，已有存档仍按可信身份校验规则处理。缺少可信上下文时不能恢复。

归属不匹配不得展示画面、标题、目录、历史，不得使用存档中的恢复参数，不得因默认 `opening == .new` 自动新开 shell，也不得删除其他账号文件。

退出账号使用 `removeAll(accountID:)`，该账号此前排队或进行中的存档和恢复任务均不得在退出后重新生效。其他账号不受影响。

## 5. 快照、偏移与代次

### 5.1 同一解析时点

在现有 `parserQueue` 两片之间执行一次：

```swift
let opaqueState = try stateGuard.serializeState()
```

不得额外嵌套 `withLock` 或 `readContent`，不得在主线程或 Swift 协作线程池调用解析接口。

同一解析时点取得：

- SwiftTerm 不透明状态。
- Core UUID。
- 当前托管 PTY ID。
- `parsedOffset`。
- `parsedShellGeneration`。
- 可信账号、宿主节点。
- 实际解析尺寸 `currentParsedSize`。
- 解析侧标题与工作目录。
- `savedAt`。
- 保存顺序及资格失效凭据。

禁止从已经节流发布的主线程 `state` 或 `metrics` 回读存档元数据。

后台只处理不可变快照的外层封装与文件提交。

### 5.2 偏移及附着基线

| 场景 | 偏移 | 存档输出代次 |
|---|---|---|
| 首次新建附着 | `attached.replayFrom` | 首段真实输出前为 `nil` |
| 存档恢复后的首次同 PTY 附着 | 保留存档偏移，等待有序事件 | 保留存档代次 |
| 同 PTY 运行中重附着 | 保留已解析偏移 | 保留已解析代次 |
| `replacedSession` 或实际新 PTY | 新 `replayFrom` | 重置为 `nil` |
| `.live`、`.replay` | 按 `feed` 实际消耗推进 | 更新为实际已解析段的代次 |
| `.synthetic` | 不推进 | 不改变 |
| `streamGap(resumeAt: R)` | 屏障处理后立即设为 `R` | 不改变 |
| `.replayEnded` | 不改变 | 不改变 |
| 同 PTY 换 shell、尚无新输出 | 不改变 | 保留原输出代次 |

额外要求：

- 真实输出偏移来自段的真实区间，严格校验连续性。
- 零字节段不得凭空建立新的已解析输出代次。
- `totalParsedBytes` 不能作为存档偏移。
- `streamGap` 在前序字节解析完成后调用 `resetParserState()`，保留画面，设置 `restoreGap`。
- 缺口后即使一字节真实输出都没有，立即保存也必须得到 `resumeAt`。
- `replayFrom > streamOffset` 不提前修改游标，等待 Connection 交付缺口屏障。
- 历史回放的输出代次低于当前可写代次合法。
- 不用 `.attached.shellGeneration` 或 `.shellReplaced` 覆盖已解析输出代次。
- 新 PTY 身份切换后，旧身份下未提交的保存失效。
- Core 不重新计算 Connection 的 `recoveryBytes`、接收游标或 L2 已交付游标。

## 6. 保存时机与注入时钟

复用 `TerminalSessionScheduling` 的单调时间和一次性定时器，另注入用于 `savedAt` 的日期来源。生产环境使用真实时钟，测试使用可手动推进的时间。

### 调度规则

| 触发 | 确定行为 |
|---|---|
| 输出静默 | 最后一次解析输出后 2 秒保存 |
| 持续输出 | 本轮首次 dirty 或上次周期快照起最多 30 秒保存 |
| 两个截止时间相同 | 合并为一次快照与写入 |
| `saveCheckpoint()` | 立即安排片间快照，等待该次真实结果 |
| `detach()` | 有序排空结束后完成最终存档，再返回 |
| App 后台、退出 | P2-05/06 调用 `saveCheckpoint()` |

要求：

- 后续输出只延后静默期限，不能无限延后周期期限。
- 保存期间发生新输出，不得误清新的 dirty 状态。
- 缺口、PTY 身份变化等会改变有效恢复基线的事件必须使后续保存使用新基线。
- 无更新时不周期性重复保存。
- 定时请求允许有界合并，不得每片产生一个后台任务或无限积压快照。
- 显式保存和最终保存等待成功、失败或明确失效。不得只等待入队。
- 失败后保留上一份有效存档，不做轮询重试。
- `forget`、账号失效、对象释放时取消相应定时器和过期任务。
- 不假设 App 被杀前能收到退出回调。

## 7. 四种动作与删除规则

严格区分下列动作。

| 用户动作 | Core / transport | 存档 |
|---|---|---|
| 暂时离开、进入后台、关闭窗口 | `saveCheckpoint()`，保留进程 | 尽力保存，已有存档保留 |
| 关闭标签页但保留会话 | `detach()`，保留托管进程 | 排空后最终保存 |
| 结束会话或程序自然退出 | `close()` 或真实退出事件 | 标签页仍在时保留最后画面与存档。没有标签页时由平台确认结束后删除 |
| 忘记会话 | `forget(terminating:)`，按用户选择是否结束进程 | 按下述裁定删除 |

### 7.1 `detach()`

顺序固定。

```text
停止新输入与新副作用
→ transport.detach()
→ 唯一消费者继续处理 L2
→ 收到唯一 .ended
→ 完成已接纳输出、屏障及输入处置
→ 最终存档并等待实际结果
→ 返回
```

- 不取消正在排空的唯一消费者。
- 不用主线程状态发布代替解析完成。
- 未交付 Core 的上游输出依靠宿主按已解析偏移回放。
- 重复或并发 `detach()` 合并，所有等待者都必须等到最终保存结束。
- 第 i 段协议错误释放等待语义保持不变。
- 正常终态与主动分离的副作用关闭时点保持第 i 段裁定。

### 7.2 `forget(terminating: false)`

- 立即撤销该 Core 的保存资格。
- 使此前排队、正在写入的保存全部失效。
- 删除所属存档，等待删除处理完成。
- 会话仍活跃时执行分离，不请求结束宿主进程。
- 已结束时不重复发送关闭请求。
- 分离尾部不得再触发有效最终保存。

### 7.3 `forget(terminating: true)`

直接使用第 i 段的不可变关闭裁定。

```swift
let outcome = await closeInternal()
```

不得在 `await close()` 返回后读取易被下一次请求覆盖的 `lastCloseOutcome` 来决定删除。

| 本次裁定 | 是否删除 | 其他行为 |
|---|---|---|
| `.confirmedHostExit(exitCode:)` | 是 | 撤销保存资格，删除存档 |
| `.denied(reason:)` | 否 | 保持附着、保留存档，一次 `.denied` |
| `.attachmentEndedWithoutConfirmedExit(error:)` | 否 | 保留存档与真实终态错误 |

仅 `.ended(exitCode: .some, error: nil)` 确认宿主退出。退出码非零同样算确认退出。

以下均不得作为删除依据：

- `.ended(nil, nil)`。
- `.ended` 携带错误，包括同时携带退出码。
- EOF、断链、关闭超时。
- `sessionNotFound`。
- 只有 `.controlDenied(kind: .write)`。
- 普通分离或协议错误释放。

重复关闭合并到同一请求。关闭拒绝后不得自动重试，不得自动执行 `forget(false)`，不得永久禁用仍活跃会话的合法存档。

已结束标签页由平台在用户关闭时调用 `forget(false)`。`setDisplayed(false)` 只解除容量保护，不表示标签页已经不存在。

## 8. 冷恢复状态机

### 8.1 首次打开决策表

| 输入 | 画面 | transport |
|---|---|---|
| 无存档 | 初始空终端 | 原样执行 `opening` 一次 |
| 有效托管存档 | 先恢复并发布 `.restored` | `.restore(id, streamOffset)` |
| 有效非托管存档 | 保留恢复画面，进入 `.ended` | 不启动 |
| 外层合法、内层损坏、有可信 PTY ID | 不展示坏状态，删除坏档 | `.restore(id, 0)` |
| 外层合法、内层损坏、无 PTY ID | 删除坏档 | 按无存档处理 |
| 外层版本不符 | Store 丢弃 | 调用方按无存档处理 |
| 外层损坏 | 不使用损坏元数据 | 仅允许独立可信的打开参数 |
| 归属不符或无法验证 | 零展示 | 不启动，不自动 `.new` |
| 首次 `.restore` 返回 `sessionNotFound` | 保留已恢复画面，进入 `.ended` | 不再启动 |
| 首次 `.restore` 返回其他错误 | 保留已恢复画面和真实错误 | 沿用 transport 契约 |

所有由存档新构造的冷恢复请求使用：

```swift
AirTTYPTYResume(
    ptySessionID: id,
    resumeOffset: offset,
    attachIntent: .observe,
    controlLease: nil
)
```

无存档时调用方明确传入的 `opening` 原样传递。

### 8.2 恢复成功

在 `parserQueue` 直接执行：

```swift
try stateGuard.restoreState(checkpoint.state)
```

随后：

1. 排空 `drainEvents()`，按恢复来源处理。
2. 恢复实际尺寸、主屏、备用屏、视口、scrollback、光标、模式、解析续态。
3. 安装 `parsedOffset`、`parsedShellGeneration` 和托管身份。
4. 恢复标题与工作目录，使解析侧插件状态和可观察状态一致。
5. 检查 `synchronizedOutputDeadline`，复用一次性 DEC 2026 超时驱动。
6. 发布 `.restored(checkpointDate: checkpoint.savedAt)`。
7. 完成发布后，根据决策表启动 transport 或进入存档终态。

不得通过重新输入历史文本、伪造 `.output`、构造第二个 guard 或重新执行初始化命令恢复画面。

恢复后无任何输出，或立即进入 `.ended`，仍必须能取得最终画面。

### 8.3 恢复失败

- `restoreState` 抛错时删除该份已验证归属的坏存档。
- 删除坏档时不得误删并发产生的更新有效存档。
- 不保留失败恢复的解析偏移、代次或元数据。
- 有原 PTY ID 时从 0 请求同一 PTY，不新开第二个 shell。
- 无 PTY ID 时按无存档处理。
- 如果恢复请求随后得到 `sessionNotFound`，进入真实终态，不自动 `.new`。

### 8.4 换代与副作用

复用第 i 段四类附着转换。

- 恢复首次附着确认为同一 PTY，且存档输出代次非空并与宿主代次不同，保留画面，只产生一次「已建立新终端」反馈。
- 存档代次为 `nil` 时，不能凭未知代次推断换代。
- 新 PTY 替换按第 i 段既有规则提示和重置。
- 历史回放、合成输出、重复附着不得重复提示同一次换代。
- 同一 PTY 无缺口时，半截 UTF-8 和控制序列必须能够续完。
- 缺口时复用完整 `resetParserState()`，不得清除既有画面。

恢复、回放、合成输出及其迟到探测不得触发：

- 自动应答写回。
- OSC 52 剪贴板操作。
- 外部通知与响铃。
- 远端尺寸副作用。
- 仅因恢复画面已经存在而产生的一次性审批、配额提示。

遵循第 i 段 r2 裁定，插件读取真实完整屏幕，活动状态允许反映当前画面。首次实时输出之前记录提示指纹基线，只有实时阶段新出现的提示才触发一次性反馈。

不得恢复已经删除的 `LiveFilteredScreenReader` 方案。

运行中断线恢复继续由 `AirTTYTerminalAttachment` 负责。Core 不直接调用 `openPTY`、不另订阅 SSE、不自行执行 Q44 新开。

## 9. Store、容量与提交一致性

扩展现有 actor。

```swift
public actor TerminalCheckpointStore {
    public init(directory: URL, capacity: Int = 256 << 20)

    public func save(_ checkpoint: TerminalCheckpoint) async throws
    public func load(sessionID: UUID) async -> TerminalCheckpoint?
    public func all() async -> [TerminalCheckpoint]
    public func remove(sessionID: UUID) async
    public func removeAll(accountID: String) async
    public func setDisplayed(_ sessionID: UUID, _ displayed: Bool) async
}
```

保留当前短写故障注入能力。

### 9.1 容量

- 默认总容量 256 MiB，按实际有效存档文件字节计算，含外层头部和元数据。
- 重新创建 Store 后仍能正确计算既有文件容量和淘汰顺序。
- 替换同 UUID 文件按净增长计费。

```text
提交后总量 = 当前有效总量 − 被替换文件大小 + 新文件大小
```

- 按最久未成功写入优先淘汰。读取、列举、显示均不刷新写入顺序。
- 同一时刻写入使用稳定的次序规则。
- 不淘汰 `setDisplayed(..., true)` 的会话。
- 不提前删除本次替换目标。
- 先计算完整可行的淘汰方案。剩余可淘汰项不足时，本次写入失败，记录 `capacityExceeded`，所有既有有效文件保持不变。
- 单份存档超过总容量时同样放弃。
- 显示保护不阻止明确的 `remove`、`removeAll` 和成功的 `forget`。

### 9.2 删除后迟到写入失效

必须覆盖三个时段。

```text
首次排队 → 片间捕获 → 后台封装和临时文件 → 最终提交
```

首次排队时绑定：

- 会话失效代次。
- 账号失效代次。
- 存档资格及 PTY 身份变化的失效凭据。
- 该会话的保存顺序。

规则：

1. `remove(sessionID:)` 使此前该会话所有待保存任务失效。
2. `removeAll(accountID:)` 使该账号所有旧任务失效，包括当前尚无磁盘文件的会话。
3. 成功执行忘记后，该 Core 实例不得再保存。
4. 旧权限、旧 PTY 身份或旧账号下的任务不得覆盖新状态。
5. 较早快照即使晚到 Store，也不得覆盖较晚已成功提交的快照。
6. 最终资格检查、容量决策和原子替换串行执行，检查与替换之间不得出现允许删除插入的挂起点。
7. 取消和过期任务只清理自己的临时文件。
8. 同一目录使用共享的写入、失效和显示保护协调机制，禁止各 Core 持有互不知情的独立 Store 状态。

仅依赖 actor 串行执行不能证明尚未进入 actor 的旧请求已失效，必须用测试覆盖。

### 9.3 文件安全与临时文件

保留现有同目录临时文件与 `rename` 原子替换。

- 目录权限 `0700`。
- 存档文件权限 `0600`。
- macOS、iOS 均排除备份。
- iOS 使用 `.completeUntilFirstUserAuthentication`。
- 初始化时清理本 Store 遗留的 `.<UUID>.tmp`。
- 不误删 `other.tmp`、无关隐藏文件、其他目录或仍在使用的临时文件。
- 编码失败、短写、磁盘空间不足、原子替换失败，保留上一份有效目标文件，清理本次临时文件。
- 不把写入失败声明为有效存档。
- 错误日志只记录操作与错误码，不记录终端正文、标题、目录、账号、凭据、控制租约或存档原文。

## 10. 确定性验收清单

使用真实 SwiftTerm、真实文件目录、可注入时钟、脚本化 Fake 和明确的同步屏障。

禁止使用固定延时、轮询、概率循环、重复运行碰运气证明正确性。超时只能作为防止测试永久挂起的保护。

以下测试名为建议，验收以实际断言为准。

### A. 格式与单次快照

| 建议测试名 | 必须证明 |
|---|---|
| `testCheckpointV2RoundTripPreservesIdentityAndUInt64Offset` | v2 全字段往返，含超过 `Int64.max` 的偏移 |
| `testV1AndUnknownVersionsAreDiscarded` | v1、未来版本直接丢弃 |
| `testCorruptEnvelopeCannotSupplyRestoreIdentity` | 损坏头部、长度、UUID 不匹配不加载 |
| `testCheckpointCapturesOneParsedSliceBoundary` | 半批解析暂停时，画面与偏移精确对应 |
| `testCheckpointUsesParserMetadataBeforeMainPublication` | 主线程尚未发布时，标题、目录、尺寸仍正确 |
| `testCheckpointRoundTripPreservesTerminalState` | 主屏、备用屏、scrollback、视口、光标、模式、颜色、OSC 8 |
| `testCheckpointEncodingFailureKeepsLastValidFile` | 序列化失败不破坏旧档，终端继续解析 |

### B. 冷恢复与副作用

| 建议测试名 | 必须证明 |
|---|---|
| `testRestorePublishesScreenBeforeTransportStart` | `start` 被调用时，恢复画面和 `.restored` 已经发布 |
| `testColdRestoreRequestsObserveWithoutLease` | 精确检查 PTY ID、偏移、`.observe`、`nil` lease |
| `testNoCheckpointHonorsExplicitOpeningIntent` | 无存档时 `.new` 和指定 `.restore` 原样传递 |
| `testValidUnmanagedCheckpointNeverStartsTransport` | 有效非托管存档只展示终态 |
| `testCorruptOpaqueStateRestoresSamePTYFromZero` | 删除坏档，原 PTY 从 0 恢复，无旧基线残留 |
| `testCorruptUnmanagedCheckpointUsesOpeningIntent` | 内层损坏且无 PTY ID 按无存档处理 |
| `testMissingHostedSessionEndsWithoutNewShell` | `sessionNotFound` 保留恢复画面，零额外启动 |
| `testRepeatedStartAndCancelledRestoreDoNotOpenTwice` | 重复启动、恢复中分离或忘记不发生迟到打开 |
| `testRestorePreservesPartialParserContinuation` | UTF-8、CSI、OSC、DCS、APC 半截续完 |
| `testRestoredDEC2026ExpiresWithoutFurtherOutput` | 无后续输出和立即终态均可取帧 |
| `testRestoredPluginMetadataSurvivesUnrelatedOutput` | 普通新输出不意外清空恢复标题、目录 |
| `testRestoreDoesNotEmitExternalSideEffects` | 恢复、回放、合成、迟到探测无外部副作用 |
| `testRestoredHintBaselineAllowsOnlyNewLiveHints` | 已有提示不重发，实时补全或消失后重现可触发 |

### C. 偏移、代次与缺口

| 建议测试名 | 必须证明 |
|---|---|
| `testGapAdvancesCheckpointOffsetWithoutRealOutput` | 缺口后立即保存，偏移等于 `resumeAt` |
| `testCheckpointImmediatelyAfterGapCanRestoreAgain` | 缺口重置后再保存再恢复，解析状态合法 |
| `testSyntheticRecoveryChangesNeitherOffsetNorGeneration` | 合成序列跨片，偏移和代次不变 |
| `testReplayEndedDoesNotRepairParsedOffset` | 回放结束不修改解析游标 |
| `testCheckpointTracksProducingGenerationAcrossReplay` | 低于可写代次的历史输出按真实生产代次保存 |
| `testShellReplacementWithoutOutputKeepsCheckpointGeneration` | 同 PTY 换代无新输出时磁盘仍为旧输出代次 |
| `testReplacedSessionDropsPreviousPTYBaseline` | 新 PTY 不继承旧身份、偏移和输出代次 |
| `testColdGenerationMismatchProducesOneNotice` | 已知代次不同时一次提示，未知代次不误报 |
| `testOldPTYSaveCannotOverwriteReplacedSession` | 旧身份快照迟到不能覆盖新 PTY |
| `testTwoConsecutiveColdRestoresPreserveExactOutput` | 连续两次实际磁盘恢复无重复、无跳跃，最终画面一致 |

### D. 权限与调度

| 建议测试名 | 必须证明 |
|---|---|
| `testCheckpointPolicyAndAccessScopeMatrix` | 完整权限交集，含 owner observer 和 guest controller |
| `testRejectsForeignAccountHostSessionAndPTYBeforeDisplay` | 四类身份分别不匹配时零展示、零打开、零误删 |
| `testDoNotPersistStillValidatesExistingCheckpoint` | 恢复授权和写入授权分开 |
| `testScopeDowngradeInvalidatesPendingSave` | owner → guest/nil → owner，旧任务仍无效 |
| `testQuietAndContinuousCheckpointDeadlines` | 2 秒、30 秒、同时到期、持续输出不饿死 |
| `testIdleCheckpointDoesNotRepeatWithoutChanges` | 无更新时不重复定时保存 |
| `testOutputDuringSaveRemainsDirty` | 在途保存不吞掉后续更新 |
| `testExplicitSaveAwaitsItsOwnCommit` | 显式保存等待本次实际结果 |
| `testWallClockChangesDoNotShiftCheckpointDeadlines` | 日期变化不影响单调时间调度 |

### E. 生命周期与删除

| 建议测试名 | 必须证明 |
|---|---|
| `testDetachDrainsThenCommitsFinalCheckpoint` | 尾部输出、输入处置、终态、最终磁盘内容及返回顺序 |
| `testConcurrentDetachAwaitsOneFinalSave` | 并发分离合并且共同等待 |
| `testCloseAndNaturalExitRetainCheckpointUntilForget` | 两种结束都保留，已结束标签页关闭后删除 |
| `testForgetWithoutTerminationDetachesAndPreventsResurrection` | 不发关闭请求，分离后不复活 |
| `testForgetTerminatingDeletesOnlyOnConfirmedExit` | 退出码 0 与非零均删除 |
| `testCloseDenialKeepsAttachmentAndCheckpoint` | 拒绝后保持附着、一次反馈，后续仍能保存 |
| `testUnconfirmedEndedNeverDeletesCheckpoint` | EOF、超时、断链、`nil,nil`、带错误退出码、`sessionNotFound` |
| `testWriteDenialDoesNotSettleForget` | 写入拒绝不能结算关闭 |
| `testForgetUsesImmutableCloseOutcomeAcrossConcurrentRequests` | 重叠 close / forget 及后续请求不能污染原裁定 |

### F. Store 与并发

| 建议测试名 | 必须证明 |
|---|---|
| `testCapacityEvictsOldestWriteNotOldestRead` | 读取不刷新淘汰顺序，重建 Store 后仍成立 |
| `testReplacementChargesOnlyNetGrowth` | 替换只计净增长，包含外层元数据 |
| `testDisplayedSessionsAreProtectedUntilReleased` | 显示保护、解除保护、显式删除 |
| `testProtectedCapacityFailurePreservesPreviousBytes` | 空间不足产生 `capacityExceeded`，旧档逐字节不变 |
| `testImpossibleEvictionPlanDoesNotDeleteCandidates` | 无可行方案时不预删部分候选 |
| `testInitializationRemovesOnlyOwnedStagingFiles` | 清理遗留临时文件，保留无关和活动临时文件 |
| `testPartialWriteAndRenameFailurePreservePreviousCheckpoint` | 短写、替换失败保留旧档 |
| `testOlderSaveCannotOverwriteNewerCommit` | 故意逆序完成，较新提交获胜 |
| `testRemoveInvalidatesSaveQueuedBeforeStoreEntry` | 尚未进入 Store 的旧保存失效 |
| `testRemoveAllInvalidatesInFlightWritesForOnlyThatAccount` | 账号退出与临时文件写入并发，其他账号不受影响 |
| `testRemoveAllInvalidatesAccountWithoutExistingFiles` | 尚无文件时退出账号同样使旧任务失效 |
| `testCheckpointFileProtectionAndBackupExclusion` | 文件权限、备份排除及 iOS 文件保护 |

## 11. 真实 netd 集成验收

**以下三项全部必做。Fake 不能替代。**

使用本次源码构建的 P2-10 同源夹具、生产 `ConnectionClient`、`UnixSocketTransport`、`AirTTYTerminalAttachment`、真实 Core、SwiftTerm 和磁盘 Store。

使用真实本机托管 PTY。测试框架可以调用既有测试支持能力，不能修改 Connection 或 Go 生产代码。

可参考：

- `Tests/SSHMonCoreTests/ConnectionNetdIntegrationTests.swift`
- `scripts/build-netd-fixture.sh`
- `AirTTYTerminalAttachment.setL2BufferHooks`
- `AirTTYTerminalAttachment.l2BufferMetrics()`
- `mesh/ptyhost/attach_leg.go`
- `mesh/ptyhost/session.go`
- `mesh/ptyhost/pump.go`

不要依赖现有 loopback SSH 夹具的有限输入生成大量输出。

### R1. 连续两次冷恢复

建议测试名 `testRealNetdTwoColdRestoresKeepSameHostedPTY`。

```text
客户端 A 创建托管 PTY
→ 输出编号序列 A
→ 存档 C1
→ 客户端 B 从磁盘加载 C1 并恢复
→ 输出编号序列 B
→ 存档 C2
→ 客户端 C 从磁盘加载 C2 并恢复
→ 输出编号序列 C
```

每次重新创建 Core、attachment、连接客户端及磁盘读取路径，不共享旧 Core 或解析器。

证明：

- 同一托管 PTY ID、同一宿主进程身份。
- 第一次请求使用 C1 的准确偏移，第二次使用 C2 的准确偏移。
- 客户端离开期间产生的输出精确续接。
- 编号序列无重复、无遗漏，最终画面符合预期。
- 没有额外创建 shell。

### R2. 离线超过回放环

建议测试名 `testRealNetdDetachedReplayGapResumesAtAdvertisedOffset`。

存档并分离被测客户端，保持宿主进程运行。由独立控制端产生超过回放环的固定编号输出，再从旧存档恢复。

证明：

- 实际 `replayFrom` 高于请求偏移。
- `streamGap` 按序到达，恢复画面保留。
- 解析偏移从实际 `resumeAt` 继续。
- 缺口提示一次。
- 再保存、再恢复不重复计入缺失区间。

### R3. 在线 `overflow_reset` 后强退恢复

建议测试名 `testRealNetdObserverOverflowCrashAndColdRestore`。

1. 独立 controller 持续消费，保持托管 PTY 和 netd 存活。
2. 被测客户端以 `.observe` 附着同一 PTY，确认自身为 observer 且 `accessScope == .owner`。
3. 使用确定性屏障暂停 observer 消费，控制端驱动固定编号的大量输出。
4. 通过容量等待、控制端进度和宿主输出偏移证明 observer 已落后于回放环。
5. 放行 observer，观察真实 `overflow_reset` 所产生的 `streamGap`、非零 `.synthetic` 和后续真实输出。
6. 在实际解析完成后提交存档，确认磁盘内容与解析游标相符。
7. **强退独立被测客户端进程**，不调用正常 `detach()`、`close()` 或退出保存回调。
8. 确认 netd、controller 和托管进程仍存活。
9. 新客户端从同一目录读取磁盘存档并恢复。
10. 验证 PTY 身份、解析偏移、真实输出、代次和最终画面。

不得用普通离线缺口替代在线 `overflow_reset`。不得暂停唯一 controller 来制造溢出。不得用直接注入 `.synthetic`、伪造事件或正常分离代替真实链路。

如果需要观察事件，在测试目标内采用保持单消费者、原有顺序和背压的记录方式。不可在生产代码新增测试专用旁路。

### 每次真实链路必须记录

| 字段 | 证据 |
|---|---|
| 宿主身份 | 测试 PTY ID、托管进程 PID 或等价稳定身份 |
| 客户端身份 | 每次被测客户端进程及退出方式 |
| 请求 | `resumeOffset`、`attachIntent` |
| 实际回放 | `[replayFrom, replayUntil)` |
| 缺口 | `resumeAt`、发生次数 |
| 合成输出 | 字节数、处理前后偏移 |
| 真实输出 | 编号范围、偏移区间、累计消费量 |
| 存档 | 已解析偏移、磁盘偏移、重新加载偏移 |
| 代次 | 存档输出代次、实际输出段代次、宿主可写代次 |
| 最终结果 | 画面断言、编号连续性、未创建额外 shell |

只记录测试生成的标识、数值、摘要和断言结果，不提交实际存档或用户终端内容。

## 12. 门禁命令

在 worktree 根目录运行。

### SSHMonKit 全量

```sh
swift test --disable-sandbox \
  --package-path Packages/SSHMonKit \
  --scratch-path .build/p2-02b1b-ii-spm
```

### SwiftTerm 全量

```sh
swift test --disable-sandbox \
  --package-path Packages/SwiftTerm \
  --scratch-path .build/p2-02b1b-ii-swiftterm
```

### 并发与恢复 TSan

```sh
swift test --disable-sandbox \
  --package-path Packages/SSHMonKit \
  --scratch-path .build/p2-02b1b-ii-tsan \
  --sanitize thread \
  --filter 'TerminalCheckpoint|TerminalColdRestore|TerminalSession|AirTTYTerminalAttachment'
```

按实际测试类名调整过滤器，记录实际执行的测试数量。不得以匹配零项的结果通过。

### 真实 netd 定向验收

```sh
bash scripts/build-netd-fixture.sh \
  "$PWD/.build/p2-02b1b-ii-netd-fixture"
```

```sh
swift test --disable-sandbox \
  --package-path Packages/SSHMonKit \
  --scratch-path .build/p2-02b1b-ii-spm \
  --filter 'TerminalCheckpointNetdIntegrationTests'
```

将上述三个真实用例放入该测试类或按实际类名调整。

定向测试自行定位上述同源夹具或在测试内部调用同源构建脚本。记录实际夹具路径、SHA-256、构建命令和独立客户端构建命令。三个真实用例不得跳过。

### Release 调用方编译回归

```sh
swift build --disable-sandbox \
  --package-path Packages/SSHMonKit \
  --scratch-path .build/p2-02b1b-ii-release \
  -c release \
  --product TerminalSessionBench
```

本段不重新承担第 i 段的 50 MiB 性能验收，但不得破坏该基准的可编译性。

### 未接线检查与全量 direct 门禁

```sh
./scripts/check-unwired-hooks.sh
./scripts/test-all.sh
```

全量门禁不得设置：

```text
TEST_RUNNER_AIRTTY_NETD_KILL_FIXTURE_DIR
AIRTTY_NETD_KILL_FIXTURE_DIR
```

必须取得本次独立运行的 `PASS`。

引用 `.build/test-all/<时间戳>/summary.txt`，记录结论、全部步骤及必跑真实进程用例结果。

`PARTIAL`、`NOT-ACCEPTANCE`、仅定向运行通过，均不算全量验收通过。原有 direct 必跑真实用例也不能替代本段 R1–R3。

## 13. 结果与证据交付

执行过程中维护：

```text
docs/refactor/cards/P2-02.progress.md
```

完成后追加：

```text
docs/refactor/cards/P2-02.result.md
## 2b-1b-ii · 存档与冷恢复
```

至少包含：

1. 派发基线、实际修改文件、各子 agent 文件归属。
2. 新增类型、接口及对应契约条款。
3. 迁移调用方、删除符号、更新的旧版格式断言。
4. 冷恢复决策表及首次启动顺序。
5. 解析快照时点、线程与锁、定时保存规则。
6. 权限交集、账号隔离、迟到写入失效与原子提交顺序。
7. 四种动作及拒绝、未知关闭结局的实际磁盘结果。
8. 全部验收项对应的测试名、命令、执行数量和输出摘要。
9. R1–R3 真实链路逐次偏移与代次记录。
10. TSan、release 编译、未接线检查、direct 门禁结论。
11. P2-05/06 所需平台接线和后续支持。
12. 质询、阻断和未完成项。

证据统一放在：

```text
docs/refactor/phase-2-evidence/
```

建议命名：

```text
p2-02b1b-ii-spm.log
p2-02b1b-ii-swiftterm.log
p2-02b1b-ii-tsan.log
p2-02b1b-ii-release-build.log
p2-02b1b-ii-checkpoint-matrix.md
p2-02b1b-ii-lifecycle.log
p2-02b1b-ii-store-races.log
p2-02b1b-ii-netd-fixture.log
p2-02b1b-ii-netd-two-restores.log
p2-02b1b-ii-netd-detached-gap.log
p2-02b1b-ii-netd-overflow-crash.log
p2-02b1b-ii-unwired.log
p2-02b1b-ii-test-all-direct.summary.txt
p2-02b1b-ii-audit.txt
```

没有证据的项目不得标记完成。完成后交 Claude 审查，不自行标记通过，不 commit、不 push。

## 14. 交给 P2-05/06 的工作

本段交付真实可调用的共享核心。以下工作留给平台迁移。

- App 启动读取存档和调用 `ptySessions.list()`。
- 提供已验证账号、宿主及敏感会话策略。
- 按 `labels` 重建标签页与分屏布局。
- 无对应存档的托管会话从 `opening: .restore(...0)` 打开。
- 平台后台、退出时调用 `saveCheckpoint()`。
- 显示和隐藏时登记 `setDisplayed`。
- 已结束标签页关闭时调用 `forget(false)`。
- 无标签页会话在列表中确认结束后删除对应存档。
- 账号退出时撤销旧会话并调用 `removeAll(accountID:)`。
- 恢复、缺口、换代、拒绝和存档失败的用户反馈。
- 用户明确选择重新连接后创建新会话。

2b-2 控制权输入限制合入前，禁止把本 Core 接入生产 App。

**派发卡正文结束。**

---

# 三、用户体验检查

依据 PLAN §2.4、P2-00 §6，以及仓库 Apple 设计技能中 `loading.md › Best practices`、`feedback.md › Best practices` 的即时内容展示、就近反馈、避免无意义打断原则。以下只确定行为和状态语义，不指定平台控件。

| 场景 | 用户应该看到 | 用户不应该看到 |
|---|---|---|
| 有效冷恢复 | 上次画面、历史、原阅读位置及恢复时间，随后自然续接输出 | 长时间空白、先清屏再恢复、历史重复打印 |
| 正在验证归属 | 已验证后才出现对应内容 | 上一账号的画面、标题或目录闪现一帧 |
| 原进程仍在 | 「已恢复会话」，继续原进程 | 恢复画面刚出现就宣称已连接成功 |
| 原进程不存在 | 「上次画面 · 会话已结束」，仍可查看历史 | 自动建立第二个 shell，或把旧画面表现成可交互的新进程 |
| shell 已替换 | 保留已有画面，一次「已建立新终端」 | 每次回放、状态刷新、重复附着都再次提示，或自动重发旧输入 |
| 历史存在缺口 | 一次明确的部分输出未恢复提示，继续显示可恢复内容 | 静默跳过缺失内容，或错误宣称完整恢复 |
| 存档恢复失败、原 PTY 仍在 | 从宿主可用缓冲重新接回原会话 | 错乱画面、损坏元数据、自动创建新进程 |
| 普通存档写入失败 | 当前终端照常工作。若平台提供保存状态，应如实显示最近成功存档仍是旧版本 | 断开连接、清屏、阻止输入、反复弹窗、虚报保存成功 |
| 容量不足放弃写入 | 当前会话继续工作，保留上一份有效存档，必要时可查看保存受限状态 | 自动删除正在显示的会话、反复打扰用户、直接显示 `capacityExceeded` |
| 关闭被拒 | 一次明确的拒绝原因，原会话仍可查看，存档保留 | 标签页消失、错误提示已结束或已忘记 |
| 恢复历史包含审批、配额、BEL 等内容 | 可以看到真实历史画面，活动状态可反映画面 | 重放旧通知、响铃、复制到剪贴板或重复触发审批 |

### 两项需要明确记录的体验边界

**第一，存档成功与连接成功分别表达。** `.restored` 只证明本地画面已经恢复。只有真实附着结果才能决定是否已恢复会话、是否处于旁观状态、是否已经结束。

**第二，存档失败暂不新增公开 UI 契约。** 当前 §3 的 `saveCheckpoint()` 返回 `async Void`，`TerminalSessionState` 也没有存档失败字段。按现有契约，本段落实真实失败结果、错误码、旧档保护和不打断会话。若需要在 P2-05/06 持续向用户展示最近一次保存失败或容量受限状态，应由 Claude 补定共享反馈接口，agy 不自行扩展公开协议。

---

**派发建议：** 第 i 段 Core 收尾审查通过、相关文件释放后即可派发本卡。Q1/Q2 继续按既有独立小卡安排。本次新增明确的执行细节包括恢复基线延迟安装、恢复发布完成确认、基准初始化调用迁移，以及账号和 PTY 身份变化时的异步保存失效规则，均已写入正文。