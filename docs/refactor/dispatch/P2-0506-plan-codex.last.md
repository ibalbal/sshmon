# P2-05 / P2-06 切片与体验方案

**给 Claude 的建议是，两张大卡各拆成 4 段，先派 P2-05A「macOS 分屏树统一」。** 这段可以直接利用已经通过审查的 P2-02a，不依赖尚未收尾的 Core，也不需要等待 P2-09。

最重要的边界是，**同一平台的生产会话、解析入口与渲染器必须在同一次交付中切换**。如果先把会话换成 Core，再让旧视图继续维护自己的 `Terminal`，就会产生两份终端状态。反过来先换渲染器，也需要为旧引擎另建临时适配层。两种拆法都违反本次重构原则。

以下是供 Claude 讨论、裁定和派发的草案。已只读核对主仓与 `p2-02b1b` worktree，没有改文件、运行构建或启动 Claude 审查。

---

## 一、现状盘点

### 1.1 macOS

| 领域 | 现有实现 | 迁移与删除 |
|---|---|---|
| 远端会话 | `Terminal/Session/SSHTerminalSession.swift`、`+Connection.swift`、`TerminalConnectionDriver.swift` | 保留平台会话外壳。删除 Driver 中的事件消费、输入队列、状态订阅、关闭编排，交给 `TerminalSessionCore` |
| 本机会话 | `Workbench/LocalPTYSession.swift`、`LocalPTYProcessTransport.swift`、`LocalPTYMasterIO.swift` | netd 托管。删除 App 内 `forkpty`、读写、子进程监控、wait/reap、进程终止逻辑 |
| 终端宿主 | `Terminal/TerminalView/SSHShellView.swift` 继承 `LocalProcessTerminalView`，通过 `InProcessTerminalCallbacks` 转接进程 | 保留 AppKit 输入、菜单、焦点、拖放等平台能力，删除进程适配和对 `LocalProcessTerminalView` 的继承 |
| 渲染 | SwiftTerm `Mac/MacTerminalView.swift`、`Apple/AppleTerminalView.swift`，CG 与旧 Metal 两条路径 | 共享 `TerminalRenderSurface`、`TerminalWindowRenderThread`、`TerminalMetalRenderer` |
| 分屏 | `TerminalSplitNode.swift` 同时定义 `SplitNode`、`LayoutNode`；`TerminalSplitContainer.swift` 再维护焦点与会话对象 | `TerminalSplitTree` 唯一持有布局和焦点，平台只持有 UUID 到会话对象的映射 |
| 活动状态 | `TerminalActivityStateMachine*.swift`、`TerminalScreenActivityProbe.swift`、`SSHTerminalSession+ActivityMonitor.swift` | 删除重复探测、迟滞、定时逻辑，使用 Core 插件产出的 `state.activity` |
| 标题与目录 | `TerminalTitleResolver*.swift`、`TerminalDirectoryTracker.swift`、`+TitleAndDirectory.swift` | 使用共享 `TitleResolver`、`DirectoryTracker`；保留标题展示与菜单 |
| 外观 | `SSHTerminalAppearance.swift`、`SSHTerminalSession+Appearance.swift`、`LocalPTYSession.swift` 各自持有偏好 | `TerminalAppearanceStore` 唯一持有共享偏好；会话临时缩放保留在平台 |
| 存档 | 工作台持有会话对象、窗口选择状态及部分主机持久化设置，尚无 §6 的完整客户端终端存档接线 | `TerminalCheckpointStore` + 宿主 `ptySessions` + 窗口布局 |
| 滚动 | `SSHShellView`、`+Viewport.swift`、`+LiveResize.swift`、`SSHTerminalSession+NotificationsAndViewport.swift`、`TerminalFloatingOverlayPills.swift` | 引擎管理视口，平台保留滚轮物理和子行偏移；最终提示归 P2-07 |

关键源码：

