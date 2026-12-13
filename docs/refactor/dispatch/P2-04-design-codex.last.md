# P2-04 设计审查

**结论：总体架构保持，建议修改契约后再派发 swarm。**

Claude 这次调整的方向是正确的，尤其是将 P2-04 限定为独立渲染内核，把生产接线与旧实现删除留给 P2-05/P2-06，以及让 guard 成为终端内容变化的唯一通知来源。这三项都建议保留。

但当前契约仍有几处会让实现者在编码过程中自行设计第二套状态管理机制。尤其是图片、唤醒和 GPU 提交失败后的处理，建议在三个子任务开始之前解决。

本次以当前工作区 `6d40fb8` 的代码为依据，只读审查，未修改任何文件，未运行会产生构建产物的命令。

以下路径中，`ST/` 代表 `Packages/SwiftTerm/Sources/SwiftTerm/`，`STTests/` 代表 `Packages/SwiftTerm/Tests/SwiftTermTests/`。

## 一、结论总表

| 项目 | 结论 | 优先级 | 核心建议 |
|---|---|---|---|
| 三线程架构、每窗口渲染线程 | 保持 | — | 每窗格一个 layer 和 display link |
| guard 唯一内容通知生产者 | 保持 | — | Core 无需参与渲染通知 |
| `TerminalRenderInvalidation` API | 替换 | 阻断 | 从 `renderSource` 绑定渲染端持有的失效对象 |
| `copyFrame` 增量拷贝 | 保持 | — | 保留现有 Bool 接口与帧复用 |
| 内容与呈现状态机 | 修改 | 阻断 | 窗格统一协调，RowModel 产出不可变场景 |
| palette | 修改 | 高 | 值类型颜色快照、独立版本、解析端发布 |
| images | 替换 | 阻断 | 解析端资源管理、可见 placement 快照、独立 GPU 缓存 |
| 新旧 Metal 共存 | 修改 | 高 | 共享稳定底层，隔离有状态的上层实现 |
| Shader 构建 | 替换 | 阻断 | 使用 Swift Build 原生 Metal 资源处理，删除双源码 |
| A/B/C 拆分 | 修改 | 阻断 | 主 agent 先冻结跨任务数据类型与 GPU 边界 |
| 非 DEC 清屏保护 | 修改 | 阻断 | 补充 guard → renderer 的清屏信息 |
| GPU 故障恢复与验收 | 修改 | 高 | 区分提交、完成、实际呈现，明确重试状态 |

---

## 二、唤醒接口：替换

### 2.1 当前 API 最大的问题是订阅入口放错了层

契约 §5.2.1 当前定义：

```swift
public final class TerminalRenderInvalidation: Sendable {
    public func bind(
        _ wake: @escaping @Sendable () -> Void
    ) -> TerminalRenderBinding
}

public var renderInvalidation: TerminalRenderInvalidation { get }
```

其中最后一个属性属于 `TerminalStateGuard`。

但未来 Core 对生产视图暴露的是：

```swift
public nonisolated var renderSource: TerminalRenderSource { get }
```

证据：

- `docs/refactor/cards/P2-00-interface.md:177-178`：Core 只公开 `renderSource`。
- `docs/refactor/dispatch/P2-02b1b-codex.md:29`：直接返回 `TerminalRenderSource(state:)`。
- `ST/Concurrency/TerminalRenderSource.swift:150-155`：guard 是 source 的私有属性。

这样到了 P2-05，视图无法通过现有公开接口取得 `renderInvalidation`。实现者很可能被迫给 Core 再加一个公开属性，或者暴露 guard。

这会破坏已经建立好的状态访问边界。

**所有渲染消费能力都应该从 `TerminalRenderSource` 获得，包括订阅内容变化。**

### 2.2 建议让渲染端持有一个统一的失效对象

```text
解析线程 / 主线程
        │
 TerminalStateGuard
        │ 内容变化
 TerminalRenderSource
        │
        ▼
 TerminalRenderInvalidation ◄── 平台呈现参数变化
        ▲                   ◄── 光标闪烁
        │                   ◄── GPU 重试 / 表面恢复
        │
        ▼
 窗口渲染线程 RunLoop
        │
 CAMetalDisplayLink
```

guard 只需要知道某个渲染消费者需要被通知。它不需要知道这个消费者是否正在绘制、正在等待 GPU、已经暂停，或者是否需要更新光标。

建议的接口形状：

```swift
public struct TerminalRenderSource: Sendable {
    public func copyFrame(
        into frame: inout TerminalRenderFrame
    ) -> Bool

    internal func bind(
        to invalidation: TerminalRenderInvalidation
    ) -> TerminalRenderBinding
}

internal final class TerminalRenderInvalidation: Sendable {
    func invalidate(_ reasons: RenderInvalidationReasons)
    func takePending() -> RenderInvalidationReasons
}

internal final class TerminalRenderBinding: Sendable {
    func unbind()
}
```

如果以后 SwiftTerm 以外的模块确实需要直接创建 binding，再提升访问级别。按照当前分层，SwiftTerm 内部的渲染表面可以直接完成绑定。

`RenderInvalidationReasons` 保持简单即可：

| 原因 | 行为 |
|---|---|
| `.content` | 尝试 `copyFrame` |
| `.presentation` | 读取最新平台参数 |
| `.blink` | 更新光标相位 |
| `.surface` | 表面恢复、尺寸变化等需要重新呈现 |
| `.retry` | 上一次提交失败或 GPU 背压解除 |

不用为每种终端操作分别建立原因位。解析端只生产 `.content`，具体变化仍由 `copyFrame` 判断。

### 2.3 合并与暂停必须共用一套同步语义

目前契约第 364 行说“原子标志，渲染端取帧时清除”，还不足以保证正确。

典型竞态：

```text
渲染线程检查 pending == false
解析线程设置 pending = true
解析线程发现 display link 仍在运行，省略唤醒
渲染线程暂停 display link
最后一次输出永久留在 pending
```

我建议：

1. 每个窗格持有一个线程安全的 pending 原因集合。
2. 生产者在同一个短锁中合并原因。
3. 从空集合变为非空集合时，投递一次窗口 RunLoop 唤醒。
4. 唤醒与 display link 当前是否暂停无关。
5. 只有窗口渲染线程能操作 `isPaused`。
6. 渲染线程在开始处理时原子取走 pending，不能在完成绘制后清空。
7. 暂停前重新检查 pending，已投递的唤醒即使晚于暂停执行也能够重新恢复。
8. GPU 提交失败通过独立的待呈现状态处理，不回滚 guard 的帧版本。

这里没有必要追求无锁。仓库已有 `OSAllocatedUnfairLock`，一次很短的位集合操作足够，且更容易验证。

窗口 RunLoop 建议使用可跨线程 signal 的 `CFRunLoopSource` 和 `CFRunLoopWakeUp`，窗口线程持有常驻 source。避免每片解析都新建一个异步闭包，也避免所有 link 暂停后 RunLoop 退出。

旧实现不能直接照搬：

- `ST/Apple/Metal/MetalTerminalRenderer.swift:22-44`：旧 `hasPendingFrame` 与 `isPaused` 配合。
- `ST/Apple/Metal/MetalTerminalRenderer.swift:55-73`：在主线程 display link 回调内清标志、绘制、暂停。

旧逻辑的成立条件是主线程串行执行，新实现已经不具备这个前提。

### 2.4 guard 在哪里发通知最安全？

**建议集中在写事务结束处，分成解析写和视口写两个入口。**

现有代码：

