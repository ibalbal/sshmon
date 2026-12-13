# P2-04 共享渲染审阅

**结论：赞成 Claude 的切法。P2-04 可以立即与 P2-11 返工、P2-02b-1a 并行，建议将其明确为「共享渲染内核与独立验收」卡。** macOS 生产接线及旧渲染删除归 P2-05，iOS 对应工作归 P2-06，最后一个旧调用方迁移后统一删除 `guardedParser`。

但有两个前提：

1. Claude 需要同步修订任务归属和依赖。现有 `TASKS.md:119-121` 明确要求 P2-04 完成 macOS 接线与删除，执行代理不能自行缩减。
2. 先补定**暂停后的渲染唤醒机制**和**帧中缺失的渲染数据**。否则即使新 Metal 渲染器独立测试通过，接入 Core 时仍可能需要返工。

以下基于当前工作区 `HEAD 6d40fb8` 及现有未提交代码，只读审阅。未修改文件，未运行构建或测试。

引用路径简写：

- `ST/` = `Packages/SwiftTerm/Sources/SwiftTerm/`
- `STTests/` = `Packages/SwiftTerm/Tests/SwiftTermTests/`
- `Mac/` = `App/macOS/`
- `iApp/` = `App/iOS/`
- `契约` = `docs/refactor/cards/P2-00-interface.md`

---

## 一、现状表

先纠正一个目录归属。**`MobileTerminalRowShaper`、`MobileProceduralGlyphRenderer`、`MobileTerminalView*` 全部已经在 SwiftTerm 包内**，位于 `ST/iOS/`。App iOS 持有视图和会话控制器，负责数据投递、平台交互和业务状态。

### 1.1 两端实际实现

| 环节 | macOS | iOS | 与契约 §5.2 的差距 |
|---|---|---|---|
| 终端所有权 | `TerminalView` 自建 `Terminal(delegate:self)` 和选择服务。`ST/Apple/AppleTerminalView.swift:220-239` | `UIView` 自建 Terminal、RowShaper，scrollback 固定 5,000。`ST/iOS/MobileTerminalView.swift:10-12,190-203` | 两端均由视图持有活引擎，尚未转交 Core |
| 排字 | `buildAttributedString` 分割属性、连字、程序化符号，再经 CoreText 排字。`ST/Apple/AppleTerminalView.swift:747-922`、`ST/Apple/Metal/MetalRowBuilder.swift:64-79,192-218` | 独立 CTLine/CTRun 排字，按终端列定位，明确 `.ligature: 0`。`ST/iOS/MobileTerminalRowShaper.swift:263-300,421` | 两套排字，连字行为不同，都依赖活 Terminal |
| 行缓存 | CG 有独立缓存；Metal 用 `cacheIdentity`、`renderVersion`、`RowVisualState` 和全局签名。超过 256 行后按最近四帧过滤。`AppleTerminalView.swift:1648-1693`、`MetalTerminalRenderer.swift:527-555,580-607,690-694` | 640 行缓存，按 identity、version、列数、palette/geometry epoch 判断命中，超限排序淘汰。`MobileTerminalRowShaper.swift:77-78,193-233` | 没有共享的、有明确容量约束的 `identity + 外观版本` LRU |
| 字形和绘制 | Metal 使用灰度/彩色 atlas、GPU 实例及行缓冲；另保留 CGContext 绘制。`MetalRowBuilder.swift:64-108`、`MetalTerminalRenderer+Encoding.swift:6-86`、`AppleTerminalView.swift:2079-2126` | `draw(_:)` 填充背景，遍历相交可见行，画高亮、字形、光标、IME 与滚动条。`MobileTerminalView.swift:388-453` | iOS 目前没有 Metal 终端绘制 |
| 程序化字形 | 已有 Box、Block、Powerline、Braille 等公共几何实现，Metal 经位图上传 atlas。`ST/Apple/Metal/MetalAtlasAndTextureStore.swift:130-211` | 独立 UIKit 坐标系实现。`ST/iOS/MobileProceduralGlyphRenderer.swift:5-45`、`MobileTerminalRowShaper+Drawing.swift:51-71` | 可以复用几何算法，必须统一颜色、坐标和栅格化入口 |
| Metal 宿主 | 每个视图按需安装 `MTKView`，renderer 实现 `MTKViewDelegate`。`ST/Mac/MacTerminalView.swift:481-490,511-557`、`MetalTerminalRenderer.swift:92-105` | UIKit `UIView` 的 CGContext | 缺少每窗格 `CAMetalLayer` 与窗口级渲染线程 |
| 帧调度 | 两条主线程 CADisplayLink 路径，分别做输出合并与 Metal 呈现。`ST/Apple/TerminalDisplayScheduler.swift:28-42,66-87`、`MetalTerminalRenderer.swift:22-73` | 主线程 CADisplayLink 只驱动惯性滚动和选区边缘滚动，绘制由 `setNeedsDisplay()` 触发。`MobileTerminalView+ScrollPhysics.swift:57-99` | 均没有渲染线程上的 `CAMetalDisplayLink` |
| DEC 2026 | 旧引擎快照、调度器门控、主线程超时。`ST/Terminal.swift:5901-5954`、`ST/Mac/MacTerminalView.swift:1027-1033` | `feed` 检查同步输出状态，delegate 负责结束后刷新。`MobileTerminalView.swift:313-323`、`MobileTerminalView+Delegate.swift:10-23` | 生产路径仍使用旧机制，尚未消费 P2-03 的拷贝端门控 |
| 滚动 | 像素偏移加直接修改 `yDisp/userScrolling`。`MacTerminalView.swift:333-385` | 手势物理直接修改缓冲区和用户滚动状态，feed 前后另行保存、恢复 `yDisp`。`MobileTerminalView+ScrollPhysics.swift:43-65`、`MobileTerminalView.swift:296-307` | 未接入 guard 的统一视口接口 |

