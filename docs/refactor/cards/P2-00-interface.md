# P2-00 · 终端层接口契约（作者：Claude；状态：**核心选择已裁定（用户 2026-12-12），待执行方疑问后冻结**）

本卡是阶段 2 的**唯一契约**。P2-01～P2-08 只依赖本卡与 P1-00（连接层，已冻结）。字段、路由、协议语义的变更只能由 Claude 修改本卡。本卡与 PLAN.md 阶段 2 冲突时以本卡为准（主要是 MTKView 改为 CAMetalLayer、视口快照改为渲染线程短锁拷贝）。

依据：PLAN.md 阶段 2；TASKS.md 阶段 2 硬指标（本机 `cat` 50 MiB 主线程最大阻塞 ≤ 100 ms，基线 13,241 ms；吞吐 ≥ 基线 3.42 MiB/s；10 万行滚动无漂移；5 会话内存 ≤ 基线；App 强退重启后会话全部可重附着），以及本卡 §9 新增的跟手指标。

---

## 0. 裁定（用户 2026-12-12，全部按 Claude 建议）

| # | 问题 | 裁定 | 理由 |
| --- | --- | --- | --- |
| T1/U2 | 线程模型 | **三线程**：每会话一个**解析线程**分片写终端状态（每片 ≤ 2 ms 或 64 KiB）；每个窗口一个**渲染线程**（`CAMetalLayer` + 按需 `nextDrawable()`，显示节拍时钟只用于连续模式；2026-12-13 用户改定，见 §5.2.1「取缓冲方式改定」），每帧在短锁内拷贝可见行，锁外绘制；**主线程**只处理输入与界面。 | 输出再多，滚动和界面动画也不卡；滚动不经解析线程往返；SwiftUI 忙时终端不掉帧。 |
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
渲染线程（每窗口一个，按需取 drawable + 显示节拍时钟）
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
3. **背压与分层预算**（卡片审阅后补，2026-12-12；取代原先「2 MiB + 16 块」的写法）：解析器跟不上时逐层停止取数，最终停止读 socket，**不丢数据**。客户端每层都有上限，任一层满就不再从上一层取：

   | 层 | 实现（唯一） | 上限 |
   | --- | --- | --- |
   | L1 socket → `AirTTYClientPTY` 有序队列 | `AirTTYStreamBuffer`，增加按字节计费 | 256 个事件，且已缓冲字节 ≤ 1 MiB；未满时允许再收一帧（单帧 ≤ 1 MiB） |
   | L2 attachment → Core（`events`） | 同一个 `AirTTYStreamBuffer`（`AsyncStream(unfolding:)` 按需交付，不另写通道类型） | 16 个事件，且 ≤ 256 KiB；未满时允许再收一个事件 |
   | L3 coalescer（含正在解析的批次） | 现有唯一 `TerminalOutputCoalescer` | 2 MiB 高水位；未满时允许再收一段；单批 ≤ 256 KiB |

   客户端在途总量最坏 ≤ 6.25 MiB（三层各超出一帧），常见 32 KiB 块下约 3.4 MiB。`attachment` 只有在 L2 有空位时才从 L1 取下一项；coalescer 在**该批解析完成后**才释放这批字节的预算（`enqueueWithBackpressure` 返回只表示「已接纳」，不表示「已解析」）。
   - 旧写法中 `AirTTYTerminalEventChannel`（容量 16）不再新建：L2 复用 `AirTTYStreamBuffer`，避免两套等待、取消、唤醒代码。
4. 渲染线程不碰 SwiftUI 或 UIKit/AppKit 视图树；与主线程只交换不可变值（尺寸、外观版本、子行像素偏移）。
5. **偏移随字节走**（审阅 H6/H7 后补，2026-12-12）：每段输出都带真实流偏移范围；缺口、`overflow_reset`、回放结束是与字节同序的事件，不得越过之前已到达的字节。Core 在解析队列上按到达顺序处理：先把之前的字节解析完，再处理事件。存档与冷恢复只使用「已完成解析」的偏移；运行中续接使用 L2 已交付偏移（§2「三种偏移的唯一负责人」）；都不使用「已接收」的偏移。
   - **解析屏障**（卡片审阅后补，2026-12-12）：`streamGap`、`replayEnded`、`shellReplaced`、`ended`、最终存档都是有序屏障：屏障之前进入 coalescer 的字节全部解析完，屏障才生效。`parsedOffset` 按 `feed(_:budget:)` **实际消费的字节数**推进，只计真实输出（`live`、`replay`），合成字节不推进。
   - **唯一的线上偏移修正**（卡片审阅后补，2026-12-12）：`replayFrom`、`replayUntil`、`overflow_reset` 的 `baseOffset` 与 `recoveryBytes` 只在 `AirTTYPTYActivity` 里换算一次（与 Go 的 `frame.OutputCursor` 同规则）；attachment 与 Core 只消费已带偏移和类别的输出，不重新累计。

---

## 2. `TerminalPTYTransport`（SSHMonCore/Terminal）

PLAN 里的「PTYTransport」**不再写新实现**，这里只定义 `TerminalSessionCore` 需要的最小协议。生产实现只有已存在的 `AirTTYTerminalAttachment`，测试替身 `FakeTerminalPTYTransport` 放在 `SSHMonCore/Testing/`（与 `FakeConnectionService` 同处；SSHMonTestSupport 目标不依赖 SSHMonCore）。

```swift
public protocol TerminalPTYTransport: AnyObject, Sendable {
    var events: AsyncStream<AirTTYTerminalEvent> { get }   // 有界、按需交付（§1 规则 3 的 L2）；事件见下文
    func start(_ intent: AirTTYTerminalOpenIntent) async   // （卡片审阅后补，2026-12-12）
    func write(_ data: Data) async
    func writeImmediately(_ data: Data, forSessionID sessionID: String) async throws -> Bool
    func resize(_ size: TerminalSize) async
    func reconnectNow() async
    func detach() async        // 会话保留在托管方
    func close() async         // 结束会话
}
extension AirTTYTerminalAttachment: TerminalPTYTransport {}
```

`AirTTYTerminalAttachment` 的构造参数增加 `labels: [String: String]`，透传到 ticket（§8.1），App 重启后据此把托管会话对回标签页和分屏位置。续接信息不再走构造参数，改由 `start(.restore(_:))` 传入（卡片审阅后补，2026-12-12）。

`AirTTYTerminalAttachedInfo` 增加 `replayFrom: UInt64`，即 netd 实际开始回放的偏移（§8.1）。`AirTTYTerminalEvent` 增加 `case shellReplaced`，对应 §8.3 的控制帧。

**输出事件、首次打开意图与连接状态**（卡片审阅后补，2026-12-12；取代审阅 H6/H7 时写的 `isReplay`、`replayEnded` 无参、`inputDropped` 事件三处）：
```swift
public struct AirTTYTerminalOutput: Sendable, Equatable {
    public enum Kind: Sendable, Equatable {
        case live          // 附着之后产生的实时输出
        case replay        // [replayFrom, replayUntil) 内的回放：附着前已产生
        case synthetic     // overflow_reset 后 netd 合成的终端恢复序列：不是会话输出
    }
    public let bytes: Data
    public let kind: Kind
    public let offsets: Range<UInt64>      // live/replay：真实流偏移（P1 Q21 口径），bytes.count == offsets.count
                                           // synthetic：空区间，上下界都等于其后真实输出的起点；不推进任何偏移
    public let shellGeneration: UInt64     // 产生这段输出的 shell 代次（§8.3）；存档取已解析末段的代次
}

public enum AirTTYTerminalEvent: Sendable, Equatable {
    case attached(AirTTYTerminalAttachedInfo)       // 增加 replayUntil
    case output(AirTTYTerminalOutput)               // 取代原来只带 Data 的 output
    case streamGap(resumeAt: UInt64)                // 续接时 replayFrom 大于请求偏移，或流中 overflow_reset 的 baseOffset 大于当前偏移
    case replayEnded(at: UInt64)                    // 每个完整结束的回放段恰好一次；空回放也发（见下「回放段规则」）
    case shellReplaced(generation: UInt64)          // §8.3
    case routeChanged(AirTTYRoute)                  // 流内 route 控制帧（链路切换）
    case controlChanged(AirTTYPTYControlState)      // presence_update 等：本附着的角色、写入模式、控制方设备名
    case controlDenied(reason: String)              // control_denied
    case reconnecting(attempt: Int, retryInSeconds: Double?)   // 由 ConnectionEventStore 派生，见下
    case reconnected                                // 同流恢复成功（2b-1a 派发前补定，2026-12-13）
    case input(AirTTYPTYInputEvent)                 // 现有：queued / flushed / discarded / queueFull
    case daemonRestarting
    case reconnectFailed(AirTTYConnError)
    case ended(exitCode: Int32?, error: AirTTYConnError?)
}
public struct AirTTYPTYControlState: Sendable, Equatable {
    public enum Role: Sendable, Equatable { case controller, observer }
    public let role: Role
    public let writeMode: String             // P1 3g：exclusive / shared
    public let controllerDeviceName: String?
}

public enum AirTTYTerminalOpenIntent: Sendable, Equatable {
    case new                                 // 新建会话
    case restore(AirTTYPTYResume)            // 存档冷恢复或从会话列表打开指定会话：会话不存在时 .ended(sessionNotFound)，不新开
}
// TerminalPTYTransport 中：start() 改为
func start(_ intent: AirTTYTerminalOpenIntent) async
```
- **首次打开与运行中重连分开**：`AirTTYTerminalAttachment` 的构造参数**不再接收 `resume`**；首次打开的方式由 Core 在恢复画面之后经 `start(_:)` 传入（§6.3）。附着成功以后的断线续接仍是 P1 Q44/Q46 的唯一循环：续接时会话不存在就新开（`attached.replacedSession == true`），不论首次是 `.new` 还是 `.restore`。
- **运行中续接的偏移**：attachment 续接时使用「已交付到 L2 的真实输出末尾偏移」（不是 L1 已接收的偏移）。旧 handle 中已计数但未交付的字节不得丢弃：要么先交付完，要么不计入续接偏移。交付到 L2 的事件 Core 一律按序消费，不丢弃（`forget`、`close` 除外），因此续接不会越过「已接收未解析」的字节，不需要 Core 向 attachment 回报解析进度。
- **回放与合成字节的切分**：`AirTTYPTYActivity` 读每个 data 帧时，按 `replayUntil` 与剩余 `recoveryBytes` 按全部有效边界（合成结束、回放终点、代次边界，见下）切分，依次交付；跨越回放终点时，在两段之间插入 `replayEnded(at:)`。不得用列表查询、时间间隔、数据块个数或输出内容猜测边界。
- **`overflow_reset` 的顺序**：先交付此前的字节 → `streamGap(resumeAt: baseOffset)`（仅当 `baseOffset` 大于当前偏移）→ `recoveryBytes` 个合成字节（`kind == .synthetic`，可能跨多帧，也可能与其后真实输出在同一帧）→ 真实输出从修正后的偏移继续。`overflow_reset` 不改变当前是否处于回放；若 `baseOffset ≥ replayUntil`，回放就此结束，在缺口之后立即发 `replayEnded`。
- **宿主丢弃输入**：`inputDropped` 控制帧由 `AirTTYPTYActivity` 映射为 `.input(.discarded(bytes:))`（P2-01 已实现），**不再另发事件**；每次宿主丢弃面向用户只产生一次提示。
- **连接状态**：`reconnecting` 由 attachment 从现有 `ConnectionEventStore.session(sessionID)` 派生，只取当前附着的 `sessionID`，相同状态不重复发；不新建第二条 SSE，也不新增重连循环。
- 事件顺序与线上帧顺序一致，经 §1 规则 3 的 L2 交付。

**2b-1a 派发前补定**（Codex 两轮审卡后，2026-12-13；依据 `dispatch/P2-02b1a-review-codex.last.md`、`P2-02b1a-rulings-codex.last.md`）：
- **同流恢复成功**：`AirTTYTerminalEvent` 增加 `case reconnected`：SSHCore 原流断线后在同一附着上恢复可用（SSE `reconnecting → connected`，无新 `session` 帧、无新 `openPTY`）。**仅从已进入重连的状态转为 connected 时发一次**；初始 connected、重复 connected、单纯 route 更新都不发。不创建新附着、不开始新回放、不重复 shell 启动动作；不得用 `.attached` 表示同流恢复。相同重连状态去重，恢复后允许再次出现相同 attempt；按当前 handle 与 `sessionID` 过滤迟到状态。Core 收到后恢复最近有效的 attached 状态。`reconnectFailed` 只是用户主动重连失败的反馈，原附着与连接状态保留；只有 `ended` 终结事件流。Core 不订阅 SSE。`TerminalLinkSignal` 同步增加 `.reconnected`。
- **输出的 shell 代次（宿主按偏移定界、带内通知）**：输出段的 `shellGeneration` 是**产生这段字节的 shell 代次**，由宿主决定，客户端不推断。
  - **生产顺序**：ptyhost 的回放环按「生产代次」记录入环的字节；**代次边界在新代次第一个字节入环时记录**（不在 `ShellReplaced()` 时读 `totalBytes`）。换 shell 时旧 leg 已读取的全部字节先以旧代次入环，新 leg 的字节才能入环（有序交接）。测试须在「Read 完成、入环前」暂停并触发换 shell。
  - **带内通知**：输出游标（实时与回放统一）在交付某代次的第一个字节之前发控制帧 `{"type":"outputGeneration","shellGeneration":G,"atOffset":O}`；每次附着与流内重新附着，游标起点都先发一次（覆盖起点偏移的代次）。客户端只按它给输出段标代次，不需要额外的代次数组。
  - 回放环保留覆盖当前 `baseOffset` 的代次及其后的边界（随环裁剪，有界）；边界快照与游标、`currentOffset`、当前代次在同一锁内取得；同一偏移连续换 shell 且中间无输出时只保留最后代次。
  - `shellReplaced` 为 `{"type":"shellReplaced","shellGeneration":G}`，表示**当前可写代次**变化，优先发送，只用于输入安全。历史回放的输出代次低于当前可写代次是合法的。
  - 同一有效 PTY 流内 `outputGeneration.atOffset` 小于当前真实接收偏移、或同一会话内代次倒退，为非重试协议错误；换链时废弃旧链路未消费的状态，以新游标重建。ptyhost 重启导致原会话消失时按冷恢复结束或运行中 Q44 新开，清空旧代次、偏移与排队输入，不沿用旧比较基准。
  - **宿主侧输入代次校验**：每个附着记录客户端已确认的可写代次（附着时为 `session.shellGeneration`）；客户端收到 `shellReplaced` 并完成 Q40 处置后发控制帧 `{"type":"ackShellGeneration","shellGeneration":G}`。宿主在换代后、收到该附着的确认前，丢弃该附着的输入并发 `inputDropped`。这样即使换代通知被输出背压延迟，旧输入也不会落进新 shell。
  - 两个代次分开：**当前可写代次**只用于输入安全；**输出段代次**用于存档与恢复比对（§6）。合成段不改变存档代次；换 shell 后尚无新输出时，存档保留最后已解析真实段的代次。
- **事件顺序**：首次附着 `attached → controlChanged → streamGap? → replayEnded?（空回放）→ 帧事件`（`outputGeneration` 先于对应字节生效）。仅当有效续接请求的 `replayFrom > resumeOffset` 时有初始缺口。data 帧恰好结束在 `replayUntil` 时立即发 `replayEnded`，不等下一帧。流内重新附着 `overflow_reset? → replayBoundary → controlChanged → route → 数据`。单个 data 帧按全部有效边界（合成结束、回放终点、代次边界）切分，可切成多段。
- **回放段规则**：同一时刻至多一段活动回放。**每个完整结束的回放段恰好发一次 `replayEnded`**；被新的 `replayBoundary` 取代或被 `ended` 终止的段不发（不得伪造已完成）。`overflow_reset` 的 `baseOffset ≥ replayUntil` 视为该段完成（带缺口），在缺口之后发 `replayEnded`。空回放（含流内换链）立即结束。副作用由每段输出的 `kind` 独立决定，Core 不依赖开始与结束必然配对。`replayBoundary.currentOffset` 必填，含显式 0（局部显式编码）；同时携带当前 `shellGeneration`。边界倒退、偏移溢出为非重试协议错误。
- **合成恢复字节跨链路**：每次重新附着（初次、流内 `replayBoundary`、续接）时，Go（`frame.OutputCursor` 的 `skip`）与 Swift（`recoveryBytes`）同步清除属于旧链路、尚未消费的合成计数；普通 route 更新不清除。
- **初始控制状态与可写判定**：`session` 控制帧与 `replayBoundary` 携带本附着的完整控制状态 `control: {role, writeMode, controllerDeviceName}`（取自宿主开流响应）。Core 保留实际 `role` 与 `writeMode`，另派生 `canWrite`：**已确认角色，且 `role == controller` 或 `writeMode == shared`**，与 Go `attach_input.go` 一致；exclusive 下的旁观者拒绝，shared 下的旁观者允许；角色未知或切换中禁止写入与补发。`control_denied` 若携带更新后的角色，先发 `controlChanged` 再发一次 `controlDenied`。
- **附着交接顺序**：先结束旧附着的事件并完成旧排队输入的归属判定，再交付新 `attached`、`controlChanged`，之后才实际补发排队输入；`flushed` 归新附着，旧输入丢弃只报告一次；新角色无权写入时，排队输入丢弃并提示一次。为此 `ConnectionClient` 的「接管 handle」与「放行补发」拆成两步（当前 `ConnectionClient.swift` 在返回 handle 前就接管并补发）。
- **多来源有序交付**：同一 PTY wire 上的 data、route、shellReplaced、outputGeneration、inputDropped、presence_update、control_denied、overflow_reset、replayBoundary 由**唯一读帧路径**按帧序生成事件；宿主 `inputDropped` 在该序列中映射为一次 `.input(.discarded)`。P1 公开的 `PTYHandle.inputEvents` 契约保留给直接调用方，attachment 不重复消费它。本地输入反馈与 SSE 派生状态按附着身份合流，不声称与 wire 有全序；SSE 派生的连接状态按「最新状态」语义有界合并；终态后不再交付。`AirTTYStreamBuffer` 保持唯一实现，支持多生产者（不覆盖等待 continuation，容量检查与入队原子，不为每个事件创建等待任务）；L1 在读下一帧前取得容量，一帧切出的多段计入该帧在途预算；L2 在向 L1 取下一项前取得容量。**输出事件单段 ≤ 64 KiB**（`AirTTYPTYActivity` 切分大帧），控制事件按编码后的字节数计费，保证任一事件都放得进 L2，不会永久等待。
- **三种偏移的唯一负责人**：真实流接收偏移归 `AirTTYPTYActivity`（切分、overflow 修正、P1 `detach()`）；L2 已交付偏移归 `AirTTYTerminalAttachment`（同一 Core 存活期间的断线续接：初值 `replayFrom`，已交付的 `streamGap` 更新为 `resumeAt`，合成段不推进；取已交付事件携带的偏移边界，不按 `bytes.count` 重新累计）；已解析偏移归 `TerminalSessionCore`（存档、冷恢复）。续接优先采用「旧 handle 已接纳事件先按序交付完再附着」。P1 `detach()` 的已接收偏移不单独决定 attachment 的续接请求。
- **关闭语义**：正常读完与上游错误先交付已接纳事件，再交付唯一终态。`detach()` 保留宿主进程：Core 先停止新输入与新副作用，再调用 `transport.detach()` 停止上游，继续消费 L2 至唯一 `.ended`，已交付 Core 的输出与屏障全部解析完后完成最终存档，最后返回；未交付 Core 的 L1 数据由宿主从已解析偏移重放（Claude 2026-12-14 修订，依据 `dispatch/P2-02b1b-readiness2-codex.last.md` 一·6，与 2b-1a 已合入的 `stopExplicitly(.detach)` 行为一致）。`close()` 请求结束宿主进程：controller 可结束；旁观者（即使 shared）可能被宿主拒绝，此时交付一次 `controlDenied`，附着保持。主动放弃消费时可放弃契约允许丢弃的未消费内容，不无限等待消费者。调用方提前退出须显式 `detach` 或 `close`，取消幂等；订阅、容量、socket、输入转发、SSE 观察的等待都可解除。
- **存档权限来源**：netd 从已鉴权的 `Caller` 确定当前附着方身份，经开流响应传到客户端；`AirTTYTerminalAttachedInfo` 增加 `accessScope: AirTTYAttachAccessScope?`（`.owner`：本机或同账号节点；`.guest`：经共享附着到他人节点）。不得用路由、设备名、labels 或 `opener.kind` 推断；只有 netd 明确给不出时才为 `nil`，Core 按 §6.2 不持久化。测试覆盖 owner、guest、nil 三种，禁止一律返回 nil 规避存档。
- **接口冻结范围**：2b-1a 合入后冻结 `TerminalPTYTransport`、终端有序事件、偏移与代次语义、附着元数据与上述行为；P2-09 可按自己的契约调整目标、凭据来源与构造入口，不改变已冻结的传输行为。