| 操作 | 当前入口 |
|---|---|
| feed | `TerminalStateGuard.swift:138-140` |
| DEC 超时 | `TerminalStateGuard.swift:132-135` |
| 恢复 | `Checkpoint/TerminalCheckpoint.swift:232-239` |
| 滚动 | `TerminalViewport.swift:140-163` |
| 选择 | `TerminalViewport.swift:167-181` |
| 搜索发布 | `TerminalViewport.swift:185-191` |
| 渲染读取 | `TerminalRenderSource.swift:164-169` |
| 事件排空 | `TerminalStateGuard.swift:118-120` |
| 长读 | `TerminalStateGuard.swift:112-116` |

这里不能直接在现有 `withViewportLock` 的末尾无条件发送通知，因为渲染读取本身也走这个方法，会形成：

```text
copyFrame → 通知 → copyFrame → 通知
```

同样，不能在现有 `withLock` 每次返回后都无条件通知而不调整内部调用，`drainEvents` 和 `readContent` 也使用它。

建议分出内部基础锁操作：

```swift
private func withParserLock<R>(...) rethrows -> R

public func withLock<R>(...) rethrows -> R

internal func withViewportLock<R>(...) rethrows -> R

internal func withViewportMutation<R>(...) rethrows -> R
```

- `withParserLock` 只负责同步和现有公平性机制。
- 公开 `withLock` 作为可能修改终端的解析事务，锁外保守发一次内容失效。
- `drainEvents`、`readContent` 等确定的只读或 bookkeeping 操作走基础锁。
- `scroll`、`setSelection`、`setSearchHighlights` 走 `withViewportMutation`。
- 未生效的滚动等操作可以通过比较前后值避免通知。
- DEC 活跃期间可以合并或抑制内容唤醒，在结束或真正超时时保证补发。

不要把通知绑定到每个 `BufferLine.contentGeneration` 的更新。

`ST/BufferLine.swift:25-47` 显示，该 generation 是行级缓存标识，而且每行预留独立编号区间。它既不是整个终端的提交版本，也无法覆盖纯光标移动、模式变化、调色板和虚拟图片 placement。

### 2.5 解绑语义

同一个 guard 可以产生多个 `TerminalRenderSource` 值，未来也可能存在多个渲染消费者。

建议支持每个 binding 独立合并和解绑，guard 只保留弱订阅或者可撤销的注册记录。绑定后立即请求一次初始帧。

解绑时递增绑定代次，排队中的旧唤醒、GPU completion、定时器回调均校验代次。无需等待所有回调同步退出。

#### 可直接替换 §5.2.1「渲染失效通知」

> 每个渲染窗格持有一个 `TerminalRenderInvalidation`，统一管理内容、呈现、闪烁、表面恢复与重试的待处理请求。通过 `TerminalRenderSource.bind(to:)` 绑定，返回可幂等解绑的 `TerminalRenderBinding`，首次绑定主动请求完整帧。Core 不暴露 guard，不参与渲染通知。
>
> guard 是终端内容失效的唯一生产者。通知集中在解析写事务和视口写事务结束处，锁外执行。渲染取帧、状态查询、事件排空、长读不得产生内容失效。DEC 2026 结束或实际超时必须触发唤醒。
>
> 每个绑定独立合并待处理原因，从无待处理变为有待处理时唤醒窗口 RunLoop。渲染线程在处理开始前原子取走原因，处理期间到达的新请求必须保留。仅窗口渲染线程操作 display link；暂停、恢复与解绑均在该线程串行处理，解绑后的旧代次请求不得影响新绑定。不得依赖轮询、主线程或光标闪烁恢复。

---

## 三、内容与呈现分离：保持方向，修改分层

### 3.1 当前行为表有两个错误

契约第 365 行规定：

> `false` 但呈现变化 → 复用上一份完整帧，只更新变换或 overlay。

问题在于，呈现变化还包括：

- 字体切换。
- 字号和行高变化。
- 连字开关。
- backing scale 变化。
- 主题和颜色变化。
- 程序化字形配置变化。

这些需要重新排字、重新生成部分或全部实例，或者重新栅格化。

旧 renderer 已经明确依赖这些输入：

- `ST/Apple/Metal/MetalTerminalRenderer.swift:527-555`：字体、scale、尺寸、颜色、连字等参与缓存失效。
- `ST/Apple/Metal/MetalTerminalRenderer.swift:583-601`：选区、搜索、连字抑制、链接悬停参与行缓存命中。

第二个问题是，第 318 行仍然写着 `copyFrame == false` 时“本帧跳过绘制”，与第 365 行已经冲突。

应将 Bool 的定义收窄为**本次调用有没有更新终端内容快照**。

### 3.2 推荐最终分层

```text
TerminalRenderSource
        │
        ▼
TerminalRenderFrame          渲染线程私有的增量输入
        │
        ├── Layout / Appearance
        ▼
TerminalRowModel             行排字、行缓存、逻辑颜色与布局
        │
        ▼
TerminalRenderScene          不可变场景，引用可复用的行
        │
        ├── Overlay / Transform
        ├── GPU 资源解析（Atlas、Texture）
        ▼
MetalTerminalRenderer        Metal 编码与提交
        │
        ▼
CAMetalLayer
```

再由每个窗格一个协调对象，例如 `TerminalRenderSurface`，统一持有：

```swift
var frame: TerminalRenderFrame
var scene: TerminalRenderScene?
var presentation: TerminalPresentationState
var needsPresentation: Bool
```

加上 GPU 在途记录和生命周期代次即可。

**只允许窗格协调对象决定是否取帧、更新场景和提交。**

RowModel 不知道 display link、暂停、GPU 背压和上一帧是否成功呈现。Metal renderer 不知道 `copyFrame`、DEC 和终端内容变化原因。

这会显著降低单元测试复杂度。

### 3.3 场景应当不可变，但不建议每帧复制完整 GPU 数据

建议场景持有不可变行对象的引用，以及本帧的行位置和绘制顺序。

```swift
struct TerminalRenderScene {
    let revision: UInt64
    let rows: [PlacedRow]
    let images: [ImagePlacement]
    let cursor: CursorGeometry?
}

struct PlacedRow {
    let content: PreparedRow
    let viewportRow: Int
}
```

这里的 `PreparedRow` 可以是由渲染线程独占的不可变引用类型。

不要把 `TerminalRenderFrame` 每帧复制一份存入 scene。现有帧的数组在下一次更新时会触发 Swift COW，滚动和高频输出时会扩大开销。

也不要把裸 `MTLTexture` 和永久有效的归一化 UV 塞入长期行缓存。

证据：

- `ST/Apple/Metal/GlyphAtlas.swift:163-187`：增长会改变 texture 尺寸并递增 generation。
- `ST/Apple/Metal/GlyphAtlas.swift:190-207`：重置会更换或清空 texture。
- `ST/Apple/Metal/MetalAtlasAndTextureStore.swift:55-68`：旧实现已经需要识别 atlas generation 变化。

推荐缓存逻辑 glyph key、位置、颜色、裁剪和装饰信息。Metal 资源准备层负责将其解析成当前 atlas 对应的实例。若为性能缓存 GPU 实例，则必须携带 atlas 代次并在提交前验证。

这样设备重建时无需重新解析终端或者重新排字全部行。

### 3.4 `TerminalPresentationState` 的字段边界

建议按变化成本组织，仍然可以是一个公开或内部结构。