### 1.2 数据实际如何进入终端

#### macOS 远端

```text
AirTTYTerminalAttachment.events
  → @MainActor TerminalConnectionDriver.render
  → SSHTerminalSession.receiveAttachedOutput
  → SSHShellView.receiveInProcessOutput
  → SSHShellView.dataReceived
  → LocalProcessTerminalView.dataReceived
  → TerminalView.feed
  → Terminal.feed
  → queuePendingDisplay
```

对应代码：

- `Mac/Terminal/Session/TerminalConnectionDriver.swift:5,53-67,111-112`
- `Mac/Terminal/Session/SSHTerminalSession+OutputAndActivity.swift:256-270`
- `Mac/Terminal/TerminalView/SSHShellView.swift:9,89-92,381-398`
- `ST/Mac/MacLocalTerminalView.swift:204-206`
- `ST/Apple/AppleTerminalView.swift:2986-3019`

**当前远端 attachment 的这条路径上，没有看到经过 `TerminalOutputCoalescer`。** 这与阶段 0 基线报告中旧 SSH 路径的描述已经不同，写卡时应以当前代码为准。

`receiveAttachedOutput` 还依赖 OSC 133 在本次同步 `feed` 内回调来判断 shell 启动完成。这也是直接改成异步解析会影响业务行为的具体例子。

#### macOS 本机

`Mac/Workbench/LocalPTYSession.swift:283-313` 中，PTY 的 `onData` 通过 `Task { @MainActor ... }` 调用 `receiveInProcessOutput`，随后进入同一条视图 feed 路径。

本机另有启动失败、重启、清屏、退出提示等直接 `feed(text:)` 调用，见同文件 `102-144,327`。

#### iOS

```text
Task.detached
  → AirTTYTerminalAttachment.events
  → TerminalOutputCoalescer.enqueue
  → deliveryQueue: .main
  → MainActor.assumeIsolated
  → MobileTerminalView.feed
  → Terminal.feed
  → setNeedsDisplay
  → UIKit draw(_:)
```

- `iApp/MobileTerminalSessionController.swift:129-134,185-222`
- `ST/iOS/MobileTerminalView.swift:296-323,388-453`
- `iApp/Terminal/TerminalRepresentable.swift:5-18,28-46`

这里已有后台消费 attachment 的任务和输出合并器，但**解析、排字、绘制仍在主线程**。此外，App 的活动判断直接访问 `terminalView.terminal`，见 `iApp/MobileTerminalSessionController+BridgeAndPreview.swift:195,274`。

### 1.3 macOS 的 Metal 实现值得复用什么

`ST/Apple/Metal/` 下现有 Swift 文件几乎全部受 `#if os(macOS)` 限制，`AppleTerminalView.swift:8` 本身也有外层 macOS 编译条件。

| 文件 | 现有实现价值 | 共享化处理 |
|---|---|---|
| `CoreTextGlyphRasterizer.swift:1-40` | CTFont 字形栅格化 | 优先直接共享 |
| `GlyphAtlas.swift:43-105,163-217` | 纹理分配、增长、generation、重置 | 优先共享，保留 GPU 在途资源保护 |
| `MetalGeometryAndCaching.swift:75-240` | 字体度量、CoreText 排字、UTF-16 映射 | 抽出纯排字与度量，去掉平台视图依赖 |
| `MetalRenderTypes.swift:43-152` | GPU 实例、行数据、缓冲结构 | 复用纯数据结构，剥离旧行状态 |
| `MetalPipelineLibrary.swift:19-39,61-99` | Shader pipeline | 将 `MTKView` 参数改为明确的 pixel format 等配置 |
| `MetalColorSpace.swift:9-24` | 色彩空间转换、颜色缓存 | 分离 `NSColor/TTColor` 和纯颜色运算 |
| `MetalAtlasAndTextureStore.swift:130-211,242,343-349` | 程序化字形、图片纹理 | 分离共享 atlas 和依赖 `TerminalView.AppleImage` 的部分 |
| `MetalRowBuilder.swift:64,192-218` | 行实例生成 | 改为 `TerminalRenderFrame` 输入 |
| `MetalCursorAndOverlayBuilder.swift:27-42,89-108,137-180` | 光标、IME | 改为帧值和不可变平台输入 |
| `MetalTerminalRenderer.swift:359-456,482-555` | 编码、在途控制、恢复逻辑 | 重做宿主、调度与数据源边界 |

当前 Metal 的 GPU 执行当然在 GPU 上，但 CPU 侧的行构建、排字、命令编码与提交由主线程驱动。甚至在 live resize 时允许等待 semaphore 16 ms，并调用 `waitUntilScheduled()`，见 `MetalTerminalRenderer.swift:373-379,445-453`。