**2b-1a 返工补定**（Codex 代码审查后，2026-12-13；依据 `dispatch/P2-02b1a-codereview-codex.last.md`）：
- **流内重新附着的输入代次**：对端 bridge 在 leg 迁移期间以**逻辑附着**为单位保留「客户端已确认的可写代次」；重新附着新 leg 时把该值带给宿主（重新附着请求携带 `ackedShellGeneration`），宿主新附着的 `ackedShellGen` 取这个值，**不取宿主当前代次**。等待可用 leg 的缓存输入带着产生时的已确认代次，与新 leg 当前可写代次不同就丢弃并发 `inputDropped`。Swift 在 `replayBoundary` 发现可写代次变化时，按普通换代处理：交付 `.shellReplaced(generation:)`、完成 Q40 处置、再发 `ackShellGeneration`。
- **重新附着不改变角色**：迁移、续接时按迁移前的角色重新附着（旁观者使用明确的 observe 意图），任何重新附着都不得让旁观者自动成为 controller；角色只经显式 `claim_control` 或宿主仲裁变化。
- **关闭由宿主裁定**：`close()` 发出关闭请求后，以宿主结果为准：宿主结束进程 → 唯一 `ended`；宿主拒绝 → 恰好一次 `controlDenied`，附着保持。客户端不得因本地以为有权关闭而提前结束本地流。宿主的拒绝、`inputDropped` 等**必须交付的反馈**与可合并的 presence 更新分开，不得被控制洪峰挤掉。
- **写权限统一在一处校验**：`AirTTYPTYActivity` 的所有输入路径（普通写入、`writeImmediately`、断线入队、补发、等待写入通道后的再次校验）统一校验 `canWrite`、可写代次与交接状态；`canWrite == false` 时不入队、不返回假成功，只产生 `.denied`；之前无权写入的输入在重新获得写权限后也不补发。
- **输入交接只有一种实现**：P1 直接调用方与 attachment 共用一次「接管」与一次「放行」；新 handle 放行前不发送任何新输入；旧队列有唯一最终处置（补发或明确丢弃恰好一次），新流立即 exit / error / EOF 时也成立。
- **背压预算是硬上限**：`AirTTYStreamBuffer` 的容量获取产生可消费、可取消的预留；已缓冲项计入完整成本后才入队；只唤醒能拿到容量的生产者；`peakBufferedBytes ≤ maxBytes` 严格成立，允许的超额只计入单独的「在途」指标。控制事件按编码后的实际字节计费。输入反馈、SSE 状态观察、LinkEdges 触发流全部有界：可合并的状态用有界最新值，不可丢的反馈用背压或有界累计。
- **终止性协议状态**：附着循环在 opening、attached、waiting 三个阶段都处理 `upgradeRequired`：解除当前读取等待，按原错误只交付一次 `ended`；手动重连收到升级错误同样终结，不作为 `reconnectFailed`。
- **认证提示去重以「呈现」为准**：同一 `(epoch, promptID)` 自动呈现至多一次（SSE 断线重连后不再次自动弹出），用户可主动重新查看；测试记录真实的 `nil → prompt` 次数，不得先去重再断言。

**2b-1a 阻断修复补定**（返工 1 复审后，2026-12-13；Claude 起草、Codex 修订，`dispatch/P2-02b1a-r2rulings-codex.last.md`）：

以下条款替代此前补定中与其冲突的规定，其余规则保持不变。

**1. 输入放行与交付屏障**

`AirTTYPTYActivity` 统一管理交接、可写代次、写权限与输入生命周期。所有输入路径共用同一套准入与发送检查。交接完成、代次已确认、角色允许写入且附着有效时才可实际发送输入。

本节涉及输入放行的「交付到 L2 消费者」指消费者通过 `events` 实际取走该事件，包含直接交给等待中消费者的情况。仅完成入队不算交付。交付通知须与 handle 身份及对应代次绑定，迟到通知不得放行新 handle 或更新代次。偏移记账与 Core 解析屏障沿用原规定。

**2. 换代确认**

收到 `shellReplaced` 或发现 `replayBoundary` 可写代次推进时，立即冻结该附着的输入，废止旧代次尚未发送的输入并按 Q40 恰好一次处置。冻结期间拒绝新输入，不将其转交新 shell。

`.shellReplaced(generation:)` 交付到 L2 消费者且 Q40 处置完成后，才发送对应 `ackShellGeneration`。ACK 成功写出后仅解除对应代次的冻结，其他屏障继续有效。连续换代时，旧 ACK 不得放行更新代次。ACK 失败按写失败语义处理，不撤回已交付事件。

P1 直接调用方以同一 L1 有序流完成换代事件接纳及 Q40 处置作为确认条件，不等待不存在的 L2。

**3. 无条件交接**

每个新 handle 自创建起均未放行，包含首次打开、无旧输入、旧输入被丢弃及 Q44 新开。先完成旧输入归属判定，再依次交付新 `attached`、初始 `controlChanged`，之后才允许补发及发送新输入。P1 直接调用方在统一接管完成、`openPTY` 返回前执行等价放行。

符合 Q40 的普通输入可在原有 64 KiB 总预算内暂存，旧输入先于新输入，保持 FIFO。角色未知、换代未确认时拒绝。`writeImmediately` 不入队，未放行时返回 `false`。不得因等待后续事件消费而阻塞当前消费者。提前 exit、error、EOF、取消及交接失败均须解除等待，并对已接纳输入完成唯一处置。

**4. 写权限校验**

普通写入、立即写入、断线入队及补发统一校验。发起时在首次挂起前检查附着身份、写权限与可写代次，记录权限失效序号。实际发送前再次检查，期间失权后恢复也不得发送原输入。宿主保留最终权限与代次校验。

发起时无权的输入不入队、不补发。attachment 交付一次 `.controlDenied(reason:)`，由 Core 映射为 `.denied`；P1 直接写入抛出明确的权限拒绝错误。已接纳后失效的输入按未发送字节数交付一次 `.input(.discarded)`，不得重复提示或返回假成功。shared observer 保留写权限。

**5. 续接角色**

`openPTY.resume` 增加必填 `attachIntent: "observe" | "auto"`。运行中续接时，已知 observer、角色未知或控制权无法确认均使用 `observe`。已确认 controller 使用 `auto` 并携带宿主可验证的原控制权标识。

宿主仅在原控制权仍有效时恢复 controller。控制权移交、主动释放或撤销使原标识失效。无法确认时以 observer 附着，不得仅因 controller 空缺自动升权。`observe` 始终以 observer 附着。显式 `claim_control` 与宿主仲裁仍按原规则执行。

同一 bridge 换链、新 bridge 续接及本机托管共用上述规则。首次主动打开沿用原附着策略。Q44 新开清除原会话身份、控制权标识和排队输入。

**6. 关闭请求与结果**

`PTYFrameClose` 携带客户端生成的非空唯一 `requestID`。每个逻辑附着最多一个未决关闭。重复 `close()` 合并到同一请求，未决期间不得以新请求覆盖旧请求。

宿主对每个请求至多裁定一次。关闭拒绝使用 `closeDenied{requestID, reason}`，与写入拒绝、presence 分离。裁定按已鉴权调用方、托管会话及逻辑附着身份保存，独立于物理 leg。未确认的拒绝跨 leg 保留并重投，客户端按请求身份去重。重复请求只返回原裁定，不重新执行关闭。结果在确认、逻辑附着最终结束或恢复窗口到期后回收。

关闭结果按以下规则处理：

- 宿主确认进程退出并发送 `PTYFrameExit`，客户端交付唯一 `.ended`。
- 匹配的关闭拒绝交付恰好一次 `.controlDenied`，清除该请求，附着保持并允许再次关闭。上层须能区分关闭拒绝与普通写入拒绝。
- 发送失败、等待结果超时、断链后无法恢复裁定，交付唯一带明确错误的 `.ended`。不得把 EOF、`daemonUnavailable`、`sessionNotFound`、写成功或本地超时解释为进程已结束，不得自动新开或重新执行关闭。
- 消费者明确放弃时解除等待并释放本地资源，不推断宿主结果。

关闭等待有界、可取消。已接纳的宿主裁定优先于本地超时。普通写入拒绝、迟到结果及其他请求的结果均不得清除当前未决关闭。

**7. 控制事件预算**

控制帧有效载荷及其派生控制事件分别按实际编码字节校验。任一超过 `maxSingleEventBytes`（256 KiB）或编码失败，按非重试协议错误终结附着，释放预留，不等待不可满足的容量。

所有入队路径禁止截断成本、编码失败按 1 字节计费或绕过单项校验。宿主生成的原因文本按 UTF-8 完整字符边界限制为 1 KiB。原有 data 帧、输出切分及分层预算保持不变。

**8. 终态与排空**

正常退出、上游错误、关闭失败及 `upgradeRequired` 均经同一终结路径处理。停止新读取与新输入，解除阻塞 I/O，保留 L1 已接纳事件、已从 L1 取出但尚未提交 L2 的事件及必须交付的反馈。按原顺序排空后交付唯一 `.ended`，终态后不再产生事件。

排空期间不再补发、ACK、恢复或新开。升级错误保留原错误，不得被解除 I/O 产生的取消或 EOF 覆盖。不得持锁等待消费者，不得取消负责排空的任务。只有消费者明确放弃消费时才允许立即丢弃并解除全部等待。

**9. 恢复触发**

沿用唯一 `ConnectionEventStore`、`LinkEdges` 与 attachment 恢复循环。在每次打开前完成订阅，由事件源在有损状态合并之前识别并锁存有效的链路恢复。每次恢复最多触发一次，初始已有的 up、重复 up 及普通状态更新不触发；同 epoch 重新连通仍可触发。

恢复信号采用有界单槽合并，消费时核实链路仍为 up。手动重连与自动恢复合并，不重复打开。`upgradeRequired` 单独锁存并优先终结，不能被随后状态覆盖。不增加第二条 SSE、轮询、定时重试或恢复循环。

**10. 协议与验证**

新增协议行为按 P2-11 登记必需能力，本机与对端均在产生副作用前完成能力校验。同步更新 WIRE、Go/Swift 类型、golden 集合与精确数量断言，缺能力返回 `upgradeRequired`，已协商但缺字段或字段非法按协议错误处理。

**协议名称冻结（Claude，2026-12-13）**：
- 续接：`openPTY.resume` 增加 `attachIntent: "observe" | "auto"`（必填）与 `controlLease: String?`。`controlLease` 是宿主签发的不透明字符串，随 `control` / `controlChanged` 在本附着成为 controller 时下发，控制权移交、主动释放、撤销或会话结束即失效；`auto` 且 lease 有效才恢复 controller。
- 关闭：`PTYFrameClose` 载荷为 JSON `{"requestID":"<非空，≤ 64 字节>"}`；拒绝为控制帧 `{"type":"closeDenied","requestID":"…","reason":"…"}`。宿主主动关闭时先发 `PTYFrameExit` 再关闭附着流。
- 能力：`pty.resumeIntent`（第 5 条）、`pty.closeRequest`（第 6 条），按 P2-11 登记为必需能力。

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
        checkpointing: TerminalCheckpointContext?,        // nil 表示本会话不存档（§6.2「上下文」）（卡片审阅后补，2026-12-12）
        restoring checkpoint: TerminalCheckpoint? = nil,  // §6：先恢复画面，再 transport.start(.restore)
        opening intent: AirTTYTerminalOpenIntent = .new,  // 无存档时的首次打开方式（例如会话列表打开指定会话）（卡片审阅后补，2026-12-12）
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
- **控制权**（审阅 H6/H7 后补，2026-12-12；卡片审阅后按新事件名更正）：`controlChanged` 映射为 `controlRole`、`writeMode` 与派生的 `canWrite`（§2「初始控制状态与可写判定」）；`controlDenied` 与 `.input(.discarded)`（含宿主 `inputDropped` 与 Q40 丢弃）映射为一次性 `inputNotice`。`canWrite == false` 时（exclusive 下的旁观者、角色未知或切换中）`send`、`paste`、自动应答不写入 transport，只产生 `.denied` 提示；shared 下的旁观者可写；是否提供「申请控制」由平台 UI 决定。**由 2b-2 实现**；2b-1 的 Core 在 2b-2 合入前不得接入生产平台。
- **回放与缺口**（审阅 H6/H7 后补，2026-12-12；卡片审阅后按 `kind` 更正）：`kind == .replay` 与 `.synthetic` 的输出照常解析上屏，但不触发外部副作用：不把 `.send` 应答写回 transport、不处理 OSC 52 剪贴板、不发通知、不累加 `bellCount`、插件不据此发出审批或配额提示；回放结束后到期的迟滞 `probeTick` 也不得为回放期间的画面补发提示。收到 `streamGap` 时，先把之前的字节解析完，再调用 SwiftTerm `resetParserState()` 丢弃未完成的解析状态，保留画面，`restoreGap = true`。
- **连接状态**（卡片审阅后补，2026-12-12）：`link` 只由 transport 事件驱动（`attached`、`reconnecting`、`reconnected`、`daemonRestarting`、`reconnectFailed`、`ended`）；Core 不订阅 `ConnectionEventStore`，不自建重连。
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
extension TerminalStateGuard { public func selectionSnapshot() -> TerminalSelectionRange? }   // 短锁读视口选区（卡片审阅后补，2026-12-12）
```

- **`resetParserState()` 的范围**（卡片审阅后补，2026-12-12）：覆盖 `CheckpointMetadata.ParserContinuation` 保存的全部未完成解析状态——解析器状态回到 ground，清空 `_pars`、`_parsTxt`、`_collect`、`_osc`、`_apc`，结束活动的 DCS handler，清空 `readingBuffer.putbackBuffer`（半截 UTF-8）。不动已提交的画面与终端模式。现有 `EscapeSequenceParser.reset()` 不清 `_parsTxt`，不能直接拿来用。
- **选区**（卡片审阅后补，2026-12-12）：选区只由 SwiftTerm 视口持有，Core 不另存一份。`.clear`、`.range`、`.all` 在主线程短锁直接设置；`.word`、`.line` 需要读内容，在解析队列两片之间用 `readContent` 算出范围后再短锁设置（异步，下一帧生效）。`selectedText()` 先用 `selectionSnapshot()` 取稳定选区，再在两片之间读内容。SwiftTerm 只允许为此新增上述两个接口。

- `TerminalSessionCore` 另加 `public func saveCheckpoint() async`：供平台在 App 进入后台、退出时调用（§6.2 的尽力写入）。
- 按键编码从视图下沉到 SwiftTerm 的 `Terminal.encode(_:)`，由 Core 在解析队列上调用。旧视图里的同类编码由 P2-04 改为调用它后删除。
- **背压（§1 规则 3 的前提）**：`TerminalPTYTransport.events` 有界、按需交付。消费方不取时，生产方挂起，不丢事件，输出与控制事件保持原顺序。（卡片审阅后更正，2026-12-12：不新建 `AirTTYTerminalEventChannel`，L2 复用 `AirTTYStreamBuffer`，`events` 仍是 `AsyncStream`，App 现有 `for await` 写法不变。）
- **coalescer 保留段属性**（卡片审阅后补，2026-12-12）：扩展现有唯一的 `TerminalOutputCoalescer`，异步路径按段保留 `kind`、真实偏移区间、`shellGeneration`；只合并属性相同且偏移连续的段（合成段只与合成段合并）。批处理器收到的是带属性的段序列，解析完一批才释放该批预算。屏障（§1 规则 5）以同序标记进入 coalescer，不越过之前的段。旧的同步 `[UInt8]` 接口只留给尚未迁移的 App，按 P2-05/P2-06 删除；不新增旁路合并器或无界任务队列。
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
    case link(TerminalLinkSignal)             // .attached(resumed:) / .reconnecting / .reconnected / .daemonRestarting / .shellReplaced / .ended(exitCode:)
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
    public func copyFrame(into frame: inout TerminalRenderFrame) -> Bool   // 只表示终端内容快照是否更新（见 §5.2.1），不代表是否需要绘制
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
- `TerminalMetalRenderer`（新名，§5.2.1）：macOS 与 iOS 共用，每个窗格一个 `CAMetalLayer`，由所在窗口的渲染线程按需 `nextDrawable()` 提交，连续模式以显示节拍时钟定节奏（见 §5.2.1「取缓冲方式改定」）。**不再使用 `MTKView`**。
- `TerminalDisplayScheduler` 改为渲染线程上的帧调度器，自适应刷新率见 §9.2。
- 删除：`MobileTerminalRowShaper`、`MobileProceduralGlyphRenderer`、iOS `draw(_:)` 的 CoreGraphics 路径、macOS CoreGraphics 路径、`setMetalRendererEnabled`、`toggleMetalRenderer`、`applyMetalRendererPreference`（T4）。

### 5.2.1 P2-04 前补定（Codex 两轮讨论后，2026-12-13；依据 `dispatch/P2-04-discuss-codex.last.md`、`dispatch/P2-04-design-codex.last.md`）

**分工**：P2-04 只建共享渲染内核并在独立宿主中验收，**不接 App、不删旧渲染路径**；生产 App 保持现有唯一渲染入口，**不加新旧渲染器开关、实验配置或双渲染**。macOS 接线与删除（CG、`MTKView`、旧 scheduler、Metal 开关、旧 `MetalTerminalRenderer` 及其行构建/overlay/图片适配）归 P2-05；iOS（`MobileTerminalRowShaper`、`MobileProceduralGlyphRenderer`、`draw(_:)`）归 P2-06；**P2-05/P2-06 中后合入者**删除 `Terminal.guardedParser` 及全部旧引擎兼容分支（`EscapeSequenceParser`、`TerminalCheckpoint`、`TerminalStateGuard`、`Terminal.swift` 中各处，逐一审计，不得全局替换为 `true`）。P2-08 前 §10 删除清单必须为 0。

**状态唯一所有者**

| 状态 | 唯一所有者 |
| --- | --- |
| 终端内容、光标、模式、调色板、图片语义 | Terminal / guard |
| 视口位置、选区、搜索命中（含当前命中） | guard |
| 字体配置、焦点、IME、手势子行偏移 | 平台视图，以不可变值发布 |
| 待处理渲染请求 | 每窗格 `TerminalRenderInvalidation` |
| 最近完整内容、最新场景、待呈现状态 | 每窗格 `TerminalRenderSurface` |
| 排字与行缓存 | `TerminalRowModel` |
| display link、闪烁相位、调度时钟 | 窗口渲染线程 |
| atlas、纹理、GPU 在途资源 | Metal 资源与提交层 |

**分层**
```text
TerminalRenderSource ── bind(to:) / copyFrame(into:)
        │