| 分组 | 字段 | 变化时的行为 |
|---|---|---|
| 布局 | 字体描述、字号、cell 度量、baseline、scale、连字与程序化字形配置 | 重建受影响的排字和栅格资源 |
| 外观 | 基础主题、选择/搜索颜色、链接样式、背景透明策略 | 更新颜色和相关实例 |
| 交互 | 焦点、IME 文本及选区、悬停链接、修饰键 | 更新 overlay 或受影响行 |
| 变换 | drawable 像素尺寸、子行偏移、裁剪 | 更新位置和变换 |
| 调度 | 窗口可见性、屏幕、设备、绑定代次 | 归 Surface 生命周期管理 |
| 闪烁 | 当前相位、下次截止时间 | 归渲染线程调度器管理 |

特别建议：

- **闪烁相位从主线程传入的 `TerminalPresentationState` 删除。** 由窗口渲染线程根据单调时钟计算。
- `IME` 除了文本，应明确预编辑选区、插入位置和必要的样式范围。
- 不跨线程传递 `NSFont`、`UIFont`、`NSColor`、`UIColor`、视图或含平台对象的任意属性字典。
- 不把 `TerminalAppearanceStore.version` 直接作为所有缓存的唯一失效条件。

最后一点需要同步修改契约 §7 第 514 行。当前 `version` 在 `osc52Policy`、`scrollbackLines` 等字段变化时也递增，这些变化不需要让字形缓存全部失效。

另一个容易遗漏的问题是 IME 定位。`TerminalRenderSource.swift:121-123` 在光标隐藏时直接返回 nil，但旧的 IME 绘制使用实际 buffer 坐标：

- `ST/Apple/Metal/MetalCursorAndOverlayBuilder.swift:27-46`：普通光标依赖隐藏与焦点状态。
- `ST/Apple/Metal/MetalCursorAndOverlayBuilder.swift:137-145`：IME 独立使用 buffer 光标位置。

推荐帧额外提供独立的输入锚点，或者将光标位置与可见性分开表示。否则隐藏光标的程序中进行中文预编辑可能无法正确定位。

### 3.5 明确行为矩阵

| 输入变化 | copyFrame | RowModel | GPU |
|---|---|---|---|
| 无变化 | 可跳过 | 不处理 | 不提交 |
| 内容变化 | 调用 | 增量更新 | 提交 |
| 单纯光标移动 | 调用 | 更新连字受影响行与光标 | 提交 |
| 字体/scale 变化 | 无需 | 根据已有 frame 重建 | 提交 |
| 子行像素偏移 | 无需 | 不重新排字 | 更新变换并提交 |
| 光标闪烁 | 无需 | 不重新排字 | 更新 overlay 并提交 |
| IME 文本变化 | 无需 | 只排预编辑文本 | 提交 |
| GPU 暂时失败 | 无需重复取帧 | 复用最新完整场景 | 重试 |
| DEC 活跃 | 返回 false | 保留最近完整内容 | 必要时重绘旧内容 |
| DEC 活跃且没有完整帧 | 返回 false | 不构造中间场景 | 等待结束或超时 |

设备重建、分辨率变化和 surface 恢复即使内容完全相同，也必须允许重新提交。

#### 可直接替换 §5.1、§5.2 的相关文字

> `copyFrame(into:)` 返回值只表示终端内容快照是否更新。返回 false 时不得以此推断是否需要绘制。`dirtyLines` 仅表示本轮重建行快照的下标，不表示所有需要更新的视觉区域。
>
> 每个窗格由 `TerminalRenderSurface` 持有私有的增量 `TerminalRenderFrame`、最新完整场景、不可变呈现参数及待呈现状态。`TerminalRowModel` 根据帧、布局与外观输入，生成由可复用不可变行组成的 `TerminalRenderScene`。Metal 后端负责 GPU 资源解析、编码与提交。RowModel 不参与帧调度、DEC 门控或 GPU 重试。
>
> 字体、度量、scale、连字等变化允许从已有完整帧重新构建场景。子行变换、光标闪烁不重新排字。IME 独立更新预编辑内容。光标相位由渲染线程维护。DEC 门控期间只允许使用最近完整内容，尚无完整内容时等待门控结束。
>
> GPU 提交失败保留最新待呈现场景；后续内容可覆盖尚未提交的旧场景。不得因新的 `copyFrame == false` 丢失待呈现请求。

---

## 四、帧补充数据：palette 修改，images 替换交接方式

这是本次审查发现的最大实现风险。

### 4.1 Palette 应当是不可变的值快照

当前颜色类型：

`ST/Colors.swift:23-29`

```swift
public class Color: Hashable {
    public var red: UInt16
    public var green: UInt16
    public var blue: UInt16
}
```

它是可变引用类型。把 `[Color]` 放进 `TerminalRenderFrame`，即使数组使用 COW，也无法形成可靠的跨线程颜色快照。

建议：

```swift
struct TerminalFrameColor: Sendable, Equatable {
    let red: UInt16
    let green: UInt16
    let blue: UInt16
}

struct TerminalFramePalette: Sendable {
    let revision: UInt64
    let ansi: [TerminalFrameColor]
    let foreground: TerminalFrameColor
    let background: TerminalFrameColor
    let cursor: TerminalFrameColor?
}
```

颜色值保留引擎的 16 位精度，转换为线性色彩空间放在锁外。

解析端在实际颜色变化时生成并替换不可变快照。`copyFrame` 只比较版本，变更时接收新快照。

不建议每次取帧重新 `map` 256 个颜色，更不建议使用数组深比较作为主要失效检测。

**需要注意，单纯监听 delegate 的 `colorChanged` 仍会漏。**

- `ST/Terminal.swift:774-790`：`installPalette` 调用 `rebuildAnsiPalette(notifyDelegate: false)`。
- `ST/Terminal.swift:585-613`：前景和背景变化可能触发整个 Base16 Lab 调色板重建。
- `ST/Checkpoint/CheckpointMetadata.swift:302-308`：恢复直接替换颜色数组。
- `ST/Checkpoint/CheckpointMetadata.swift:78-87`：存档已经存在值类型颜色转换先例。

建议在引擎颜色状态的统一写入路径维护版本，并在恢复发布时强制刷新。一次解析事务内部多次改色可以只生成最终快照。

平台主题初始化或切换如何作用到引擎也必须明确。OSC 查询会读取终端颜色，不能让渲染端私下覆盖而导致应用查询出来的颜色和实际显示不同。

### 4.2 当前 guard 根本没有接住行内图片

执行卡第 30 行只允许 A 修改几个 Concurrency 文件，并限制 `TerminalViewport.swift` 只能改高亮类型。

现状如下：

1. `ST/Concurrency/TerminalStateGuard.swift:61-66` 将 delegate 设置为 `TerminalEventCollector`。
2. `ST/Concurrency/TerminalEventCollector.swift:5-57` 没有实现图片创建和 cell 像素尺寸回调。
3. `ST/Terminal.swift:7303-7305,7356-7360` 默认尺寸返回 nil，默认图片创建为空。
4. `ST/SixelDcsHandler.swift:151` 依赖 `createImageFromBitmap`。
5. `ST/Terminal.swift:2117` 的 iTerm 行内图片依赖 `createImage`。
6. `ST/KittyGraphics.swift:1147-1152` 的普通 Kitty placement 也依赖这两个回调。

旧视图承担了大量实际图片语义：

- `ST/Apple/AppleTerminalView.swift:3178-3257`：解析尺寸请求、比例及占用行列。
- `ST/Apple/AppleTerminalView.swift:3260-3276`：注册 Kitty placement。
- `ST/Apple/AppleTerminalView.swift:3299-3328`：图片附着、换行、滚动。
- `ST/Buffer.swift:200-217`：图片附着和清除计数。