另一个容易混淆的细节是，旧 `CommittedViewportSnapshot` 主要服务 CG。Metal 激活时 `captureCommittedViewport` 会提前返回，见 `AppleTerminalView.swift:1522-1528`。旧 Metal 仍直接读取 `terminalView.terminal.displayBuffer`，见 `MetalTerminalRenderer.swift:488-506`。

---

## 二、推荐范围

### 2.1 为什么不建议先给旧视图套 guard

**理论上能做，工程上不值得。**

P2-03 的 guard 已经规定了排他所有权：

- `ST/Concurrency/TerminalStateGuard.swift:44-47,61-80`：接管 Terminal，并将 `tdel` 更换为 `TerminalEventCollector`。
- 同文件 `89-106`：解析操作可能等待已有视口请求，且不可重入。
- `ST/Terminal.swift:499-506`：视口状态在 guard 接管后要求持锁。
- `ST/Concurrency/TerminalEventCollector.swift:3-56`：事件缓存在 guard 内，解析完成后才由上层分发。

这意味着旧视图无法继续安全地持有 Terminal、直接读取缓冲区、操作选区、执行同步 delegate 回调。

先接旧视图，至少还要额外实现：

1. 串行解析队列与分片投递。
2. 事件 drain、终端应答、标题、剪贴板和尺寸回调。
3. DEC 2026 一次性定时器。
4. 原有活 Terminal 访问的迁移。
5. 输出、断线、重放、视口变化与 renderer 唤醒的排序。

这些职责基本覆盖了 P2-02b-1b 的核心工作，见 `docs/refactor/dispatch/P2-02b1b-codex.md:20-29`。

另一种做法是在主线程持锁 feed，或者同时维持旧 Terminal 和镜像 guard Terminal。前者违反契约 §1，后者引入双份终端状态与同步问题，都不推荐。

### 2.2 建议的卡片分工

| 归属 | 做什么 | 完成边界 |
|---|---|---|
| **P2-04** | 共享行模型、Metal 后端、窗口渲染线程、帧调度、刷新率控制、独立宿主测试、复用旧底层实现 | 真实 guard → 增量帧 → GPU → 实际呈现，macOS/iOS 均能使用 |
| **P2-02b-1b** | 会话持有 guard、解析、事件、DEC 定时、恢复及渲染唤醒生产端 | Core 对外提供可用的 renderSource |
| **P2-05** | macOS 本地及远端会话迁移，平台视图使用新 renderer | 删除 Mac 旧 feed、CG、MTKView、旧 scheduler、Metal 开关 |
| **P2-06** | iOS 会话与视图迁移，保留手势物理 | 删除 Mobile 独立排字和 CG、旧 feed、硬编码 scrollback、`yDisp` 恢复 |
| **P2-05/06 最后合入者** | 两端公共旧引擎清理 | 删除 `guardedParser`、旧同步快照、旧超时与剩余兼容分支 |
| **P2-07** | 滚动体验、新输出提示、回到最新 | 接共享视口，完成跨端交互验收 |
| **P2-08** | 真 App、物理设备、实际 PTY 的端到端性能 | 两道验收门 |

建议将 P2-04 内部再分成两个可独立审查的交付点：

- **04a**：`TerminalRowModel`、共享字形与 GPU 实例、离屏 Metal 测试。
- **04b**：窗口渲染线程、CAMetalLayer 宿主、CAMetalDisplayLink、刷新率、真实呈现测试。

两者可以同一张卡、分提交。这样能先验证排字正确性，再处理系统显示时序。

### 2.3 哪些能现在删除

| 项目 | 建议 |
|---|---|
| 已抽出、并由旧 Metal 与新 Metal 共同调用的纯底层代码 | **可以立即删除原重复实现**，例如 atlas、栅格器、相同的 shader pipeline 构建逻辑 |
| 共享 pipeline 对 `MTKView` 的直接参数依赖 | **可以立即消除**，旧 renderer 改传配置值即可 |
| `renderFrame(into externalDrawable:...)` 中未使用的外部 drawable 分支 | 当前生产调用只传 `nil`，见 `MetalTerminalRenderer.swift:356,359,389-398`。可在提取时合并清理，优先级低 |
| Mac 旧 CG、旧调度、`MTKView` | **保留到 P2-05** |
| Mac Metal 开关、默认值、菜单与回退 | **保留到 P2-05 一次删除** |
| iOS RowShaper、MobileProceduralGlyphRenderer、`draw(_:)` | **保留到 P2-06** |
| `guardedParser` 及旧同步快照 | **等待最后一个旧视图及相关原始 Terminal 调用迁移** |

目前 CG 仍承担实际功能，包括 Metal 初始化失败回退及 Demo 截图：

- `Mac/Terminal/Session/SSHTerminalSession+Appearance.swift:39-81`
- `Mac/Terminal/Session/SSHTerminalSession.swift:180,210,222`
- `Mac/Workbench/LocalPTYSession.swift:265-273`

开关也有真实入口：

- `Mac/Terminal/Views/TerminalAppearanceMenuButton.swift:140-144`
- `Mac/Terminal/CommandPalette/TerminalCommandPaletteController+Items.swift:371`
- `Mac/Terminal/TerminalView/SSHShellView+MouseAndMenu.swift:378`
- `Mac/Terminal/Session/SSHTerminalSession+SplitPanes.swift:44,226-228,337-339`

**当前没有可以安全整项删除的 §10 生产渲染路径。**

此外，`guardedParser` 的清理范围比 `Terminal.swift` 更大，还涉及：

