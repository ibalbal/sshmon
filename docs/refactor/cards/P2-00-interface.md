# P2-00 · 终端层接口契约（作者：Claude；状态：**核心选择已裁定（用户 2026-12-12），待执行方疑问后冻结**）

本卡是阶段 2 的**唯一契约**。P2-01～P2-08 只依赖本卡与 P1-00（连接层，已冻结）。字段、路由、协议语义的变更只能由 Claude 修改本卡。本卡与 PLAN.md 阶段 2 冲突时以本卡为准（主要是 MTKView 改为 CAMetalLayer、视口快照改为渲染线程短锁拷贝）。

依据：PLAN.md 阶段 2；TASKS.md 阶段 2 硬指标（本机 `cat` 50 MiB 主线程最大阻塞 ≤ 100 ms，基线 13,241 ms；吞吐 ≥ 基线 3.42 MiB/s；10 万行滚动无漂移；5 会话内存 ≤ 基线；App 强退重启后会话全部可重附着），以及本卡 §9 新增的跟手指标。

---

## 0. 裁定（用户 2026-12-12，全部按 Claude 建议）

| # | 问题 | 裁定 | 理由 |
| --- | --- | --- | --- |
| T1/U2 | 线程模型 | **三线程**：每会话一个**解析线程**分片写终端状态（每片 ≤ 2 ms 或 64 KiB）；每个窗口一个**渲染线程**（`CAMetalLayer` + `CAMetalDisplayLink`），每帧在短锁内拷贝可见行，锁外绘制；**主线程**只处理输入与界面。 | 输出再多，滚动和界面动画也不卡；滚动不经解析线程往返；SwiftUI 忙时终端不掉帧。 |
| T2 | netd 托管远端 SSHCore PTY | **是**。`ptyhost` 托管所有引擎的 PTY（本机、OpenSSH、SSHCore），App 退出等于 detach。 | 默认引擎 SSHCore 现在 detach 即关闭，达不到「强退后全部可重附着」。P2-01 范围相应扩大。 |
| T3 | 包结构 | `SSHMonCore` 依赖本地 `Packages/SwiftTerm`。 | 只有一个目标，iOS 与 macOS 共用。 |
| T4 | macOS CoreGraphics 路径 | **删除**，连同「Metal 渲染」开关；两端只用 Metal。 | 不留新旧并存。 |
| T5 | iOS 被杀后的重附着 | 阶段 2 只承诺对端 Mac 托管的会话（`Engine=netd`）；直连 SSH 会话在 U4 完成前随 App 结束，但借助 U1 仍会显示上次画面，并提供「重新连接」。 | iOS 进程内的 Go 随 App 结束。 |
| U1 | 重开 App 时的恢复 | **客户端终端存档 + 按偏移续接**（§6）：重开时先瞬间显示上次的画面与全部 scrollback，再从存档偏移续接 netd 缓冲。回放缓冲只作兜底。 | 不闪、不乱码，备用屏幕等模式不丢；不需要在 Go 里另写解析器。 |
| U3 | 跟手指标 | P2-08 新增按键到上屏延迟与自适应刷新率（§9）。 | 用户最直接的感受原来没有指标。 |
| U4 | 断网、睡眠、iPhone 被杀后远端会话不丢 | 远端会话托管程序**并入 P3-03**（与远端 netd 是同一个组件）。阶段 2 只要求 `ptyhost.Handle` 与引擎无关，给它留好位置（§8.3）。 | 不新增卡。 |
| U5 | 高延迟预测回显（mosh 风格） | 记入 BACKLOG，阶段 3 之后单独立卡。 | 独立功能，涉及密码输入与全屏程序的例外，不放进阶段 2。 |

> 命名：沿用 PLAN 与 TASKS 已写明的类型名（`TerminalSessionCore`、`TerminalSplitTree` 等），不加 `AirTTY` 前缀，与现有 `SSHMonCore/Terminal` 一致。

---

## 1. 分层与线程

```
ConnectionService.openPTY ──► AirTTYTerminalAttachment（P1 Q46，唯一的重连/续接循环）
                                   │ conforms to TerminalPTYTransport（§2）
                                   ▼
TerminalSessionCore（§3，SSHMonCore/Terminal）
   ├─ TerminalOutputCoalescer（唯一，有界，背压）
   ├─ 解析线程（每会话一个串行队列）
   │     ├─ 持 TerminalStateGuard 锁，分片执行 Terminal.feed
   │     ├─ 插件（§4）在两片之间运行
   │     └─ 存档写出（§6）在两片之间序列化
   └─ TerminalSessionState（主线程可观察，节流到每帧最多一次）

TerminalStateGuard（§5，SwiftTerm 分叉）：OSAllocatedUnfairLock 保护的 Terminal
   ▲ 短锁拷贝可见行                     ▲ 短锁：滚动、选择（主线程）
   │
渲染线程（每窗口一个，CAMetalDisplayLink）
   TerminalRowModel ─► MetalTerminalRenderer ─► 每个窗格一个 CAMetalLayer
平台视图（Mac 视图后继 / MobileTerminalView）：只负责输入、手势、焦点、无障碍
```

规则：
1. 字节只有一条路：transport → coalescer → 解析线程。任何视图不得直接调用 `Terminal.feed`。
2. **只有** `TerminalStateGuard` 能访问 `Terminal`、`Buffer`、`BufferLine`。分两类状态：
   - **缓冲区内容**（行、单元格、光标、模式、字符集）：解析线程是唯一写者。解析线程写时持锁；解析线程自己读时不需要持锁。
   - **视口标量**（`yDisp`、`userScrolling`、选择、搜索高亮）：主线程也会写，任何线程读写都要持锁。
   - 持锁上限：解析一片 ≤ 2 ms；渲染拷贝 ≤ 0.5 ms（只拷贝脏行）；主线程滚动或选择 ≤ 0.5 ms。
   - 重操作（搜索、大范围取文本、存档序列化）在解析线程两片之间执行，只在读取视口标量时短暂持锁，内容部分不持锁读取，因此不阻塞渲染；以异步结果返回。代价是执行期间暂停解析（10 万行序列化 ≤ 50 ms）。