所以即使 A 成功增加 `frame.images`，大部分普通图片仍然不会出现在帧中。

这里需要先补齐解析端图片语义，尤其是图片占位、滚动和光标推进。renderer 后续无法补做这些操作。

### 4.3 推荐的资源交接

```text
Terminal / KittyGraphics / 行图片
             │
             ▼
解析端图片资源与 placement 管理
    ├── 不可变图片数据
    ├── 资源版本
    └── 位置与显示关系
             │
          copyFrame
             ▼
TerminalFrameImages
    ├── 可见 placement
    └── 对应不可变资源引用
             │
             ▼
MetalTextureStore
    ├── 按资源版本上传
    ├── GPU 字节预算
    └── 在途资源生命周期
```

建议资源标识至少包含：

```swift
struct ImageResourceKey: Hashable, Sendable {
    let sourceGeneration: UInt64
    let resourceID: UInt64
    let revision: UInt64
}
```

其中 `sourceGeneration` 可以使用现有绑定或恢复代次。若 `resourceID` 能保证全局唯一，也可以进一步简化。

需要区分：

- 图片资源变化。
- 图片 placement 变化。
- 行内图片附着和清除。
- Kitty Unicode placeholder 对应的虚拟 placement。
- GPU 纹理是否已上传。

不能依靠图片数量和 placement 数量判断失效。旧实现：

`ST/Apple/Metal/MetalTerminalRenderer.swift:520-526`

```swift
KittyCacheStamp(
    imagesCount: ...,
    placementsCount: ...,
    nextImageId: ...,
    nextPlacementId: ...
)
```

同 ID 替换图片或同 key 修改 placement 时，这些值可以完全不变。

对应写入证据：

- `ST/KittyGraphics.swift:1397-1414`：按 key 覆盖 placement。
- `ST/KittyGraphics.swift:1730-1744`：同 ID 替换 payload。
- `ST/KittyGraphics.swift:1746-1752`：仅访问资源也会更新 LRU tick。

访问计数变化不应造成视觉失效。

### 4.4 不建议把整个 `KittyGraphicsState` 传给 frame

看起来最省事的方式是跨线程共享一个字典值，利用 Swift COW 避免立即复制。

这个方法的隐藏成本是下一次解析线程写字典时可能触发整表复制，包括仅更新 LRU tick 的情况。

而且当前缓存规模很大：

- `ST/TerminalOptions.swift:61-62,76`：默认 Kitty 缓存 320 MiB。
- `ST/KittyGraphics.swift:145-147`：单图上限 400 MiB，缓存配置上限 4 GiB。

五个会话的默认缓存预算合计已经达到 1.56 GiB，虽然实际使用量取决于内容，渲染端仍然不能无界保留原始 payload、解码位图和 GPU 纹理。

建议：

- 解析端保留原有图片资源和语义的唯一权威状态。
- 行附着只引用不可变图片资源和裁剪区域，不生成每行一张新的像素位图。
- 帧只包含可见行及 overscan 所需的 placement 和资源引用。
- 虚拟 placement 需要可按图片 ID 查询的索引，避免每帧遍历全部图片。
- 图片解码、缩放、纹理上传、像素裁剪都放在渲染拷贝锁外。
- 若异步解码，等待期间有字节预算，完成时校验资源版本及绑定代次。

还有一个缺失契约是图片所需的 cell 尺寸。当前 `TerminalSize` 只有 `cols` 和 `rows`，见 `Packages/SSHMonKit/Sources/SSHMonCore/Connection/ConnectionDomainModels.swift:162-169`。

建议另设本地的 `TerminalCellMetrics` 值，通过解析队列与 resize 有序交给 guard，不需要修改 PTY 线上尺寸协议。需定义尚未安装度量时的确定性行为。

### 4.5 图片何时释放？

| 资源 | 所有者 | 释放条件 |
|---|---|---|
| Kitty 原始 payload | 引擎资源管理 | 协议删除、同 ID 替换、引擎预算淘汰、重置 |
| 行内图片引用 | BufferLine | 行裁掉、擦除、替换、重置 |
| 帧和场景引用 | 窗格 | 新快照不再引用、绑定销毁 |
| 解码中资源 | 资源准备层 | 完成、取消或代次失效 |
| GPU 纹理缓存 | Metal 资源层 | 不再需要、字节预算淘汰、设备重建 |
| 已提交 GPU 资源 | 在途提交记录 | 对应 command buffer 完成 |

特别要注意，图片离开当前视口并不等同于可以从引擎中删除，滚回历史仍需要使用。

反过来，行缓存长期持有图片 payload 也会阻止引擎淘汰生效。长期行缓存尽量仅保留资源标识。

恢复时必须切断旧图片引用：

`ST/Checkpoint/CheckpointMetadata.swift:309-310` 已经重置 Kitty state。但 renderer 侧还需要同步失效自己的场景和纹理索引，避免旧图片在新状态中复活。

### 4.6 是否能满足 0.5 ms？

已有数据来自 `docs/refactor/phase-2-evidence/p2-03-r1-bench.txt:29-33`。

| 指标 | P2-03 已有结果 |
|---|---:|
| 终端尺寸 | 120 × 40 |
| 输出 | 50 MiB |
| 拷贝次数 | 133 |
| 拷贝持锁 P99 | 0.06425 ms |
| 拷贝持锁最大值 | 0.072083 ms |
| 含等待 P99 | 1.5895 ms |

这个基准说明普通文本场景存在余量，**无法证明加入图片和颜色之后仍然达标**。

尤其 `ST/Concurrency/TerminalRenderSource.swift:29-44` 已经会在锁内处理变化行的字符簇与超链接。再加入大规模图片查找、ARC 析构、颜色数组转换，很容易扩大峰值。

另外，当前 Kitty 解析本身就包含同步解压和图片处理：

- `ST/KittyGraphics.swift:454-468`：Base64 解码与解压。
- `ST/KittyGraphics.swift:470-516`：裁剪、PNG 解码与像素缓冲。
- `ST/KittyGraphics.swift:1416-1426`：删除 placement 时可能遍历两个缓冲区。

这些可能影响解析端 2 ms 预算。P2-04 应单列图片解析压力测试，不能只测 `copyFrame`。

建议增加以下基准：

1. 大尺寸视口的全部行冷拷贝。
2. 每行包含大量组合字符和超链接。
3. 每帧仅执行 OSC 调色板变化。
4. 大量不可见图片，当前视口只有少量图片。
5. 同 ID 图片反复替换和删除。
6. 多窗格共享窗口线程，同时快速滚动和上传纹理。
7. 大图解析期间测解析持锁、主线程等待和渲染等待。

旧快照大资源的最后一次释放也应安排在锁外。现有恢复逻辑 `ST/Checkpoint/TerminalCheckpoint.swift:234-239` 已经有 `withExtendedLifetime(old)` 的范例。

#### 可直接替换 §5.2.1「帧补充数据」

> `TerminalRenderFrame` 包含不可变的 `TerminalFramePalette` 和 `TerminalFrameImages`。调色板包含值类型的 ANSI 256 色、前景、背景及光标颜色，具有独立版本。颜色安装、OSC 修改、重置与存档恢复必须更新相应快照，禁止跨线程共享可变 `Color` 对象。
>
> SwiftTerm 解析端负责 Kitty、Sixel、iTerm 行内图片的资源、占位、滚动及光标语义。图片资源采用不可变数据和稳定资源版本，placement 与资源内容分别记录变化。帧仅交接可见行和上下余量所需的 placement 与资源引用，包含 Kitty 虚拟 placement。禁止复制整个图片资源表或在渲染拷贝锁中解码、缩放、上传纹理、遍历全部历史图片。
>
> GPU 资源缓存按字节限制，图片同 ID 替换、删除、历史裁行、恢复、设备重建及绑定销毁均有明确失效规则。已提交帧使用的资源保留到对应 GPU 工作完成。图片和颜色变化即使不改变任何行，也必须使 `copyFrame` 返回 true。
>
> 图片布局所需的 cell 像素度量通过解析队列有序发布，与视觉呈现配置保持一致，不依赖视图树。