TerminalRenderSurface（每窗格，唯一决定是否取帧、建场景、提交）
        │  TerminalRenderFrame（私有增量帧）+ TerminalPresentationState（不可变）
TerminalRowModel ──▶ TerminalRenderScene（不可变；引用可复用的不可变行）
        │
TerminalMetalRenderer（资源准备 → 编码 → 屏幕呈现 / 离屏截图）
        │
CAMetalLayer ◀── 所属窗口渲染线程按需 nextDrawable()；显示节拍时钟（每窗口一个）加在该线程 RunLoop
```
RowModel 不知道 display link、DEC、GPU 背压；Metal 层不知道 `copyFrame` 与 DEC。长期行缓存只存逻辑字形键、位置、颜色、裁剪与装饰，**不存裸 `MTLTexture` 或绝对 UV**；GPU 实例若缓存须带 atlas 代次并在提交前校验。

**渲染失效（唤醒）**
- 订阅入口在 `TerminalRenderSource`（Core 只公开 `renderSource`，不暴露 guard）：`func bind(to: TerminalRenderInvalidation) -> TerminalRenderBinding`，首次绑定立即请求完整帧；`TerminalRenderBinding.unbind()` 幂等。
- 每窗格一个 `TerminalRenderInvalidation`，原因集合 `.content / .presentation / .blink / .surface / .retry`；guard 只产生 `.content`。
- 同步：短锁（`OSAllocatedUnfairLock`）合并原因；从空变非空时用窗口线程常驻 `CFRunLoopSource` + `CFRunLoopWakeUp` 唤醒一次，与 display link 是否暂停无关；只有窗口渲染线程操作 `isPaused`；渲染线程处理**开始前**原子取走原因，处理中到达的请求保留；暂停前再查一次；解绑递增绑定代次，旧唤醒、GPU 完成、定时回调校验代次。
- guard 发通知的位置：拆出 `withParserLock`（基础锁）。公开 `withLock`（解析写事务）结束后锁外发一次 `.content`；`scroll`、`setSelection`、`setSearchHighlights` 走 `withViewportMutation`，值未变不通知；`copyFrame`、`drainEvents`、`readContent`、状态查询**不得**产生通知。DEC 2026 活跃期间可合并，结束或超时必须补发。不按 `BufferLine.contentGeneration` 发通知。

**`copyFrame` 与呈现**
- `copyFrame(into:)` 返回值只表示**终端内容快照是否更新**，不代表是否需要绘制；`dirtyLines` 只表示本轮重建的行快照下标。（取代 §5.1 中「返回 false 时本帧跳过绘制」。）
- `TerminalPresentationState` 按变化成本分组：布局（字体描述、字号、cell 度量、baseline、scale、连字与程序化字形配置）→ 重建受影响排字与栅格；外观（主题、选区/搜索色、链接样式、背景透明）→ 更新颜色；交互（焦点、IME 文本与预编辑选区与插入点、悬停链接、修饰键）→ 更新 overlay 或受影响行；变换（drawable 像素尺寸、子行偏移、裁剪）→ 只更新位置。**闪烁相位不在其中**，由窗口渲染线程按单调时钟计算。不跨线程传 `NSFont/UIFont/NSColor/UIColor` 或视图对象。
- 渲染外观缓存不以 `TerminalAppearanceStore.version` 作唯一失效条件（§7 的 `version` 在 `osc52Policy`、`scrollbackLines` 变化时也递增）；用布局与外观各自的版本。
- 帧增加独立的**输入锚点**（光标 buffer 位置，与光标可见性分开），保证隐藏光标的程序里 IME 预编辑定位正确。
- 行为矩阵：

| 输入变化 | copyFrame | RowModel | GPU |
| --- | --- | --- | --- |
| 无变化 | 可跳过 | 不处理 | 不提交 |
| 内容变化 | 调用 | 增量更新 | 提交 |
| 单纯光标移动 | 调用 | 更新受连字影响的行与光标 | 提交 |
| 字体 / scale 变化 | 不需要 | 由已有完整帧重建 | 提交 |
| 子行像素偏移 | 不需要 | 不重新排字 | 更新变换并提交 |
| 光标闪烁 | 不需要 | 不重新排字 | 更新 overlay 并提交 |
| IME 文本变化 | 不需要 | 只排预编辑文本 | 提交 |
| GPU 暂时失败 | 不重复取帧 | 复用最新完整场景 | 下次绘制机会重试 |
| DEC 活跃 | 返回 false | 保留最近完整内容 | 必要时重绘旧内容 |
| DEC 活跃且尚无完整帧 | 返回 false | 不构造中间场景 | 等待结束或超时 |

设备重建、分辨率变化、表面恢复即使内容不变也必须能重新提交。GPU 提交失败保留最新待呈现场景，后续内容可覆盖未提交的旧场景，不得因新的 `copyFrame == false` 丢失待呈现请求。

**帧补充数据**
- `TerminalFramePalette`：值类型颜色（16 位精度）的 ANSI 256 色、前景、背景、光标色，带独立 `revision`；颜色安装、OSC 修改、重置、存档恢复都在引擎颜色的统一写入路径更新版本（不靠 delegate `colorChanged`，`installPalette` 不通知）；一次解析事务内多次改色只发布最终快照；`copyFrame` 只比版本。不得跨线程共享可变 `Color` 对象。OSC 查询返回的颜色与显示一致，渲染端不私自覆盖。
- `TerminalFrameImages`：SwiftTerm 解析端负责 Kitty、Sixel、iTerm 行内图片的资源、占位、滚动与光标语义（`TerminalEventCollector` 补齐 `createImage`、`createImageFromBitmap`、cell 像素尺寸回调）。资源 `ImageResourceKey(sourceGeneration, resourceID, revision)`，资源内容与 placement 分别记录变化（不得用图片/placement 数量判断失效；访问 LRU tick 不触发视觉失效）。帧只交接可见行与上下余量所需的 placement 与资源引用（含 Kitty 虚拟 placement，按图片 ID 建索引），不复制整个图片表，锁内不解码、不缩放、不上传、不遍历全部历史图片。图片与颜色变化即使不改任何行也使 `copyFrame` 返回 true。
- 图片资源生命周期：Kitty 原始 payload 归引擎（删除、同 ID 替换、预算淘汰、重置时释放）；行内引用归 BufferLine；帧与场景引用归窗格；GPU 纹理按字节预算淘汰，已提交帧使用的资源保留到对应 command buffer 完成；恢复存档、设备重建、绑定销毁时 renderer 侧同步失效场景与纹理索引。大资源最后一次释放安排在锁外（参照 `TerminalCheckpoint` 的 `withExtendedLifetime`）。
- `TerminalCellMetrics`（cell 像素尺寸）经解析队列与 resize 有序交给 guard，不改 PTY 线上尺寸协议；尚未安装度量时行为确定（图片按默认度量占位，安装后重排）。
- **非 DEC 分段清屏保护**：guard 在解析事务发布时把一次性的 `pendingDestructiveErase` 转换为单调 `eraseRevision`，与 `synchronizedRevision`、`lastMutationTime` 一起放进 `TerminalFrameUpdateHint`；每个渲染消费者自己记上次处理的标记。调度器以旧参数为基准（普通 7.5/16.67 ms、交互 2/5 ms）做**有上限**的合并等待；完整 DEC 提交不再额外等待；单独 `clear` 且无后续输出必须在最大窗口后呈现。不得由 renderer 消费活 Terminal 的一次性标志。
- **搜索当前命中**：保留现有 range 与区间索引，`setSearchHighlights(_:current:)` 增加可选当前命中；帧增加 `currentSearchHighlight`；普通与当前命中都输出与**实际绘制行（含上下余量）**相交的部分；切换当前命中不重建索引。Core 的命中导航接口由后续接口卡补定。

**共享与命名**
- 只共享具有稳定独立接口的图形底层：CoreText 栅格化、`GlyphAtlas`（先修复：新纹理分配失败时**不得覆盖**仍可能被 GPU 引用的旧纹理，本轮资源准备失败、保留原代次交 Surface 重试；单帧字形超出单 atlas 容量时确定性处理，不得 reset 活锁）、纯颜色计算、程序化字形几何（含 `ProceduralGlyphCanvas.swift`）、shader 与 pipeline 构建。共享层不得依赖 `TerminalView`、`MTKView`、活 `Terminal`、AppKit/UIKit 视图对象或旧 renderer 类型；依赖方向只能是「旧 renderer → 共享底层 ← 新 renderer」。
- 旧行构建、旧图片适配、视图 overlay、旧 renderer 与 scheduler 保持隔离，由 P2-05 删除；禁止为兼容旧实现给新 RowModel、场景或 Surface 加分支。
- 新类型直接用最终名称（`TerminalMetalRenderer`、`TerminalRenderSurface`、`TerminalFrameScheduler` 等），与旧 `MetalTerminalRenderer`、`TerminalDisplayScheduler` 不同名，不用临时命名空间。

**Shader 构建**：只保留一份 `Shaders.metal`，`Package.swift` 以 `.process(...)` 声明为资源，由 Swift 6.4 默认 Swift Build 与 Xcode 在构建期生成 library，`device.makeDefaultLibrary(bundle: .module)` 加载；删除 `Resources/Shaders.metal.txt`、运行时 `makeLibrary(source:)` 与候选 bundle 搜索；原双文件一致性测试改为真实 library、shader function、pipeline 创建测试。GPU 验收不用 `--build-system native`。若某必要构建路径无法处理 Metal 资源，改用按 SDK 区分的显式构建期编译，禁止运行时源码回退。`Package.swift` 最低版本写 `.macOS("15.0")` 或升级 tools-version 到 6.0。

**只用 Metal、可验证的恢复**（用户 2026-12-13：不保留 CoreGraphics 回退，也不做「无法显示」界面）
- ~~屏幕渲染只用 `CAMetalDisplayLink.Update.drawable`~~（已由「取缓冲方式改定」取代）：屏幕渲染只经渲染线程唯一的按需取缓冲路径；不跨帧持有 drawable。
- 故障行为：GPU 在途帧满 → 不等待，保留最新场景，完成回调唤醒；临时资源分配失败 → 有上限退避，不高频空转；command buffer 异步失败 → 检查完成状态，重新标记待呈现；layer 隐藏或尺寸为零 → 挂起，恢复可见时主动重绘；设备失效 → 失效 GPU 代次并重建资源（统一资源失效入口；macOS 适用时接设备通知，iOS 不需要）；shader 缺失或 ABI 错误 → 构建与集成验收失败，不得以无限重试掩盖。
- 完成回调带 surface 与设备代次，旧回调只释放自身资源。窗口渲染线程**不得同步等待 GPU**（旧 resize 等 16 ms 的做法不迁移）。
- 提交、GPU 完成、实际呈现分别记录；实际呈现用 `addPresentedHandler` 与非零 `presentedTime` 并关联场景序号。
- 截图：Metal 离屏渲染，与屏幕同一场景和编码路径。

**最低系统版本**：SwiftTerm 包与 App 一致（macOS 15、iOS 17，用户 2026-12-13），新渲染代码不写版本判断。保留现有全部能力：Kitty 图形、行内图片、OSC 调色板、IME、程序化字符、连字（用户 2026-12-13）。

**体验语义**（Codex 体验审查后补定，2026-12-13；依据 `dispatch/P2-04-ux-codex.last.md`。目标：打开立即看见，输入立即响应，阅读位置不动，窗口变化不闪，后台安静省电，恢复时始终知道自己在哪个会话）
- **呈现快照（像素 ↔ 文字的唯一映射）**：每次实际呈现的场景对应一份不可变 `TerminalPresentedSnapshot`，含会话与缓冲区代次、历史裁行基准、视口起始行、可见行（含余量）文本与软换行、cell ↔ grapheme ↔ UTF-16 映射、字符矩形、选区、输入插入点、`TerminalLayoutSnapshot`、场景序号。平台的命中测试、选择、链接、复制、IME 候选定位、选择手柄、VoiceOver 都只读这一份，**不访问活 `Terminal`，不另建 cell→文字转换**。选择请求带历史锚点（缓冲区代次 + 历史绝对行）提交；历史已裁掉时请求明确失效，**不得悄悄选中复用行**。快照只覆盖可见区与余量，完整历史仍走 Core 的异步读取。光标闪烁与单纯主题变化不产生文字变化通知。
- **布局版本**：`TerminalLayoutSnapshot(revision, drawableSize, scale, cellMetrics, columns, rows, contentInsets, subrowOffset)` 由平台以不可变值发布，字形与图片定位、背景裁剪、光标、命中、IME、手柄、VoiceOver、PTY 尺寸协调都用同一份。同一尺寸输入产生确定的行列数；单调扩大窗口时列数不反向变化；scale 变化按目标屏重建栅格资源。
- **连续缩放**：每个显示机会用最新可用尺寸；layer 尺寸先变时旧内容按原比例裁剪或补背景，**禁止非等比拉伸文字**；行列数未变不触发重排、不重复发 PTY resize；行列数连续变化时解析队列合并过期尺寸请求，**最终尺寸必须处理**；不固定等待用户停止拖动。用户阅读历史时 resize 保持阅读锚点（当前逻辑行与字符）。
- **DEC 与 resize 交叉**：`Terminal.resize` 结束同步输出时，Surface 仍视为未完成重绘，保留最近完整内容按新尺寸裁剪，直到获得可呈现的新内容或达到有上限的等待（与非 DEC 清屏保护同一上限），不得无限冻结。
- **会话隔离**：重新绑定到其他会话（含跨账号、跨窗口迁移）时，旧内容立即失去展示资格，已交给 GPU 的旧画面也不得在新绑定后上屏；不同会话不得借用旧画面填补等待，等待期间画该会话的背景色。同一会话可保留最近完整画面。
- **恢复连续性**：同一会话断线、重连、回放、存档恢复期间保留最近有效画面与阅读锚点，**不插入空终端帧**；存档首帧即使用存档视口；图片缺失不改变文字位置、不复活旧纹理。回放不触发响铃、剪贴板、审批提示或 VoiceOver 历史朗读（事件抑制由 Core 负责，§2）。
- **连字**：光标所在 cell 打断连字（与 Ghostty 一致，便于逐字符编辑），光标离开后下一有效帧恢复；连字拆分只由逻辑光标位置决定，**闪烁、选区变化不重新排字**，打断连字不移动其他字符（固定 cell 网格）。
- **光标**：每 500 ms 切换一次相位（明灭周期 1 s），由单调时钟推导，阻塞后不补放；获得焦点、按键、IME 开始时立即亮起，按键后保持可见 500 ms，连续输入期间不闪；失焦停止闪烁并用静态非活动样式；光标不可见、窗格隐藏、App 进入后台停止定时；遵守系统「非闪烁插入光标」偏好。
- **IME**：预编辑只进入呈现状态，不进入终端内容、复制结果或存档；提供预编辑字簇、UTF-16 选区、显示列、矩形之间的统一映射；隐藏普通光标不影响 IME。
- **Surface 策略（唯一一处，P2-05/06 只接平台事件）**：

| 状态 | 刷新行为 |
| --- | --- |
| 正在滚动、拖选、缩放 | 请求屏幕允许的最高刷新率（最高 120 Hz） |
| 连续键盘输入 | 输入立即唤醒，短时保持高刷新 |
| 持续高速输出 | 按实际变化请求高刷新 |
| 零星离散更新 | 单帧唤醒，不必进入 500 ms 高刷新窗口 |
| 可见但失焦 | 内容照常更新，不闪烁，纯输出上限 60 Hz |
| 静止且不闪烁 | display link 暂停，GPU 提交为 0 |
| 静止且闪烁 | 每 500 ms 一次相位唤醒 |
| 窗格不可见、窗口最小化、尺寸为零、App 后台 | 停止绘制、闪烁与定时 |
| 低电量模式 | 上限 60 Hz，静态内容按需绘制 |
| 60 Hz 外接显示器 | 用该屏实际能力，不请求无意义的 120 Hz |

  500 ms 是持续交互的退出上限；活跃窗口内没有内容或呈现变化时不得复制帧、重新排字或提交 GPU。
- **可访问性预留**：`TerminalPresentationState` 增加 `TerminalAccessibilityPreferences(increasedContrast, reduceMotion, reduceTransparency, prefersNonBlinkingCursor, differentiateWithoutColor)`；iOS 动态字体经布局版本生效；系统强调色进外观参数，变化不触发全屏重新排字；当前搜索命中在颜色之外另有形态（轮廓或下划线）。增大对比度只作用于 AirTTY 自有的默认主题、选区、搜索、光标与提示，**不在着色器中改写 ANSI / OSC 颜色**（必要的高对比度调色板经引擎统一颜色路径安装）。
- **输入到呈现的关联**：每窗格记录输入事件序号、内容版本、交互版本、布局版本、场景序号与实际呈现时间（非零 `presentedTime`），供 §9.1 端到端验收。
- **诊断**：渲染各阶段用固定容量计数器与环形缓冲统计，并打 signpost（`ParseSlice`、`ViewportLockWait`、`FrameCopy`、`RowShape`、`PrepareTextures`、`MetalEncode`、`GPUComplete`、`Presented`、`SurfaceResume`、`ResizeReflow`）。性能 HUD 只在 Debug / 内部构建出现、默认关闭、每秒刷新 ≤ 4 次、不参与终端失效、不延长活跃刷新；正式构建不含 HUD 入口；诊断不记录终端文本、输入、命令、剪贴板、凭据或图片数据。

**P2-04 返工补定**（Codex 代码审查后，2026-12-13；依据 `dispatch/P2-04-codereview-codex.last.md`）：
- **延迟基线先做对照实验**：在独立最小 Metal 宿主（正常前台 `.regular` App、key window、可见未遮挡、主 RunLoop 正常运行；SDR sRGB、不透明、关闭 EDR、`framebufferOnly = true`、`presentsWithTransaction = false`）里，对照 backing layer 与子层、drawable 数 2 / 3、`preferredFrameLatency` 1 / 2，分别测持续运行 ≥ 300 帧、空闲后单次提交、空闲后连续提交、运行中随机相位输入；逐帧保留 callback、`targetTimestamp`、`targetPresentationTimestamp`、commit、GPU 起止、非零 `presentedTime` 与全部零值，附 Instruments（Metal / Core Animation / Display）轨迹与完整源码。探针里可另测「输入事件后受限异步获取 drawable 直接提交」作对照，**内核正式路径仍只用 `Update.drawable`**；若对照证明直接提交显著更好，交 Claude 裁定是否改契约，本卡不自行采用。
- **延迟验收口径**：§9 的绝对目标不变。内核在探针最优配置上的额外延迟 P95 ≤ 0.5T（回显、滚动、首帧、外观切换各自计算）为本卡硬性条件；探针最优配置自身达不到绝对目标的部分，以完整证据记为「平台实测值」，不得写成「平台下限」或「内核零额外帧」。内核必须在现契约内做到：真实输入事件经常驻 source 立即唤醒并开启有界交互窗口；收到失效后在渲染线程提前 `copyFrame` / 排字 / 准备资源，`Update.drawable` 到达只做核对、编码、提交；采用对照实验得出的最优 layer 配置与 drawable 数。
- **测量规则**：每个样本以提交 ID 关联输入序号、不可变场景、绑定代次与实际呈现，取第一份真正包含目标内容（回显 marker、目标视口 / 选区 / 布局 / 外观版本）的有效呈现；起点为字节进入解析队列或真实输入事件；每种条件 ≥ 1000 个随机显示相位样本；报告发起、成功、超时、丢弃数，超时不得从统计里消失；预算以断言执行；宿主不阻塞主 RunLoop。
- **有效呈现**：只有真实非零 `presentedTime` 更新 `TerminalPresentedSnapshot`、交互延迟与有效帧计数；模拟器、headless、离屏的完成事件用不同类型报告，不得合成正值 `presentedTime`。`submittedTime`、GPU 完成、呈现三个时钟分开。内容未变的重复提交不计有效帧。
- **会话与资源隔离**：一次取帧、构建、提交全程持有同一份不可变来源与绑定代次，提交临界点再核对；是否跨会话以渲染线程实际应用的来源判断（覆盖 `A → B → B`、复制中重绑、B 处于 DEC、旧帧已 commit）；跨会话切换时旧 layer 立即失去展示资格，新 layer 先显示目标会话背景。renderer 内部的图片纹理、异步解码、pin、退休、淘汰一律以 `(sessionID / sourceID, ImageResourceKey, deviceGeneration)` 为身份；异步结果插入前原子核对当前资源版本与绑定代次；无预算时返回背压，不同步解码。
- **恢复不设会丢画面的上限**：保留「最新尚未有效呈现的目标版本」，直到它或更新版本真正呈现才清除；前几次快速重试，之后有上限的指数退避，隐藏时停计时、可见时主动重试；退避只在成功完成后重置。在途槽位释放的通知与场景发布资格分开（过期回调也要唤醒等待者）。待构建 / 待变换版本持久保存到实际应用。atlas 容量永久不足与临时分配失败分开处理，前者确定性分批编码。设备重建成功后统一切换并唤醒所有受影响 Surface。
- **锁预算是绝对上限**：以锁获得、锁内结束、锁外整理三个时间点计量，按最大值与超限次数验收（0.5 ms）；图片裁剪、重处理、历史扫描移出锁，裁剪优先用 UV 与 placement 表达。
- **窗口线程独占**：display link 的创建、暂停、参数设置只在所属窗口渲染线程；attach / detach / move / 截图为异步命令加完成通知，不同步等待渲染线程或 GPU；renderer 与可变 atlas 归属单个窗口线程，迁移时原子交接。

**取缓冲方式改定**（用户 2026-12-13 裁定，取代本节及「P2-04 返工补定」中「只用 `Update.drawable`」的规定；依据对照实验 `phase-2-evidence/p2-04-r1-probe/`：本机 60 Hz，`CAMetalDisplayLink.Update.drawable` 路径随机相位输入到上屏 P50 ≈ 59 ms、P95 ≈ 66 ms，空闲后首次 ≈ 103 ms；渲染线程按需 `nextDrawable()` 路径 P50 ≈ 25 ms、P95 ≈ 32 ms，空闲后首次 ≈ 19 ms）：
- **唯一取缓冲路径**：只由所属窗口渲染线程调用 `CAMetalLayer.nextDrawable()`，新内核不再使用 `CAMetalDisplayLink` 及其 drawable，`TerminalMetalDisplayLink` 删除。取缓冲前提：有待呈现的新场景、Surface 可见且尺寸非零、该 layer 在途 drawable 数 < `maximumDrawableCount`（以 completed / presented 回调回收计数，保证 `nextDrawable()` 不会长时间阻塞）。`allowsNextDrawableTimeout = true`；取到 nil 按恢复规则重试，不阻塞线程。
- **何时提交**：离散更新（回显、零星输出、光标亮相、选区单步、外观切换）在本刷新周期内尚未提交过该 Surface 时**立即**取缓冲、编码、提交；本周期已提交过则合并到下一个节拍。连续模式（滚动、拖选、缩放、持续高速输出、动画）由**显示节拍时钟**定节奏，每个节拍最多提交一次。
- **显示节拍时钟**：每窗口一个，只提供刷新时刻与目标呈现时刻，不提供 drawable。macOS 用 `NSView.displayLink(target:selector:)`（14+）得到的 `CADisplayLink`，iOS 用 `CADisplayLink`，均加在窗口渲染线程 RunLoop；`preferredFrameRateRange` 按 Surface 策略表设置；无连续模式时暂停。离散更新不等待节拍。
- **不变的部分**：常驻 `CFRunLoopSource` 唤醒、提前在渲染线程准备场景、只认非零 `presentedTime`、会话与资源隔离、恢复规则、Surface 策略表、锁预算全部照旧；「窗口线程独占」改为节拍时钟的创建、暂停、参数设置只在所属渲染线程。
- **验收基线**：「延迟验收口径」中的探针最优配置改为探针的按需 `nextDrawable()` 路径（backing / 子层 × drawable 2 / 3 中的最优者，补足 ≥ 1000 样本）；内核相对它的额外延迟 P95 ≤ 0.5T。
- 旧 `MetalTerminalRenderer` 与 App 内旧路径不动，由 P2-05 / P2-06 删除。
- **基线按场景对齐**（Claude 2026-12-14，P2-04 返工 1 验收后补定）：每个延迟条件的基线必须是探针在**同一场景**下的测量；冷启动新窗口首帧（新建 `NSWindow` / `UIWindow` + 新 layer，到首个含目标内容的非零 `presentedTime`）以探针同样新建窗口的首帧为基线（≥ 1000 次），不得借用离散输入的基线。内核仍须 P95 ≤ 探针同场景 P95 + 0.5T，且 `timeout == 0`。窗口映射期间的丢帧计入延迟，不另豁免。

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
- **输入跟随**（三端一致）：由设置 `TerminalAppearanceStore.scrollToBottomOnInput` 控制，**默认开**（用户 2026-12-13）。开启时，可打印字符、回车、退格等会写入 PTY 的键盘输入回到底部；关闭时输入不移动视口，只靠「回到最新」按钮回底。无论开关，复制、搜索、单独的修饰键、单纯点击与选择不触发回底。点击「回到最新」取消现有惯性，原子清零子行偏移并滚到底部；用户自行滚到底部时提示立即消失；备用屏（vim 等）不显示普通历史的新输出提示，退出备用屏恢复主屏原阅读位置；阅读锚点被真正裁掉时停在最接近的可用历史，不跳到底部。「回到最新」的计数节流更新，不随每行输出触发界面布局。
- 删除：iOS `MobileTerminalView.feed` 保存与恢复 `yDisp`（`MobileTerminalView.swift:296-304`），以及 iOS 硬编码的 5,000 行 scrollback。

---

## 6. 终端存档与瞬间恢复（U1）

### 6.1 存档内容与格式
```swift
public struct TerminalCheckpoint: Sendable {
    public static let formatVersion: UInt16 = 3  // 版本不符直接丢弃，不做迁移（尚无正式用户）。2：增加代次、账号、宿主（2026-12-12）及 serverID（P2-0506D-0）；3：增加 controlLease（MAC-restore-control，2026-12-25）
    public let sessionID: UUID                   // TerminalSessionCore.id
    public let ptySessionID: String?             // 托管会话才有
    public let streamOffset: UInt64              // 已完成解析的 PTY 输出偏移（P1 Q21 的 resumeOffset 口径），不是已接收偏移（审阅 H6/H7 后补，2026-12-12）
    public let shellGeneration: UInt64?          // §8.3；托管会话才有（审阅 H6/H7 后补，2026-12-12）
    public let accountID: String                 // 存档所属账号；恢复前校验（审阅 H6/H7 后补，2026-12-12）
    public let hostNodeID: String                // PTY 所在宿主节点（本机即本机节点 ID）（审阅 H6/H7 后补，2026-12-12）
    public let serverID: String?                 // 归属服务器 ID（P2-0506D-0 补充，本机或未绑定服务器可为 nil）
    public let cols: Int, rows: Int
    public let state: Data                       // SwiftTerm 序列化：主屏与备用屏、scrollback、光标、模式、字符集、制表位、标题栈
    public let title: String
    public let workingDirectory: String?
    public let savedAt: Date
    public let controlLease: String?             // 仅本端确认为 controller 且非空时写入；nil 表示冷恢复旁观（v3，MAC-restore-control）
}
```
- 第 1 版存档**不含图片**（Sixel、Kitty 图形）：恢复后图片位置为空白，其余文字、颜色、超链接（OSC 8）完整保留。
- 序列化格式由 SwiftTerm 分叉提供：`Terminal.serializeState() throws -> Data` 与 `Terminal.restoreState(_:) throws`（经 `TerminalStateGuard` 调用）。编码失败必须抛错，不得以空 `Data` 表示失败（审查 P2-03 后更正，2026-12-12）。行内属性按游程编码，整体用 LZFSE 压缩。单个会话不超过 32 MiB，超出时从最旧的 scrollback 开始截掉。
- 序列化必须在解析线程两片之间完成，保证存档与 `streamOffset` 一致。压缩和写盘在后台队列进行。
- （卡片审阅后更正，2026-12-12）`serializeState()` 返回前已完成游程编码、裁剪与 LZFSE 压缩（P2-03）。Core 在两片之间调用一次，同时取已解析偏移、该段 `shellGeneration` 与元数据；后台只做外层封装与原子写盘，**不再压缩一次**，也不把活的 `Terminal` 交给后台。编码失败保留上一份有效存档。
- 外层 `TerminalCheckpoint.formatVersion` 与 SwiftTerm 不透明状态的编码版本各自独立：外层元数据变化只升外层版本。

### 6.2 `TerminalCheckpointStore`（SSHMonCore/Terminal）
```swift
public actor TerminalCheckpointStore {
    public init(directory: URL, capacity: Int = 256 << 20)   // App 容器内 Application Support/AirTTY/terminal-checkpoints/；启动时清理遗留临时文件（审阅 H6/H7 后补，2026-12-12）
    public func save(_ checkpoint: TerminalCheckpoint) async throws   // 原子替换写入
    public func load(sessionID: UUID) async -> TerminalCheckpoint?
    public func all() async -> [TerminalCheckpoint]
    public func remove(sessionID: UUID) async
    public func removeAll(accountID: String) async    // 退出账号时调用（审阅 H6/H7 后补，2026-12-12）
    // （卡片审阅后补，2026-12-12）
    public func setDisplayed(_ sessionID: UUID, _ displayed: Bool) async   // 平台登记正在显示的会话，容量淘汰时受保护
}