3. 从 transport 到解析器的在途字节上限 2 MiB（coalescer 高水位）。超过时停止从 `events` 取数据，背压经 `PTYHandle.output`（有界 256 块，P1 Q17）传到 socket，**不丢数据**。前提是 `AirTTYTerminalAttachment` 按需交付输出：现有 `events` 是无界 `AsyncStream`，`forwardOutput` 不等消费方就继续读 `PTYHandle.output`，停止取 `events` 挡不住上游。2b 把 attachment 的输出改为消费方取一个、它才从 handle 读一个（审查 P2-02a 后补，2026-12-12）。
4. 渲染线程不碰 SwiftUI 或 UIKit/AppKit 视图树；与主线程只交换不可变值（尺寸、外观版本、子行像素偏移）。
5. **偏移随字节走**（审阅 H6/H7 后补，2026-12-12）：每段输出都带真实流偏移范围；缺口、`overflow_reset`、回放结束是与字节同序的事件，不得越过之前已到达的字节。Core 在解析队列上按到达顺序处理：先把之前的字节解析完，再处理事件。存档与续接只使用「已完成解析」的偏移，从不使用「已接收」的偏移。

---

## 2. `TerminalPTYTransport`（SSHMonCore/Terminal）

PLAN 里的「PTYTransport」**不再写新实现**，这里只定义 `TerminalSessionCore` 需要的最小协议。生产实现只有已存在的 `AirTTYTerminalAttachment`，测试替身 `FakeTerminalPTYTransport` 放在 `SSHMonCore/Testing/`（与 `FakeConnectionService` 同处；SSHMonTestSupport 目标不依赖 SSHMonCore）。

```swift
public protocol TerminalPTYTransport: AnyObject, Sendable {
    var events: AsyncStream<AirTTYTerminalEvent> { get }   // attached / output / input / daemonRestarting / reconnectFailed / ended
    func start() async
    func write(_ data: Data) async
    func writeImmediately(_ data: Data, forSessionID sessionID: String) async throws -> Bool
    func resize(_ size: TerminalSize) async
    func reconnectNow() async
    func detach() async        // 会话保留在托管方
    func close() async         // 结束会话
}
extension AirTTYTerminalAttachment: TerminalPTYTransport {}
```

`AirTTYTerminalAttachment` 的构造参数增加两项，都透传到 ticket（§8.1）：
- `labels: [String: String]`：App 重启后据此把托管会话对回标签页和分屏位置。
- `resume: AirTTYPTYResume?`：从存档续接（§6）。

`AirTTYTerminalAttachedInfo` 增加 `replayFrom: UInt64`，即 netd 实际开始回放的偏移（§8.1）。`AirTTYTerminalEvent` 增加 `case shellReplaced`，对应 §8.3 的控制帧。

**输出事件携带偏移与回放标记**（审阅 H6/H7 后补，2026-12-12）：
```swift
public struct AirTTYTerminalOutput: Sendable {
    public let bytes: Data
    public let offsets: Range<UInt64>      // 真实流偏移（P1 Q21 口径），bytes.count == offsets.count
    public let isReplay: Bool              // 属于续接时的回放（附着前已产生的输出）
}
// AirTTYTerminalEvent 中：
case output(AirTTYTerminalOutput)        // 取代原来只带 Data 的 output
case streamGap(resumeAt: UInt64)          // replayFrom 大于请求偏移，或流中 overflow_reset：之后的字节从 resumeAt 起
case replayEnded                          // 回放部分结束，之后都是实时输出
case controlChanged(TerminalControlRole, deniedReason: String?)   // control_denied / 控制权变化（P1 3g）
case inputDropped(bytes: Int)             // §8.3 宿主写入失败
```
- `overflow_reset` 携带的恢复字节不计入正常偏移：attachment 先发 `streamGap(resumeAt: 新 baseOffset)`，再把恢复字节作为 `isReplay == true`、偏移从新 baseOffset 起的输出交付。
- 事件顺序与线上帧顺序一致，经 §3.1 的有界通道交付。

---

## 3. `TerminalSessionCore` 公共 API（SSHMonCore/Terminal）

```swift
@MainActor @Observable
public final class TerminalSessionCore: Identifiable {
    public nonisolated let id: UUID                       // 客户端会话 ID：分屏叶子、标签页、存档文件都用它
    public init(
        id: UUID = UUID(),
        transport: any TerminalPTYTransport,
        appearance: TerminalAppearanceStore,
        checkpoints: TerminalCheckpointStore,
        restoring checkpoint: TerminalCheckpoint? = nil,  // §6：先恢复画面，再启动 transport
        plugins: [any TerminalSessionPlugin] = TerminalSessionPlugins.standard,
        initialSize: TerminalSize
    )

    // 生命周期
    public func start()
    public func reconnectNow()
    public func detach() async                            // 关闭标签页但保留会话；按 §6.2 写出最终存档（审阅 H6/H7 后补，2026-12-12）
    public func close() async                             // 结束会话（进程结束）；存档按 §6.2「结束会话」处理（审阅 H6/H7 后补，2026-12-12）
    public func forget(terminating: Bool) async           // 忘记会话：删除存档；terminating 为 true 时同时结束进程（审阅 H6/H7 后补，2026-12-12）

    // 状态（SwiftUI 观察）
    public private(set) var state: TerminalSessionState

    // 渲染线程入口（nonisolated；只供 MetalTerminalRenderer 使用）
    public nonisolated var renderSource: TerminalRenderSource { get }

    // 输入：编码（Kitty 键盘、应用光标键、bracketed paste）按当前终端模式完成
    public func send(_ input: TerminalInput)
    public func paste(_ text: String)                     // 是否需要确认由 UI 决定；这里只做按模式编码
    public func resize(_ size: TerminalSize)

    // 视口与选择：主线程短锁直接改，下一帧即生效
    public func scroll(_ request: TerminalScrollRequest)  // .lines(Int) / .pages(Int) / .toBottom / .toLine(Int)
    public func select(_ request: TerminalSelectionRequest)

    // 重操作：在解析线程两片之间执行
    public func selectedText() async -> String?
    public func search(_ query: TerminalSearchQuery?) async -> TerminalSearchSummary   // nil 表示清除；高亮由渲染线程读取
    public func screenText(range: TerminalTextRange) async -> String                   // 文本快照、复制、无障碍
}

public struct TerminalSessionState: Sendable, Equatable {
    public var link: Link                      // .restored(checkpointDate:) / .connecting / .attached(AirTTYTerminalAttachedInfo)
                                               // / .reconnecting(attempt:retryIn:) / .daemonRestarting / .ended(exitCode:error:)
    public var restoreGap: Bool                // §6.3：存档与 netd 缓冲之间有缺口时为 true，UI 显示一次提示
    public var title: String                   // TitleResolver
    public var workingDirectory: String?       // DirectoryTracker
    public var activity: TerminalActivity      // ActivityDetector（迟滞之后的结果）
    public var approvalHint: TerminalApprovalHint?   // 屏幕识别，只在没有 hooks 时作提示
    public var quotaHint: TerminalQuotaHint?
    public var bellCount: UInt64
    public var scroll: TerminalScrollState     // §5.3；「回到最新」的唯一依据
    public var pendingInputBytes: Int          // P1 Q40：重连期间排队的输入
    public var controlRole: TerminalControlRole       // .controller / .observer（P1 3g；H5（审阅 H6/H7 后补，2026-12-12））
    public var inputNotice: TerminalInputNotice?      // 一次性提示：.discarded(bytes:) / .denied(reason:) / .queueFull(bytes:)，UI 显示后清除
}
public enum TerminalControlRole: Sendable, Equatable { case controller, observer }
```