---

## 五、新旧共存：修改，采用有限共享

### 5.1 不建议完全独立重写，也不建议全面抽取

如果当前就把整个旧 `Apple/Metal` 改造成新旧共用的后端，很容易让新架构长期背负以下兼容需求：

- `MTKView`。
- `TerminalView`。
- `TerminalView.AppleImage`。
- 旧的双缓冲模式。
- 旧视图的行缓存签名。
- AppKit 颜色、字体和生命周期。
- 旧主线程调度及重试。

如果完全独立重写，栅格化、atlas、颜色和 shader 则出现两套实现，增加图形回归风险。

我的建议是以**依赖边界**决定是否共享。

### 5.2 建议复用清单

| 文件或能力 | P2-04 处理 | 原因 |
|---|---|---|
| `CoreTextGlyphRasterizer.swift` | 共享 | `:2-10` 已主要依赖 CoreGraphics、CoreText |
| `GlyphAtlas.swift` | 共享底层，修正失败语义 | 资源分配与视图无关 |
| `Shaders.metal` | 共享唯一源码 | 两端需要一致的图形行为 |
| `MetalPipelineLibrary.swift` | 共享 | `:61,73,87,99` 的 view 依赖实际主要为 pixel format |
| `MetalColorSpace.swift` | 共享纯颜色计算 | `:9-18,53-70` 的 AppKit 转换与缓存单独留在旧路径 |
| 程序化 glyph 几何算法 | 共享 | 保留像素对齐等已有逻辑 |
| `MetalAtlasAndTextureStore.swift` | 部分共享 | `:242,259-287` 的旧图片接口依赖视图和活 Terminal |
| `MetalGeometryAndCaching.swift` | 按类型选择 | 纯几何可以共享，旧视图缓存状态隔离 |
| `MetalRenderTypes.swift` | 仅共享稳定 GPU 数据布局 | `:58-78` 已包含具体 GPU 资源和旧行结构 |
| `MetalRowBuilder*.swift` | 留旧，新写 | `MetalRowBuilder.swift:31,111-154` 深度依赖 TerminalView |
| `MetalCursorAndOverlayBuilder.swift` | 留旧，新写 | 依赖活视图与 buffer |
| `MetalTerminalRenderer*.swift` | 留旧，新写 | 整个调度和状态所有权已经变化 |

### 5.3 推荐目录

```text
Apple/
├── Metal/                       旧 renderer，P2-05 删除其上层
│   ├── MetalTerminalRenderer.swift
│   ├── MetalRowBuilder.swift
│   └── ...
│
└── Rendering/
    ├── Model/
    │   ├── TerminalRowModel.swift
    │   ├── TerminalRowCache.swift
    │   └── TerminalRenderScene.swift
    ├── GPU/
    │   ├── GlyphAtlas.swift
    │   ├── CoreTextGlyphRasterizer.swift
    │   ├── MetalPipelineLibrary.swift
    │   └── Shaders.metal
    ├── Metal/
    │   ├── TerminalMetalRenderer.swift
    │   └── TerminalTextureStore.swift
    └── Scheduling/
        ├── TerminalRenderSurface.swift
        ├── TerminalWindowRenderThread.swift
        └── TerminalFrameScheduler.swift
```

这个目录是职责示意，实际移动文件可以减少到必要范围。

关键是依赖方向：

```text
旧 renderer ──► 共享 GPU 底层 ◄── 新 renderer
```

不允许共享层反向 import 或引用旧 renderer 的类型。

另外，建议直接给新类型使用稳定的最终名称，例如 `TerminalMetalRenderer`。旧类型是 `MetalTerminalRenderer`，两者可以共存。如果 Claude 要求最终统一使用原名，再使用内部命名空间。

单纯为了 P2-05 改一次名字而引入临时命名空间，收益有限。

### 5.4 一个必须提前修复的底层问题

`ST/Apple/Metal/GlyphAtlas.swift:190-207` 中 reset 的逻辑，在新 texture 分配失败时会覆盖原 texture。

这与注释中保护在途 GPU command buffer 的目标存在冲突。若旧 texture 仍被 GPU 使用，回退分支会破坏正在绘制的内容。

共享之前应规定：

> atlas 无法安全分配新资源时，本轮资源准备失败，保留原有 generation 和仍在使用的资源，交给 Surface 重试。禁止覆盖仍可能被 GPU 引用的纹理。

若单帧需要的字形集合超过单 atlas 容量，也要有确定性处理，避免不断 reset → 重建 → reset 的活锁。可以采用按页分配、批次绘制或有界的资源准备失败机制。

#### 可直接替换执行卡第 16 行及命名规则

> P2-04 只抽取具有独立稳定接口的图形底层，包括 CoreText 栅格化、atlas 分配、纯颜色计算、程序化字形几何、shader 与 pipeline 构建。新旧调用方共用这一份实现。共享层不得依赖 `TerminalView`、`MTKView`、活 `Terminal`、AppKit/UIKit 视图对象或旧 renderer 的缓存与调度类型。
>
> 旧行构建、旧图片适配、视图 overlay、旧 renderer 与 scheduler 保持隔离，由 P2-05 删除。禁止为了兼容旧实现给新 RowModel、场景或 Surface 加分支。任务结果附永久保留文件和 P2-05 可删除文件的逐项清单，并验证新实现没有对待删除类型的依赖。

---

## 六、Shader 构建期编译：替换原方案

这部分需要修正我上次讨论时给出的保守判断。当前工具链已经具备更简单的方案。

### 6.1 当前工作区的情况

`Packages/SwiftTerm/Package.swift:1,8,14-16,24`：

```swift
// swift-tools-version: 5.9

platforms: [.macOS(.v13), .iOS(.v17)]

exclude: [
    "UPSTREAM.md",
    "Sources/SwiftTerm/Apple/Metal/Shaders.metal",
    "Tests"
]

resources: [
    .copy("Resources/Shaders.metal.txt"),
    .copy("LICENSE")
]
```

当前明确排除了 `.metal`，只复制 `.txt`。

旧 pipeline 在 `ST/Apple/Metal/MetalPipelineLibrary.swift:110-138` 中优先调用：

```swift
device.makeLibrary(source: source, options: nil)
```

相应测试 `STTests/TerminalRenderingAndMetalTests.swift:236-245` 只验证两份源码字节一致。

因此现有方案不能满足这次构建期编译要求。

### 6.2 SwiftPM 和 Xcode 的实际差异