- `ST/EscapeSequenceParser.swift:532`
- `ST/Checkpoint/TerminalCheckpoint.swift:251,257`
- `ST/Concurrency/TerminalStateGuard.swift:8-10,64`
- `ST/Terminal.swift:349,832-845,904,4316,4546,5703,5908-5926`

不能简单全局替换成 `true`，还要审计原始 Terminal 的存档调用、OSC 行为、尺寸通知与备用屏测试。

### 2.4 与「不留新旧并存」的关系

`PLAN.md:67-76` 要求阶段内完成迁移与删除。契约 `P2-00-interface.md:628-645` 也将删除清单定义为阶段结束检查，并明确 P2-05/06 迁移调用方。

所以分卡完成合理，但建议 Claude 明文规定：

- P2-04 新内核有真实独立宿主和验收证据。
- 生产 App 保持现有唯一渲染入口。
- 不增加新旧 renderer 选择开关、实验配置或自动双渲染。
- P2-05 增加 P2-04 依赖。
- P2-08 前必须完成所有旧实现删除。

这样能保留明确的退出条件。

---

## 三、文件白名单与并行冲突

### 3.1 推荐 P2-04 白名单

以下是适合直接写进执行卡的范围。新增文件名为建议，允许按职责调整。

```text
Packages/SwiftTerm/
  Sources/SwiftTerm/
    Apple/
      Rendering/                         # 新增
        TerminalRowModel.swift
        TerminalRowCache.swift
        TerminalRowShaper.swift
        TerminalRenderAppearance.swift
        TerminalRenderSurface.swift
        TerminalWindowRenderThread.swift
        TerminalDisplayScheduler.swift
        MetalTerminalRenderer.swift
        ...按职责拆分

      Metal/
        CoreTextGlyphRasterizer.swift
        GlyphAtlas.swift
        MetalGeometryAndCaching.swift
        MetalRenderTypes.swift
        MetalColorSpace.swift
        MetalAtlasAndTextureStore.swift
        MetalPipelineLibrary.swift
        MetalError.swift
        MetalRowBuilder.swift
        MetalRowBuilder+Graphics.swift
        MetalCursorAndOverlayBuilder.swift
        MetalTerminalRenderer.swift
        MetalTerminalRenderer+Encoding.swift
        Shaders.metal

      BlockElementRenderer.swift
      BoxDrawingRenderer.swift
      ProceduralGlyphRenderer.swift
      ProceduralGlyphCanvas.swift
      ProceduralGeometricAndSextantRenderer.swift
      TerminalDisplayScheduler.swift       # 仅旧符号隔离或公共逻辑提取

  Resources/Shaders.metal.txt
  Tests/SwiftTermTests/
    TerminalRowModelTests.swift
    TerminalRenderSchedulerTests.swift
    TerminalWindowRenderThreadTests.swift
    TerminalMetalFrameTests.swift
    TerminalRenderIntegrationTests.swift
    TerminalRenderingAndMetalTests.swift   # 限旧测试迁移/不稳定断言处理
    ...本卡新增夹具和基准

  UPSTREAM.md
  Package.swift                           # 仅确需测试资源或目标调整时

docs/refactor/cards/P2-04.progress.md
docs/refactor/cards/P2-04.result.md
docs/refactor/phase-2-evidence/p2-04-*
```

旧 `MetalTerminalRenderer`、`TerminalDisplayScheduler` 已经占用目标类型名。**不要在同一 Swift module 重复声明。** 可采用内部命名空间隔离新实现，或将旧类型机械改名为 `Legacy...`，后者需要有限放开：

- `ST/Mac/MacTerminalView.swift:134,171,542`
- `ST/Apple/Metal/MetalPipelineLibrary.swift:196`

我更推荐内部命名空间，减少 P2-04 对生产视图的修改。P2-05 删除旧类型后收敛最终名称。

还有一个包资源陷阱：`Packages/SwiftTerm/Package.swift:13-16` 排除了 `.metal` 源文件，实际打包的是 `Resources/Shaders.metal.txt`。现有一致性测试在 `STTests/TerminalRenderingAndMetalTests.swift:236`。修改 shader 必须保持两份一致。

### 3.2 默认只读范围

```text
App/**
mesh/**
Packages/SSHMonKit/**
ST/Concurrency/**
ST/Checkpoint/**
ST/Terminal.swift
ST/Buffer.swift
ST/BufferLine.swift
ST/EscapeSequenceParser.swift
ST/Mac/**
ST/iOS/**
ST/Apple/AppleTerminalView.swift
ST/Apple/TerminalViewDeadline.swift
scripts/**
```

若确实需要补帧字段或唤醒契约，建议 Claude 先单独冻结接口并指定唯一修改者，再调整白名单。

### 3.3 并行矩阵

| 并行卡 | 文件重叠 | 判断 |
|---|---|---|
| P2-11 返工 | 无 | **可以立即并行** |
| P2-02b-1a | 无 | **可以并行**，该卡甚至明确禁止修改 SwiftTerm |
| P2-02b-1b | 都在 SwiftTerm 包内，但按上述边界没有同文件修改 | **有条件并行**，需先冻结唤醒和帧数据接口 |
| P2-05 | 有旧 Mac renderer、scheduler、相关测试依赖 | 应在 P2-04 之后 |
| P2-06 | 目录可以不重叠，但依赖新渲染 API | 应在 P2-04 之后 |