// 存档上下文（卡片审阅后补，2026-12-12）：由连接层与平台提供，Core 不自行判定共享权限
public struct TerminalCheckpointContext: Sendable, Equatable {
    public let accountID: String           // 已验证的当前账号
    public let hostNodeID: String          // PTY 所在宿主节点
    public let policy: Policy
    public enum Policy: Sendable, Equatable {
        case persist
        case doNotPersist(Reason)          // 不写盘；已有存档在恢复时照常校验
        public enum Reason: Sendable, Equatable { case unverifiedAccount, guestOfShare, sensitive }
    }
}
```
- **上下文**（卡片审阅后补，2026-12-12）：客户端会话身份就是 `TerminalSessionCore.id`；托管会话身份（`ptySessionID`、`shellGeneration`）取自 transport 的 `attached` 与输出段。`checkpointing == nil` 或 `.doNotPersist` 时不写盘。访客判定（本端经共享附着到别人的机器）由连接层按打开方式给出，主人看访客会话不经过本路径（主人不能附着，§8.2）。
- **迟到写入失效**（卡片审阅后补，2026-12-12）：`remove(sessionID:)`、`removeAll(accountID:)`、`forget` 之后，此前已排队或正在执行的保存一律作废，不得把已删除的存档写回来。实现方式由执行方定（例如每个会话、每个账号的写入代次，保存时校验），测试必须覆盖「删除与写盘并发」。
- **写入时机**：输出停止 2 s 后；持续有输出时每 30 s 一次；detach、App 进入后台、App 退出时各一次（尽力而为）。
- **四种动作**（审阅 H6/H7 后补，2026-12-12）（取代原先「标签页关闭即删除」的写法）：

  | 动作 | 进程 | 存档 |
  | --- | --- | --- |
  | 暂时离开（App 进后台、窗口关闭、App 被杀） | 保留 | 按写入时机保存 |
  | 关闭标签页但保留会话（`detach()`） | 保留 | 写出最终存档，供以后重开 |
  | 结束会话（`close()`，或程序自己退出） | 结束 | 对应标签页还在时保留，用来显示最后画面；用户关闭该标签页时删除。没有对应标签页（例如在会话列表里结束）时立即删除 |
  | 忘记会话（`forget(terminating:)`） | 按用户选择 | 立即删除 |

  （卡片审阅后补，2026-12-12）会话已结束、用户再关闭它的标签页时，平台调用 `forget(terminating: false)` 删除存档，不另设接口。

- **不存档的会话**（审阅 H6/H7 后补，2026-12-12）：通过共享附着到别人机器的会话（本端是访客）默认不存档；敏感会话由平台标记后不存档。
- **归属**（审阅 H6/H7 后补，2026-12-12）：恢复前校验 `accountID` 等于当前账号，不等的不显示、不恢复；退出账号时 `removeAll(accountID:)`。
- **容量**（审阅 H6/H7 后补，2026-12-12）：总量上限 256 MiB，超出时按最久未写入淘汰（不淘汰正在显示的会话）。（卡片审阅后补，2026-12-12）剩下的都受显示保护、仍放不下时：本次写入放弃，保留该会话上一份有效存档，记错误码 `capacityExceeded`，不影响会话。
- **安全**：存档可能含敏感输出。iOS 使用 `NSFileProtectionCompleteUntilFirstUserAuthentication`，两端都设置 `isExcludedFromBackup`。压缩不提供保密性。

### 6.3 重开 App 的流程（P2-05 / P2-06 实现）
1. 读取全部存档，丢掉 `accountID` 不是当前账号的（不显示），并调用 `ptySessions.list()`（§8.2）。（审阅 H6/H7 后补，2026-12-12）（卡片审阅后补）`hostNodeID`、`accountID` 先校验再显示，不得先显示后校验。
2. 对每份存档，先用 `restoring:` 建立 `TerminalSessionCore`：Core 先 `restoreState`，**成功后**才调用 `transport.start(.restore(resume))`。画面和 scrollback **立即显示**，状态为 `.restored`。
   - （卡片审阅后补，2026-12-12）`restoreState` 抛错（版本不符、损坏）：丢弃该存档；若元数据里有 `ptySessionID`，按 `.restore({ptySessionId, resumeOffset: 0})` 从 netd 缓冲起点附着，**不新开第二个 shell**；没有则按无存档处理。
3. 托管会话仍在：`resume = {ptySessionId, resumeOffset: streamOffset}` 续接。
   - `replayFrom == streamOffset`：无缝续上。
   - `replayFrom > streamOffset`（中间有一段超出了 netd 缓冲）：保留已恢复的画面，先 `resetParserState()`，再从 `replayFrom` 接着输出，`restoreGap = true`，UI 提示一次「部分输出已超出缓冲」。
   - 宿主的 `shellGeneration` 与存档不同：画面属于旧 shell，保留画面，提示一次「已建立新终端」（审阅 H6/H7 后补，2026-12-12）。
   - 回放部分（直到 `replayEnded`）不触发外部副作用（§3「回放与缺口」）。
4. 托管会话已不存在，或者是非托管会话（例如 iOS 直连）：保留画面，状态为 `.ended`，提供「重新连接」（新开会话，不是补发）。（卡片审阅后补，2026-12-12）`.restore` 收到 `sessionNotFound` 时**不自动新开**；这与运行中断线续接（P1 Q44/Q46，会话不存在就新开）是两条不同规则，后者不变。
5. netd 有托管会话但没有对应存档：按 `labels` 建立标签页，以 `opening: .restore({ptySessionId, resumeOffset: 0})` 从缓冲起点回放兜底。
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
    public var scrollToBottomOnInput: Bool       // 默认 true；见 §5.3「输入跟随」（用户 2026-12-13）
    public var version: UInt64 { get }           // 任一字段变化就递增；渲染缓存不以它作唯一失效条件（§5.2.1）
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
- **回放终点**（卡片审阅后补，2026-12-12）：`session` 控制帧再增加 `replayUntil`（uint64），即 ptyhost 在附着锁内取得的 `CurrentOffset`（`replayCursorLocked` 已与回放起点一起原子算出）。回放区间为 `[replayFrom, replayUntil)`，保证 `replayFrom ≤ replayUntil`；之后的字节都是实时输出。
  - Go：`conn.PTYSessionControlMessage` 增加 `ReplayUntil uint64 \`json:"replayUntil"\``；`writePTYStart` 增加该参数。本机、OpenSSH、SSHCore 都经 `stream_pty_hosted.go` 从 `StreamOpenResponse.CurrentOffset` 取值；对端初次打开（`stream_pty_peer.go`）取对端响应的 `CurrentOffset`，并取 `max(replayUntil, replayFrom)`。
  - **对端流内重新附着**（`stream_pty_peer.go` 中 `resumePeerPTY` 之后）：本端在转发对端新回放之前，发托管控制帧 `{"type":"replayBoundary","currentOffset":U}`（`PTYControlPayload` 复用已有的 `currentOffset` 字段），表示从客户端当前偏移到 `U` 是回放；有缺口时先发现有的 `overflow_reset`，再发它。Swift 对它的处理与 `session` 帧的 `replayUntil` 相同（再产生一次 `replayEnded`）。
  - Swift：`AirTTYPTYSessionControlMessage.replayUntil: UInt64`、`AirTTYPTYControlType.replayBoundary`。是否支持由 P2-11 的能力表登记为 `pty.replayUntil`；对方不具备该能力时，按 P2-11 对「影响偏移正确性的能力」的规定处理（返回升级错误），**不猜边界**。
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
- `ptyhost.Handle` 增加 SSHCore 实现，负责 channel 读写、window-change、退出码。SSHCore 断线后的流内重连在 Handle 内部完成。换成新 shell 时，ptyhost 向所有附着方发控制帧 `{"type":"shellReplaced","shellGeneration":G}`（输出段代次另由带内 `outputGeneration` 给出，宿主输入代次校验用 `ackShellGeneration`，均为 2b-1a 补定，见 §2），客户端按 P1 Q40 丢弃排队的输入并提示用户；终端画面保留，不清屏。
- **shell 代次**（审查 P2-01 后补，2026-12-12）：`ptyhost.Session` 持有 `shellGeneration`（新建为 1，每次换 shell 加 1），出现在 `session` 控制帧、`shellReplaced` 控制帧与 `PTYSessionInfo` 中。客户端排队输入时记下代次，续接后 ID 与代次都相同才补发，否则按 Q40 丢弃并提示。存档同时记录代次。
- **输入未送达**：宿主写入 PTY 失败（例如 SSHCore 正在重连）时，向该附着方发控制帧 `{"type":"inputDropped","bytes":N}`，客户端按 Q40 的丢弃提示处理。不得静默吞掉。（卡片审阅后补，2026-12-12）客户端只经 `.input(.discarded(bytes:))` 一条路径呈现，每次宿主丢弃一次提示，不另发 `inputDropped` 事件。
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
- （卡片审阅后补，2026-12-12，P2-02b-1a 增加）`pty.control.session.replay.json` 补 `replayUntil`；新增 `pty.control.session.emptyReplay.json`（`replayFrom == replayUntil`）、`pty.control.replayBoundary.json`。Go 的文件集断言与 Swift 的总数、分类断言同步更新，不得删除既有断言。
- （TERM-size 并入，2026-12-26）新增第 20 份 `p2` golden：`pty.control.outputSize.json`（`{"type":"outputSize","cols":94,"rows":37,"atOffset":8693}`），同步登记必需能力 `pty.outputSize`（见文末「TERM-size · PTY 尺寸随输出有序传递」）。