约束：
- 重连期间的输入排队（上限 64 KiB），以及「续上同一会话才补发，否则丢弃并提示」的规则（P1 Q40），只实现一次，位置是传输层的 `AirTTYPTYActivity`（P1 已实现，`shellReplaced` 丢弃由 P2-01 补上）。`TerminalSessionCore` 不再排队，只把 `AirTTYPTYInputEvent` 映射到 `pendingInputBytes` 与一次性提示（审查 P2-02a 后更正，2026-12-12）。
- **控制权**（审阅 H6/H7 后补，2026-12-12）：`controlChanged` 映射为 `controlRole`；`control_denied`、`inputDropped`、Q40 的丢弃都映射为一次性 `inputNotice`。旁观（`.observer`）时 `send`、`paste` 不写入 transport，只产生 `.denied` 提示；是否提供「申请控制」由平台 UI 决定。
- **回放与缺口**（审阅 H6/H7 后补，2026-12-12）：`isReplay == true` 的输出照常解析上屏，但不触发外部副作用：不把 `.send` 应答写回 transport、不处理 OSC 52 剪贴板、不发通知、不累加 `bellCount`、插件不据此发出审批或配额提示。收到 `streamGap` 时，先把之前的字节解析完，再调用 SwiftTerm `resetParserState()` 丢弃半截 UTF-8、CSI、OSC、DCS、APC，保留画面，`restoreGap = true`。
- 不含外观、菜单、焦点。迁移后，`SSHTerminalSession`、`LocalPTYSession`、`MobileTerminalSessionController` 只是平台外壳，各持有一个 `TerminalSessionCore`。

### 3.1 补充类型（写 P2-02b 前补定，2026-12-12）

```swift
// SSHMonCore/Terminal
public enum TerminalInput: Sendable {
    case text(String)              // 键入或输入法提交的文字；按当前模式编码
    case key(TerminalKeyEvent)     // 功能键与组合键；Kitty 键盘、应用光标键按当前模式编码
    case bytes(Data)               // 已编码的原始字节（片段、宏），原样写入
}
public enum TerminalSelectionRequest: Sendable {
    case clear
    case range(TerminalSelectionRange)          // 拖选；行号为当前缓冲区绝对行
    case word(row: Int, col: Int)               // 双击
    case line(row: Int)                         // 三击
    case all
}
public struct TerminalSearchQuery: Sendable, Equatable {
    public var text: String
    public var caseSensitive: Bool
    public var isRegex: Bool
}
public struct TerminalSearchSummary: Sendable, Equatable {
    public var matchCount: Int
    public var truncated: Bool                  // 命中超过上限（10,000）时为 true
}
public typealias TerminalTextRange = TerminalSelectionRange

// SwiftTerm（平台无关，供 Core 与 P2-04 的共享视图共用）
public struct TerminalKeyEvent: Sendable, Equatable { /* 按键、修饰键、按下/重复/抬起 */ }
extension Terminal { public func encode(_ key: TerminalKeyEvent) -> [UInt8] }   // 按当前模式
extension TerminalStateGuard { public func resetParserState() }   // 丢弃未完成的转义序列与半截 UTF-8，不动画面（§3 回放与缺口）（审阅 H6/H7 后补，2026-12-12）
```

- `TerminalSessionCore` 另加 `public func saveCheckpoint() async`：供平台在 App 进入后台、退出时调用（§6.2 的尽力写入）。
- 按键编码从视图下沉到 SwiftTerm 的 `Terminal.encode(_:)`，由 Core 在解析队列上调用。旧视图里的同类编码由 P2-04 改为调用它后删除。
- **背压（§1 规则 3 的前提）**：`TerminalPTYTransport.events` 改为有界的单消费者序列 `AirTTYTerminalEventChannel`（容量 16 个事件）。消费方不取时，生产方挂起，不丢事件，输出与控制事件保持原顺序。
- **OSC 9;4 进度**：SwiftTerm `TerminalParseEvent` 增加 `.progress(Terminal.ProgressReport)`，Core 映射为 `TerminalSignal.progress(state:percent:)`，由 `ActivityDetector` 消费。

---

## 4. 插件协议