具体依据：

- `docs/refactor/dispatch/P2-11-r1-agy.md:5-10`
- `docs/refactor/dispatch/P2-02b1a-codex.md:5-12`
- `docs/refactor/dispatch/P2-02b1b-codex.md:5-9,31-34`

其中 1a 实际还会修改 `SSHMonCore/Terminal/TerminalPTYTransport.swift`，但不会触碰 SwiftTerm。

**并行的非源码冲突**也要写进卡：

- P2-04 用单独的 `.build/p2-04-*` scratch path。
- 其他卡同时编译 SSHMonKit 时，要注意 SwiftTerm 依赖的源码变化。
- 全量 `test-all.sh` 建议串行执行并记录当时工作区版本。
- `TASKS.md`、`ACTIVE.md`、契约由 Claude 统一维护，避免多个执行代理同时改表。

---

## 四、P2-04 必须先解决的接口问题

这里有三个会实际影响可交付性的缺口。

### 4.1 display link 暂停后，谁唤醒它？

这是我认为**最重要的契约缺口**。

现有 `ST/Concurrency/TerminalRenderSource.swift:150-169` 只有 `copyFrame` 拉取接口。Core 契约也只有 `renderSource` getter，见契约 `177-178`。

假设 display link 已因空闲 500 ms 暂停，此后解析队列收到新输出，没有新的 tick，就没有人调用 `copyFrame`。

不能依赖：

- 每秒轮询；
- 光标闪烁顺便检查；
- SwiftUI `state` 更新；
- 每批输出同步跳回主线程。

建议 Claude 在接口卡补一个**可合并、可解除绑定的渲染失效通知**。具体 API 由 Claude 定义，语义至少包括：

1. 解析完成、DEC 结束或超时、恢复、尺寸变化、滚动、选择、搜索结果发布均可触发。
2. 通知可从解析队列直接唤醒窗口渲染线程。
3. 回调在 guard 锁外执行。
4. 多次变化合并为一次待处理请求。
5. pause 和新通知同时发生时，不能丢掉最后一次唤醒。
6. 窗格解绑后旧通知失效。

P2-04 实现消费端及测试生产者，P2-02b-1b 实现真实生产端。

### 4.2 `copyFrame == false` 不等于所有情况下都无需绘制

`TerminalRenderSource.swift:113-136` 当前会在两种情况下返回 false：

- DEC 2026 正在进行。
- 终端帧内容和已有标量没有改变。

但以下变化可能完全发生在 Terminal 之外：

- 子行像素偏移；
- 光标闪烁；
- 主题、字号、scale；
- IME 预编辑；
- 窗口恢复可见、drawable 丢失后重试。

建议执行卡明确区分**终端内容变化**和**呈现状态变化**。

| 条件 | 正确行为 |
|---|---|
| `false`，没有其他变化 | 不排字、不提交 |
| `false`，仅像素偏移或闪烁变化 | 复用上一份完整帧，更新变换或 overlay |
| `true`，`dirtyLines` 为空 | 更新光标、选区、搜索、模式及视口位置 |
| `true`，存在脏行 | 增量重建快照对应行，其他行按 identity 复用 |
| 上次 GPU 提交失败 | 保留待呈现状态，下次重试，不能因新的 `false` 把最后一帧丢掉 |
| DEC 门控中 | 不展示未提交内容，必要的重绘只能使用上一份完整帧 |

P2-03 交接 `P2-03.result.md:70-76` 已覆盖其中大部分，但没有完整规定外部失效和提交失败后的处理。

特别注意 `dirtyLines` 是 `frame.lines` 的下标。必须通过以下映射定位：

```swift
let absoluteRow = frame.firstLineAbsoluteIndex + index
let viewportRow = absoluteRow - frame.scroll.topLine
```

`frame.cursor` 已经是视口坐标，不可再减一次 `topLine`。

### 4.3 现有帧不足以覆盖旧 Metal 的所有功能

| 数据 | 当前来源 | 新帧情况 |
|---|---|---|
| 单元格、组合字符、链接、行模式 | `TerminalRenderSource.swift:18-44` | 已具备 |
| 光标、终端模式、选区、搜索 | 同文件 `55-69,121-145` | 基本具备 |
| 字体、scale、主题、焦点、IME | `MetalCursorAndOverlayBuilder.swift:41-42,137-173` | 需要额外不可变平台输入 |
| 当前搜索命中与普通命中的区别 | `AppleTerminalView.swift:1329-1357` | `TerminalHighlightRange` 只是选区类型别名，见 `TerminalViewport.swift:28` |
| 终端动态调色板、OSC 改色 | `AppleTerminalView.swift:429-497`、`Terminal.swift:2158,2210-2216` | 帧中没有完整颜色版本及调色板 |
| Kitty 图片、placement、行图片 | `MetalTerminalRenderer.swift:520-525`、`MetalRowBuilder+Graphics.swift:106-137,175-195` | 帧中没有图片数据或资源引用 |

其中图片尤其重要。契约 `388` 只说**存档 v1 不保存图片**，不能据此推导实时渲染可以删除图片功能。

现有 guard 的 `TerminalEventCollector.swift:5-56` 也没有图片事件，而 `Terminal.swift:7356-7360` 的默认图片 delegate 实现为空。