Go 与 Swift 的契约测试读同一批文件（做法同 P1-00 §5）。WIRE.md 补上对应章节。

---

## 9. 验收指标增补（U3，写入 P2-08）

### 9.1 跟手
- **按键到上屏延迟**：从按键事件进入 App，到该字符所在帧被呈现（drawable 的非零 `presentedTime`）。本机会话 P95 ≤ 1 帧（120 Hz 下约 8.3 ms），P99 ≤ 2 帧。远端会话扣除 RTT 后同一标准。**在 50 MiB `cat` 进行的同时测一遍**，指标不变。用能产生可识别回显的真实 PTY 程序测，每种负载 ≥ 1,000 次、覆盖显示周期不同相位；空闲 500 ms 后首键单独统计；禁止以光标变化或本地预绘代替真实回显。分段报告 App 输入处理、PTY/网络回显、解析等待与执行、渲染等待与编码、GPU 完成到上屏；远端同时公布原始延迟（不只扣除 RTT 后的值）。
- **有效帧**：帧率只统计实际呈现（非零 `presentedTime`）且该窗格画面有变化的帧；重复提交、光标闪烁、其他窗格的提交不计入。连续交互 P99 帧间隔 ≤ 2 帧，正常负载最长相邻有效帧间隔 ≤ 4 帧，连续交互中超过 50 ms 的停顿为 0 次；故障注入单独统计。
- **首帧与切换**（P2-08 真实 App）：新建本机标签至有效内容 P95 ≤ 100 ms（另报 shell 启动时间）；切换到已存在标签首帧 P95 ≤ 2 帧；窗口从后台回来本地已有画面 P95 ≤ 50 ms，不等待网络。
- **重开恢复**：App 冷启动到上次画面出现（含 scrollback）≤ 300 ms（5 个会话，各 1 万行）；续接完成前不显示空白屏。
- **滚动**：`cat` 50 MiB 进行时滚动历史，渲染线程最差 1 秒窗口 ≥ 110 fps（macOS ProMotion）/ ≥ 55 fps（iPhone）。

### 9.2 自适应刷新率
- 有输出、在滚动、在做动画时，`preferredFrameRateRange` 请求 120 Hz；最近 500 ms 没有变化就暂停 display link，有新内容时再恢复（光标闪烁按 2 Hz 单独唤醒）。细分策略见 §5.2.1「Surface 策略」表（失焦、隐藏、低电量、60 Hz 外接屏、零星更新单帧唤醒）。iPhone 需核对构建产物的 `CADisableMinimumFrameDurationOnPhone` 并在 ProMotion 真机确认实际节拍，`preferredFrameRateRange` 不能单独作为 120 Hz 证明。
- 空闲 60 秒：关闭闪烁时 GPU 提交为 0；开启闪烁时只有约 120 次相位更新；隐藏窗格提交与唤醒为 0；同时记录五会话并行的 CPU、唤醒次数与 GPU 活跃时间。
- 证据：Instruments 的 Display/Core Animation 轨迹截图，空闲时的帧数接近 0。

---

## 10. 删除清单（阶段结束时 `git grep -w` 为 0）

`LocalPTYMasterIO`、`LocalPTYProcessTransport`、`MobileTerminalRowShaper`、`MobileProceduralGlyphRenderer`、`PersistentPTYSessionStore`、`PersistentPTYSessionRecord`、`CommittedViewportSnapshot`、`captureCommittedViewport`、`shouldHoldCommittedViewport`、`SplitNode`（App 内）、`sshPTYBridge`、`setMetalRendererEnabled`、`toggleMetalRenderer`、App 中对 SwiftTerm `LocalProcess` / `LocalProcessTerminalView` 的引用、App 内的 `TerminalScreenActivityProbe` 与 `TerminalActivityStateMachine`（下沉后删除），以及终端渲染中的 `MTKView`。

## 11. 卡与本契约的对应

| 卡 | 实现本契约的 | 备注 |
| --- | --- | --- |
| P2-01（Go + SSHMonCore/Connection） | §8 全部、T2 | 范围比 TASKS 原写法大：增加 SSHCore 托管；会话列表、命名、结束，以及可见性与寿命规则；`replayFrom`；续接后让全屏程序重画；`airtty term list` 迁到新路由 |
| P2-02 | §2、§3、§4、§6.2、§7 | 只建新实现与单测，不迁移调用方。分两步：**2a**（与 P2-01、P2-03 并行）做不依赖 SwiftTerm 新接口的部分；**2b**（P2-03 合入后）做 `TerminalSessionCore` 本体与包依赖 |
| P2-02b-1a（卡片审阅后补，2026-12-12） | §1 规则 3/5（L1、L2）、§2 全部、§8.1 回放终点、§8.4 新 golden | 连接层有序事件、偏移与回放切分、首次打开意图、连接状态派生；Go 传 `replayUntil` 与 `replayBoundary`。合入后冻结 Connection 接口 |
| P2-02b-1b（卡片审阅后补，2026-12-12） | §1 规则 5（L3、屏障）、§3（控制权除外）、§3.1 coalescer 与 SwiftTerm 两个接口、§4、§6 | Core 本体、存档与冷恢复；不改 Connection |
| P2-02b-2（卡片审阅后补，2026-12-12） | §3 控制权、§3.1 按键编码与 OSC 9;4 | 只消费 2b-1a 已冻结的事件 |
| P2-03 | §5.1、§5.3、§6.1、T1 | `TerminalStateGuard`、分片解析、渲染拷贝、DEC 2026 门控、状态序列化与恢复 |
| P2-04 | §5.2、§9.2、T4 | 渲染线程、`CAMetalLayer` + 按需 `nextDrawable()` + 显示节拍时钟、RowModel |
| P2-05 / P2-06 | §6.3 恢复流程，迁移调用方，执行 §10 删除清单；在现有工作台中加入「这台 Mac 上的会话」列表（会话名为主行，副行显示开启者、连接状态、共享到期时间；提供重命名、结束、撤销共享，均接通后端）；标签页显示会话名，可重命名 | 不做新页面；正式的页面设计在阶段 4 |
| P2-07 | `TerminalScrollState.unseenLinesBelow` 驱动的「回到最新」 | 先出原型 |
| P2-08 | 原硬指标 + §9 | 含推迟过来的 P1-07 那 12 个场景 |
| P3-03 | §8.3 的远端托管程序（U4） | 不新增卡 |

## 12. 冻结条件
执行 P2-01、P2-02、P2-03 的代理各自在 result 中提出疑问，Claude 回复并写入本卡「执行方疑问裁定」一节后，状态改为「已冻结」。


> 卡片审阅后补的终端增量已由用户 2026-12-12 确认冻结，含：对端流内重新附着补发的输出按回放处理，不回写终端应答；P2-11 先于 P2-02b-1a。

### 2b-1b-i 质询裁定（Claude 2026-12-14）
- **Q1 写入代次校验（解冻 Connection 的唯一一处）**：`TerminalPTYTransport.write(_:)` 与 `writeImmediately(_:forSessionID:)` 改为携带调用方准入时的可写代次：`write(_ data: Data, expectedGeneration: UInt64?)`、`writeImmediately(_ data: Data, forSessionID: String, expectedGeneration: UInt64?) throws -> Bool`（旧签名删除，不并存）。`AirTTYTerminalAttachment` 原样传给 `AirTTYPTYActivity.write(…, forGeneration:)`；代次不符（含换 handle 后）→ 不写、交付一次 `.input(.discarded(bytes:))`，`writeImmediately` 返回 `false`。`nil` 仅用于尚未附着过的首写。Core 在准入时取 `inputGate` 的已交付可写代次填入。**实施时机**：P2-09 合入后（两者都改 `AirTTYTerminalAttachment.swift`），作为 2b-1b-i 收尾小卡，在 2b-2 接入平台之前完成。
- **Q2 选区锚点与软折行**：批准在 `Packages/SwiftTerm/Sources/SwiftTerm/Concurrency/TerminalStateGuard+Session.swift` 增加**只读**访问，供 `readContent` 闭包内使用：每行 `isWrapped`、`logicalLineID`、`logicalCellOffset`，以及 `bufferGeneration`、`reflowGeneration`；另提供按逻辑行拼接、保留硬换行与折行边界有效空格的只读文本读取。不得把内部可变结构整体公开，不改 P2-04 名下文件。与 Q1 同一张收尾小卡实施。

### 用户体验裁定（用户 2026-12-14，P2-05/06 依据；方案见 `dispatch/P2-0506-plan-codex.last.md` 4.2）
- **A 存档失败**：持续、低干扰显示「最新画面暂未保存 · 上次保存 HH:mm」直到下次成功；不弹窗、不占终端行、不每次重复提示；容量受限同样表达；敏感 / 访客会话的「不存档」是策略，不得显示成失败。需要 Core 暴露节流去重的保存状态（最近成功时间 + 失败类别），由平台接入接口卡补定。
- **B iOS 恢复入口**：复用现有终端 Tab，分「正在进行」「上次画面」两组；点「上次画面」先进入可阅读、复制、搜索的历史画面，新开 shell 必须明确点「重新连接」；不新增顶级 Tab。
- **D 关闭标签**：⌘W / 触控关闭**即结束进程（沿用现状）**，关闭前确认；即 `forget(terminating: true)`，宿主拒绝关闭时标签保留并提示原因（§2 关闭被拒规则不变）。已结束会话关闭标签 = `forget(terminating: false)`，无需确认。
- **E iPad 分屏**：本阶段直接开放 8 个窗格（与 Mac 一致）；iPhone 不超过 2 个。窄窗口、外接键盘、Stage Manager 下的多窗格交互仍须先出原型审批，再接线。

<!-- §13–§14 由 Codex 起草（dispatch/P2-0506-iface-codex.last.md），Claude 2026-12-14 审定冻结 -->
# §13 平台接入接口增量（P2-05C / P2-06C，Claude 2026-12-14 冻结）

本节补定 §2、§3、§3.1、§4、§5、§6、§7、§8.3 未覆盖的平台接入接口。与此前规定冲突时，以本节及末尾「用户体验裁定（2026-12-14）」为准。

### 13.0 公共约束

1. `TerminalSessionCore` 仍为 `@MainActor @Observable`，平台只通过其公开接口操作会话。
2. 本节新增的跨线程值类型均遵守 `Sendable`，可观察状态及结果类型遵守 `Equatable`。平台不得取得活 `Terminal`、`Buffer`、`BufferLine` 或 `TerminalStateGuard`。
3. 解析、模式读取、语义提取、配置修改、完整历史搜索均在现有会话解析队列的两片之间完成。主线程短锁操作、解析锁预算及渲染失效规则沿用 §1、§5。
4. 现有 `TerminalSessionInputGate`、`TerminalSessionWriteQueue`、`TerminalSessionTransportWriter` 继续作为 Core 唯一输入路径。Q40 断线输入队列仍只由 `AirTTYPTYActivity` 持有。
5. 区分三种身份。`Core.id: UUID` 是客户端会话身份，`attached.sessionID` 是当前连接身份，`attached.ptySessionID` 是宿主 PTY 身份。任何一个都不得替代另外两个。
6. 可观察状态沿用每帧最多一次的发布机制。不可丢失的反馈沿用第 i 段已有的有界 `TerminalSessionFeedbackEvent` 聚合及消费机制，平台不得通过轮询或比较提示字符串判断操作结果。

---

## 13.1 冷恢复后申请控制（①）

**实施归属：Q1/Q2 卡负责 transport 与 Connection，2b-2 负责 Core，05C/06C 负责平台接线。**

### 公开接口

`TerminalPTYTransport` 增加：

```swift
func claimControl(
    forSessionID sessionID: String,
    expectedGeneration: UInt64,
    size: TerminalSize
) async throws -> Bool
```

`TerminalSessionCore` 增加：

```swift
public func requestControl() async -> TerminalControlRequestResult
```

```swift
public enum TerminalControlRequestResult: Sendable, Equatable {
    case alreadyController
    case submitted
    case unavailable
    case superseded
    case failed(AirTTYConnError)
}
```

`TerminalSessionState` 保留第 i 段已有的 `controlState`、`controlRole`，补齐：

```swift
public var writeMode: String? { get }
public var canWrite: Bool { get }
public var controllerDeviceName: String? { get }
```

### 语义

- 冷恢复使用存档中的控制租约：存档记录了本端作为控制者时的租约，则以 `.auto` + 该租约续接——租约仍有效即恢复为控制者，已失效则由 netd 给旁观者；存档没有租约则 `.observe`。冷恢复从不发送 `claim_control`。成功恢复画面、成功附着、恢复控制权仍是三个独立事实。
- 只有用户明确申请控制时才调用 `requestControl()`。首次键入、获得焦点、切换标签、结束回放均不得隐式申请。
- `requestControl()` 仅针对当前有效附着。已经为 controller 返回 `.alreadyController`，不重复发送。
- 未附着、角色未确认、正在交接、正在关闭、已经分离、历史只读或终态返回 `.unavailable`。
- Core 在请求准入时捕获连接身份、可写代次及当前有效尺寸。Connection 在实际写控制帧前重新检查 handle、连接身份和代次。
- 通过现有 `PTYFrameControl` 发送 `claim_control`，携带当前 `cols`、`rows`。该操作不受普通输入的 `canWrite` 限制，不进入 Q40 队列，不跨附着补发。
- 同一附着上的并发申请合并为一次发送。请求发送后发生换代、换附着或关闭，旧请求不得修改新附着状态。
- transport 返回 `true` 表示控制帧已写出，映射 `.submitted`。发送前身份失效返回 `false`，映射 `.superseded`。传输错误映射 `.failed`，不自动重试。

### 仲裁与拒绝

- 只有后续有序的 `.controlChanged` 可以改变 `controlState`、`controlRole`、`writeMode`、`canWrite`。
- `.submitted` 不代表已经取得控制权。现有协议没有申请专用的 `requestID` 或独立成功回执，不得伪造逐请求授权结果。
- 宿主可能直接将原 controller 降为 observer。平台必须依据真实角色变化更新双方状态。
- `.controlDenied(reason:kind:)` 沿用既有反馈路径。`.write` 不结算关闭请求，`.close` 只结算对应关闭请求，不将任何一种拒绝擅自关联为申请控制的回执。
- `canWrite` 仍按 §2 派生。已确认 controller 可写，shared observer 可写，exclusive observer、角色未知或权限交接中不可写。写权限不授予关闭权限。
- 新取得的 `controlLease` 由 Connection 用于运行中续接，并写入该会话的存档以供冷恢复；不写入布局、日志或其他平台持久化状态。

**冻结关系：** 本项是 Q1 之外新增的一处 §2 Swift 接口解冻。沿用现有 Go 控制帧和仲裁规则，不增加 Go 路由、JSON 字段或协议能力。

---

## 13.2 呈现快照锚定选区（②）

**实施归属：Q1/Q2 卡，05C/06C 负责平台调用。**

`TerminalSessionCore` 增加：

```swift
@discardableResult
public func select(
    _ request: TerminalAnchoredSelectionRequest
) -> TerminalAnchoredSelectionOutcome
```

直接复用 SwiftTerm 已有结果类型：

```swift
public enum TerminalAnchoredSelectionOutcome: Equatable, Sendable {
    case applied(TerminalSelectionRange)
    case rejectedBufferChanged
    case rejectedTrimmed
}
```

### 语义

- 平台从实际呈现的 `TerminalPresentedSnapshot` 命中测试结果构造请求，保留原始按下锚点、两端独立的缓冲区代次、历史裁行基准、重排代次、逻辑行及 cell 偏移。
- 平台在提交前必须确认两个端点均属于当前 Core 对应的有效渲染绑定。跨会话、跨绑定的迟到事件直接放弃。
- Core 在主线程通过现有 `guard.applyAnchoredSelection(_:)` 短锁提交，原样返回结果。
- `.applied` 表示已实际安装选区。返回范围为当前缓冲区坐标，结束列为开区间。
- `.rejectedTrimmed` 表示原始锚点或任一端点已被裁掉。
- `.rejectedBufferChanged` 表示缓冲区已替换、切屏或无法确定性完成跨重排映射。
- 拒绝时不安装替代范围，不将坐标夹到第 0 行，不选择已被复用的行，不覆盖现有有效选区。
- 每次新选择意图均使此前未完成的 `.word`、`.line` 计算失效，包含新请求最终被拒绝的情况。

### 与 Q2、§3.1 的关系

- 现有 `select(_ request: TerminalSelectionRequest)` 保留。平台拖选及手柄调整一律调用锚定重载。
- `.word`、`.line` 在解析队列计算后按照 Q2 的历史锚点和代次校验提交。计算后发生裁行、重排或备用屏切换时，该次计算失效。
- `selectedText()` 在解析片间按仍有效的选区读取，软折行连续拼接，硬换行保留，折行边界有效空格保留。读取时选区已失效返回 `nil`。
- 历史只读会话支持上述选择与复制能力。

不新增第二份选区状态，不修改 Connection。

---

## 13.3 搜索当前命中、导航与定位（③）

**实施归属：2b-2，05C/06C 负责搜索界面与快捷键。**

扩展 §3.1 的结果类型：

```swift
public enum TerminalSearchDirection: Sendable, Equatable {
    case previous
    case next
}

public enum TerminalSearchStatus: Sendable, Equatable {
    case ready
    case noMatches
    case cleared
    case invalidRegex
    case superseded
    case stale
}

public struct TerminalSearchSummary: Sendable, Equatable {
    public let generation: UInt64
    public let matchCount: Int
    public let currentIndex: Int?
    public let truncated: Bool
    public let status: TerminalSearchStatus
}
```

Core 接口：

```swift
public func search(
    _ query: TerminalSearchQuery?
) async -> TerminalSearchSummary

public func moveSearch(
    _ direction: TerminalSearchDirection,
    generation: UInt64
) async -> TerminalSearchSummary
```

### 搜索与导航

- `generation` 为 Core 内单调递增的搜索请求代次。新查询、清除查询均产生新代次。
- 搜索在解析队列两片之间执行，沿用 `TerminalSearchQuery` 的大小写及正则语义。按文档顺序记录命中，最多 10,000 个，实际超过上限时 `truncated == true`。
- `currentIndex` 从 0 开始，表示已收录结果中的当前位置。首次有效搜索选中第 0 项。
- `.next`、`.previous` 按收录顺序循环导航。连续导航按调用顺序生效，不能因异步返回顺序错乱而跳项。
- 首次选中及后续导航均由 Core 将当前命中滚入可见区域。已经完整可见时不移动视口，否则采用使其可见的最小滚动量。
- 普通命中、当前命中、视口定位作为同一次有效搜索提交生效。平台不得根据结果自行计算缓冲区行号并发起第二次滚动。

### 结果及失效

| 状态 | 规定 |
|---|---|
| `.ready` | 至少一个命中，`currentIndex` 有效 |
| `.noMatches` | 命中数为 0，清除高亮，不改变视口 |
| `.cleared` | `nil` 或空查询，清除全部命中及当前项，不改变视口 |
| `.invalidRegex` | 正则无效，清除本次搜索高亮，不回退为普通文本 |
| `.superseded` | 已有更新代次，不修改新查询的结果、高亮或视口 |
| `.stale` | 原结果已无法与当前历史可靠对应，撤销失效结果，不定位到复用行 |