插件在**解析线程**的两片之间运行。`TerminalLinkSignal` 是插件看到的精简连接信号，由 `TerminalSessionCore` 从 `AirTTYTerminalEvent` 映射而来，使插件不依赖连接层枚举的演变。插件可以读取当前屏幕（在解析线程上，无需持锁，见 §1 规则 2），不得访问主线程状态。每个插件只写 `TerminalSessionState` 的一个字段，一个字段也只由一个插件写。

```swift
public protocol TerminalSessionPlugin: Sendable {
    associatedtype Output: Sendable & Equatable
    var stateKey: WritableKeyPath<TerminalSessionState, Output> { get }
    mutating func handle(_ signal: TerminalSignal, screen: TerminalScreenReader, now: ContinuousClock.Instant) -> Output?
    var screenProbeInterval: Duration? { get }   // 需要定时读屏的插件设置；统一节流，最多 4 Hz
}

public enum TerminalSignal: Sendable {
    case outputBatch(byteCount: Int)
    case title(String)                        // OSC 0/2
    case workingDirectory(URL)                // OSC 7
    case semanticMark(TerminalSemanticMark)   // OSC 133 A/B/C/D(exit)
    case alternateScreen(Bool)
    case synchronizedOutput(Bool)             // DEC 2026
    case bell
    case userInput(TerminalInputKind)         // 回车、Ctrl-C 等，用于活动判定
    case link(TerminalLinkSignal)             // .attached(resumed:) / .reconnecting / .daemonRestarting / .shellReplaced / .ended(exitCode:)
    case progress(state: TerminalProgressState, percent: UInt8?)   // OSC 9;4（§3.1）
    case probeTick
}
```

标准插件（`TerminalSessionPlugins.standard`），都由现有代码下沉而来：

| 插件 | 来源（迁移后删除） | 写入 |
| --- | --- | --- |
| `ActivityDetector` | `TerminalActivityStateMachine(+Signals)`；`TerminalScreenActivityProbe`（App 与 SSHMonCore 各一份）；`TerminalActivityHysteresis`；iOS `+BridgeAndPreview.swift:243-350` | `activity` |
| `TitleResolver` | `TerminalTitleResolver(+Conversation)` | `title` |
| `DirectoryTracker` | `TerminalDirectoryTracker` | `workingDirectory` |
| `ApprovalHint` | `TerminalApprovalRegistry` 中识别屏幕的部分 | `approvalHint` |
| `QuotaHint` | 现有的屏幕配额识别 | `quotaHint` |

阶段 3 的 hooks 才是 Agent 状态的权威来源。届时 `ApprovalHint` 和 `QuotaHint` 只在会话没有 hooks 时生效；阶段 2 不加 hooks 分支。

---

## 5. 终端状态访问、渲染与滚动（SwiftTerm 分叉）

### 5.1 `TerminalStateGuard` 与渲染拷贝（`Packages/SwiftTerm/Sources/SwiftTerm/Concurrency/`）

```swift
public final class TerminalStateGuard: Sendable {
    public init(terminal: Terminal)
    public func withLock<R>(_ body: (Terminal) throws -> R) rethrows -> R   // 遵守 §1 规则 2 的时长上限
}

// 渲染线程每帧调用：持锁只拷贝变化过的行，返回渲染线程私有的帧
public struct TerminalRenderSource: Sendable {
    public func copyFrame(into frame: inout TerminalRenderFrame) -> Bool   // 没有变化时返回 false，本帧跳过绘制
}

public struct TerminalRenderFrame {            // 渲染线程私有，跨帧复用
    public var cols: Int
    public var rows: Int
    public var lines: [TerminalFrameLine]      // 可见行 + 上下各 1 行余量（像素级平滑滚动）
    public var firstLineAbsoluteIndex: Int
    public var cursor: TerminalFrameCursor?
    public var modes: TerminalFrameModes       // altScreen、reverseVideo、cursorStyle、光标闪烁
    public var scroll: TerminalScrollState
    public var selection: TerminalSelectionRange?
    public var searchHighlights: [TerminalHighlightRange]   // 只含与可见行相交的部分
    public var dirtyLines: IndexSet
}

public struct TerminalFrameLine {
    public var identity: UInt64                // 行内容一变就换新值；TerminalRowModel 行缓存 LRU 的键
    public var cells: [CharData]
    public var graphemes: [Int: String]        // 组合字符簇（cell 下标 → 文本）
    public var isWrapped: Bool
    public var semanticMark: TerminalSemanticMark?
}
```

- `BufferLine` 增加单调递增的 `contentGeneration`，渲染拷贝只拷贝 `contentGeneration` 变化过的行。
- **DEC 2026 门控在拷贝端**：同步输出进行时，`copyFrame` 返回 false；结束或超时（150 ms，沿用分叉现值）后再拷贝一次。
- 删除：`AppleTerminalView` 与 `MacTerminalView` 中的 `CommittedViewportSnapshot`、`captureCommittedViewport`、`shouldHoldCommittedViewport`。

### 5.2 共享渲染（P2-04）
- `TerminalRowModel`：输入 `TerminalRenderFrame`，输出 GPU 字形实例；负责行缓存 LRU（键为 `identity` 加外观版本）、连字、程序化 Box/Block 字形、搜索高亮、选择。平台无关，运行在渲染线程。
- `MetalTerminalRenderer`：macOS 与 iOS 共用，每个窗格一个 `CAMetalLayer`，由所在窗口的渲染线程用 `CAMetalDisplayLink`（macOS 14+、iOS 17+）驱动。**不再使用 `MTKView`**。
- `TerminalDisplayScheduler` 改为渲染线程上的帧调度器，自适应刷新率见 §9.2。
- 删除：`MobileTerminalRowShaper`、`MobileProceduralGlyphRenderer`、iOS `draw(_:)` 的 CoreGraphics 路径、macOS CoreGraphics 路径、`setMetalRendererEnabled`、`toggleMetalRenderer`、`applyMetalRendererPreference`（T4）。