建议 Claude 先列出旧功能保留矩阵。平台状态可走不可变配置，解析产生的颜色和图片需要明确的快照或资源交接机制。禁止 renderer 回头访问活 Terminal 来补数据。

---

## 五、验收清单

建议把 P2-04 的验收分为确定性测试、真实 GPU 测试和压力证据三层。下面的数值中，锁预算、刷新率和超时来自契约；具体测试场景和断言方式是我的建议。

### 5.1 独立测试宿主

用 SwiftTerm 测试目标创建最小宿主：

```text
测试字节流
  → 专用串行解析队列
  → 真实 TerminalStateGuard.feed(_:budget:)
  → drainEvents + DEC 一次性定时
  → TerminalRenderSource
  → 窗口专用 Thread / RunLoop
  → TerminalRowModel
  → MetalTerminalRenderer
  → CAMetalLayer
```

macOS 使用可见 `NSWindow`，iOS 使用最小 UIKit 测试宿主。均不需要 SSHMonKit、ConnectionService 或实际 SSH。

解析夹具必须按 `P2-03.result.md:48-53` 驱动真实 guard，不能用手工拼装的 `TerminalRenderFrame` 代替所有测试。

### 5.2 必须通过的测试

| 验收项 | 测试方法 | 明确失败条件 |
|---|---|---|
| 三线程隔离 | 记录解析、copy、shape、encode、present 的线程 ID | 任何排字、拷贝、编码出现在主线程，或 renderer 直接访问视图树 |
| 每窗口一线程 | 两个窗口，第一个窗口挂三个窗格 | 同窗格组出现多个渲染线程，或两个窗口共用同一专用线程 |
| 渲染独立性 | 主线程测试性阻塞 200 ms，同时持续解析并请求绘制 | 已建立的渲染线程停止处理新帧，或出现同步回主线程依赖 |
| 主线程独立性 | 人为在排字或 GPU 提交前阻塞渲染线程，主线程持续发滚动和输入事件 | 主线程等待 renderer 完成，或解析线程无法继续 feed |
| 增量拷贝 | 冷帧、重复帧、单行变化、滚动一行、全屏重排 | 未变行重新拷贝，移动行被错误重排，或单行修改导致全屏重建 |
| 行缓存 | 限定容量 N，按固定访问序列验证命中、淘汰、再访问 | 实际淘汰对象与 LRU 不符，容量无上限，或缓存失效后出现旧内容 |
| 标量变化 | 单独改变光标、选区、搜索、reverse video、子行偏移 | 内容不变时错误跳过视觉更新 |
| DEC 2026 | 跨多个解析片段执行开启、清屏、局部输出、结束 | 任一中间内容出现在 GPU 输出，结束后未提交完整帧 |
| DEC 超时 | 不发送结束符，重复开启，之后停止输入 | 首次 deadline 被续期，超时依赖下一批输出，或出现重复提交 |
| 空闲调度 | 注入可控时钟测试 499/500/501 ms | 提前暂停、持续空转、暂停后无法恢复 |
| 光标 | 空闲、可见且允许闪烁时独立 2 Hz 唤醒 | 闪烁事件重新启动长时间 120 Hz 空转，或隐藏光标仍持续唤醒 |
| GPU 背压 | 强制在途帧占满、模拟提交失败、重新激活 surface | 死锁、主线程等待、最后一次变化无法呈现 |
| 生命周期 | resize、换屏、隐藏、恢复、跨窗口移动、销毁 | 旧层继续收到更新，线程或 display link 泄漏 |
| 视觉一致性 | 相同语料对两端实例、列坐标和离屏像素做 golden 对照 | CJK、emoji、组合字符、连字、Box/Block、光标、选择、高亮发生错位 |

线程设计上建议**每窗口一个专用 Thread 和 RunLoop，窗格各自持有 layer 与对应 display link，统一注册到该窗口的 RunLoop**。`CAMetalDisplayLink` 初始化时绑定目标 layer，允许多个 link 在同一窗口线程处理。契约并没有要求整个窗口只能有一个 link。