SwiftPM 6.4 已经将 Swift Build 设为默认构建系统。在 Apple 平台，该构建系统采用与 Xcode 一致的 Metal、资源目录和 storyboard 处理规则。依据见 [SwiftPM 6.4 官方发行说明](https://docs.swift.org/latest/documentation/packagemanagerdocs/6.4/)。

仓库已有工具链证据：

- `docs/refactor/phase-2-evidence/p2-03-r1-strict.txt:1`：Apple Swift 6.4.2。
- `docs/refactor/phase-2-evidence/p2-03-r1-bench.txt:47`：`--build-system native` 已弃用。
- `scripts/test-all.sh:145-149`：SwiftTerm 默认使用正常 `swift test`，SSHMonKit 目前显式使用 native。

| 构建路径 | 建议 |
|---|---|
| Xcode App 引用 SwiftTerm | 使用包的 Metal 资源编译 |
| Swift 6.4 默认 `swift build` | 使用 Swift Build，验证生成的库 |
| Swift 6.4 默认 `swift test` | 同上，并实际加载 pipeline |
| `--build-system native` | 不作为 Metal 集成验收路径 |
| 老工具链 | 如确实要求支持，再引入显式预编译方案 |

**执行卡第 62 行的 Release 基准显式指定了 `--build-system native`，同时又包含 GPU 集成测试，应修改。**

### 6.3 推荐方案

直接把唯一的 Metal 源文件声明为处理资源：

```swift
resources: [
    .process("Sources/SwiftTerm/Apple/Metal/Shaders.metal"),
    .copy("LICENSE")
]
```

从 exclude 中移除它，删除 `Resources/Shaders.metal.txt`。

加载：

```swift
let library = try device.makeDefaultLibrary(
    bundle: Bundle.module
)
```

加载后验证全部 shader function 和 pipeline 创建。Apple 官方提供了针对指定 bundle 的 [makeDefaultLibrary(bundle:)](https://developer.apple.com/documentation/metal/mtldevice/makedefaultlibrary%28bundle%3A%29)，无需遍历主 bundle 和其他候选 bundle。

将原来的双文件一致性测试替换成：

1. SwiftTerm 自己的资源 bundle 能加载 library。
2. 需要的 shader function 全部存在。
3. 所有 pipeline 能够创建。
4. Release 模式能通过同样的验证。
5. macOS、iOS Simulator 和 iOS Device 构建分别验证目标产物。
6. 新旧 renderer 均只通过该加载入口取得 shader。

不建议现在就写自定义 SwiftPM build plugin，也不建议提交一份跨平台通用的预编译 `.metallib`。

如果实际验证发现某个必须支持的构建后端无法编译，再使用显式的、按目标 SDK 区分的 Metal 工具链编译步骤。Apple 提供了[命令行预编译方案](https://developer.apple.com/documentation/metal/building-a-shader-library-by-precompiling-source-files)。

### 6.4 两个容易漏掉的构建问题

**最低版本的语法。**

当前 `swift-tools-version` 为 5.9，本机 PackageDescription 的 `arm64-apple-macos.swiftinterface:566-567` 表明 `.macOS(.v15)` 常量要求 PackageDescription 6.0。

可以暂时使用：

```swift
platforms: [.macOS("15.0"), .iOS(.v17)]
```

或者显式升级 tools version 到 6.0，同时保持旧 UI 目标原有语言模式。

**Swift 6 严格并发的验证范围。**

`Package.swift:24` 仍为 Swift 5 语言模式。现有 P2-03 也采用独立严格检查，见 `docs/refactor/cards/P2-03.result.md:40,119`。

本卡普通 `swift test` 通过不能直接证明新渲染代码通过 Swift 6 严格并发。需要单独的严格检查命令和证据，不能顺带要求整套旧 UI 在本卡完成迁移。

#### 可直接替换契约第 372 行、执行卡第 21/62 行

> SwiftTerm 保留唯一 Metal 源码，由 SwiftPM 的 Swift Build 和 Xcode 在目标平台构建期生成 shader library，并通过 `device.makeDefaultLibrary(bundle: Bundle.module)` 加载。删除 `Resources/Shaders.metal.txt`、运行时源码编译和候选 bundle 搜索。原双文件一致性测试改为真实 library、shader function 与 pipeline 创建测试。
>
> P2-04 以 Swift 6.4 默认构建系统作为 SwiftTerm GPU 构建和验收路径。Release GPU 集成测试不得显式切换至旧 native 后端。若某必要构建路径无法处理 Metal 资源，采用按 SDK 区分的显式构建期编译，禁止运行时源码回退。分别提供 macOS、iOS Simulator 和 iOS Device 的构建产物验证证据。

这项建议有官方工具链依据，但本次只读审查没有实际修改 manifest 并构建验证，因此建议主 agent 在 swarm 开始前先完成一个最小 shader 构建验证。

---

## 七、swarm 拆分：修改

原来的 A/B/C 按大职责拆分合理，具体文件归属和开始顺序需要调整。

### 7.1 当前拆分会遇到的冲突

| 冲突 | 代码或卡片证据 |
|---|---|
| A 需要修改视口写事务，白名单只允许修改高亮类型 | 执行卡 `:30`，`TerminalViewport.swift:140-191` |
| A 需要处理图片 delegate，文件不在白名单 | 执行卡 `:30,35`，`TerminalEventCollector.swift:5-57` |
| A 需要处理颜色版本、图片资源变动和清屏元数据，相关引擎文件受限 | 执行卡 `:35`，`Terminal.swift:389-392,774-790` |
| B 获得整个 `Apple/Metal/*`，C 却承担 Metal 编码 | 执行卡 `:31-32` |
| C 依赖 A 的唤醒 API，又依赖 B 的完整输出类型 | 执行卡 `:26-32` |
| 主 agent 修改资源声明，B 修改 shader 和旧加载器，容易出现构建中断 | 执行卡 `:31-33` |
| P2-02b-1b 也会修改 SwiftTerm guard 附近代码 | `P2-02b1b-codex.md:9,31-34` |

还有一处文件范围遗漏。执行卡第 31 行的 `ProceduralGlyph*Renderer.swift` 不能覆盖 `ST/Apple/ProceduralGlyphCanvas.swift`，而该文件 `:9-23` 就存在 UIKit、AppKit 和 `TTColor` 入口。

### 7.2 推荐阶段 0，由主 agent 完成

swarm 开始前，先冻结以下内容：

1. `TerminalRenderSource` 绑定签名和 `TerminalRenderBinding` 生命周期。
2. 失效原因集合及线程安全消费语义。
3. `TerminalFramePalette`、图片资源 key、placement、输入锚点及清屏元数据。
4. `TerminalPresentationState` 和 `TerminalRenderScene` 的字段、坐标系与单位。
5. RowModel 的输入输出。
6. GPU 实例布局、资源准备和提交结果的接口。
7. surface 生命周期和完成回调的代次规则。
8. `Package.swift` 最低版本、单一 shader 资源声明及最小构建验证。
9. 测试替身和固定输入样例。

这里不需要为每个类型都建立 protocol。跨任务边界优先使用简单 struct、enum 和具体函数签名。只有时钟、display link、GPU 提交等确实需要替换测试的边界使用协议。

### 7.3 调整后的文件归属

| Agent | 职责 | 独占文件 |
|---|---|---|
| **主 agent** | 冻结接口、shader 构建、资源加载、测试宿主、集成与验收 | `Package.swift`、共享接口文件、`Shaders.metal`、`MetalPipelineLibrary.swift`、原 shader 测试、集成测试、证据 |
| **A** | guard 写事务、失效注册、快照、颜色和图片解析端 | `Concurrency/TerminalRenderSource.swift`、`TerminalStateGuard.swift`、`TerminalViewport.swift`、`TerminalEventCollector.swift`、新增 frame/resource 文件，以及必要的 `Terminal.swift`、`KittyGraphics.swift` 小范围写入钩子 |
| **B** | 行排字、缓存、逻辑场景、光标和 IME、程序化几何 | 新 `Rendering/Model/**`，程序化字形文件及 `ProceduralGlyphCanvas.swift`，纯颜色与排字辅助文件 |
| **C** | 渲染线程、调度、surface、Metal 资源准备、编码和恢复 | 新 `Rendering/Scheduling/**`、`Rendering/Metal/**`，`GlyphAtlas.swift`、`CoreTextGlyphRasterizer.swift`、atlas/texture 相关底层 |

如果希望尽量平衡 B/C 的工作量，CoreText 栅格器可分给 B，但 `GlyphAtlas` 的资源生命周期、GPU generation 和提交必须由同一方维护。

旧 renderer 的接线建议由主 agent 独占。B/C 提供抽取后的底层接口，主 agent 改动旧调用处，可以杜绝多人同时编辑旧的 697 行 renderer。

### 7.4 并行方法

```text
主 agent    冻结共享类型 + shader 构建验证
               │
      ┌────────┼────────┐
      ▼        ▼        ▼
A 真实 guard  B 固定帧   C 固定场景+假 GPU
  快照测试     行模型测试   调度与恢复测试
      │        │        │
      └────────┼────────┘
               ▼
主 agent    真实 feed → frame → scene → Metal
```

A 不依赖 B/C。

B 可以使用固定 `TerminalRenderFrame` 和 presentation 输入，不等 A。

C 可以使用固定 scene 和注入的 GPU backend，不等 B。

最后真实集成由主 agent 验收，严格保留执行卡第 45 行的要求。

如果图片解析语义工作量过大，我更倾向将其拆成同一 P2-04 下的独立前置里程碑，先验收图片确实进入 frame，再验收最终 Metal 图片显示。不要把图片问题拖到 P2-05 的生产迁移阶段。

#### 可直接替换执行卡「并行注意」

> 主 agent 在 swarm 启动前冻结所有跨任务值类型、失效绑定、场景输入输出、资源版本和 GPU 完成语义，完成单一 shader 构建与加载验证。共享接口文件由主 agent 独占。A 负责终端状态与帧发布，B 负责平台无关场景构建，C 负责 GPU 资源与窗口调度。
>
> A、B、C 分别通过真实 guard、固定帧、固定场景与可注入后端独立测试。任一子任务不得以等待另一子任务具体实现作为开始条件。主 agent 独占旧调用方迁移及集成测试。取消 `Apple/Metal/*` 整目录归属，按文件清单明确唯一编辑人。
>
> P2-02b-1b 的 `resetParserState`、`selectionSnapshot` 优先放入独立扩展文件。共享 guard 文件如已被其他卡占用，先完成文件归属协调。

---

## 八、其他必须补充的设计问题

### 8.1 非 DEC 分段清屏保护缺失输入：修改，阻断

这是除了图片以外，当前执行卡最可能导致返工的遗漏。

契约第 369 行要求继承旧 scheduler 的 destructive erase 保护，但 renderer 当前完全拿不到该信息。

旧实现：

- `ST/Terminal.swift:356,389-392`：`pendingDestructiveErase` 是一个可消费的 Bool。
- `ST/Apple/TerminalDisplayScheduler.swift:249-251`：调用 `consumePendingDestructiveErase()`。
- `ST/Apple/TerminalDisplayScheduler.swift:257-260`：读取最近输入时间。
- `ST/Apple/TerminalDisplayScheduler.swift:284-308`：根据更新范围和近期输入决定立即刷新或延迟。
- `ST/Apple/TerminalDisplayScheduler.swift:113-117`：普通保护窗口为 7.5/16.67 ms，交互窗口为 2/5 ms。

新 renderer 不允许回读 Terminal，而 `TerminalRenderFrame` 没有上述字段。

另外，不能让多个渲染消费者各自消费一个全局 Bool。

建议 guard 在解析事务结束时消费一次旧 erase 信号，转换成单调递增的标记，并发布足够的合并提示。每个渲染消费者自行记录上次处理的标记。

最小方案可以包含：

```swift
struct TerminalFrameUpdateHint {
    let eraseRevision: UInt64
    let synchronizedRevision: UInt64
    let lastMutationTime: ContinuousClock.Instant
}
```

近期用户输入可以通过 Surface 的本地交互事件传入。若保留旧调度算法依赖的更新范围，也要给出明确定义，不能直接用 `dirtyLines` 替代。

建议先以旧参数作为基准，冻结最大等待时间和用户可见行为。持续反复清屏不能无限延期，单独执行 `clear` 后没有新输出也必须按期限显示清屏结果。

**替换文字：**

> guard 在解析事务发布时将 destructive erase 转换为可供多个渲染消费者独立观察的单调标记，并提供合并保护需要的时间与更新提示。调度器保留最近可呈现场景，对非 DEC 分段清屏执行有上限的合并等待；完整 DEC 提交不再额外等待。单独清屏且无后续输出必须在最大窗口后呈现。不得由 renderer 消费活 Terminal 的一次性标志。

### 8.2 `CAMetalDisplayLink` 的 drawable 语义：修改

执行卡第 22 行写“取不到 drawable”。这个概念来自旧 `MTKView` 路径。

新 API 的 `CAMetalDisplayLink.Update.drawable` 是非可选值。本机 SDK `CAMetalDisplayLink.h:19-25` 也确认了这一点。

Apple 的 [CAMetalDisplayLink 回调文档](https://developer.apple.com/documentation/quartzcore/cametaldisplaylinkdelegate/metaldisplaylink%28_%3Aneedsupdate%3A%29) 明确要求使用 update 中的 drawable，并在目标截止时间前请求呈现。

因此：

- 不要在 `needsUpdate` 中额外调用 `layer.nextDrawable()`。
- 不缓存上一帧的 drawable 以便重试。
- 不假设每个期望的时间点都会收到回调。
- 截止时间已经错过时允许丢弃当前绘制机会，保留最新场景。
- 用 GPU 后端测试替身模拟资源不可用、提交失败和表面不可用。

**替换文字：**

> 屏幕渲染只使用 `CAMetalDisplayLink.Update.drawable`。绘制机会缺失、表面暂不可用、GPU 背压、命令缓冲区或编码器创建失败时，保留最新待呈现场景，等待下一次有效绘制机会。不得跨帧持有 drawable 用于重试，不得重复向 layer 申请 drawable。

### 8.3 “Metal 不失败”应改为可验证的恢复保证：修改

保持用户要求的 Metal-only，删除 CoreGraphics fallback。

但要区分：

| 故障 | 建议行为 |
|---|---|
| GPU 在途帧已满 | 不等待，保留最新场景，completion 唤醒 |
| 临时资源分配失败 | 有界退避，不进入高频空转 |
| command buffer 异步失败 | 检查完成状态，重新标记待呈现 |
| layer 隐藏或尺寸为零 | 挂起，恢复可见时主动重绘 |
| 设备失效 | 失效 GPU 代次，重建相关资源 |
| shader 缺失或 ABI 错误 | 构建和集成验收失败，禁止以无限重试掩盖 |

设备移除通知还存在平台差异。本机 SDK `Metal.framework/Headers/MTLDevice.h:155-174` 中，设备通知对 iOS 不可用，并标注不适用于 Apple Silicon。Apple 的 [MTLCopyAllDevicesWithObserver 文档](https://developer.apple.com/documentation/metal/mtlcopyalldeviceswithobserver) 也已标为弃用。

因此跨平台核心应有统一的 GPU 资源失效入口，设备通知只作为适用 macOS 环境的触发方式。无需让 iOS 实现一个不存在的通知入口。

旧代码 `ST/Apple/Metal/MetalTerminalRenderer.swift:428-437` 中的 completion 只释放 semaphore 和触发待绘制请求，尚未处理异步错误状态。

另外，应区分三个时刻：

- command buffer 已提交。
- GPU 已完成。
- drawable 已实际呈现。

Apple 的 [presentedTime 文档](https://developer.apple.com/documentation/metal/mtldrawable/presentedtime) 明确指出，未呈现或被丢弃的帧可以返回 `0`。

不能仅以调用 `commit()` 或收到 completion 作为上屏证据。

**替换文字：**

> 只使用 Metal。临时 GPU 或 surface 故障不得丢失最新待呈现场景，恢复后无需新的终端输出即可重绘。完成回调携带 surface 和设备代次，旧回调只释放自身资源，不得覆盖新状态。持续失败执行有上限的退避并记录诊断，禁止 120 Hz 空转。设备变化通过统一资源失效入口处理，按平台能力接入系统通知。
>
> 提交、GPU 完成和实际呈现分别记录。实际呈现测试使用 `addPresentedHandler` 和非零 `presentedTime`，并关联场景序号。

### 8.4 搜索当前命中的来源尚未定义：修改

当前：

`ST/Concurrency/TerminalViewport.swift:28`

```swift
public typealias TerminalHighlightRange = TerminalSelectionRange
```

`ST/Concurrency/TerminalViewport.swift:185-191` 的发布接口只有 ranges。

契约 §3：

- `P2-00-interface.md:236-244` 的 `TerminalSearchQuery` 没有当前命中。
- `TerminalSearchSummary` 只包含总数和截断标志。

如果直接把 `TerminalHighlightRange` 改为新结构，不仅要改现有测试，还会影响未来 Core。

推荐保留现有 range 和索引结构，在 `TerminalViewport.Overlay` 中增加一个可选的 `currentMatch`，同样使用稳定历史坐标。

```swift
public func setSearchHighlights(
    _ ranges: [TerminalHighlightRange],
    current: TerminalHighlightRange? = nil
)
```

帧中可以相应增加：

```swift
var currentSearchHighlight: TerminalHighlightRange?
```

这样不会破坏普通命中的索引、裁行和选择规则。

未来需要上下一个命中时，只修改 current，不要每次重建全部一万条命中的区间树。旧 `TerminalHighlightIndex` 已经在锁外构建，见 `TerminalViewport.swift:88-110`，值得保留。

还建议明确上下各一行余量是否需要高亮。目前 `TerminalRenderSource.swift:119-130` 拷贝包含余量，但高亮查询只查 `top..<bottom`。平滑滚动时刚露出的下一行可能缺失高亮。

**替换文字：**

> 保留现有搜索 range 和区间索引，另行维护可选的当前命中范围。普通命中与当前命中均采用可随历史裁行正确平移的坐标，帧只输出与实际绘制行范围相交的部分，包括平滑滚动余量。切换当前命中不得重建全部搜索索引。Core 的命中导航接口由后续接口卡统一补定。

### 8.5 每窗口一个线程需要窗格间公平性验收：保持架构，补测试

每窗格一个 display link、每窗口一个 RunLoop 是合理的，建议继续保持。

但是同一个窗口三个 pane 共用渲染线程时，一个窗格的大图解码、atlas 扩容或 GPU semaphore 等待可以拖慢其余窗格。

旧 `ST/Apple/Metal/MetalTerminalRenderer.swift:372-379` 在 resize 时最多可能等 16 ms。这个行为不能迁移过去。

应明确：

- 窗口渲染线程禁止同步等待 GPU。
- 不允许一个窗格连续排空所有积压任务才处理其他窗格。
- 每个窗格仅保留最新待提交状态。
- 昂贵图片解码不得阻塞整个窗口的渲染调度。
- 资源缓存可以按窗口和设备共享，行模型和场景状态按窗格隔离。

**替换文字：**

> 增加同窗口三窗格公平性测试。窗格 A 持续大量输出并触发 atlas 扩容，窗格 B 持续滚动，窗格 C 闪烁或接收键盘回显。注入 A 的 GPU 背压和图片资源延迟，验证 B/C 仍能持续取得绘制机会，窗口渲染线程不等待任何一个窗格的 GPU 完成。

### 8.6 验收证据需要补两个细节：修改

**第一，锁耗时测量。**

当前 `onLock` 只标记获得锁的时间。`STTests/TerminalFeedBenchmarkTests.swift:16-23` 以函数返回时刻近似持锁结束。

如果将来 `copyFrame` 增加锁外整理和延迟释放，这个测量会把锁外工作也算作持锁。

建议 benchmark-only 增加锁内结束时间记录，区分：

```text
等待锁     = acquired - begin
实际持锁   = beforeUnlock - acquired
锁外整理   = returned - beforeUnlock
CPU 帧耗时 = submitted - begin
呈现延迟   = presentedTime - begin
```

**第二，两端像素 golden。**

macOS 与 iOS 的系统字体、emoji、字体 fallback 和栅格结果可能不同。强制所有像素逐字节一致会制造大量不稳定测试。

建议分层验收：

- 固定字体与确定性输入下，比较行布局、glyph 位置、颜色、图片顺序及实例。
- 程序化几何和纯色区域可以严格比较。
- 系统字体、CJK、emoji 使用各平台 golden 和预先定义的容差。
- Metal 离屏截图必须使用与屏幕相同的 scene 和编码路径，允许不同的目标纹理与异步读回。

---

## 九、建议 Claude 在派卡前冻结的最终架构

```text
TerminalSessionCore
    │
    └── TerminalRenderSource
            ├── bind(to:)
            └── copyFrame(into:)
                    │
                    ▼
          TerminalRenderSurface
            按窗格持有
            ├── Invalidation
            ├── RenderFrame
            ├── PresentationState
            ├── RowModel / RowCache
            ├── RenderScene
            └── Pending Presentation
                    │
                    ▼
          TerminalWindowRenderThread
            每窗口唯一
            ├── RunLoop
            ├── FrameScheduler
            ├── 每窗格 CAMetalDisplayLink
            └── 可共享的 GPU 资源
                    │
                    ▼
          TerminalMetalRenderer
            ├── 资源准备
            ├── 编码
            └── 屏幕呈现 / 离屏截图
```

最重要的长期维护原则是明确每种状态只有一个所有者。

| 状态 | 唯一所有者 |
|---|---|
| 终端内容、光标、模式、调色板、图片语义 | Terminal / guard |
| 视口位置、选择、搜索命中 | guard |
| 字体配置、焦点、IME、手势子行偏移 | 平台视图，以不可变值发布 |
| 待处理渲染请求 | 每窗格 Invalidation |
| 最近完整内容与待呈现场景 | 每窗格 Surface |
| 排字和行缓存 | RowModel |
| display link、闪烁及调度时钟 | 窗口渲染线程 |
| atlas、纹理、GPU 在途资源 | Metal 资源与提交层 |

**我的最终建议是先修改五处，再派发 P2-04。**

1. 唤醒入口移到 `TerminalRenderSource`，由窗格统一合并失效请求。
2. 将 RowModel 的输出冻结为可复用不可变场景，统一由 Surface 管理呈现状态。
3. 补全图片解析生产端、颜色版本及非 DEC 清屏提示，开放必要的文件白名单。
4. 采用 Swift 6.4 默认 Swift Build 的单一 Metal 源码构建方案，先完成最小实际验证。
5. 调整 swarm 的 GPU 文件归属和接口先行范围，让 A/B/C 都能够独立编译和测试。

其余已经裁定的三线程、Metal-only、最低系统版本、独立宿主验收和 P2-05/P2-06 删除边界均可以保持。

这样 P2-05 的主要工作会真正收敛为 **接入 Core、适配平台交互、删除旧实现**，无需再次设计渲染内核。