### 5.3 滚动（三端统一）
```swift
public struct TerminalScrollState: Sendable, Equatable {
    public let topLine: Int              // yDisp
    public let bottomLine: Int           // yBase（最新一屏的顶行）
    public let isUserScrolling: Bool     // 引擎 userScrolling
    public let unseenLinesBelow: Int     // 滚离底部后新增的行数；> 0 时显示「回到最新」
    public let scrollbackLimit: Int
}
```
- 视口位置**只由引擎**持有。用户滚离底部后，新输出不移动视口。缓冲区已满、旧行被裁掉时，`topLine` 同步减去裁掉的行数，视口内容不漂移。
- 像素级子行偏移只存在于平台视图（手势物理，`MobileTerminalView+ScrollPhysics.swift` 保留），每跨过一整行才调用 `scroll(.lines(n))`；偏移值作为不可变值交给渲染线程。
- 删除：iOS `MobileTerminalView.feed` 保存与恢复 `yDisp`（`MobileTerminalView.swift:296-304`），以及 iOS 硬编码的 5,000 行 scrollback。

---

## 6. 终端存档与瞬间恢复（U1）

### 6.1 存档内容与格式
```swift
public struct TerminalCheckpoint: Sendable {
    public static let formatVersion: UInt16 = 1  // 版本不符直接丢弃，不做迁移（尚无正式用户）
    public let sessionID: UUID                   // TerminalSessionCore.id
    public let ptySessionID: String?             // 托管会话才有
    public let streamOffset: UInt64              // 已完成解析的 PTY 输出偏移（P1 Q21 的 resumeOffset 口径），不是已接收偏移（审阅 H6/H7 后补，2026-12-12）
    public let shellGeneration: UInt64?          // §8.3；托管会话才有（审阅 H6/H7 后补，2026-12-12）
    public let accountID: String                 // 存档所属账号；恢复前校验（审阅 H6/H7 后补，2026-12-12）
    public let hostNodeID: String                // PTY 所在宿主节点（本机即本机节点 ID）（审阅 H6/H7 后补，2026-12-12）
    public let cols: Int, rows: Int
    public let state: Data                       // SwiftTerm 序列化：主屏与备用屏、scrollback、光标、模式、字符集、制表位、标题栈
    public let title: String
    public let workingDirectory: String?
    public let savedAt: Date
}
```
- 第 1 版存档**不含图片**（Sixel、Kitty 图形）：恢复后图片位置为空白，其余文字、颜色、超链接（OSC 8）完整保留。
- 序列化格式由 SwiftTerm 分叉提供：`Terminal.serializeState() throws -> Data` 与 `Terminal.restoreState(_:) throws`（经 `TerminalStateGuard` 调用）。编码失败必须抛错，不得以空 `Data` 表示失败（审查 P2-03 后更正，2026-12-12）。行内属性按游程编码，整体用 LZFSE 压缩。单个会话不超过 32 MiB，超出时从最旧的 scrollback 开始截掉。
- 序列化必须在解析线程两片之间完成，保证存档与 `streamOffset` 一致。压缩和写盘在后台队列进行。

### 6.2 `TerminalCheckpointStore`（SSHMonCore/Terminal）
```swift
public actor TerminalCheckpointStore {
    public init(directory: URL, capacity: Int = 256 << 20)   // App 容器内 Application Support/AirTTY/terminal-checkpoints/；启动时清理遗留临时文件（审阅 H6/H7 后补，2026-12-12）
    public func save(_ checkpoint: TerminalCheckpoint) async throws   // 原子替换写入
    public func load(sessionID: UUID) async -> TerminalCheckpoint?
    public func all() async -> [TerminalCheckpoint]
    public func remove(sessionID: UUID) async
    public func removeAll(accountID: String) async    // 退出账号时调用（审阅 H6/H7 后补，2026-12-12）
}
```
- **写入时机**：输出停止 2 s 后；持续有输出时每 30 s 一次；detach、App 进入后台、App 退出时各一次（尽力而为）。
- **四种动作**（审阅 H6/H7 后补，2026-12-12）（取代原先「标签页关闭即删除」的写法）：

  | 动作 | 进程 | 存档 |
  | --- | --- | --- |
  | 暂时离开（App 进后台、窗口关闭、App 被杀） | 保留 | 按写入时机保存 |
  | 关闭标签页但保留会话（`detach()`） | 保留 | 写出最终存档，供以后重开 |
  | 结束会话（`close()`，或程序自己退出） | 结束 | 对应标签页还在时保留，用来显示最后画面；用户关闭该标签页时删除。没有对应标签页（例如在会话列表里结束）时立即删除 |
  | 忘记会话（`forget(terminating:)`） | 按用户选择 | 立即删除 |

- **不存档的会话**（审阅 H6/H7 后补，2026-12-12）：通过共享附着到别人机器的会话（本端是访客）默认不存档；敏感会话由平台标记后不存档。
- **归属**（审阅 H6/H7 后补，2026-12-12）：恢复前校验 `accountID` 等于当前账号，不等的不显示、不恢复；退出账号时 `removeAll(accountID:)`。
- **容量**（审阅 H6/H7 后补，2026-12-12）：总量上限 256 MiB，超出时按最久未写入淘汰（不淘汰正在显示的会话）。
- **安全**：存档可能含敏感输出。iOS 使用 `NSFileProtectionCompleteUntilFirstUserAuthentication`，两端都设置 `isExcludedFromBackup`。压缩不提供保密性。

### 6.3 重开 App 的流程（P2-05 / P2-06 实现）
1. 读取全部存档，丢掉 `accountID` 不是当前账号的（不显示），并调用 `ptySessions.list()`（§8.2）。（审阅 H6/H7 后补，2026-12-12）
2. 对每份存档，先用 `restoring:` 建立 `TerminalSessionCore`。画面和 scrollback **立即显示**，状态为 `.restored`。
3. 托管会话仍在：`resume = {ptySessionId, resumeOffset: streamOffset}` 续接。
   - `replayFrom == streamOffset`：无缝续上。
   - `replayFrom > streamOffset`（中间有一段超出了 netd 缓冲）：保留已恢复的画面，先 `resetParserState()`，再从 `replayFrom` 接着输出，`restoreGap = true`，UI 提示一次「部分输出已超出缓冲」。
   - 宿主的 `shellGeneration` 与存档不同：画面属于旧 shell，保留画面，提示一次「已建立新终端」（审阅 H6/H7 后补，2026-12-12）。
   - 回放部分（直到 `replayEnded`）不触发外部副作用（§3「回放与缺口」）。