Apple 的 [CAMetalDisplayLink 文档](https://developer.apple.com/documentation/quartzcore/cametaldisplaylink) 也明确了 layer 绑定、RunLoop、暂停及失效的生命周期。

### 5.3 行缓存与增量拷贝的重点

已有 P2-03 测试可以作为基线：

- `STTests/TerminalRenderFrameTests.swift:61`：只复制变化行。
- `:102`：视口移动复用与余量。
- `:128`：DEC 2026。
- `:157`：120 Hz 并发读取。
- `STTests/TerminalGuardScrollTests.swift:22,158`：10 万行满缓冲及选区、搜索平移。

P2-04 还必须证明从这些帧到 GPU 的行为。

建议提供以下可观测计数：

```text
copyAttempts
framesChanged
copiedLines
rowCacheHits / rowCacheMisses / rowCacheEvictions
shapedRows
atlasGeneration / atlasResets
encodedFrames
submittedFrames / presentedFrames / droppedFrames
displayLinkWakeups / idlePauses
```

至少加四个容易漏掉的反例：

1. `dirtyLines` 为空，但光标从连字中移出，相关行的连字显示必须恢复。
2. 缓存行被淘汰后，即使当前帧该行不脏，也必须能够重建。
3. atlas 增长或重置后，旧 GPU UV 和实例不能引用错误纹理。
4. 仅改变子行偏移时，不重新排字，实际呈现位置必须变化。

建议将基础行缓存与动态 overlay 分开管理。`identity + 外观版本` 负责基础内容，光标连字抑制、选区、搜索等另做受影响行的视觉状态失效。

### 5.4 持锁与性能证据

契约 `50-55` 的预算应原样执行：

| 操作 | 上限 |
|---|---:|
| 解析分片 | 2 ms 或 64 KiB |
| 渲染拷贝持锁 | 0.5 ms |
| 主线程滚动或选择持锁 | 0.5 ms |

必须分别记录**等待锁的耗时、持锁耗时、整帧耗时**，给出 P50、P95、P99、最大值和超限次数。

现有 `ST/Concurrency/TerminalRenderSource.swift:163-169` 已提供 benchmark 的 `onLock` 入口，可以直接使用。

P2-03 最后一次 Release 数据为 45.142 MiB/s、拷贝持锁 P99 0.064 ms、含等待 P99 1.590 ms，见 `P2-03.result.md:127`。但 `TerminalFeedBenchmarkTests.swift:39-44` 使用的是 120 Hz 定时器模拟拷贝，尚未包含真实行排字与 GPU 呈现。

所以它只能作为 P2-04 性能回归参考。

还建议在排字阶段注入人为延迟，并证明此时解析队列及主线程视口操作仍然能够推进。这比单纯检查 `Thread.isMainThread == false` 更能证明锁边界正确。

### 5.5 DEC 2026 的职责边界

- `TerminalRenderSource.swift:114` 已负责门控。
- `TerminalStateGuard.swift:128-135` 暴露 deadline 和 expire 接口。
- `TerminalStateGuard.swift:8-10` 明确 guard 为 150 ms，旧模式为 1 s。
- `Terminal.swift:5923-5928` 保证重复开启不延长首次 deadline。

P2-04 不应再实现一套 renderer 超时机制。

测试夹具模拟未来 Core 的解析队列定时器，由解析端调用 expire、drain、唤醒 renderer。测试需要覆盖无后续输出、提前结束、过期回调、重复开启及超时后正常恢复。

另一个需要单独测试的情况是**没有使用 DEC 2026 的分段清屏重绘**。旧 scheduler 在 `TerminalDisplayScheduler.swift:245-255,295-330` 有 destructive erase 的合并保护。只保留 DEC 门控，可能重新引入 AI CLI 刷新时的闪白。

### 5.6 已知不稳定 Metal 测试

`STTests/TerminalRenderingAndMetalTests.swift:247-300` 现在做的是：

1. 手动驱动四次旧 display link。
2. 收集 `ObjectIdentifier(drawable)`。
3. 第 294 行断言相邻地址不同。

这个断言依赖 drawable 对象身份及地址复用行为。`docs/refactor/BACKLOG.md:65` 已明确新实现不得继续依赖该断言。

而且同文件 `362-406` 还有另一项测试要求 `drawableID` 严格增长，也需要一起审查。

建议新测试改成验证：

- 每个有效 update 恰好消费其提供的 drawable。
- 同一个 update 不重复提交。
- 每个滚动步骤产生正确的像素偏移和对应帧序号。
- 不需要第二次 VSync 跳转。
- GPU command buffer 完成状态正常。
- 可见宿主上确实发生对应帧的 presentation。

使用 [`MTLDrawable.addPresentedHandler` 和 `presentedTime`](https://developer.apple.com/documentation/metal/mtldrawable) 确认实际呈现。现有 `MetalTerminalRenderer.swift:455-456` 的测试钩子在提交后立即调用，无法证明实际已经上屏。

旧测试在旧路径存在期间保留其行为覆盖。若本卡处理不稳定断言，应先补等价、可证伪的行为测试，再移除身份假设，并保留原失败日志。不能靠重跑通过、扩大 skip 或单纯删断言完成验收。

### 5.7 建议验证命令

以下供执行卡使用，本次未运行。

```sh
swift test --disable-sandbox \
  --package-path Packages/SwiftTerm \
  --scratch-path .build/p2-04-spm
```

```sh
swift test --disable-sandbox \
  --package-path Packages/SwiftTerm \
  --scratch-path .build/p2-04-tsan \
  --sanitize=thread \
  --filter 'TerminalRowModel|TerminalRenderScheduler|TerminalWindowRenderThread|TerminalRenderIntegration|TerminalRenderFrame|TerminalGuardScroll'
```

```sh
AIRTTY_P203_BENCH=1 \
swift test --disable-sandbox \
  --package-path Packages/SwiftTerm \
  --scratch-path .build/p2-04-release \
  --build-system native -c release \
  --filter 'TerminalFeedBenchmarkTests|TerminalGuardScrollTests|TerminalRenderIntegration'
```

另要求：

- 新代码 Swift 6 完整严格并发检查。
- macOS 可见窗口 Metal 集成测试。
- iOS Simulator 构建及最小宿主测试。
- Metal API Validation。
- Instruments Display/Core Animation、Time Profiler、线程轨迹。
- `./scripts/check-unwired-hooks.sh`。
- `./scripts/test-all.sh`，引用实际 summary 与结论。

没有 Metal 设备时允许明确记录环境限制，不能将跳过的 GPU 测试算成已通过。完整门禁仍以 `PASS` 为准。

---

## 六、哪些指标必须留到 P2-08

| 指标 | P2-04 能证明 | P2-08 最终验收 |
|---|---|---|
| 50 MiB 大量输出 | guard 与渲染器并发、锁预算、主线程心跳 | 真实本机 `cat` 吞吐 ≥ 3.42 MiB/s，主线程最大阻塞 ≤ 100 ms |
| 滚动 | 10 万行、满缓冲、余量、像素偏移和独立宿主呈现 | 真实 App 10 万行 ProMotion ≥120 fps、iPhone ≥60 fps |
| 输出并发滚动 | 独立宿主压力测试 | 50 MiB `cat` 同时滚动，最差一秒 Mac ≥110 fps、iPhone ≥55 fps |
| 输入延迟 | 合成输入到渲染提交、实际呈现的测量能力 | 本机按键到上屏 P95 ≤1 帧、P99 ≤2 帧；远端扣 RTT；大输出期间同标准 |
| 冷启动 | 已恢复 guard → 第一帧 | 五会话各一万行，冷启动 ≤300 ms，续接前无白屏 |
| 内存 | 独立多窗格缓存有界、资源释放 | 五个真实会话并行，内存不高于基线 |
| 自适应刷新率 | 120 Hz 请求、500 ms 暂停、2 Hz 单独唤醒及真实宿主轨迹 | App 空闲轨迹、真实设备刷新与能耗表现 |
| 功能回归 | 字形、颜色、选择、IME overlay 的组件测试 | vim、htop、tmux、Claude、输入法、复制粘贴、恢复和真机录屏 |

依据为 `PLAN.md:273-282`、`TASKS.md:97,144-149`、契约 `615-625`。

**特别提醒 P0 基线的测量口径。** `docs/refactor/phase-0-evidence/terminal-baseline.md:12-19,63` 表明当时是 Debug 构建，且显示链未正常触发，回退到了 120 Hz 主线程定时器。旧基准还通过 `MTKViewDelegate` 统计 draw 次数，见 `App/Tests/SSHMonAppTests/TerminalPerformanceBaselineBench+Metrics.swift:121-141`。

因此 P2-05 删除 MTKView 时必须同步迁移基准采集代码。P2-08 应分别给出同口径回归结果和物理屏真实呈现结果，避免将旧定时器驱动的 draw FPS 与新 GPU 实际 presentation FPS 直接比较。

---

## 七、风险与需要拍板的问题

### 应由 Claude 写卡时直接裁定

| 优先级 | 问题 | 推荐决策 |
|---|---|---|
| 阻断 | 暂停后缺少唤醒来源 | 先冻结可合并、锁外、支持解绑的唤醒接口 |
| 阻断 | `copyFrame(false)` 与外部重绘关系 | 区分内容更新和呈现失效，保留最后完整帧 |
| 阻断 | 当前帧缺少图片、动态颜色等 | 补不可变渲染输入契约，明确唯一修改者 |
| 高 | 两端迁移后谁删 guard 分支 | 指定最后合入者，或单独设阶段内清理子卡 |
| 高 | 旧渲染相关测试与基准依赖 | P2-05/06 同步迁移，保留行为断言 |
| 高 | 旧 scheduler 非 DEC 清屏保护 | 将无 DEC 的分片刷新纳入回归，不机械照搬整个旧 scheduler |
| 高 | 多窗口与多窗格 GPU 生命周期 | 单窗口线程，按 layer 管理 link，解绑后拒绝旧请求 |

### 需要用户确认的产品问题

我认为真正需要用户拍板的只有以下三项。

**1. Metal 不可用及 Demo 截图时允许怎样表现？**

契约已经裁定只用 Metal，无需重新讨论是否保留 CG。需要补的是设备不可用、pipeline 初始化失败、离屏截图时的产品行为。

推荐使用明确的不可用状态及独立 Metal 离屏截图能力，生产环境不保留 CG fallback。

**2. 实时图片与旧渲染特性是否要求完全保留？**

推荐默认保留目前真实可用的 Kitty 图形、图片、OSC 调色板、IME、程序化字符等能力。若阶段 2 准备主动缩减图片支持，需要用户明确批准，不能由执行代理自行遗漏。

**3. SwiftTerm 是否继续支持独立 macOS 13 客户端？**

`Packages/SwiftTerm/Package.swift:8` 仍声明 macOS 13，而 `Config/Base.xcconfig:4-5` 的 App 已是 macOS 15、iOS 17。CAMetalDisplayLink 从 macOS 14、iOS 17 可用。

推荐 P2-04 先以可用性标记隔离新实现，不擅自提高包最低版本。若 SwiftTerm 只服务本项目，后续可统一最低版本并删除旧平台兼容代码。

---

## 最终建议给 Claude

P2-04 卡的目标可写为：

> 在 SwiftTerm 内建立 macOS/iOS 共用的 `TerminalRowModel`、Metal 渲染后端及窗口级渲染线程。仅消费真实 `TerminalRenderSource` 与不可变呈现参数，完成增量行缓存、程序化字形、选择与搜索、DEC 2026 门控消费、自适应刷新率和真实 GPU 呈现验证。独立于 App、SSHMonKit 和连接层。生产迁移与对应旧实现删除分别由 P2-05、P2-06 完成，最后一个迁移调用方负责清除全部旧引擎兼容分支。

**我的建议是现在派发 P2-04，先做 04a，同时由 Claude 补定唤醒和帧数据契约。** 不需要等待 P2-11 或 Core 完成，也不建议为提前接入旧视图另建一套临时会话核心。