- 搜索与导航须校验缓冲区、历史裁行及重排身份。仍可确定性定位的历史命中允许平移。无法重新验证的结果必须失效。
- 已经失效的导航请求不得隐式重跑查询后选择一个不同的命中。
- 命中集合及当前命中唯一归 guard 持有，沿用 `setSearchHighlights(_:current:)`、`setCurrentSearchHighlight(_:)`。仅切换当前项不得重建完整区间索引。
- 平台仅保存查询条件、摘要和代次，不缓存一份独立命中数组。
- 只读历史与已结束会话同样支持搜索和导航。

**冻结关系：** 补齐 §5.2.1 明确预留的 Core 搜索导航接口。允许 2b-2 在 SwiftTerm 增加必要的只读索引访问及原子定位能力。

---

## 13.4 布局、字体度量、引擎调色板与运行中偏好（④）

**实施归属：2b-2 负责共享接口及引擎接入，05C/06C 提供平台度量与配置。**

```swift
public struct TerminalEnginePalette: Sendable, Equatable {
    public let ansi16: [TerminalFrameColor]
    public let foreground: TerminalFrameColor
    public let background: TerminalFrameColor
    public let cursor: TerminalFrameColor?
}

public struct TerminalEngineConfiguration: Sendable, Equatable {
    public let revision: UInt64
    public let layout: TerminalLayoutSnapshot
    public let palette: TerminalEnginePalette
    public let scrollbackLines: Int
    public let cursorStyle: TerminalCursorStyle
    public let osc52Policy: TerminalOSC52Policy
}

public enum TerminalConfigurationResult: Sendable, Equatable {
    case applied
    case unchanged
    case superseded
    case invalid
    case closed
}
```

Core 增加：

```swift
public func applyConfiguration(
    _ configuration: TerminalEngineConfiguration
) async -> TerminalConfigurationResult
```

以上输入值类型提供公开初始化器，参数与所列字段同名同型。

### 配置来源与顺序

- 平台按 §5.2.1 确定字体、字号、动态字体、临时缩放、scale、cell 度量与有效布局，以同一份 `TerminalLayoutSnapshot` 驱动渲染和 Core。
- 共享偏好来自唯一 `TerminalAppearanceStore`。平台不得为共享偏好建立另一份持久化状态。
- `revision` 为每个 Core 的完整配置提交代次，单调递增。不能仅使用 Store 的 `version`，因为平台尺寸、临时缩放及显示器变化也会改变配置。
- 在解析队列两片之间依序安装 cell metrics、更新引擎网格、默认颜色、光标及 scrollback。完成后发布一致的状态与渲染失效。
- 连续配置允许有界合并，最后一份有效配置必须处理。被更新配置取代的请求返回 `.superseded`，不得迟到覆盖。
- 保留 §3 的 `resize(_:)`，其尺寸修改必须进入同一有序配置路径。平台完整接入后，布局变化统一通过 `applyConfiguration` 提交，不重复发送尺寸。

### 尺寸与历史

- `cols ≥ 2`、`rows ≥ 1`，均可由现有 PTY 尺寸协议表达。cell 度量及 scale 必须为有限有效值。
- 格数未变时不发送 PTY resize，不触发文字重排。度量变化仍须更新图片占位与布局。
- 只有有效在线附着才产生远端尺寸副作用。恢复、回放及历史只读状态允许本地布局调整，不得由历史中的尺寸事件修改远端。
- 存档恢复首先发布存档的实际尺寸、视口及历史，再协调平台最新配置，保持 §5 的阅读锚点。
- `scrollbackLines` 限定为 1,000…100,000。运行中修改立即作用于主缓冲区，备用屏不获得独立 scrollback。
- 缩小容量发生实际裁行时保留仍存在的阅读锚点，锚点已被裁掉则定位到最近可用历史，并使失效的选择和命中按相应条款处理。

### 颜色与偏好

- `ansi16` 必须恰有 16 项，使用 SwiftTerm 现有 16 位 `TerminalFrameColor`。
- 主题更新仅修改引擎默认色。OSC 4、10、11、12 等显式颜色覆盖继续有效，直到终端协议要求重置。重置恢复最新主题默认色。
- 引擎统一生成 `TerminalFramePalette` 的 256 色、颜色来源及 `revision`。OSC 查询结果必须与实际呈现一致。
- 字体配置、连字、焦点、IME、视觉铃及子行变换继续归平台呈现层。纯呈现变化不引起引擎重排。
- `osc52Policy` 的运行中变更对其后实时事件生效。回放、恢复、合成输出仍禁止剪贴板副作用。

### 返回结果

`.applied` 表示本地引擎已经提交配置，不代表远端已确认 resize。有效值完全相同返回 `.unchanged`。非法配置返回 `.invalid`，不部分应用。Core 已销毁或不再接受配置返回 `.closed`。

不修改 PTY 线上尺寸协议。

---

## 13.5 本机 PTY 带启动参数创建（⑤）

**实施归属：05C。共享请求类型归 SSHMonCore，受审客户端归 SSHMonSSHMac。**

```swift
public struct AirTTYLocalPTYLaunchRequest: Sendable, Equatable {
    public let sessionID: UUID
    public let cwd: String?
    public let command: String?
    public let args: [String]
    public let env: [String: String]
    public let injectHookEnv: Bool
    public let term: String
    public let size: TerminalSize
    public let labels: [String: String]
}

public struct AirTTYLocalPTYLaunchResult: Sendable, Equatable {
    public let ptySessionID: String
}

public protocol AirTTYLocalPTYLaunching: Sendable {
    func createLocalPTY(
        _ request: AirTTYLocalPTYLaunchRequest
    ) async throws -> AirTTYLocalPTYLaunchResult
}
```

### 创建范围

- 普通本机 Shell 不带额外启动要求时，继续通过标准 `AirTTYTerminalAttachment` 与 `.new` 打开。
- 需要指定 cwd、启动命令、argv、环境覆盖或 Hook 注入时，使用 §8.3 保留的 `POST /v1/agent/local-pty`。
- 仅允许具备本机 PTY 创建能力的 macOS 直装版使用。MAS、iOS 或宿主策略禁止时返回明确的不可用或权限错误，不回退 App 内 fork。

### 字段与行为

| Swift 字段 | 现有 POST 字段 | 规定 |
|---|---|---|
| `sessionID` | `sessionId` | 每次用户明确新建分配新的 UUID，关联客户端会话与 Hook 身份 |
| `cwd` | `cwd` | 有效绝对目录，遵循宿主现有校验 |
| `command` | `command` | 可执行程序，不把整条命令字符串误作程序路径 |
| `args` | `args` | 独立 argv 参数，保留参数边界 |
| `env` | `env` | 仅传必要、获准的环境覆盖 |
| `injectHookEnv` | `injectHookEnv` | Hook 令牌及端点由 netd 注入 |
| `term`、`size` | `term`、`cols`、`rows` | 与首次附着尺寸一致 |
| `labels` | `labels` | 沿用 §8.1 限制及用途 |

- 保留已有自定义 Shell 命令的登录、交互及命令执行语义。Shell 命令与明确的可执行程序及 argv 不得混淆。
- 保留工作目录、Workspace 等必要非秘密上下文，不复制 App 完整环境，不将令牌写入 `labels`、存档或诊断。
- 服务端 HTTP 201 响应读取 **`session.sessionId`**，校验非空且与本次创建身份一致。该响应沿用 `ManagedPTYSessionInfo`，不得直接按 §8.2 的 `AirTTYPTYSessionInfo` 解码。

### 创建与附着顺序

1. 经现有受审 IPC 客户端及版本协商完成创建。
2. 收到有效创建结果后，使用同一本机目标和真实 PTY ID 建立 Core。
3. 首次打开使用 `.restore`，偏移 0，`.observe`，无 lease。
4. 此次明确新建操作允许在首次附着确认后发起一次针对新 PTY 的控制申请，采用 §13.1 同一接口。该授权不得延续到后续冷恢复。
5. 控制权确认及真实连接状态决定可交互性。

### 错误与不确定结果

- 参数非法、宿主不可用、策略拒绝、额度不足、版本不兼容、重复创建及响应非法必须分别保留真实错误语义。
- HTTP 409 不表示客户端已经拥有原会话，不能直接当作创建成功。
- 创建请求写出后发生断链或响应丢失，结果标记为不确定，禁止自动重复 POST。仅能通过受信会话列表及身份核对恢复关联。
- 创建成功而附着失败时保留已创建的 PTY 身份，重试仅针对该 PTY 附着，不重新执行启动命令。
- 禁止在失败时创建 `isLocalScaffold` 生产会话、显示虚假就绪或悄悄换成普通 Shell。

**冻结关系：** 复用现有 `mesh/netd/agent_local_pty_control.go` 已定义的请求及响应。无需扩展 `AirTTYPTYTicketOptions`、`ConnectionService.openPTY` 或 Go 路由及 JSON。

---

## 13.6 语义命令、模式、端口提示与指定会话写入（⑥）

**实施归属：2b-2 负责共享读写接口，05C 迁移 Diff、Bot 和命令槽，06C 迁移移动端探测及端口提示。**

### 13.6.1 只读语义和模式

```swift
public struct TerminalModeSnapshot: Sendable, Equatable {
    public let alternateScreen: Bool
    public let bracketedPasteMode: Bool
    public let mouseReportingEnabled: Bool
    public let cursorHidden: Bool
    public let synchronizedOutput: Bool
}

public struct TerminalSemanticSnapshot: Sendable, Equatable {
    public let sessionID: UUID
    public let revision: UInt64
    public let bufferGeneration: UInt64
    public let reflowGeneration: UInt64
    public let historyTrimBaseline: Int
    public let blocks: [SemanticCommandBlock]
}

public enum TerminalSemanticReadError: Error, Sendable, Equatable {
    case stale
    case unavailable
    case notFound
}
```

`TerminalSessionState` 增加：

```swift
public var modes: TerminalModeSnapshot
public var semanticRevision: UInt64
public var detectedLocalhostPort: Int?
```

Core 增加：

```swift
public func semanticSnapshot() async -> TerminalSemanticSnapshot

public func commandOutput(
    blockID: UInt64,
    revision: UInt64,
    includeCommand: Bool
) async throws -> String
```

### 语义

- `SemanticCommandBlock` 复用 SwiftTerm 现有不可变值类型，保留命令阶段、命令文本、行范围、退出码及时间。不得公开内部 marker 或 BufferLine。
- `semanticRevision` 在命令结构或其定位关系发生实质变化时推进。平台根据变化请求快照，不随每一段输出扫描全部历史。
- `semanticSnapshot()` 在解析片间生成，同一快照的行坐标、历史基准及代次必须来自同一时点。
- `commandOutput` 只对同一 Core、同一有效语义版本和命令块提取文本。版本过期返回 `.stale`，命令不存在或已裁掉返回 `.notFound`，无法读取返回 `.unavailable`。不得用后来复用的行替代原输出。
- `commandOutput` 保留完整逻辑行及软折行语义。用于 Bot 摘要、记录或跨模块传递时仍执行现有敏感内容脱敏与长度限制。
- `modes` 用于平台交互判断及呈现。实际输入编码、粘贴准入必须重新读取解析队列上的当前模式。
- 当前可见文字及命中测试仍取 `TerminalPresentedSnapshot`。命令槽不得使用异步语义快照自行建立另一套像素映射。

### 实时完成事件

`TerminalSessionPlatformCallbacks` 增加：

```swift
public var commandFinished:
    (@Sendable (TerminalCommandCompletion) -> Void)?
```

```swift
public struct TerminalCommandCompletion: Sendable, Equatable {
    public let sessionID: UUID
    public let blockID: UInt64
    public let revision: UInt64
    public let command: String?
    public let exitCode: Int?
}
```

- 仅真实实时输出导致命令首次进入 finished 阶段时交付，按解析顺序执行。
- 同一命令的重复标记、历史恢复、回放、合成输出及后续屏幕探测不得重复产生完成事件。
- 跨线程只传递值。平台进行 UI 或 Bot 状态操作时回到 MainActor 并校验会话身份。
- 命令完成由 OSC 133 等真实语义提供，不将纯屏幕猜测作为已执行、已完成的证据。

### 端口提示

- `detectedLocalhostPort` 复用现有 `TerminalScreenActivityProbe` 的检测结果，范围限于 1…65535，无有效结果为 `nil`。
- 探测复用 §4 片间调度及最高 4 Hz 节流，不增加平台扫描器或轮询。
- 恢复、回放及其迟到探测不产生新的端口提示。换代、换 PTY 或清除有效结果时撤销旧提示。
- 端口提示不自动创建转发、不访问端口。真正操作使用现有连接层转发服务。

### 13.6.2 指定会话的可确认写入

```swift
public struct TerminalWriteTarget: Sendable, Equatable {
    public let sessionID: UUID
    public let attachmentID: String
    public let generation: UInt64
}

public enum TerminalDeliveryRequest: Sendable, Equatable {
    case text(String)
    case paste(String, requireBracketedForMultiline: Bool)
    case bytes(Data)
}

public enum TerminalDeliveryRejection: Sendable, Equatable {
    case empty
    case wrongSession
    case notAttached
    case notWritable
    case staleGeneration
    case bracketedPasteRequired
    case queueFull
    case closed
    case notSent
}

public enum TerminalDeliveryResult: Sendable, Equatable {
    case written(bytes: Int)
    case rejected(TerminalDeliveryRejection)
    case indeterminate(AirTTYConnError)
}
```

Core 增加：

```swift
public var writeTarget: TerminalWriteTarget? { get }

public func deliver(
    _ request: TerminalDeliveryRequest,
    to target: TerminalWriteTarget
) async -> TerminalDeliveryResult
```

### 目标与准入

- 调用方在用户确定接收对象时取得 `writeTarget`，之后不得根据当前焦点、活动标签、当前分屏或最近连接替换目标。
- `writeTarget.sessionID` 对应 `Core.id`，`attachmentID` 对应当前 `attached.sessionID`，`generation` 对应已交付的可写 shell 代次。
- 无有效可写附着时 `writeTarget == nil`。切换附着、失权后恢复、换 shell 或关闭均使此前尚未完成准入的投递失效。Core 内部仍需校验第 i 段已有的附着及权限失效序号。
- 写入前在解析队列核实实际模式并编码。多行审查内容要求 bracketed paste 时，接收端未开启该模式返回 `.bracketedPasteRequired`，不得拆成多次普通输入或附加回车。
- `paste` 沿用现有转义清理、换行规范化及单次 bracketed paste 编码。内容清理后为空返回 `.empty`。

### 顺序与结果

- 与普通用户输入及自动应答共用既有有界写入顺序和准入预算。
- `deliver` 使用 Q1 的 `writeImmediately(_:forSessionID:expectedGeneration:)`，不得进入 Q40 断线补发，不允许自动重投。
- `.written(bytes:)` 仅在本次完整编码结果获得 transport `true` 后返回，字节数包含实际写出的协议包装。
- 调用方能够在准入阶段明确判定的拒绝返回对应类型。transport 返回 `false` 且无法进一步可靠区分时返回 `.notSent`，不得从提示文字或迟到反馈猜测原因。
- 发生可能已经部分写出的传输错误，返回 `.indeterminate`，保留原错误，不自动重试。
- 所有等待中的操作在失效、关闭或取消时必须完成结算，不得因写队列清理永久挂起。
- 已由 §2 输入事件交付的拒绝、丢弃及队列满提示不得重复生成。

**确认边界：** `.written` 证明当前连接通道完成写出。现有 PTY 协议不提供逐笔宿主接收确认，后续宿主仍可能报告 `inputDropped`。Diff 与 Bot 不得把 `.written` 表达为命令已经执行或 Agent 已经处理。

现有 `send(_:)`、`paste(_:)` 保留用于普通交互输入。需要可靠判断本次提交结果的业务调用方统一迁移至 `deliver`，其上层同步 `Bool` 回调同步迁移为异步结果。

---

## 13.7 输入自动跟随（⑦）

**实施归属：2b-2 补齐共享 Store 和输入行为，05C/06C 接入平台，P2-07 负责设置入口及最终提示。**

补齐 §7 已规定的属性：

```swift
public var scrollToBottomOnInput: Bool
```

`TerminalSessionPlatformCallbacks` 增加：

```swift
public var inputFollowRequested:
    (@MainActor @Sendable () -> Void)?
```

### 语义

- 默认 `true`，使用共享 Store 的偏好持久化和版本递增规则。实际值未改变时不重复递增版本。
- 开启时，普通文字、IME 最终提交以及实际编码为非空 PTY 输入的键盘按键，在成功准入后回到底部。
- 关闭时，上述输入不改变视口。
- 复制、选择、点击、搜索、仅修饰键、IME 预编辑、自动终端应答、回放、断线队列补发、程序化业务投递均不触发自动回底。粘贴按本节建议归入非键盘输入，默认不触发。
- 无权、已失效、编码为空或整笔被拒绝的输入不触发回底。
- 同一用户输入只触发一次。已获准进入 Q40 的输入在准入时处理，恢复补发不重复处理。
- 实际回底与平台取消惯性、清零子行偏移在同一次 MainActor 处理内完成。回调只负责平台持有的手势及子行状态，视口滚动仍由 Core 调用 guard 完成。
- 迟到的回底请求不得覆盖用户之后主动发起的新滚动。
- 备用屏不改变主屏历史阅读位置，遵守 §5.3 的备用屏及新输出提示规则。

本项不增加设置页面，不建立新的滚动状态源。

---

## 13.8 存档保存状态与关闭结果（⑧、用户裁定 A/D）

**实施归属：2b-1b-ii，05C/06C 负责呈现及操作。**

### 13.8.1 持续保存状态

```swift
public enum TerminalCheckpointEligibility: Sendable, Equatable {
    case pending
    case enabled
    case disabled
}

public enum TerminalCheckpointFailure: Sendable, Equatable {
    case encoding
    case capacityExceeded
    case io
}

public struct TerminalCheckpointStatus: Sendable, Equatable {
    public let eligibility: TerminalCheckpointEligibility
    public let lastSavedAt: Date?
    public let failure: TerminalCheckpointFailure?
}
```

`TerminalSessionState` 增加：

```swift
public var checkpoint: TerminalCheckpointStatus
```

保留原接口：

```swift
public func saveCheckpoint() async
```

### 状态规则

| 场景 | 状态 |
|---|---|
| 尚未确认附着权属 | `.pending`，无失败 |
| 具备存档资格 | `.enabled` |
| 账号未验证、敏感、访客或无持久化资格 | `.disabled`，无失败 |
| 恢复有效旧档 | `lastSavedAt` 初始化为可信存档的 `savedAt` |
| 本次原子提交成功 | 更新 `lastSavedAt`，清除 `failure` |
| 编码失败 | `.encoding`，保留上一份有效存档和时间 |
| 容量保护导致放弃保存 | `.capacityExceeded`，保留上一份有效存档和时间 |
| 文件或原子提交失败 | `.io`，保留上一份有效存档和时间 |
| 保存取消、资格过期、被新保存取代 | 不记为失败，不推进成功时间 |

- 状态更新必须对应当前账号、Core、存档资格代次及保存顺序。旧任务不得覆盖新结果。
- `lastSavedAt` 表示最后一次真正提交成功的快照时间。开始保存、取得快照、进入后台任务队列均不得更新。
- 状态与普通连接状态独立。保存失败不关闭会话、不影响输入或解析。
- 维持 ii 卡现有静默 2 秒、持续输出 30 秒、显式保存及最终保存规则，不增加轮询重试。
- `saveCheckpoint()` 和最终保存等待真实成功、失败或明确失效。显式调用返回前，对应结果必须已经完成状态结算。
- 状态通过现有 MainActor 发布机制节流、去重。相同失败不造成重复通知。