4. 托管会话已不存在，或者是非托管会话（例如 iOS 直连）：保留画面，状态为 `.ended`，提供「重新连接」（新开会话，不是补发）。
5. netd 有托管会话但没有对应存档：按 `labels` 建立标签页，从 `baseOffset` 回放兜底。
6. 续接完成后，netd 会让全屏程序重画（§8.1）。

---

## 7. `TerminalSplitTree` 与 `TerminalAppearanceStore`（SSHMonCore/Terminal）

```swift
public struct TerminalSplitTree: Sendable, Equatable, Codable {
    public indirect enum Node: Sendable, Equatable, Codable {
        case leaf(UUID)                                                     // TerminalSessionCore.id
        case split(id: UUID, axis: Axis, first: Node, second: Node, ratio: Double)   // ratio 限定在 0.1…0.9
    }
    public enum Axis: String, Sendable, Codable { case horizontal, vertical }
    public enum Direction: Sendable { case left, right, up, down }
    public private(set) var root: Node?
    public private(set) var focused: UUID?

    public mutating func split(_ leaf: UUID, axis: Axis, inserting new: UUID, before: Bool = false)
    public mutating func remove(_ leaf: UUID)                  // 焦点移到兄弟节点
    public mutating func setRatio(_ ratio: Double, split: UUID)
    public mutating func equalize()
    public mutating func focus(_ leaf: UUID)
    public func neighbor(of leaf: UUID, _ direction: Direction) -> UUID?   // 按几何位置找，不按树的顺序
    public var leaves: [UUID] { get }                          // 阅读顺序
    public static let maxLeaves = 8                            // iPhone 由平台层限制为 2
}
```
- 取代 macOS 的 `SplitNode` / `LayoutNode`（`TerminalSplitNode.swift`）和 iOS `TerminalSplitWorkspaceView` 的独立模型。叶子只存 ID，不持有会话对象。
- 分屏树随窗口状态保存，重开 App 时与 §6.3 的存档一起恢复布局。

```swift
@MainActor @Observable
public final class TerminalAppearanceStore {
    public init(defaults: UserDefaults = .standard)
    public var fontFamily: String
    public var fontSize: Double                  // 全局值；单个会话的临时缩放由平台层持有
    public var lineHeightMultiplier: Double
    public var themeIDLight: String
    public var themeIDDark: String
    public var ligaturesEnabled: Bool
    public var cursorStyle: TerminalCursorStyle
    public var visualBell: Bool
    public var osc52Policy: TerminalOSC52Policy
    public var scrollbackLines: Int              // 默认 10,000，限定在 1,000…100,000
    public var version: UInt64 { get }           // 任一字段变化就递增；作为 RowModel 缓存键的一部分
}
```
- 取代 `SSHTerminalSession+Appearance.swift` 与 `LocalPTYSession.swift:148-275` 中的外观逻辑。旧的 UserDefaults 键直接删除，不做迁移。
- `PersistentSessionMode` 与 shell 集成自动注入属于连接或主机设置，不放进这里。

---

## 8. netd 托管 PTY：列表、续接、结束（Go，P2-01）

### 8.1 ticket 扩展（`POST /v1/conn/ticket`，`kind=pty`）
`pty` 选项增加 `name`（基础名，见 §8.2「命名」）与 `labels`：
```json
{ "cols": 120, "rows": 40, "term": "xterm-256color",
  "resume": { "ptySessionId": "…", "resumeOffset": 1048576 },
  "name": "prod-db",
  "labels": { "airtty.client": "mac", "airtty.sessionId": "<TerminalSessionCore.id>", "airtty.serverId": "…" } }
```
- `labels` 只在新建会话时生效，限制沿用 `ptyhost` 现值：最多 32 个，键 ≤ 64 字节，值 ≤ 256 字节；超出返回 `invalidRequest`。netd 原样保存，不解释含义。
- `resumeOffset` 小于缓冲起点时，从缓冲起点回放。`session` 控制帧（P1 Q21）增加 `replayFrom`，即实际回放起点。客户端据此判断有没有缺口（§6.3），并从这里累计 offset。
- 续接完成后，netd 让全屏程序重画：本机与 OpenSSH 向前台进程组发一次 SIGWINCH，SSHCore 发一次 window-change。

### 8.2 会话列表、命名、结束（用户 2026-12-12 裁定）

**一条规则**：会话活到有人结束它，或者它依赖的共享授权结束为止；**没有任何单独的计时器**（删除现行 detach 后 12 h 回收）。**每个会话都有名字**，列表以会话名为主标识，名字可以改。

| 方法 路由 | 请求 | 响应 | 取代 |
| --- | --- | --- | --- |
| `GET /v1/conn/pty-sessions` | query：`peerNodeId`（可选；为空表示本机 netd） | `{sessions: [PTYSessionInfo]}` | `GET /v1/agent/local-pty`；iOS `PersistentPTYSessionStore` |
| `PATCH /v1/conn/pty-sessions/{ptySessionId}` | query：`peerNodeId`（可选）；body `{name}` | `PTYSessionInfo` | 新增（重命名） |
| `DELETE /v1/conn/pty-sessions/{ptySessionId}` | query：`peerNodeId`（可选） | 204；不存在返回 `sessionNotFound` | `DELETE /v1/agent/local-pty/{id}` |