- [TerminalConnectionDriver.swift](App/macOS/Terminal/Session/TerminalConnectionDriver.swift#L101) 当前把输出降成字节交给平台，部分新增连接事件直接忽略。
- [SSHShellView.swift](App/macOS/Terminal/TerminalView/SSHShellView.swift#L9) 同时承担视图、输入及旧进程适配。
- [LocalPTYProcessTransport.swift](App/macOS/Workbench/LocalPTYProcessTransport.swift#L107) 仍直接执行 `forkpty`。
- [TerminalSplitContainer.swift](App/macOS/Terminal/Session/TerminalSplitContainer.swift#L10) 当前限制为 6 个窗格、比例 0.2～0.8，与 §7 已通过的共享模型存在差异。
- [AppModel+WorkbenchSessions.swift](App/macOS/App/AppModel+WorkbenchSessions.swift#L95) 涉及本机启动环境、关闭、重启与 App 退出。

**有四处容易漏迁。**

1. `WorkbenchReviewPaste.swift` 直接读取 `bracketedPasteMode`。
2. `Workbench/Bots/AppModel+WorkbenchBotIO.swift` 直接读取终端内容和语义命令。
3. `SemanticCommandGutterView.swift`、`SSHShellView+SemanticShellAndLinks.swift` 读取活终端的语义数据。
4. `AppModel+WorkbenchSessions.swift` 的本机启动失败路径仍能创建 `isLocalScaffold` 会话，甚至显示「本地终端已就绪」。生产路径必须删除这种虚假成功，Demo 可以继续使用明确隔离的预览数据。

这些调用方决定了 macOS 接入不能只改 `App/macOS/Terminal/**`。

### 1.2 iOS / iPadOS

| 领域 | 现有实现 | 迁移与删除 |
|---|---|---|
| 会话 | `MobileTerminalSessionController.swift` 直接创建 attachment、输入队列、事件任务、状态订阅和主线程 coalescer | 保留平台外壳，每个会话一个 Core，删除平台数据管线 |
| 渲染 | SwiftTerm `iOS/MobileTerminalView.swift` 自建 `Terminal`，通过 `draw(_:)` 绘制 | 保留 UIView 宿主，接入共享 Metal Surface |
| 排字 | `MobileTerminalRowShaper.swift`、`MobileTerminalRowShaper+Drawing.swift`、`MobileProceduralGlyphRenderer.swift` | 全删，改用共享 `TerminalRowModel` |
| 输入与搜索 | `MobileTerminalView+TextInput.swift`、`+HardwareKeyboard.swift`、`+SelectionAndSearch.swift`、`+SearchAndText.swift` | 保留 UIKit 输入协议、手势与系统菜单，按键编码交 Core，坐标映射使用呈现快照 |
| 分屏 | `Stores/TerminalStore.swift` 的主副会话、焦点、比例状态，`TerminalSplitWorkspaceView.swift` 负责布局 | 使用 `TerminalSplitTree`；监控、Diff、SFTP 伴随视图继续由平台管理 |
| 活动状态 | `MobileTerminalSessionController+BridgeAndPreview.swift` 扫屏、迟滞、通知、端口探测 | 活动状态交 Core，通知交平台回调，端口识别需补定共享入口 |
| 外观 | `MobileTerminalFontStore`、`MobileSettingsDisplayTerminalCard`、`MobileSettingsView` | 迁至共享 Appearance Store，保留手势临时缩放 |
| 存档 | `Terminal/PersistentPTYSessionStore.swift`、`PersistentPTYSessionRecord`、`TerminalStore.reattachPersistedPTY` | 删除旧记录体系，使用共享存档与对端真实会话列表 |
| 滚动 | `MobileTerminalView.feed` 保存、恢复 `yDisp`，硬编码 5,000 行；`+ScrollPhysics.swift` 管惯性 | 保留手势物理，删除直接操作缓冲区与历史位置的代码 |

关键源码：

- [MobileTerminalSessionController.swift](App/iOS/MobileTerminalSessionController.swift#L158)
- [MobileTerminalView.swift](Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalView.swift#L296)
- [TerminalStore.swift](App/iOS/Stores/TerminalStore.swift#L43)
- [PersistentPTYSessionStore.swift](App/iOS/Terminal/PersistentPTYSessionStore.swift#L36)
- [TerminalSessionPage.swift](App/iOS/Terminal/TerminalSessionPage.swift#L143)

有三个需要纠正的认识。

**第一，旧存档没有保存终端画面。** 当前 `PersistentPTYSessionStore` 是最多 64 条的对端 PTY 元数据记录，保存 ID、主机、标题等。现有实现已经没有 PLAN 早期描述的客户端 12 小时 TTL。迁移时不能把这些记录当作已经验证归属的新版存档。

**第二，iOS 的实际恢复入口在 Cockpit。** `SSHMonIOSApp.swift` 生产 Tab 使用 `CockpitTerminalsView` 和 `CockpitInboxView`。还要迁移 `CockpitInboxSections`、`MobileAppModel+Cockpit`、通知深链、工作区恢复、退出账号与 `MobileIOSFeatureVerificationSuite`。只修改 `TerminalWorkspaceView` 会漏掉生产入口。

**第三，iPad 的伴随模式不能误删。** 当前支持终端与监控、Diff、SFTP 并排。共享树只表达终端会话叶子，伴随页面由平台决定如何组合，不能伪造一个 UUID 作为监控或 Diff 会话。

### 1.3 两端最终唯一的数据路径

```text
ConnectionService.openPTY
    └─ AirTTYTerminalAttachment
         └─ TerminalSessionCore
              ├─ 唯一异步 TerminalOutputCoalescer
              ├─ 每会话解析队列
              ├─ TerminalStateGuard
              ├─ 活动、标题、目录等插件
              ├─ TerminalCheckpointStore
              └─ renderSource
                   └─ 每窗格 TerminalRenderSurface
                        ├─ TerminalRowModel
                        ├─ TerminalMetalRenderer
                        └─ CAMetalLayer

每窗口 TerminalWindowRenderThread
    └─ 调度该窗口全部 Surface

平台主线程
    ├─ 输入、手势、焦点、菜单
    ├─ TerminalPresentationState
    └─ TerminalPresentedSnapshot
```

遵循 [P2-00 §5.2.1 最新补定](docs/refactor/cards/P2-00-interface.md#L465)。PLAN 中早期的 `MTKView` 与共享旧 scheduler 方案已经被后续裁定取代。

---

## 二、切片方案

### 2.1 依赖关系

```text
P2-02a ✅ ───────┬── 05A 分屏 ── 05B 外观 ──┐
                 └── 06A 分屏 ── 06B 外观 ──┤
                                            │
P2-04 ✅ ───────────────────────────────────┤
                                            │
P2-02b-1b-i ─┬── Q1/Q2 收尾 ← P2-09 ───────┤
              └── 2b-1b-ii ── 2b-2 ────────┤
                                            │
Claude 接口补定 + 交互原型审批 ──────────────┤
                                            │
                       ┌────────────────────┴──────────────┐
                       ↓                                   ↓
                 05C Mac 整体接入                     06C iOS 整体接入
                       ↓                                   ↓
                 05D Mac 会话管理                     06D iOS 会话管理
                       └─────────────────┬─────────────────┘
                                         ↓
                                  P2-07 → P2-08
```

图中 Q1/Q2 与 ii 的先后应根据文件占用安排。两者都要改 Core，不能仅依据逻辑依赖同时修改相同文件。

目前 [TASKS.md](docs/refactor/TASKS.md) 的 P2-05、P2-06 都依赖完整 P2-02。建议 Claude 正式拆出 A、B 子卡，明确其依赖为 P2-02a，保留 C、D 的完整依赖。否则现有总表不支持提前派生产代码卡。

### 2.2 P2-05 macOS，建议 4 段

| 卡 | 唯一目标 | 本卡交付与删除 | 依赖 |
|---|---|---|---|
| **05A** | 分屏模型统一 | 全部 Mac 终端分屏使用共享树，删 `SplitNode`、`LayoutNode`、`SplitAxis`、旧树转换及重复焦点状态 | 2a |
| **05B** | 统一终端外观偏好 | 全部远端、本机、分屏、设置及菜单读取同一个 `TerminalAppearanceStore`，删除重复偏好存储和传播逻辑 | 2a，建议在 A 后 |
| **05C** | Mac 生产终端整体接入新内核 | 本机与远端全部接 Core、Metal、输入、活动、生命周期、存档与冷恢复；删除 App fork、旧渲染、旧解析及进程适配 | A、B、01、04、完整 02、09、接口补定、相关原型审批 |
| **05D** | 托管会话可管理 | 在现有工作台完成「这台 Mac 上的会话」、命名、附着、终止、撤销共享与权限展示，删除旧管理入口 | C、管理流程原型审批 |

#### 05A 为什么最适合先派

[TerminalSplitTree.swift](Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSplitTree.swift) 已经实现：

- UUID 叶子、递归布局、焦点。
- 拆分、移除、比例、等分。
- 几何方向邻居。
- Codable 及非法布局拒绝。
- 8 叶上限和 0.1～0.9 比例。

App 目前仍维护另一整套算法。迁移这一项可以独立消除重复实现，直接验收键盘、焦点、广播和分屏行为。

#### 05B 的边界

只迁移已经统一定义的外观设置。

- 字体族、字号、行高、主题、连字、光标、视觉铃、OSC 52、scrollback。
- 全局偏好归 Store，会话局部缩放归平台。
- 旧持久化键按 §7 删除。
- Option-as-Meta、鼠标报告、复制即选、粘贴确认等平台行为沿用现有归属。
- `PersistentSessionMode`、Shell 集成自动注入继续属于主机或连接配置。

此卡不提前替换渲染器。旧 Metal 选择机制随 05C 的渲染切换整体删除。

#### 05C 为什么必须作为一次合入

Mac 本机和远端终端共用 `SSHShellView`，当前大量功能直接读取活的 `Terminal`。如果按本机、远端、渲染分别切换，会迫使同一个宿主长期支持两种引擎。

建议 05C 内部最多 3 个子 agent：

| 执行者 | 独占范围 |
|---|---|
| 主 agent | 会话外壳、生命周期、冷恢复装配、跨模块集成、门禁 |
| 子 agent A | SwiftTerm Mac 宿主迁移、旧 Metal/CG 删除、渲染测试 |
| 子 agent B | Workbench 本机托管、启动与退出、删除 LocalPTY 进程代码 |
| 子 agent C | AppKit 输入、选区、IME、无障碍、平台回调与相关测试 |

主 agent 先确定共享边界和每个文件的唯一编辑者。可以分步骤开发，整卡通过后一次合入。

**05C 必须包含真实冷恢复。** 如果只接存档写入，把重开恢复留到 05D，App 退出后将出现用户无法找回托管进程的中间版本。

05D 负责完整管理体验。05C 已经能恢复原有标签、布局和会话，05D 再补齐管理动作及其权限表达。

### 2.3 P2-06 iOS，建议 4 段

| 卡 | 唯一目标 | 本卡交付与删除 | 依赖 |
|---|---|---|---|
| **06A** | 共享分屏模型 | 迁移 `TerminalStore` 和全部分屏调用方，删除独立终端分屏模型，保留伴随模式 | 2a、09 释放文件 |
| **06B** | 统一移动端终端外观 | 迁移设置、全局字号、主题、动态字体与临时缩放，删除 `MobileTerminalFontStore` 及重复持久化 | 2a、09 释放文件 |
| **06C** | iOS 生产终端整体接入新内核 | Core + Metal + 输入 + 共享活动状态 + 存档与恢复，替换全部旧记录调用方 | A、B、04、完整 02、09、接口补定、相关原型审批 |
| **06D** | 对端会话可管理 | 现有终端入口展示对端托管会话、存档，支持真实重命名、恢复、结束和忘记 | C、管理流程原型审批 |

06C 内部建议分工：

- 子 agent A 独占 SwiftTerm `iOS/**`，负责 Metal 宿主、手势、输入法、无障碍与旧 CG 删除。
- 子 agent B 独占 `MobileTerminalSessionController*`，负责 Core、回调、活动与连接状态。
- 子 agent C 独占 Cockpit 恢复入口、旧持久化记录删除、深链与验证套件。
- 主 agent 独占 `TerminalStore`、App 生命周期、装配、Info.plist 和总集成。

06C 必须同时删除旧 `PersistentPTYSessionStore` 和 `PersistentPTYSessionRecord`，现有入口至少要能真实恢复、重新连接、关闭以及忘记。06D 增加完整的远端列表管理能力。

### 2.4 哪些能提前并行

| 工作 | 和 2b-1b-ii | 和 2b-2 | 当前注意事项 |
|---|---|---|---|
| 05A Mac 分屏 | ✅ | ✅ | 已核对 P2-09 worktree，拟改文件当前没有差异 |
| 05B Mac 外观 | ✅ | ✅ | 避开 P2-09 的连接构造文件，与 05A 的同名测试文件串行 |
| 06A iOS 分屏 | ✅ | ✅ | **先等 P2-09 释放 `TerminalStore.swift` 等文件** |
| 06B iOS 外观 | ✅ | ✅ | P2-09 已改控制器及其扩展，需等待释放 |
| 两端流程说明、SwiftUI 原型、快照 | ✅ | ✅ | 独立 `Prototypes/` 与 `design/`，不接真实 Core |
| 05C / 06C 生产接线 | ❌ | ❌ | 2b-2 明确禁止提前接入 |
| 05D / 06D 管理实现 | 不建议 | 不建议 | 先原型，待各自 C 合入 |

当前 [ACTIVE.md](docs/refactor/cards/ACTIVE.md) 仍列有 P2-09、2b-1b-i 占用。实际查看 P2-09 worktree 后，iOS 占用范围比只看任务名称更大，包括 `TerminalStore.swift`、两份控制器文件、`TerminalSessionPage.swift` 等。

并行卡建议使用独立 worktree 跑全量门禁，避免其他卡的文件变化导致 `STALE`。

### 2.5 旧渲染与 `guardedParser` 的删除归属

详见 [P2-04.result §8](docs/refactor/cards/P2-04.result.md#L250)。

**05C 删除 Mac 独占旧路径：**

- `Apple/Metal/MetalTerminalRenderer.swift` 及 `+Encoding`。
- `MetalRowBuilder*`、`MetalCursorAndOverlayBuilder`、旧纹理与缓冲适配。
- `TerminalDisplayScheduler`、旧 Caret、Deadline、Mac CG 绘制和 `MTKView`。
- `setUseMetal`、`setMetalRendererEnabled`、`toggleMetalRenderer`、`applyMetalRendererPreference` 及菜单、设置、测试旧分支。
- App 对 `LocalProcess`、`LocalProcessTerminalView` 的全部引用。
- SwiftTerm `LocalProcess` 的旧私有合并器，处理仍在使用它的包内调用方。

保留共享 `GlyphAtlas`、CoreText 栅格化、shader、pipeline、程序化字形底层。

**06C 删除 iOS 独占旧路径：**

- `MobileTerminalRowShaper*`、`MobileProceduralGlyphRenderer`。
- `MobileTerminalView.draw(_:)` 终端 CG 路径。
- 视图自建的解析器、重复按键编码、搜索与选区实现。
- `feed` 保存恢复 `yDisp`、5,000 行硬编码。
- 旧 PTY 记录与平台同步输出合并入口。

**最后合入生产内核接线的一方承担共同删除责任。** 建议 Claude 明确指定 05C、06C 的合入顺序，默认由 06C 收尾。如果顺序反转就由 05C 承担。不能等到 05D 或 06D 的管理界面完成后再删。

共同删除清单：

```text
Terminal.guardedParser
Terminal.swift 的旧引擎兼容条件
EscapeSequenceParser.swift 的兼容分支
Checkpoint/TerminalCheckpoint.swift 的兼容入口
Concurrency/TerminalStateGuard.swift 的过渡判断
KittyGraphics.swift 的兼容分支
AppleTerminalView.swift 的 committedViewport 与旧直绘路径
CommittedViewportSnapshot
captureCommittedViewport
shouldHoldCommittedViewport
MetalColorSpace.swift 仅供旧路径使用的 TTColor 重载
TerminalOutputCoalescer 旧同步 [UInt8] / Data 接口
```

特别提醒，**P2-04 交接清单遗漏了 `KittyGraphics.swift` 中的 5 处 `guardedParser`**，涉及第 158、751、763、1159、1296 行。收尾时必须按实际搜索结果逐处审计，还要保留真正必要的所有权校验。

`AppleTerminalView.swift` 当前最外层为 macOS 条件编译。05C 能直接删除的旧绘图实现应当随 05C 删除，最后合入方负责确认无剩余兼容路径。

---

## 三、体验方案

### 3.1 体验主张

我建议这一阶段围绕一句话组织：

> **打开就看见，切换不串屏，翻阅不跳动，恢复时知道自己连接的是谁。**

终端内容保持实色、稳定。会话名、路由、连接状态、控制权与存档提示集中在终端附近的功能层。正常使用时尽量安静，需要用户处理时才提升视觉权重。

符合 [PLAN §5.2](docs/refactor/PLAN.md) 的终端优先、路由可见、监控安静、键盘优先和克制动效。

下表中标为「契约」的是既有验收标准，标为「建议」的是我建议增加的 App 集成测试。

### 3.2 体验与验收矩阵

| 场景 | 用户感受到的变化与主要风险 | 验收口径 |
|---|---|---|
| 新开终端 | 打开后立即看到对应内容，避免空白、闪黑和错误会话残影 | **契约**：本机新标签至有效内容 P95 ≤100 ms，另报 Shell 启动耗时 |
| 冷启动恢复 | 先看见上次画面和历史，再续接输出 | **契约**：5 会话各 1 万行，冷启动至上次画面 ≤300 ms；合法存档恢复途中无空终端帧 |
| 标签切换 | 已打开终端切换时保持原阅读位置，隐藏会话不浪费 GPU | **契约**：已有标签首帧 P95 ≤2 帧；后台恢复本地画面 P95 ≤50 ms。建议真实 App 连续切换 100 次，错误会话像素为 0 |
| 分屏 | 新窗格独立输入、独立历史、独立选区；关掉主窗格后其他窗格继续工作 | **建议**：同主机、跨主机、嵌套分屏、关闭主叶、拖动比例、焦点循环、广播、跨窗口迁移全部录屏；非广播输入误投 0 次 |
| 连续拖动缩放 | 字体保持清晰，窗口变大时不会列数反向减少，拖动期间持续更新 | **契约**：相同行列不重复发送 resize；连续变化合并过期请求，最终尺寸必达；不拉伸旧字形；DEC 与 resize 交叉无无限冻结 |
| 字体与主题 | 所有会话外观一致，单窗格临时缩放独立，主题切换不引发整屏闪动 | **契约**：纯主题、强调色、选区、搜索高亮变化 `shapeRow` 增量为 0；字体、scale 变化按需重排。建议检查中英文、Emoji、Powerline、Box/Block、OSC 自定义颜色 |
| 翻阅历史 | 持续输出时仍停留在正在阅读的内容 | **契约**：满缓冲裁行不漂移；vim 备用屏退出恢复主屏锚点；真实锚点被裁掉时停在最近历史 |
| 输入延迟 | 高速输出时仍能正常输入、移动光标及操作 TUI | **契约**：本机真实回显 P95 ≤1 帧、P99 ≤2 帧；远端扣 RTT 后同目标，同时公布真实延迟；空闲及 50 MiB 输出负载分别验收 |
| 搜索、选区、复制 | 屏幕上点中的字符和复制结果一致 | **建议**：字符矩形误差 ≤1 物理像素；软折行不插入换行，硬换行保留；中文宽字符、组合字符、Emoji、反向拖选、裁行与 reflow 竞态全部通过 |
| 中文输入法 | 候选窗跟随实际输入位置，隐藏光标的全屏程序也能输入 | **建议**：系统拼音输入在普通 Shell、vim、tmux、claude 测试，覆盖底行、末两列、跨行组合、取消与提交，重复提交 0 次，预编辑进入复制及存档 0 次 |
| VoiceOver | 可以逐行阅读当前终端、知道焦点、会话与连接状态 | **建议**：Mac、iPhone、iPad 真机走查；主题切换、光标闪烁、历史回放均不产生重复朗读；状态变化有文字表达 |
| 低电量与隐藏 | 最小化或转入后台后终端安静，回来立即显示 | **契约**：静止关闭闪烁 60 秒 GPU 提交 0；开启闪烁约 120 次相位更新；隐藏窗格提交和唤醒 0；低电量上限 60 Hz |

### 3.3 渲染接线必须保持的体验语义

有几项需要直接写入 05C / 06C 的 DoD。

**每个窗口一个渲染线程，每个窗格一个 Surface。**

- Mac 多个 `NSWindow` 独立调度，iPad 多个 `UIWindow` 同理。
- `attachPane`、`detachPane`、`movePane`、截图全部异步。
- 渲染线程通过 `CAMetalLayer.nextDrawable()` 按需取缓冲。
- 显示节拍只负责持续交互节奏，离散输入立即唤醒。
- 不在平台层增加第二个 scheduler、刷新定时器或 GPU 同步等待。
- iOS 在 [Config/iOS-Info.plist](Config/iOS-Info.plist) 配置并检查构建产物中的 `CADisableMinimumFrameDurationOnPhone = true`。

**用户操作依据已经呈现的画面。**

`TerminalPresentedSnapshot` 是平台命中测试、链接、选区手柄、IME、VoiceOver 的统一坐标依据。完整历史读取走 Core 异步接口。

特别要防止：

- 输出不停刷新时，用户选中第 100 行，复制却得到下一批复用行。
- 切换标签后的第一下点击落到上一会话。
- 调整字体后 IME 候选框仍使用旧字符尺寸。
- 已经裁掉的选区被悄悄改成第 0 行。
- GPU 完成回调晚到，使旧账号、旧窗格的图像重新出现。

**恢复期间始终保留同一会话的最后有效画面。** 切换到其他会话时，旧画面立即失去展示资格；等待新画面期间只允许目标会话自身的背景。需要同时验证 `A → B → B`、B 处于 DEC 同步输出、旧 GPU 帧已提交等情况。

**截图也要迁移。** [P2-04.result §8.3](docs/refactor/cards/P2-04.result.md#L269) 已列出旧截图与基准调用点。使用返工后实际的窗口渲染线程异步 `captureOffscreen` 接口，避免沿用结果文件早期的同步 Surface 截图写法。

### 3.4 断线、恢复与存档提示

我建议把三个维度分开表达，避免一个 `connected` 状态承载所有含义：

- 当前显示什么画面。
- 当前是否附着到真实进程。
- 当前是否有写入权限。

建议的终端标题区示意：

```text
prod-db 2          直连 · 18 ms          正在重新连接
──────────────────────────────────────────────
$ tail -f /var/log/app.log
……保留最后有效输出……
```

恢复过程中：

```text
prod-db 2          上次画面 · 14:32       正在续接
```

获得宿主确认后：

```text
prod-db 2          直连 · 18 ms          已恢复会话
```

状态表达建议如下。

| 真实状态 | 用户看到的文案 | 动作与持续方式 |
|---|---|---|
| 账号或宿主归属待验证 | 正在验证会话 | 不显示旧标题、目录和内容 |
| 本地画面恢复成功 | 上次画面 · 14:32 | 显示历史，等待真实附着结果 |
| 网络暂时中断 | 正在重新连接 | 保留画面，详情显示重试进度 |
| 原进程续接成功 | 已恢复会话 | 短暂确认，随后回到常规路由信息 |
| 原进程已不存在 | 上次画面 · 会话已结束 | 持续展示，可明确选择「重新连接」 |
| Shell 已替换 | 已建立新终端 | 单次提示，旧输入不得补发 |
| 回放存在缺口 | 部分输出未能恢复 | 单次明确提示，详情保留记录 |
| exclusive 旁观 | 正在旁观 · 只读 | 持续展示，拒绝写入有反馈 |
| shared 旁观 | 正在旁观 · 可输入 | 依据真实 `canWrite` 允许输入 |
| 输入没有送达 | 部分输入未发送 | 一次提示；可附未发送字节数 |
| 存档失败 | 暂未保存最新画面 | 低干扰持续状态，成功写入后清除，需 Claude 补接口 |

不能把 `.restored` 当成已经连上，也不能把 `.ended(nil,nil)` 当成宿主进程已经确认退出。

### 3.5 关闭与恢复的关键状态机

这是我认为比 Metal 切换更容易出用户事故的部分。

目前 [Mac Driver 关闭路径](App/macOS/Terminal/Session/TerminalConnectionDriver.swift#L165) 和 [iOS stop](App/iOS/MobileTerminalSessionController.swift#L385) 都存在先取消消费、后请求关闭的问题。iOS 还会提前删除旧记录。

平台接线必须改成：

| 用户动作 | Core 调用 | 用户结果 |
|---|---|---|
| App 后台、正常退出 | `saveCheckpoint()`，按生命周期分离 | 尽力保存，托管进程不结束 |
| 关闭标签，保留会话 | `await detach()` | 最终存档完成后移除标签，可再次附着 |
| 结束会话 | `await close()` | 等宿主确认；标签还在时保留最后画面 |
| 关闭已结束标签 | `await forget(terminating: false)` | 删除对应存档 |
| 忘记会话，保留进程 | `await forget(terminating: false)` | 删除存档，不结束宿主进程 |
| 忘记并结束 | `await forget(terminating: true)` | 只在宿主确认结束后删除 |
| 宿主拒绝结束 | 保持 Core 和事件消费 | 页面、存档及会话全部保留，明确提示原因 |

严格采用 [2b-1b-ii §7](docs/refactor/dispatch/P2-02b1b-ii-agy.md#L347) 的裁定。

必须覆盖关闭拒绝、关闭超时、断链、EOF、协议错误、重复点击、关闭期间收到旧输出、退出账号与迟到存档并发。任何未确认的结束都不能误删记录。

### 3.6 每主机只认证一次

沿用 [P1-00 Q47](docs/refactor/cards/P1-00-interface.md#L210)，此项应该成为 05C、06C 的硬验收条件。

**同一个已认证主机身份下，增加标签或分屏只增加 PTY 通道。**

建议统一测试：

1. 对同一主机依次开 3 个标签和多个分屏。
2. 同时开启监控、SFTP、端口转发。
3. 关闭其中一个窗格，其余保持连接。
4. 重新附着已有托管会话。
5. 并发打开多个相同身份的终端。
6. 分别验证 sshcore 和 OpenSSH 兼容路径。

预期同一有效认证周期内，认证交互最多一次，连接复用有真实证据。切换账号、目标身份或发生确需重新认证的断线另行统计。

不得通过缓存明文口令、把凭据放进存档或 `labels`、另建平台认证池来实现。

### 3.7 哪些必须先出 SwiftUI 原型

依据 [PLAN §5.3](docs/refactor/PLAN.md)，建议区分内部实现替换与用户可见的新流程。

| 内容 | 是否先审批 | 原因 |
|---|---|---|
| 05A 原有分屏布局的数据模型替换 | 无须新页面原型 | 保留现有视觉结构和操作方式，做前后截图对照 |
| 06A 原有双终端分屏模型替换 | 无须新页面原型 | 不改变现有伴随布局 |
| 外观偏好存储迁移 | 无须 | 仅内部存储变化 |
| Metal 内核、解析队列、输入映射 | 无须 | 通过既有画面、像素与交互回归验收 |
| 新的断线、恢复、旁观、存档提示 | **需要** | 新状态表达直接影响用户判断 |
| 关闭标签、结束、忘记的操作流程 | **需要** | 涉及进程终止和历史删除 |
| Mac「这台 Mac 上的会话」 | **需要** | 新增管理入口及权限操作 |
| iOS 恢复入口、存档列表与重新连接 | **需要** | 涉及恢复目标和新旧进程区别 |
| iPad 新增多窗格布局、改变分屏操作 | **需要** | 主要交互变化 |
| 三端「回到最新」与输入跟随设置 | **需要，归 P2-07** | TASKS 已明确要求 |

我建议先行准备两组设计目录：

```text
docs/refactor/design/terminal-session-state/
docs/refactor/design/terminal-session-management/
```

各自包含流程说明、状态表、SwiftUI 假数据原型、快照、设计审查报告。覆盖 Mac、iPhone、iPad，浅色与深色、默认字号与大字号。通过 Claude 与用户审批后直接接线。

设计依据包括 apple-design 技能中的：

- `loading.md › Best practices`，要求尽快呈现内容。
- `feedback.md › Best practices`，要求反馈可访问。
- `accessibility.md › Vision`，要求颜色以外也能传递信息。
- `split-views.md › Platform considerations`，要求适应窗口宽度和合理分隔尺寸。

实现前后分别审查可访问性、平台惯例、排版与颜色材质、交互反馈、文案五个维度。Critical / High 必须为 0。当前没有新原型和真机截图，因此不能预先宣称通过设计验收。

---

## 四、需要 Claude 或用户裁定的问题

这里分两类。第一类影响是否有能力完整接入，建议在 05C / 06C 派发前冻结。第二类属于用户体验取舍，可以通过原型一起定稿。

### 4.1 Claude 接口裁定

| 问题 | 我的推荐 | 理由 |
|---|---|---|
| **① 冷恢复后怎样取得控制权？** | 增加经过 Core、transport 的显式申请控制能力，恢复成功但只读时提供真实「申请控制」 | ii 明确冷恢复使用 `.observe`、无 lease。当前公开 Core 和 transport 缺少申请控制入口，独占会话可能恢复后只能看 |
| **② 选区锚点如何从平台进入 Core？** | 公开接受 `TerminalAnchoredSelectionRequest` 的 Core 入口与拒绝结果 | SwiftTerm 已有锚定选择能力，当前 Core 只公开普通 range/word/line，平台不能越层取 guard |
| **③ 搜索上一个、下一个命中如何实现？** | 补定 Core 当前命中导航、结果索引和滚动定位接口 | §5.2.1 已明确导航接口待补，当前 worktree 只返回 `matchCount/truncated` |
| **④ 字体度量、调色板和运行中偏好怎样进入引擎？** | 补定 Core 有序提交 cell metrics、布局尺寸、引擎颜色、运行中 scrollback 更新能力 | 当前 Core 初始化读取部分偏好，直接 `resize(size)` 无法完整表达图片度量、OSC 调色板和动态修改 |
| **⑤ 本机 cwd、启动命令和 Hook 环境怎样传给 netd？** | 保留现有 §8.3 允许的本机 POST 创建能力，由受审客户端封装，创建一次后按返回 ID 附着；普通 Shell 沿用标准 PTY 路径 | 当前 `AirTTYPTYTicketOptions` 没有 cwd/command/env，直接统一为普通 `.new` 会丢失现有启动能力 |
| **⑥ Diff、Bot、语义命令槽与端口提示如何迁移？** | 由 Claude 明确只读语义结果、必要模式信息和指定会话的可确认写入接口 | 现有功能读取活终端；`Core.send` 和 `paste` 返回 Void，不能直接替代需要可靠投递结果的操作 |
| **⑦ `scrollToBottomOnInput` 由谁落地？** | 在共享 Store 补齐契约已经规定的字段与行为，P2-07 交付设置入口和最终提示 | 主仓与当前 worktree 的 `TerminalAppearanceStore` 都尚未包含该字段 |
| **⑧ 存档失败反馈** | Core 暴露节流、去重的保存状态，含最近成功时间和失败类别 | `saveCheckpoint()` 为 `async Void`，目前不能可靠地告诉用户保存是否成功 |
| **⑨ 未登录与直连会话的可信归属** | 明确账号及宿主身份来源，无法验证时不落盘、不展示旧档；由连接层明确哪些目标可跨进程恢复 | 防止根据 `labels`、路由、名称推断身份，尤其是 iOS 直连与 MAS 进程内运行 |

其中 ①、②、③、④、⑤、⑥ 会直接影响功能完整性，建议 Claude 集中补一张平台接入接口增量卡。在补齐之前，agy 可以继续 A、B 和设计卡。

Q1/Q2 已经有 [单独收尾卡](docs/refactor/dispatch/P2-02b1b-q12-agy.md)，无需重新裁定原问题。这里的锚点问题特指**平台提交入口**，Q2 的只读访问和 Core 内部 `.word/.line` 修复并未完全覆盖这一层。

### 4.2 用户体验裁定

#### A. 存档失败是否需要持续展示？

**推荐持续、低干扰、可查看详情。**

- 单次临时失败时，当前终端继续工作。
- 保存失败状态持续到下一次成功。
- 显示最近成功保存时间，避免用户以为刚才的内容已经保存。
- 容量受限时说明「最新画面暂未保存」。
- 无需每 30 秒重复弹窗，不占终端输出行。
- 敏感会话与访客会话属于明确的不存档策略，不能伪装成写入失败。

这是 [BACKLOG.md](docs/refactor/BACKLOG.md#L87) 明确留给 P2-05/06 派发前的裁定项。我推荐本阶段就解决，因为用户一旦形成「可以随时强退」的预期，静默失败的代价很高。

#### B. iOS 存档从哪里恢复？

**推荐复用现有终端 Tab 的「会话记录」区域。**

建议分组：

```text
终端

正在进行
  prod-db                 Mac Studio · 直连
  build-agent             MacBook · 正在旁观

上次画面
  staging                 今天 14:32 · 会话已结束
  test-server             昨天 21:09 · 直连 SSH
```

- 同账号且对端仍托管的会话，点击恢复已有 PTY。
- 直连 SSH 的上次画面，点击先进入可阅读、复制、搜索的历史画面。
- 真正创建新 Shell 必须明确选择「重新连接」。
- 新建终端始终明确为新建，避免自动选择同一主机下不确定的旧会话。
- 收件箱、通知和工作区深链按会话身份进入相同恢复流程。

不新增顶级 Tab，不提前重构阶段 4 的信息架构。

#### C. 启动时是否自动恢复全部会话？

**推荐立即恢复上次窗口与标签布局，其他会话通过完整列表找回。**

按现有 §6.3，应为合法存档和可附着的托管会话建立恢复入口，不能只恢复最近一个。建议 Claude 明确是否允许非前台标签延迟建立网络附着，以控制 64 个托管会话场景的资源成本。

无论采用哪种网络调度，都必须先校验身份，先显示合法本地画面，不等待网络，不重复创建 Shell。

#### D. 关闭标签默认做什么？

**推荐 `⌘W` 和触控关闭标签默认分离并保留会话。**

「结束会话」作为独立的破坏性动作，需要明确确认。「忘记会话」明确说明是否同时终止进程。

当前 Mac 本机已经存在“关闭标签即终止进程”的确认文案，迁移时必须同步调整。否则用户会对新旧行为产生误解。

#### E. iPad 是否立即开放 8 个窗格？

**推荐共享模型支持 8 叶，首版移动端继续保持现有双窗格操作，新增多窗格交互待原型批准。**

Mac 按契约开放 8 叶。iPhone 不超过 2 叶。iPad 应首先验证窄窗口、外接键盘、Stage Manager、分屏伴随模式，再确定多窗格上限与入口。

#### F. 外观迁移是否保留旧字号？

契约 §7 已明确旧偏好键直接删除，建议遵守。需要单独裁定的是移动端字号范围。

当前 iOS 为 9～24 pt，共享 Store 为 10～22 pt。建议 iOS 基础显示字号遵守 PLAN 最小 11 pt，并通过动态字体与布局版本适配大字号。Mac 保持最小 10 pt。

#### G. Mac 会话列表需要显示哪些操作？

遵循 §8.2 与 §11：

- 主行使用会话名，OSC 标题独立显示。
- 副行显示开启设备、连接状态、共享到期时间。
- 本机列表订阅 `ConnectionEventState.ptySessions`，禁止轮询。
- 对端列表打开时和操作成功后主动获取。
- 重命名、结束调用 `PTYSessionService`。
- 撤销共享使用现有 [MeshDaemonController.revokeShare](App/macOS/Mesh/MeshDaemonController+PeersAndShares.swift#L337)。
- 主人可以管理共享访客的会话，但不能附着窥看访客终端。

没有真实后端能力的操作不显示。尤其是「申请控制」，必须完成接口接线后才能进入正式 UI。

---

## 五、P2-08 还要验什么

[P2-04.review.md](docs/refactor/cards/P2-04.review.md) 已经补记 12 月 14 日的冷启动对齐测试通过。

独立宿主 60 Hz 的补测结果：

| 项目 | P95 |
|---|---:|
| 冷启动新窗口首帧 | 56.70 ms |
| 仅内核段 | 40.76 ms |
| 预热新窗格 | 33.23 ms |
| 恢复可见 | 32.58 ms |

冷启动补测 `timeout = 0/1000`。这一项已经闭环。

真实 App 仍须按照 [P2-00 §9](docs/refactor/cards/P2-00-interface.md#L861) 单独验收：

1. **Mac ProMotion 120 Hz、iPhone 真机刷新率。**
2. **真实 App 冷启动、窗口、切换标签、恢复可见。**
3. **真实 PTY 输入至目标字符实际呈现。**
4. **真机功耗、低电量、物理外接屏热切换。**
5. **iOS 构建产物、系统输入法、VoiceOver 联调。**

另保留全部原有性能指标：

- 50 MiB `cat` 吞吐不低于 P0 基线，主线程占用下降。
- 10 万行历史滚动 Mac ProMotion ≥120 fps，iPhone ≥60 fps。
- 大量输出同时滚动，最差 1 秒窗口分别 ≥110 / 55 fps。
- 连续交互 P99 帧间隔 ≤2 帧，正常负载最长 ≤4 帧，超过 50 ms 停顿为 0。
- 5 会话并行内存不高于同设备、同构建、同数据集的基线。
- 渲染拷贝及视口操作持锁最大值 ≤0.5 ms，逐次统计超限次数。

**有一个性能风险应提前告诉用户。** P2-04 的 60 Hz 最小宿主按需取缓冲探针，随机相位输入到呈现 P95 约 32 ms，已经高于 60 Hz 单帧时间。完整真实 PTY 链路要达到 P95 一帧非常有挑战。

建议保留契约绝对目标，由 05C、06C 提前采样，P2-08 做最终裁定。不要把 P2-04 的「相比同场景探针额外 ≤0.5T」作为真实 App 已经达到一帧的证明。

测量只认可包含目标内容的非零 `presentedTime`，每条件至少 1,000 个随机相位样本，超时和丢弃完整计入。模拟器、离屏截图与 GPU 完成时间不能冒充有效呈现。

---

# 六、第一段派发卡草案

以下可以直接交给 agy。建议 Claude 先在 TASKS 中登记该子卡及其独立依赖。

---

## P2-05A · macOS 终端分屏统一到 TerminalSplitTree

你是 AirTTY 重构执行代理 agy。

### 0. 唯一目标

将 macOS 现有终端分屏的布局、焦点、拆分、移除、比例调整全部迁移至已实现的 `SSHMonCore.TerminalSplitTree`，删除 App 中重复的两套分屏树及其算法。

保留现有页面布局、键盘操作、会话生命周期和业务功能。

本卡独立合入、独立验收，不接入 `TerminalSessionCore`，不切换渲染器，不修改连接层。

### 1. 前置与阅读

依赖 P2-02a 已通过审查。

先读：

1. `GEMINI.md`、`docs/refactor/PLAN.md`，重点为执行总则、阶段 2、页面规范。
2. `docs/refactor/TASKS.md`、`docs/refactor/cards/ACTIVE.md`。
3. `docs/refactor/cards/P2-00-interface.md` §7、§10。
4. `docs/refactor/cards/P2-02.result.md` 的 2a、行为差异与测试迁移。
5. `Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSplitTree.swift`。
6. `Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalSplitTreeTests.swift`。
7. `.claude/skills/apple-design/SKILL.md`。

确认 Claude 已登记 P2-05A，检查实际工作区差异与 ACTIVE 文件归属。若存在冲突，停止冲突文件，记录在结果中。

最多使用 3 个子 agent。不得 commit、push、建分支，不修改系统网络配置，不上传任何文件。

### 2. 允许修改的生产文件

以 `App/macOS` 为根目录。

```text
Terminal/Session/TerminalSplitContainer.swift
Terminal/Session/TerminalSplitNode.swift
Terminal/Session/SSHTerminalSession+SplitPanes.swift

Terminal/Views/TerminalSplitTreeView.swift
Terminal/Views/TerminalStageView.swift
Terminal/Views/TerminalSplitDividerView.swift
Terminal/Views/SplitDividerGrabNSView.swift
Terminal/Views/SplitDividerHandleRepresentable.swift

Workbench/WorkbenchCommandRouter.swift
```

`SSHTerminalSession+SplitPanes.swift` 仅允许修改分屏相关入口，不改外观、认证、终端输出与连接行为。

允许修改对应分屏测试，包括：

```text
App/Tests/SSHMonAppTests/
    TerminalSplitAndPasteSanitizationTests.swift
    TerminalSplitAndPasteSanitizationTests+MenuAndMetal.swift
    TerminalSplitPolishTests.swift
    TerminalArchitectureUpgradeTests+PaletteAndSplits.swift
```

允许新增职责明确的 App 分屏测试文件。

### 3. 禁止范围

不得修改：

- `mesh/**`
- `Packages/SSHMonKit/**`
- `Packages/SwiftTerm/**`
- `App/iOS/**`
- `TerminalConnectionDriver.swift`
- `SSHTerminalSession+Connection*.swift`
- `Workbench/LocalPTY*.swift`
- 认证、凭据、连接目标与重连代码。
- Metal、CG、解析器、输入编码及输出合并器。
- 其他任务的结果文件和接口契约。

不得新增页面、设置、开关、临时模型或持久化格式，不在本卡实现跨启动恢复。

### 4. 实现要求

#### 4.1 唯一布局状态

`TerminalSplitContainer` 持有且只持有一份 `TerminalSplitTree`。

```swift
private var tree: TerminalSplitTree
```

初始化使用主会话已有 UUID。

视图与代码需要的根节点、叶子顺序、数量、焦点全部从 `tree` 派生。不得另存 `layoutRoot` 或第二份可写焦点状态。

叶子只保存会话 UUID。平台继续负责：

- 主会话与伴随会话对象的生命周期。
- UUID 到会话的映射。
- AppKit 第一响应者。
- 广播输入开关与分发。
- 跨主机目标选择及当前目录继承。
- 未读、响铃、审批状态的聚合展示。

不得把会话对象放回共享树。

#### 4.2 全部树操作迁移

| 操作 | 唯一实现 |
|---|---|
| 初始化 | `TerminalSplitTree(leaf:)` |
| 分屏 | `tree.split` |
| 关闭窗格 | `tree.remove` |
| 更新比例 | `tree.setRatio` |
| 设置焦点 | `tree.focus` |
| 读取顺序 | `tree.leaves` |
| 方向邻居 | `tree.neighbor` |
| 全部等分 | `tree.equalize`，仅用于现有对应操作 |

现有下一窗格、上一窗格继续按阅读顺序循环。方向导航使用几何邻居，不能改变这两类操作的既有语义。

单个分隔条双击恢复 0.5，只重置该分隔条，不能误调用整树等分。

#### 4.3 统一限制

按照 P2-00 §7 与 P2-02a 的已确认行为：

- 上限使用 `TerminalSplitTree.maxLeaves`，当前为 8。
- 比例由共享树限定在 0.1～0.9。
- 初始比例 0.5。
- 无效比例、重复 UUID、错误目标处理复用共享实现。

删除 App 内独立的 6 叶上限、0.2～0.8 限制及重复 clamp 算法。

窗口太小时可以在视图层处理实际可用尺寸，不能反向生成第二套布局模型。

#### 4.4 保留现有会话行为

- 同主机分屏继承当前目录。
- 跨主机分屏不得继承源主机目录、凭据或错误的跳板配置。
- 关闭主窗格后，存活的伴随窗格继续工作。
- 关闭非最后窗格不得关闭整个标签。
- 分屏失败时不得遗留被创建但不属于树的会话。
- 达到 8 叶时，第 9 次请求必须在创建会话前被拒绝。
- 只剩一个窗格时关闭广播输入。
- 分屏内输入、菜单、焦点、未读、响铃、连接数量保持原有行为。
- 不新增认证请求，不改变同主机连接复用策略。

#### 4.5 视图迁移

`TerminalSplitTreeView` 直接递归展示 `TerminalSplitTree.Node`。

遇到 `.leaf(UUID)` 时通过容器解析会话对象。不得通过 `buildSplitNode` 重新构建包含会话对象的镜像树。

视图边界负责 `Double` 与 `CGFloat` 的转换。分隔条拖动、鼠标状态、双击复原和现有 resize 时机保持一致。

### 5. 必须删除

```text
App/macOS/Terminal/Session/TerminalSplitNode.swift
SplitNode
TerminalSplitContainer.LayoutNode
SplitAxis
buildSplitNode(from:)
layoutRoot
replacingLeaf(_:with:)
updatingRatio(splitID:ratio:)
removingLeaf(_:)
```

删除旧树持有的独立焦点状态及重复布局算法。

允许保留查询性质的计算属性，以减少平台调用方重复解析。禁止以 typealias、包装旧树或复制共享算法来通过删除检查。

### 6. 并行文件归属

| 执行者 | 文件归属 |
|---|---|
| 主 agent | `TerminalSplitContainer.swift`、`TerminalSplitNode.swift`、必要的分屏会话入口、集成与结果 |
| 子 agent A | `TerminalSplitTreeView.swift`、`TerminalStageView.swift`、3 个分隔条文件 |
| 子 agent B | `WorkbenchCommandRouter.swift`、分屏快捷键及关联测试 |
| 子 agent C | 分屏生命周期、比例、焦点、对象释放及新增回归测试 |

主 agent 开始前明确每个测试文件的唯一编辑者。子 agent 不得同时修改同一文件。

### 7. 验收清单

以下全部必须有证据。

| 编号 | 验收项 | 通过条件 |
|---|---|---|
| A1 | 初始化 | 单叶 UUID 与焦点一致 |
| A2 | 横向与纵向分屏 | 阅读顺序、方向、焦点正确 |
| A3 | 非对称嵌套 | 几何邻居与共享树结果一致 |
| A4 | 上限 | 8 叶成功，第 9 次拒绝，无多余会话 |
| A5 | 比例 | 0.1、0.9、0.5 边界及复原正确 |
| A6 | 同主机目录 | 继承当前焦点会话目录 |
| A7 | 跨主机目录 | 不继承另一主机目录 |
| A8 | 焦点 | 快捷键、菜单、鼠标点击与第一响应者一致 |
| A9 | 关闭主窗格 | 存活伴随窗格不消失、不复活已关闭主窗格 |
| A10 | 关闭其他窗格 | 只关闭目标窗格，焦点移到正确兄弟节点 |
| A11 | 广播 | 每个有效目标恰好收到一次，源窗格不重复 |
| A12 | 单窗格 | 广播关闭，控制状态一致 |
| A13 | 生命周期 | 关闭和整体清理后无残留 companion 或重复停止 |
| A14 | Codable | 共享树往返保持 ID、比例、焦点，非法布局被拒绝 |
| A15 | 视觉 | 原有工具栏、标题、分隔条、焦点指示与快捷键无非预期退化 |
| A16 | 连接复用 | 分屏代码不引入额外认证或新的连接管理路径 |

保留原有测试的有效行为断言。涉及旧 6 叶和旧比例的断言按 2a 契约更新，并在 result 解释行为变化。不得通过删除测试、跳过测试或放宽其他断言获得通过。

### 8. 验证命令

共享树定向验证：

```sh
swift test --package-path Packages/SSHMonKit \
  --scratch-path .build/p2-05a-spm \
  --filter TerminalSplitTreeTests
```

App 开发期回归：

```sh
./scripts/test-all.sh --only app
```

旧符号删除检查：

```sh
git grep -n -w -E \
'SplitNode|LayoutNode|SplitAxis|buildSplitNode|layoutRoot|replacingLeaf|updatingRatio|removingLeaf' \
-- App/macOS App/Tests
```

结果应为零。同步清理测试中的旧类型描述。

最终门禁：

```sh
./scripts/check-unwired-hooks.sh
./scripts/test-all.sh
```

`--only app` 只计 PARTIAL。最终 direct 必须 PASS，不使用外部 netd 夹具。

### 9. 证据与交付

```text
docs/refactor/cards/P2-05A.progress.md
docs/refactor/cards/P2-05A.result.md

docs/refactor/phase-2-evidence/p2-05a/
    split-tests.txt
    deletion-audit.txt
    test-all-summary.txt
    before/
    after/
```

至少提供：

- 单窗格、横向、纵向、嵌套、8 叶、关闭主窗格后的真实 App 截图。
- 分隔条拖动、焦点切换、广播和关闭的录屏或可重复测试证据。
- 同主机分屏没有新增认证路径的验证记录。
- 每个 agent 的实际修改文件。
- 测试命令、输出摘要、删除检查、全量 summary 原始路径。
- 未完成项与超出范围的问题。

本卡不新增页面。如果执行中发现必须改变用户操作、增加控制项或重做分屏视觉，先停止对应 UI 变化，提交 Claude 按 PLAN §5.3 裁定。

完成后标记待审，由 Claude 按 `REVIEW.md` 审查。不得自行标记通过。

**派发卡结束。**

---

## 七、建议 Claude 现在的调度顺序

1. **立即派 05A**，先消除 Mac 分屏模型重复。
2. 同步准备跨平台「连接、恢复、旁观、存档」流程与原型，先让用户审。
3. Claude 补齐平台接入接口，优先解决冷恢复控制权、选择锚点、搜索导航和本机参数化启动。
4. 05A 通过后派 05B；P2-09 释放文件后派 06A、06B。
5. Q1/Q2、ii、2b-2 全部通过后，派 05C 与 06C，明确最后合入方的共同删除责任。
6. 分别完成 05D、06D，再进入 P2-07 和 P2-08。

我最希望 Claude 优先裁定的是**冷恢复后的控制权**。目前完整存档能够恢复画面，但冷恢复明确从旁观身份开始。如果独占会话没有真实的申请控制入口，用户将看到熟悉的终端，却无法继续输入。这会直接影响阶段 2 最核心的「重开即接回」体验。