### 用户裁定 A

`eligibility == .enabled` 且 `failure != nil` 时，终端附近持续低干扰显示：

- 已有有效存档时显示「最新画面暂未保存 · 上次保存 HH:mm」。
- 尚无成功记录时显示「最新画面暂未保存」。

下一次有效保存成功后清除。不得弹窗、占用终端内容行、逐次重复提示或将策略性不存档表示为失败。

本条取代 ii 卡附录「存档失败暂不新增公开 UI 契约」。

### 13.8.2 关闭标签与忘记会话

将 §3 原有 `forget(terminating:)` 的返回类型补定为：

```swift
public enum TerminalForgetOutcome: Sendable, Equatable {
    case forgotten
    case denied(reason: String)
    case terminationUnconfirmed(error: AirTTYConnError?)
    case removalFailed(hostExitConfirmed: Bool)
}

@discardableResult
public func forget(
    terminating: Bool
) async -> TerminalForgetOutcome
```

沿用第 i 段已经存在的 `TerminalCloseOutcome` 作为本次关闭裁定来源。

| 动作或结果 | 规定 |
|---|---|
| 用户关闭仍活跃的标签 | 确认后调用 `forget(terminating: true)` |
| 用户取消确认 | 不发送关闭，不删除存档，不移除标签 |
| `.confirmedHostExit` | 撤销存档资格，等待删除成功，返回 `.forgotten` |
| `.denied` | 返回 `.denied`，保留标签、附着和存档，提示一次原因 |
| 未确认宿主退出 | 返回 `.terminationUnconfirmed`，保留标签及存档 |
| 已确认结束的标签再次关闭 | 无需确认，调用 `forget(terminating: false)` |
| 明确忘记但保留进程 | `forget(terminating: false)`，删除存档并分离 |
| 删除失败 | 返回 `.removalFailed`，保留真实进程结局，不虚报删除成功 |

- 只有 `.ended(exitCode: .some, error: nil)` 证明宿主退出，非零退出码同样成立。
- EOF、超时、普通 detach、附着错误、`sessionNotFound` 均不得被当前关闭请求解释为宿主确认退出。
- 不得在 `await close()` 后读取易变的 `lastCloseOutcome` 决定删除。使用该次请求的不可变裁定。
- 重复关闭合并，拒绝后不自动重试，不自动退化为 `forget(false)`，不得以列表 DELETE 绕过控制权拒绝。
- 只有 `.forgotten` 允许平台将该次关闭视为完成。删除失败后的重试不得重复结束已确认退出的进程。
- 仅历史画面的本地关闭不发送宿主关闭帧。存在尚未确认归宿的远端进程时，删除其恢复记录必须由用户明确选择忘记。

**用户裁定 D 覆盖 §3、§6.2 和 ii 卡中将普通关闭标签描述为 `detach()` 的条款。** `detach()` 保留为明确的分离操作及适用的生命周期操作。App 后台、窗口退出和正常退出仍不等于用户关闭标签。

---

## 13.9 可信身份、托管范围与历史只读打开（⑨、用户裁定 B/E）

**实施归属：2b-1b-ii 定义共享资格与恢复规则，05C/06C 负责可信身份装配、平台生命周期与恢复入口。**

### 13.9.1 存档身份及托管能力

```swift
public enum TerminalHosting: Sendable, Equatable {
    case localDaemon
    case peerDaemon(nodeID: String)
    case inProcess
    case unknown
}

public protocol TerminalHostingResolver: Sendable {
    func hosting(
        for attachment: AirTTYTerminalAttachedInfo
    ) -> TerminalHosting
}
```

§3 的 Core 初始化参数增加：

```swift
hostingResolver: any TerminalHostingResolver
```

该解析器由受审的连接装配层提供，绑定当前连接运行方式、已验证节点和实际开流目标。不得由页面自行实现路由推断。

### 身份来源

- `TerminalCheckpointContext.accountID` 来自当前已认证账号，至少包含稳定的服务端身份域与用户 ID。相同用户 ID 在不同服务端不得共享存档命名空间。
- 本机宿主身份来自当前已验证账号对应的 `selfNodeId`。
- 对端宿主身份来自经过认证并与本次开流绑定的目标节点 ID。
- `hostNodeID` 表示 PTY 托管所在节点。普通 SSH 目标的主机地址、别名、Server UUID 不得替代托管节点身份。
- 账号或宿主身份不完整、未登录、账号正在切换时，`checkpointing == nil`。不展示旧档，不使用旧档的任何恢复参数，不写盘。
- 无存档资格不影响用户明确发起的合法新建连接。
- 禁止根据 `labels`、会话名称、设备名称、路由种类、`opener.kind`、controller 身份或 `ptySessionID` 是否存在推断账号和授权。

### 托管能力矩阵

| 实际托管方式 | `TerminalHosting` | 跨 App 进程续接 | 存档 PTY ID / 代次 |
|---|---|---|---|
| macOS 直装版，由本机 netd 托管本机 Shell | `.localDaemon` | 支持 | 真实值 |
| macOS 直装版，由本机 netd 托管 SSHCore / OpenSSH | `.localDaemon` | 支持 | 真实值 |
| 任一平台，由已验证的对端 Mac netd 托管 | `.peerDaemon(nodeID:)` | 支持 | 真实值 |
| iOS / MAS 进程内运行的直连 SSH | `.inProcess` | 不承诺 | 均为 `nil` |
| 实际宿主或托管能力无法验证 | `.unknown` | 禁止自动续接 | 禁止建立新的有效存档 |

- 进程内实现即使在运行中取得了 PTY ID，也不得据此承诺跨进程恢复。运行中续接仍保留真实连接身份和可写代次。
- `.inProcess` 在账号及宿主身份可信且具备存档资格时可以保存画面、历史和解析状态。外层存档保持 v2，`ptySessionID`、`shellGeneration` 写 `nil`。
- `.localDaemon`、`.peerDaemon` 只有取得可验证的真实托管 PTY ID 才允许以托管身份存档。
- 托管方式在附着时确认。普通 `routeChanged` 不得改变既有存档的归属。
- 身份、宿主或附着权属改变时，旧资格下所有尚未提交的保存失效。

### 存档与恢复资格

写盘资格必须同时满足：

1. 当前账号与宿主身份已经验证。
2. `checkpointing.policy == .persist`。
3. 最近有效 `attached.accessScope == .owner`。
4. 已确认适用的托管范围。
5. 存档资格和账号代次仍然有效。

owner observer 可以存档，guest controller 不可以存档。`accessScope == nil` 不允许存档。

恢复资格独立校验 `Core.id`、账号、可信宿主、明确指定的 PTY 目标及当前授权。`.doNotPersist(.sensitive)` 等策略继续按 ii §4.2 区分禁止新写盘和读取已验证旧档。未验证账号、已撤销授权和不匹配身份不得显示任何旧内容。

账号退出或切换时，先撤销旧账号的输入、存档、恢复和展示资格，解除旧渲染绑定，再执行 `removeAll(accountID:)` 等既有清理。迟到的文件读取、解析结果、GPU 呈现或异步回调均不得使旧账号内容重新出现。

### 13.9.2 历史只读打开

```swift
public enum TerminalRestorationMode: Sendable, Equatable {
    case automatic
    case historyOnly
}
```

Core 初始化参数增加：

```swift
restorationMode: TerminalRestorationMode = .automatic
```

`TerminalSessionState` 增加：

```swift
public var isHistoryOnly: Bool
```

| 模式 | 规定 |
|---|---|
| `.automatic` | 沿用 ii §8 冷恢复决策表及 §6.3 的恢复发布顺序 |
| `.historyOnly` | 只恢复已验证的本地存档，禁止启动 transport，禁止自动附着或新开 Shell |

- `.historyOnly` 必须有通过身份校验的存档。无有效存档、损坏或归属不符时明确返回恢复失败状态，不执行默认 `.new`。
- 恢复顺序保持为身份校验 → 解析队列恢复 → 安装可信基线 → MainActor 实际发布恢复画面 → 进入只读状态。
- 历史只读允许滚动、选择、复制、搜索、字体和本地布局调整。禁止发送输入、申请控制、触发自动应答或远端尺寸变更。
- 历史只读本身不证明远端进程已经退出。
- 用户明确选择「重新连接」后，才允许建立新的 Core 及 `.new` 会话，不沿用旧输入、租约或待发命令。
- 对端暂时离线、列表查询失败或网络不可达时，不得把托管会话改判为已经结束，不得清除原有 PTY 身份。后续仍允许按原身份恢复。

### 13.9.3 平台恢复和分屏约束

- macOS 在 05C 完成真实窗口、标签、布局及会话恢复。无存档的合法托管会话仍可从偏移 0 附着。
- iOS 在 06C 复用现有生产终端 Tab，分为「正在进行」「上次画面」两组，不新增顶级 Tab。
- 「正在进行」对应经确认仍可打开的会话。「上次画面」通过 `.historyOnly` 进入。暂时无法确认宿主状态时保留真实的未知或离线语义。
- 同一托管身份在列表和存档间去重。收件箱、通知深链、工作区恢复使用同一身份校验及打开规则。
- Mac 和 iPad 每棵 `TerminalSplitTree` 最多 8 个终端叶子，iPhone 最多 2 个。监控、Diff、SFTP 等伴随内容不占用终端叶子。
- 每个终端叶子绑定唯一客户端会话 UUID。分屏焦点变更不得影响已明确指定目标的写入、控制申请及关闭操作。
- iPad 窄窗口、Stage Manager、外接键盘交互仍须完成用户裁定 E 规定的原型审批。

---

# §14 冻结接口例外及执行卡归属

## 14.1 Connection 与 Go 协议变更清单

| 项目 | Swift Connection | Go 路由 / JSON | 裁定 |
|---|---|---|---|
| Q1 写入代次 | 已批准解冻 | 不改 | 原裁定保持 |
| ① 申请控制 | **新增解冻** | 不改 | 增加 transport 控制帧发送入口 |
| ② 锚定选区 | 不改 | 不改 | 复用 SwiftTerm 已有公开类型 |
| ③ 搜索导航 | 不改 | 不改 | 补 Core 与 guard 导航 |
| ④ 引擎配置 | 不改 | 不改 | 保持现有 PTY resize |
| ⑤ 本机启动 | 不改冻结的 Connection | 不改 | 独立封装已有 POST |
| ⑥ 指定写入 | 复用 Q1 | 不改 | 确认范围截至客户端通道写出 |
| ⑦ 输入跟随 | 不改 | 不改 | 补齐 Store 和 Core |
| ⑧ 存档反馈、关闭结果 | 不改 | 不改 | 扩展 Core 状态及返回值 |
| ⑨ 身份与托管范围 | 不改冻结的事件协议 | 不改 | 由受审连接装配提供可信解析器 |

### ① 为什么必须解冻

现有 `TerminalPTYTransport` 没有发送控制申请的方法。普通 `write`、`writeImmediately` 在 exclusive observer 下必须拒绝，不能借用它们发送控制帧。通过 detach 再附着也不能合法取得控制权，因为 §2 要求无法证明原 lease 时以 observer 附着。

Go 已有 `claim_control`，宿主仲裁见 `mesh/ptyhost/arbitration.go`。因此只增加 Swift 发送入口即可。

### ⑤ 为什么无需解冻

`mesh/netd/agent_local_pty_control.go` 已支持 cwd、command、args、env、labels、尺寸及 `injectHookEnv`。§8.3 明确保留 POST，客户端只需正确封装及关联返回身份。

无需把启动参数复制进 `AirTTYPTYTicketOptions`，也不增加第二套创建路由。

### ⑥ 与 ⑨ 的能力边界

- 若未来要求证明指定输入已被宿主 PTY 完整接收，需要独立的请求身份和宿主写入回执，届时须另行修订 Go 帧协议、P2-11 能力及 golden。本节不承诺该能力。
- ⑨ 的托管解析必须由连接装配提供真实、可验证的绑定。如果某条生产路径无法证明实际托管节点，按 `.unknown` 拒绝存档。不得为满足覆盖率而让平台猜测。后续若确需线上传递宿主证明，再提交独立协议裁定。

以上方案在本次范围内不新增 Go wire 类型、路由、JSON 字段或能力名。

---

## 14.2 与现有 2b-2 卡的重叠及合并裁定

| 现有卡内容 | 重叠或冲突 | 合并后归属 |
|---|---|---|
| 第 1 项按键编码 | ⑥ 输入模式、⑦ 输入跟随都必须复用该路径 | 2b-2 统一处理编码、模式读取、准入、跟随 |
| 第 2 项 OSC 9;4 | ⑥ 也涉及解析事件及插件 | 保留原项，追加语义完成与共享端口结果，不增加第二个事件收集器 |
| 第 3 项 `controlChanged`、`controlDenied` 映射 | 第 i 段已经实现角色保存、拒绝分类和一次性反馈 | 2b-2 复用既有实现，补齐 `canWrite`、实际输入限制及回归验证 |
| 第 3 项控制权 | 当前卡只消费事件，无法主动申请控制 | Swift transport 发送归扩充后的 Q1/Q2，Core 申请接口归 2b-2 |
| 第 3 项 `.discarded`、`.queueFull` | 第 i 段已存在有界写入环、反馈聚合及失效清理 | 2b-2 扩展同一条路径，不重复映射 |
| 禁止修改 Connection | ① 必须增加发送能力 | 保持 2b-2 禁令，Connection 修改集中到 Q1/Q2 |
| SwiftTerm 仅允许第 1、2 项 | ③④⑥ 需要 guard、颜色、搜索及语义能力 | 扩大 2b-2 的 SwiftTerm 白名单，仅限本节指定能力 |
| `send`、`paste` 返回 Void | ⑥ 业务调用方需要可确认结果 | 保留普通输入接口，增加同一写入路径上的 `deliver` |
| 存档失败及关闭交付 | 2b-2 不应持有存档或关闭裁定 | 全部归 ii，2b-2 仅回归验证控制与关闭拒绝互不干扰 |
| 合入后「可接入」 | 仅完成原卡尚缺平台必要接口 | 完成本节相应共享接口后才能声明平台可接入 |

---

## 14.3 最终执行归属及顺序

| 执行卡 | 本次增加的职责 |
|---|---|
| **P2-02b-1b-ii** | ⑧ 保存状态、`TerminalForgetOutcome`、⑨ 可信归属消费、托管资格、历史只读恢复 |
| **Q1/Q2 收尾卡** | 原 Q1 写入代次、原 Q2 逻辑行及选区、① transport 控制申请、② Core 锚定选区公开入口 |
| **P2-02b-2** | 原按键、进度及控制权，① Core 申请、③ 搜索导航、④ 引擎配置、⑥ 共享语义及指定写入、⑦ 输入跟随 |
| **P2-05C** | ⑤ 本机创建客户端及真实附着，macOS 全部平台接线、生命周期、可信身份、Diff/Bot/命令槽迁移 |
| **P2-06C** | iOS/iPad 全部平台接线、可信身份、历史只读、终端 Tab 两组、端口提示与分屏约束 |
| **P2-07** | 输入跟随设置入口、「回到最新」最终交互和提示 |
| **P2-05D / P2-06D** | 完整托管会话列表管理、重命名、结束、授权等既有管理范围 |

实施顺序：

1. 第 i 段审查通过并释放相关文件。
2. ii 完成共享存档与生命周期接口。
3. P2-09 合入后，由扩充后的 Q1/Q2 卡集中完成 Connection 解冻及选区工作。ii 与 Q1/Q2 共享 Core 文件，禁止同时编辑。
4. 2b-2 消费前述结果，一次完成平台需要的剩余共享接口。
5. 05C / 06C 在完整 P2-02、P2-04、相关前置卡及原型审批完成后接入生产平台。

**不新增执行卡，不将上述共享能力推迟到 05D/06D。**

## 14.4 Claude 对三个边界的裁定（2026-12-14）
1. **控制申请**：复用现有 `claim_control`，以有序的真实 `.controlChanged` 为授权依据，不新增申请回执协议。平台在 `.submitted` 后显示「正在申请控制…」，直到角色变化或拒绝。
2. **业务投递确认级别**：本阶段确认到客户端连接通道完整写出；宿主逐笔回执不在阶段 2 范围。
3. **输入跟随与粘贴**：**用户粘贴等同键盘输入**，遵守 `scrollToBottomOnInput`（与常见终端一致，用户看得到粘贴结果）；只有程序化业务投递（Diff / Bot / 命令槽等 `deliver`）不主动打断历史阅读。

## 用户体验裁定（2026-12-14，续）
- **C 启动恢复**：重开 App 立即恢复上次窗口、标签与分屏布局；每个标签先显示本地合法存档画面（不等网络、不重复创建 shell）；**只有前台标签立即附着，后台标签在切换到它时才附着**；其余托管会话从会话列表找回。（05C / 06C）
- **F iOS 字号**：iOS 基础字号 11–22 pt，系统动态字体经布局版本适配；Mac 保持 10–22 pt。Store 的平台下限由平台层限定，不改 Store 契约字段。（06B）

<!-- 存档事务与统一授权栅栏、Q3 渲染撤权：Codex 起草（dispatch/P2-02b1b-ii-design-codex.last.md 第二节），Claude 2026-12-15 审定冻结 -->

## 2b-1b-ii 存档事务、统一授权栅栏与渲染撤权（2026-12-15 冻结）
## 【补丁开始】

### §2 增补 · transport 启动授权

将 `TerminalPTYTransport` 中：

```swift
func start(_ intent: AirTTYTerminalOpenIntent) async
```

替换为：

```swift
@discardableResult
func start(
    _ intent: AirTTYTerminalOpenIntent,
    permit: AirTTYTerminalStartPermit
) async -> AirTTYTerminalStartResult
```

新增：

```swift
public enum AirTTYTerminalStartResult: Sendable, Equatable {
    case started
    case alreadyStarted
    case revoked
}

public struct AirTTYTerminalStartPermit: Sendable {
    // 不透明、不可由普通调用方构造。
    // 由当前连接生命周期的统一授权状态机签发。
}
```

1. 本接口用于 Core 启动唯一 transport。生产实现仍只有 `AirTTYTerminalAttachment`，不得新增第二个 transport 消费者或重连循环。
2. 启动令牌绑定当前生命周期、打开意图及其授权栅栏。恢复目标包含明确 PTY ID 时，必须精确绑定。
3. transport 实现必须在实际隔离域内，将令牌的最终检查及消费、`idle → opening` 和启动任务登记作为一个不可分割的同步提交操作。禁止在 Reader 检查通过后无条件跨 actor 启动。
4. 撤权先发生时不得进入 `.opening`，不得创建打开任务，不得调用连接服务，返回 `.revoked`。
5. 启动先发生时，后续撤权必须终止相应生命周期的打开和重连工作，不得安装迟到 handle，不得交付旧生命周期事件。
6. 已经提交到外部服务的请求由现有取消、分离和资源释放机制收敛，不新增宿主关闭语义。
7. 正常存档恢复、损坏托管档回退、损坏非托管档回退、无存档显式恢复和普通新建均经过同一启动提交实现。
8. 合法独立新建连接无需获得存档权限。其连接生命周期仍须可撤销。
9. 不提供无条件授权的公开默认令牌、默认协议实现或 Core 绕过入口。未绑定 Core 的既有 P1 直接 attachment 调用可通过其独立连接生命周期委托到唯一启动提交实现。
10. 测试替身、独立客户端和基准替身遵守同一实际启动边界。

本项只解冻 Swift 启动接口及最小生产实现，不修改 Go 路由、JSON、控制帧和协议能力。