```go
type PTYSessionInfo struct {
    PTYSessionID    string             `json:"ptySessionId"`
    Name            string             `json:"name"`            // 会话名：主标识，见下文「命名」
    NameIsDefault   bool               `json:"nameIsDefault"`   // true 表示仍是自动生成的名字
    Opener          PTYSessionOpener   `json:"opener"`          // 谁开的（次要信息）
    Route           proto.RouteInfo    `json:"route"`           // local / direct / jump / …，含 engine
    ServerID        string             `json:"serverId,omitempty"`
    Labels          map[string]string  `json:"labels,omitempty"`
    Attachments     []PTYAttachedDevice `json:"attachments"`    // 当前连着的设备（设备名、是否控制方）
    Cols            uint16             `json:"cols"`
    Rows            uint16             `json:"rows"`
    BaseOffset      uint64             `json:"baseOffset"`
    CurrentOffset   uint64             `json:"currentOffset"`
    Exited          bool               `json:"exited"`
    ExitCode        *int               `json:"exitCode,omitempty"`
    CreatedAt       time.Time          `json:"createdAt"`
    LastActivityAt  time.Time          `json:"lastActivityAt"`  // 最后一次输出或输入
    DetachedAt      *time.Time         `json:"detachedAt,omitempty"`
}
type PTYSessionOpener struct {
    Kind           string     `json:"kind"`                     // thisDevice | ownDevice | share
    DeviceName     string     `json:"deviceName"`               // 发起设备名，例如「Y 的 iPhone」
    ShareID        string     `json:"shareId,omitempty"`        // kind=share 时：通过哪份共享
    ShareLabel     string     `json:"shareLabel,omitempty"`     // 共享的显示名（主人创建共享时填写的）
    ShareExpiresAt *time.Time `json:"shareExpiresAt,omitempty"` // 共享到期时间；永久共享为空
}
```

**命名**
- 新建时，客户端可在 ticket 的 `pty.name` 中给出基础名；省略时由 netd 决定：
  - 远端会话：目标主机在 AirTTY 里的显示名，由客户端传入；
  - 本机会话：这台 Mac 的设备名。
- **默认名由 netd 统一去重**：同名的存活会话依次编号，例如「prod-db」「prod-db 2」「prod-db 3」，取最小的未用编号。所有设备看到的名字一致。
- 重命名：`PATCH` 的 `name` 去掉首尾空白后为 1～64 个字符。传空字符串表示恢复默认名，`nameIsDefault` 回到 true。用户手动起的名字允许重复，不追加编号。
- 能结束会话的人就能重命名（见下表）。
- 终端标题（OSC 0/2，由 `TitleResolver` 得出）与会话名分开：标签页与列表主行显示会话名，副行显示当前标题或正在运行的程序。

**谁能看、谁能结束**

| 会话（按 `opener.kind`） | 谁能在列表里看到 | 谁能结束、重命名 | 自动结束 |
| --- | --- | --- | --- |
| `thisDevice`：这台 Mac 上开的 | 这台 Mac 的主人（本机 App 与 CLI，以及同账号的其他设备） | 主人 | 无（程序自己退出除外） |
| `ownDevice`：同账号的其他设备（例如自己的 iPhone）经 Mesh 开的 | 同上 | 主人 | 无 |
| `share`：别人凭共享在这台 Mac 上开的 | **主人能看到全部**；访客只能看到**自己**开的会话（同一授权、同一访客账号），同一共享码的其他访客互不可见 | 主人，以及开它的访客本人 | **共享到期或被撤销时立即结束**；期限未知时最后一个附着方离开即结束 |

- **访客隔离（用户 2026-12-12 第二次裁定）**：一个共享码可被多人兑换，每个访客只能看到、附着、重命名、结束自己开的会话。多人共同操作同一终端以后作为显式协作功能另行设计。
- **共享期限**：截止时间取授权票据期限与共享目录期限中较早者；两者都未知时，不允许无附着托管，最后一个附着方离开即结束。
- 主人对 `share` 会话：能看到列表、能重命名、能结束，也能撤销那份共享（沿用现有撤销接口）。默认**不能附着**，因为对方在里面输入的可能是他自己的口令或密钥；以后要不要提供「旁观」另行裁定。
- 数量：一台 Mac 最多 64 个会话（现值）。每份共享另外限制最多 8 个，避免占满主人的名额。超出时新建返回 `maxSessions`。
- 已退出的会话沿用现行 5 分钟回收；之后 App 依靠 §6 的存档显示最后画面。
- `peerNodeId` 非空时，netd 经 `PEER_PTY_CTRL` 向对端执行同样的操作（列表、重命名、结束），可见范围按上表由对端判定。授权拒绝沿用 P1 Q36 的 `policyDenied` 与 `denyReason`。
- **变化通知**：本机会话新建、改名、附着变化、退出、结束时，`/v1/conn/events` 发送 SSE 事件 `ptySession`（data 为完整的 `PTYSessionInfo`）与 `ptySessionRemoved`（data 为 `{ptySessionId}`），客户端据此更新列表，不轮询。对端 Mac 上的会话在打开列表时拉取一次，执行操作后再拉取一次。
- iOS 与 MAS 经 cbridge 提供同名能力。iOS 没有本机托管 PTY，本机列表固定为空（T5）。
- **回放缓冲**：普通 shell 默认由 256 KiB 提高到 **1 MiB**，上限 4 MiB 与全局 128 MiB 预算不变。日常恢复依赖 §6 的存档，缓冲只需覆盖 App 离开期间的输出。
- Swift：`ConnectionService` 增加 `var ptySessions: any PTYSessionService { get }`，提供：
  - `list(peerNodeID: String?) async throws -> [AirTTYPTYSessionInfo]`
  - `rename(ptySessionID: String, name: String, peerNodeID: String?) async throws -> AirTTYPTYSessionInfo`
  - `terminate(ptySessionID: String, peerNodeID: String?) async throws`

  变化事件并入 `ConnectionEventState.ptySessions`（以 `ptySessionId` 为键），沿用 P1 Q39 的单一状态源。

