以下为建议写入 `docs/refactor/cards/P2-00-interface.md` 的新增章节草案。已核对方案 §4.1、现有契约、三张执行卡、2b-1b-i worktree 以及相关 Swift、Go 接口。

**建议不新增执行卡。** ① 的连接层部分并入 Q1/Q2，② 同属 Q1/Q2，③④⑥⑦ 并入 2b-2，⑧⑨ 的共享部分并入 2b-1b-ii，⑤ 及平台接线归 05C/06C。

本次仅提供待审契约，未修改任何文件。

---

# §13 平台接入接口增量（P2-05C / P2-06C，待 Claude 审定）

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

- 冷恢复继续使用 `.observe`、`controlLease: nil`。成功恢复画面、成功附着、恢复控制权是三个独立事实。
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
- 新取得的 `controlLease` 只由 Connection 用于运行中续接，不写入存档、布局、日志或平台持久化状态。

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

---

## 提请 Claude 审定的三个边界

以下为本草案新增的建议裁定，尚未经用户单独确认。

1. **控制申请的确认级别。** 复用现有 `claim_control`，以真实 `controlChanged` 为授权依据，不新增申请回执协议。
2. **业务投递的确认级别。** 本阶段确认到客户端连接通道完整写出。若要求宿主逐笔确认，则必须扩大 Go 协议范围。
3. **输入跟随中的粘贴行为。** §5.3 只明确规定键盘输入，本草案建议普通粘贴及程序化业务投递均不主动打断历史阅读。

其余 A、B、D、E 四项直接采用用户已写入契约的裁定。尤其是 **D 已覆盖原方案中默认关闭标签即分离的建议**，执行卡和平台迁移均应同步采用确认后结束进程的语义。