---

### §5.1 增补 · Q3 渲染访问撤销

在 `TerminalStateGuard` 增加：

```swift
public func suspendRenderAccess()
public func authorizeRenderAccess()
public func revokeRenderAccess()
```

`TerminalRenderFrame` 增加只读访问状态：

```swift
public private(set) var renderGeneration: UInt64
public private(set) var isAccessRevoked: Bool
```

**访问状态**

1. 同一个 `TerminalStateGuard` 的全部既有及未来 `TerminalRenderSource`、全部读帧重载及其绑定共享唯一渲染访问状态和单调访问代次。
2. 普通独立 guard 默认允许渲染。需要恢复授权的 Core 在公开渲染入口前暂停访问，完成身份校验和实际授权发布后才允许读取。
3. `revokeRenderAccess()` 可以从非解析线程调用，具备同步封读语义，幂等且永久撤销当前 guard。
4. 已撤销 guard 不得通过重新授权调用复活。重新取得展示资格须建立新的授权生命周期。
5. 撤权不得依靠解析队列清屏，不得从其他线程执行解析状态写入，不得创建第二个 guard、解析器或终端缓冲副本。

**读帧与撤权串行顺序**

6. 撤权与全部读帧具有明确的串行顺序，覆盖视口读取、锁外行物化和最终帧交付。禁止仅在读帧入口检查一次授权。
7. 撤权先完成时，后续调用不得读取旧终端内容。撤权期间已经开始的读取须在撤权返回前完成既有读取或放弃旧结果，其结果不得继续获得展示资格。
8. 不扩大解析及视口锁到耗时的帧构建、回调和 GPU 操作。不得违反 §1 的单解析写者与短锁约束。
9. `removeAll(accountID:)` 及等价账号撤销操作返回前必须完成上述同步封读，即使解析队列仍然暂停。

**强制空帧**

10. 当传入帧尚含旧内容或访问代次不匹配时，撤权后的 `copyFrame(into:)` 必须清除全部旧内容，更新访问代次及撤权状态，返回 `true`，触发内容失效更新。
11. 空帧不得保留文字、字形、图片、光标、输入锚点、选择、搜索、链接、语义标记或旧历史映射。
12. 已清空且代次相同的帧后续可返回 `false`。不得通过只返回 `false` 保留旧场景。
13. 撤权空帧优先于 DEC 2026、无脏行、清屏合并及保留最近完整画面的优化。
14. 访问暂停、授权和撤销产生必要的强制失效通知。通知在内部状态锁外执行。

---

### §5.2.1 增补 · 撤权后的场景与 GPU 隔离

1. 渲染撤权具有与跨会话切换相同的内容隔离要求，使用现有 Surface、绑定代次、会话门和 layer 隔离机制。
2. 撤权立即使旧帧、行缓存、图片引用、已构建场景、预准备场景、DEC 保留场景及呈现快照失去展示资格。
3. `latestPresentedSnapshot` 在撤权完成后不得返回旧内容。平台命中测试、选择、复制、链接、IME 和无障碍不得访问旧快照。
4. 离屏截图和异步截图完成必须校验访问资格，撤权后不得交付旧截图。
5. 已编码但尚未提交的 GPU 工作须在实际提交点接受访问栅栏约束。撤权先发生时不得提交旧工作。
6. 已提交的 GPU 工作通过撤销旧 layer 展示资格进行隔离，旧完成和呈现回调仅释放自身资源，不得重新安装旧快照、恢复旧场景或安排旧内容重试。
7. 隐藏、后台、零尺寸、GPU 背压和设备失效期间同样完成逻辑撤权。恢复可见时首先呈现合法新内容或空背景。
8. 不同步等待 GPU，不依赖下一帧到来才撤销访问，不另建第二套 Surface 或渲染调度路径。
9. 外部已经独立复制的值不具备物理收回能力。所有受控读取、缓存、展示及异步交付路径必须遵守访问代次。

---

### §6.2 修订 · 存档授权与目录事务

保留 v2 外层格式、四种生命周期动作、默认容量、文件保护、静默保存和持续输出保存时机。

所有读写、删除及显示保护操作均由同一规范化目录下的统一授权及事务协调器管理。

**公开存档操作调整**

```swift
public struct AirTTYCheckpointAccess: Sendable {
    // 由可信账号及宿主装配层建立的不可伪造访问能力。
}

public struct AirTTYCheckpointSavePermit: Sendable {
    // 已绑定首次排队资格的一次保存操作。
}

public struct AirTTYCheckpointRemovalPermit: Sendable {
    // 已绑定明确删除目标的一次操作。
}
```

Store 的生产写入与单项删除入口调整为：

```swift
public func save(
    _ checkpoint: TerminalCheckpoint,
    using permit: AirTTYCheckpointSavePermit
) async throws

public func remove(
    sessionID: UUID,
    using permit: AirTTYCheckpointRemovalPermit
) async throws
```

账号级删除须绑定当前可信账号生命周期：

```swift
public func removeAll(
    accountID: String,
    using access: AirTTYCheckpointAccess
) async throws
```

读取和列举绑定可信访问范围，恢复使用带已提交版本及授权来源的读取结果。不得根据调用方传入的 `TerminalCheckpoint` 字段创建新的当前登录授权。

上述公开访问对象均为统一授权状态机的受限投影，不得各自维护授权代次。

测试可通过 `@testable` 和明确的测试装配建立可信访问。不得为测试保留无条件授权的生产写入入口。

旧无凭据写入、删除重载及全部调用方在本卡一次迁移完成。

**目录事务**

1. 同一目录内的目标替换、全部淘汰项及相关目录元数据构成一个事务。
2. 每次事务在修改既有文件前持久化完整意图记录及恢复所需的全部旧档副本。
3. 事务具备唯一原子提交标记。提交标记建立前恢复旧集合，提交标记建立后保留新集合。
4. 最终提交必须原子复核目标及全部淘汰项的授权、文件版本、显示保护、容量和保存顺序。
5. 任何未完成事务对 `load`、`all`、归属判断、容量计算和其他 Store 不可见。
6. 事务应用失败时恢复全部旧档。恢复本身失败时保留恢复记录及全部必要副本，禁止将未提交目标加入已提交目录。
7. 目录进入待恢复状态后，在恢复完成前不得继续普通写入或返回未经验证的目录内容。
8. 启动时先恢复事务，再建立目录账本、执行事务性容量收敛及清理安全临时文件。所有 Store 经过统一完成屏障。
9. 恢复过程幂等，允许恢复期间再次发生进程终止。
10. 禁止仅凭临时文件名删除可能是唯一有效副本的备份。无法判定归属或恢复方向时隔离保留并记录错误。
11. 事务标记、文件和目录元数据按平台支持的持久化语义显式同步。结果不明确时必须恢复确认，不得同时报告保存失败并发布已提交新档。
12. 同目录跨进程访问必须排他协调。无法获得写入权时明确失败，不得并行执行不知情的事务或恢复。
13. 临时事务文件遵守与存档相同的权限、备份排除和 iOS 文件保护要求。不得记录终端正文或敏感元数据到诊断日志。
14. 容量按已提交有效存档实际字节计算。临时准备空间不足时保留旧档并报告 I/O 失败。

---

### §13.8.1 增补 · 有界保存和完整快照版本

1. 保存资格由 §13.10 的唯一授权栅栏决定。
2. 每个 Core 维护单调快照版本，覆盖全部影响可持久化内容的变化，包括终端解析状态、已解析偏移、输出代次、尺寸、标题、工作目录、合成解析续态标记和存档身份。
3. `.shellReplaced` 及附着时检测到的等价换代在清空标题或目录时必须推进快照版本，即使没有新的真实输出。
4. 合并操作必须在同一准入临界区验证原操作令牌仍然有效，且新旧请求具有相同的授权生命周期、完整身份、栅栏、槽位版本和快照版本。
5. 不得加入已过期、已删除、已撤权或已被新提交取代的旧操作。
6. 每个 Core 最多两个在途保存批次和一个尚未捕获的待处理批次。周期、显式和最终保存共用同一调度器。
7. 尚未捕获的请求允许在同一有效生命周期内向较新的完整快照合并。不得跨授权栅栏继承等待者。
8. 显式保存及最终保存等待真实提交、失败或明确失效，并在对应状态完成 MainActor 结算后返回。
9. 不得为同一批次的每个调用者分别创建捕获任务、后台提交任务或保存发布回调。
10. 保存结算继续分别维护实际成功提交水位和最新有效尝试水位。较旧成功不得清除较新失败，较旧失败不得覆盖较新成功。
11. 保存期间发生的新变化保持 dirty。无变化不重复周期保存。失败不启动轮询重试。
12. 存档访问被撤销时，取消定时器和待处理请求，完成所有失效等待者的结算。

---

### §13.8.2 增补 · 忘记与删除重试

1. `forget(terminating: false)` 一经接纳，立即撤销原 Core 的保存资格并推进栅栏。
2. `forget(terminating: true)` 仅在本次不可变 `TerminalCloseOutcome` 为 `.confirmedHostExit` 后进入删除状态。拒绝或未确认不得使仍合法的存档资格永久失效。
3. 删除失败保留不可变宿主结局及明确的待删除操作，返回 `.removalFailed(hostExitConfirmed:)`。
4. 待删除操作只能重试原有目标的删除，不得保存、扩大删除范围或绕过归属检查。
5. 每次删除尝试、删除失败及最终完成均推进授权栅栏。重试不得凭旧授权继续执行。
6. 删除失败期间不得签发同一待删除身份的新保存资格。
7. 已被新生命周期或其他归属替换的文件不得由旧删除操作删除。
8. 已确认其他归属或文件不存在时保留不属于本方的文件，同时使本方有权撤销的旧操作失效。
9. 无法确认归属、读取失败或事务无法确认时不得报告 `.forgotten`。
10. 删除失败后重试不得重复结束已确认退出的宿主进程。
11. 被拒绝恢复的 Core 可以结束本地标签，但不得影响其他归属的存档及操作。
12. 仅历史只读状态不证明宿主退出。未知宿主归宿的恢复记录必须经用户明确选择忘记后才能删除。

---

### §13.9.1 增补 · 身份与撤权

1. 存档完整归属为已验证账号、Core UUID、已验证宿主节点及明确托管身份。
2. 托管身份为非空真实 PTY ID 或经过可信解析器确认的 `.inProcess`。缺失、未知和非法身份不得互相替代。
3. 显式恢复目标必须区分未指定、合法指定和非法指定。空值及纯空白目标属于非法指定，禁止按未指定处理。
4. 对恢复、删除和保存使用同一完整身份定义。成功附着、成功恢复及 controller 身份均不得扩大文件归属权限。
5. 同 UUID 文件槽位必须维护已提交归属和版本，禁止不同归属通过普通保存覆盖。同一会话真实 PTY 替换仅通过可信替换事件产生的受控身份迁移完成。
6. 当前账号授权失效后，旧 Core、旧异步任务、旧恢复对象及旧公开操作不得通过重新签发恢复能力。相同账号再次登录必须建立新的授权生命周期。
7. 撤权操作返回前关闭旧生命周期的输入、存档、恢复、展示和启动能力。受控的旧标题、目录、读取结果、反馈、呈现快照及异步回调不得重新出现。
8. 账号级清理失败不恢复授权。未完成清理须隔离并保留可恢复的清理状态。
9. 禁止写盘不自动删除合法旧档。敏感策略与历史只读规则维持现有裁定。

---

### §13.10 统一授权栅栏与提交顺序

**本节是存档、恢复发布、删除、淘汰和 Core 启动的唯一授权规则。**

1. 每个规范化存档目录只有一个授权状态机。账号生命周期、会话绑定、存档归属、操作权限和授权栅栏均由该状态机管理。
2. 每个完整身份具有单调授权栅栏，UUID 物理文件槽位另具单调归属版本。二者共同构成一次操作的不可变资格。
3. 所有异步操作必须在首次接纳时取得不可变操作令牌。令牌绑定签发者、授权生命周期、完整身份、授权栅栏、槽位版本、操作种类、操作顺序及必要的预期文件版本。
4. 操作令牌仅授权指定操作。删除重试、显示权限及恢复权限不提供保存权限。
5. 所有最终生效操作必须在实际生效位置原子复核并消费相应资格。禁止检查后跨锁、跨 actor 或经过异步等待再无条件生效。
6. 保存提交点为目录事务提交标记的原子切换。恢复发布提交点为 MainActor 受保护发布。transport 启动提交点为 attachment 实际进入 `.opening` 并登记启动任务。渲染读取及提交遵循 Q3。
7. 删除、忘记、撤权、身份变化、权限变化、生命周期结束和淘汰均按作用范围推进栅栏。旧令牌永久失效，禁止使用身份豁免恢复旧权限。
8. 普通删除使此前请求失效，保留仍活跃且合法会话发起新保存的能力。忘记永久结束原 Core 的存档生命周期。
9. 账号级撤权覆盖尚无磁盘文件的会话、尚未进入 Store 的请求、正在恢复的 Core 和已经取得的渲染入口。其他账号不受影响。
10. 删除和保存不得通过缺失宿主或 PTY 字段跳过校验。公开 Store 与 Core 经过同一操作签发和提交实现。
11. 已验证的损坏档清理绑定原完整身份和精确文件版本。清理后回退启动必须消费由同一合法状态转换产生的启动资格，不得由旧异步任务重新获取最新权限。
12. 授权序列不可回绕。协调器重建不得重新接纳旧实例签发的令牌。
13. 状态转换和同步提交临界区不得包含 `await`、任意外部回调或无界耗时操作。慢速文件准备、恢复、序列化和资源释放在适当的独立执行域完成。
14. 不允许 Controller、Reader、Store、Core 或渲染层自行维护与本节平行的业务授权真相。

### §14.1 追加解冻清单

| 项目 | Swift 变更 | Go / JSON | 范围 |
|---|---|---|---|
| Q3 渲染撤权 | SwiftTerm guard、帧、Surface、GPU 最终隔离 | 不改 | 只为同步封读和场景失效 |
| 启动授权 | TerminalPTYTransport、AirTTYTerminalAttachment、全部替身 | 不改 | 只为实际启动提交及撤权收敛 |
| 存档授权 | Store 访问凭据、保存和删除入口 | 不改 | 消除公开操作旁路 |
| 目录事务 | SSHMonCore 内部实现 | 不改 | 保留 v2 存档格式 |

以上解冻不包含 Q1、Q2、主动控制申请、P2-09 认证重构或平台生产接入。

## 【补丁结束】

### Claude 裁定（2026-12-15）
1. 批准：Store 公开操作必须携带可信授权，消除无凭据的保存 / 删除旁路。
2. 批准：transport 启动许可由实际 attachment actor 消费，闭合跨 actor 窗口。
3. 批准 Q3：SwiftTerm 撤权覆盖 guard、Surface 与 GPU 展示资格；`removeAll` 返回前同步封读；撤权后强制失效更新（非返回 false）。
4. 实施卡 `dispatch/P2-02b1b-ii-F-agy.md` 视为契约重定后的新实施（非收尾 2），在现有 worktree 上继续，保留存档格式、解析快照、冷恢复、关闭裁定与真实 netd 验收链路。

---

## TERM-size · PTY 尺寸随输出有序传递（2026-12-24 裁定，2026-12-26 并入）

> 来源：`docs/refactor/cards/TERM-size-contract.md`（由 Codex 审卡 `dispatch/TERM-observer-size-card-codex.last.md`、`dispatch/TERM-size-A-card-codex.last.md` 与 Claude 裁定定稿；随 `TERM-size-A/B/C` 合入 `d1864808` 并入本契约，增补 §2、§8.4、§13.4）。

### 产品行为与终点线
- 任何附着端（控制者、旁观者、shared 写入者、冷恢复、iPhone）都使用**宿主提交的同一串尺寸边界**解析输出，彼此一致、与宿主一致，画面不持续错位。窗口大小只决定显示（等比缩放 / 平移），不改远端托管会话的终端网格。
- **保证强度 = 本机终端**：调整尺寸瞬间已产生、尚在途中的字节按旧尺寸解析，由程序收到 SIGWINCH 后重绘收敛——本机终端模拟器同样如此。不追求「逐字节按产生时尺寸」：标准 SSH 的 `window-change` 无远端确认，无法做到。

### 权威尺寸所有权
- **唯一主人**：netd 托管会话（`ptyhost.Session` 唯一提交入口）。只有可写附着（`controller`，或 `shared` 写模式下的任何附着）可以**提出**尺寸（`PTYFrameResize` = 意图）；只读旁观者的 resize 只作信息，不修改宿主 PTY 尺寸。
- **提交后发布**：netd 将意图串行提交到 PTY，**提交成功后**才成为权威尺寸并发布；失败不发布、不吞错（记日志并保持旧值）。权威值是**实际应用的值**（例如 Windows ConPTY 截断后的值），不是请求值。
- **SSH 托管 PTY**：以 `window-change` 发送成功为提交（与 OpenSSH 相同）；断线期间的意图延迟保留，在重连后提交并发布。
- **App 端网格与本地窗口分离**：远端托管会话的网格尺寸 = 收到的最近一次权威 `outputSize`，所有角色一致（仅 `.historyOnly` 历史只读会话允许本地重排；远端托管会话禁用 DECCOLM 远端单方改列）。本地窗口尺寸只作为「意图」在可写时上送。

### 线上格式、严格校验与能力协商
PTY 流控制帧（JSON，与 `outputGeneration` 同一带内机制；Golden：`mesh/conn/testdata/contract/p2/pty.control.outputSize.json`）：

```json
{"type":"outputSize","cols":94,"rows":37,"atOffset":8693}
```

- **严格解码**：`cols` 必填且 `2 ≤ cols ≤ 65535`（SwiftTerm 下限）、`rows` 必填且 `1 ≤ rows ≤ 65535`、`atOffset` 必填（含显式 `0`，局部显式编码）；字段缺失或越界、在收到任何合成恢复字节或真实输出字节前缺少当前 leg / 当前 `overflow_reset` 之后的 `outputSize`、或同一 leg 内 `atOffset` 倒退，均为不可重试协议错误。
- **边界语义**：
  - `atOffset`：从该输出偏移起（含）字节按此尺寸解析。
  - 每个附着在**第一个数据字节之前**（含静默冷恢复、空闲旁观者与零输出会话）收到一次，值为其起始游标处生效的尺寸（回放从旧偏移开始时给旧尺寸）；同偏移与 `outputGeneration` 共存时，顺序为 `outputSize` → `outputGeneration` → 随后字节。
  - 之后每次权威尺寸变化，在提交时刻的输出偏移处插入，**即使没有新输出也立即宣告**；尺寸未变不发。同一偏移多次变化只保留最后一个（回到前一条边界尺寸时弹出冗余末项）。
  - 宿主按偏移记录尺寸边界（与 shell 代次边界同一结构，随环形缓冲淘汰）；`overflow_reset` 时，重置点生效的尺寸排在恢复字节之前；流内 `replayBoundary` 与冷恢复从存档偏移续接时，宿主宣告该偏移处生效的尺寸。
  - shell 替换不重置尺寸。
- **`presence_update` 尺寸降级**：`presence_update` 中的 `cols` / `rows` 降为「信息」（列表显示用），不构成权威网格尺寸，客户端不得据此改网格。
- **必需能力（P2-11）**：netd 在本机控制面（`GET /v1/conn/hello`）与对端（`PEER_HELLO` / `PEER_PTY`）必需能力表中登记 `pty.outputSize`（紧随 `pty.outputGeneration`），客户端强制校验，缺失返回 `upgradeRequired`。项目无已发布用户，不做版本兼容。