### 8.3 托管范围（T2）与为远端托管预留的位置（U4）
- `ptyhost.Handle` 增加 SSHCore 实现，负责 channel 读写、window-change、退出码。SSHCore 断线后的流内重连在 Handle 内部完成。换成新 shell 时，ptyhost 向所有附着方发控制帧 `{"type":"shellReplaced"}`，客户端按 P1 Q40 丢弃排队的输入并提示用户；终端画面保留，不清屏。
- **shell 代次**（审查 P2-01 后补，2026-12-12）：`ptyhost.Session` 持有 `shellGeneration`（新建为 1，每次换 shell 加 1），出现在 `session` 控制帧、`shellReplaced` 控制帧与 `PTYSessionInfo` 中。客户端排队输入时记下代次，续接后 ID 与代次都相同才补发，否则按 Q40 丢弃并提示。存档同时记录代次。
- **输入未送达**：宿主写入 PTY 失败（例如 SSHCore 正在重连）时，向该附着方发控制帧 `{"type":"inputDropped","bytes":N}`，客户端按 Q40 的丢弃提示处理。不得静默吞掉。
- 删除 `connsvc/stream_pty.go` 的 `sshPTYBridge`，以及 detach 等同 close 的分支。`streamHandler` 的 PTY 分支统一为 `streamHostedPTY`；对端 `Engine=netd` 的会话本来就由对端托管，不在此列。
- **为 U4 预留**：`ptyhost.Handle` 不得依赖具体引擎，环形缓冲与偏移计数只在 `ptyhost` 里实现。P3-03 的远端托管程序作为另一种 Handle 接入：它在远端托管 shell，经 SSH exec 通道使用本卡同一套 PTY 帧协议。阶段 2 不实现它。
- `/v1/agent/local-pty` 的 POST（带 command、env 的 Agent 启动）去留由阶段 3 的 SessionManager 决定。阶段 2 只删除 GET 与 DELETE，调用方迁到 §8.2。

### 8.4 Golden
新增目录 `mesh/conn/testdata/contract/p2/`，文件如下：
- `ticket.pty.labels.request.json`
- `pty-sessions.list.response.json`
- `pty-sessions.list.peer.response.json`
- `pty-sessions.patch.request.json`、`pty-sessions.patch.response.json`
- `pty-sessions.delete.error.json`
- `events.ptySession.json`、`events.ptySessionRemoved.json`
- `pty.control.session.replay.json`
- `pty.control.shellReplaced.json`

Go 与 Swift 的契约测试读同一批文件（做法同 P1-00 §5）。WIRE.md 补上对应章节。

---

## 9. 验收指标增补（U3，写入 P2-08）

### 9.1 跟手
- **按键到上屏延迟**：从按键事件进入 App，到该字符所在帧被呈现（`CAMetalDisplayLink` 的 presentation 时间戳）。本机会话 P95 ≤ 1 帧（120 Hz 下约 8.3 ms），P99 ≤ 2 帧。远端会话扣除 RTT 后同一标准。**在 50 MiB `cat` 进行的同时测一遍**，指标不变。
- **重开恢复**：App 冷启动到上次画面出现（含 scrollback）≤ 300 ms（5 个会话，各 1 万行）；续接完成前不显示空白屏。
- **滚动**：`cat` 50 MiB 进行时滚动历史，渲染线程最差 1 秒窗口 ≥ 110 fps（macOS ProMotion）/ ≥ 55 fps（iPhone）。

### 9.2 自适应刷新率
- 有输出、在滚动、在做动画时，`preferredFrameRateRange` 请求 120 Hz；最近 500 ms 没有变化就暂停 display link，有新内容时再恢复（光标闪烁按 2 Hz 单独唤醒）。
- 证据：Instruments 的 Display/Core Animation 轨迹截图，空闲时的帧数接近 0。

---

## 10. 删除清单（阶段结束时 `git grep -w` 为 0）

`LocalPTYMasterIO`、`LocalPTYProcessTransport`、`MobileTerminalRowShaper`、`MobileProceduralGlyphRenderer`、`PersistentPTYSessionStore`、`PersistentPTYSessionRecord`、`CommittedViewportSnapshot`、`captureCommittedViewport`、`shouldHoldCommittedViewport`、`SplitNode`（App 内）、`sshPTYBridge`、`setMetalRendererEnabled`、`toggleMetalRenderer`、App 中对 SwiftTerm `LocalProcess` / `LocalProcessTerminalView` 的引用、App 内的 `TerminalScreenActivityProbe` 与 `TerminalActivityStateMachine`（下沉后删除），以及终端渲染中的 `MTKView`。

## 11. 卡与本契约的对应

| 卡 | 实现本契约的 | 备注 |
| --- | --- | --- |
| P2-01（Go + SSHMonCore/Connection） | §8 全部、T2 | 范围比 TASKS 原写法大：增加 SSHCore 托管；会话列表、命名、结束，以及可见性与寿命规则；`replayFrom`；续接后让全屏程序重画；`airtty term list` 迁到新路由 |
| P2-02 | §2、§3、§4、§6.2、§7 | 只建新实现与单测，不迁移调用方。分两步：**2a**（与 P2-01、P2-03 并行）做不依赖 SwiftTerm 新接口的部分；**2b**（P2-03 合入后）做 `TerminalSessionCore` 本体与包依赖 |
| P2-03 | §5.1、§5.3、§6.1、T1 | `TerminalStateGuard`、分片解析、渲染拷贝、DEC 2026 门控、状态序列化与恢复 |
| P2-04 | §5.2、§9.2、T4 | 渲染线程、`CAMetalLayer` + `CAMetalDisplayLink`、RowModel |
| P2-05 / P2-06 | §6.3 恢复流程，迁移调用方，执行 §10 删除清单；在现有工作台中加入「这台 Mac 上的会话」列表（会话名为主行，副行显示开启者、连接状态、共享到期时间；提供重命名、结束、撤销共享，均接通后端）；标签页显示会话名，可重命名 | 不做新页面；正式的页面设计在阶段 4 |
| P2-07 | `TerminalScrollState.unseenLinesBelow` 驱动的「回到最新」 | 先出原型 |
| P2-08 | 原硬指标 + §9 | 含推迟过来的 P1-07 那 12 个场景 |
| P3-03 | §8.3 的远端托管程序（U4） | 不新增卡 |

## 12. 冻结条件
执行 P2-01、P2-02、P2-03 的代理各自在 result 中提出疑问，Claude 回复并写入本卡「执行方疑问裁定」一节后，状态改为「已冻结」。
