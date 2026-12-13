你是 agy（AirTTY 重构的执行代理），执行 **P2-04：共享终端渲染内核**。用 swarm 并行：先由主 agent 完成「阶段 0」，再按「子任务与文件归属」拆给子 agent，子 agent 只改自己名下的文件。

## 先读
1. `AGENTS.md`、`docs/refactor/PLAN.md` §0.1、§1、阶段 2。
2. 契约 `docs/refactor/cards/P2-00-interface.md`：§1（三线程与锁预算）、§5.1、§5.2、**§5.2.1（本卡依据，逐条遵守）**、§5.3、§9.2、§10、§11。
3. `docs/refactor/cards/P2-03.result.md`「P2-04 · 增量帧」与「质询」。
4. 讨论记录（以契约为准）：`docs/refactor/dispatch/P2-04-discuss-codex.last.md`（现状）、`P2-04-design-codex.last.md`（架构）、`P2-04-ux-codex.last.md`（体验）。

## 目标
在 `Packages/SwiftTerm` 内建立 macOS / iOS 共用的终端渲染内核：真实 `TerminalStateGuard` → `TerminalRenderSource`（`bind(to:)` 唤醒 + `copyFrame` 增量帧）→ 每窗格 `TerminalRenderSurface` → `TerminalRowModel` → 不可变 `TerminalRenderScene` → `TerminalMetalRenderer` → 每窗格 `CAMetalLayer`，由窗口渲染线程上的 `CAMetalDisplayLink` 驱动，自适应刷新率。保留现有全部能力（文字、连字、程序化字符、选区、搜索当前命中、OSC 调色板、IME、Kitty / Sixel / iTerm 图片）。**独立于 App、SSHMonKit 与连接层**，在独立测试宿主中验收。

两个里程碑，同一张卡、同一个进度文件，**两者都完成才算本卡完成**：
- **M1**：文字全链路（唤醒、帧、调色板、清屏提示、搜索当前命中、RowModel、场景、Metal、渲染线程、恢复、截图）。
- **M2**：图片全链路（解析端图片语义 → 帧中 placement 与资源引用 → GPU 纹理缓存与生命周期）。

## 不做（契约 §5.2.1）
- 不接 App、不改 `ST/Mac/**`、`ST/iOS/**`、`ST/Apple/AppleTerminalView.swift`；生产 App 继续用现有渲染入口。不加新旧渲染器开关、实验配置或双渲染。
- 不删 CG 路径、`MTKView`、旧 scheduler、Metal 开关、旧 `MetalTerminalRenderer`、`MobileTerminalRowShaper`、`guardedParser`（P2-05 / P2-06 负责）。
- 例外：契约 §5.2.1「共享与命名」列出的稳定底层抽到共享位置，旧 renderer 改为调用共享实现，旧的重复实现立即删除，逐项列出。

## 阶段 0（主 agent，swarm 启动前完成并在 progress 记录）
1. 冻结跨子任务的值类型与签名：`bind(to:)` / `TerminalRenderBinding` / `TerminalRenderInvalidation` 原因集合与同步语义；`TerminalFramePalette`、`ImageResourceKey`、placement、输入锚点、`TerminalFrameUpdateHint`、`currentSearchHighlight`；`TerminalPresentationState`、`TerminalRenderScene` 的字段、坐标系与单位；RowModel 输入输出；GPU 实例布局、资源准备与提交结果接口；surface 生命周期与完成回调的代次规则。跨任务边界优先用 struct / enum / 具体函数签名，只有时钟、display link、GPU 提交等需要测试替换的边界用协议。
2. `Package.swift`：最低版本 macOS 15、iOS 17；`Shaders.metal` 以 `.process` 声明；删除 `Resources/Shaders.metal.txt`；`MetalPipelineLibrary` 改为 `makeDefaultLibrary(bundle: .module)`，删除运行时源码编译与候选 bundle 搜索。**先做最小构建验证**：macOS `swift build` / `swift test`、iOS Simulator 与 iOS Device 构建都能生成并加载 library、创建全部 pipeline。验证不过，停下写进 progress「质询」。
3. 修复 `GlyphAtlas` 分配失败覆盖在途纹理的问题（契约 §5.2.1「共享与命名」）。
4. 测试替身与固定输入：固定 `TerminalRenderFrame`、固定场景、可注入的时钟 / display link / GPU 后端。

## 子任务与文件归属（swarm）

| Agent | 职责 | 独占文件 |
| --- | --- | --- |
| 主 agent | 阶段 0、共享接口文件、shader 与资源加载、旧 renderer 改调用共享底层、独立测试宿主（macOS 可见 `NSWindow`；iOS 最小 UIKit 宿主）、集成、门禁、结果 | `Package.swift`、新共享接口文件、`ST/Apple/Metal/Shaders.metal`、`MetalPipelineLibrary.swift`、旧 renderer 的调用处、原 shader 测试、`STTests/TerminalRenderIntegration*`、`UPSTREAM.md`、`docs/refactor/cards/P2-04.{progress,result}.md`、`docs/refactor/phase-2-evidence/p2-04-*` |
| A · 状态与帧 | guard 写事务拆分与唤醒、`bind(to:)`、调色板版本与快照、清屏提示、搜索当前命中、输入锚点；M2 的解析端图片语义（`TerminalEventCollector` 图片与 cell 度量回调、资源与 placement 版本、可见 placement 交接、`TerminalCellMetrics`） | `ST/Concurrency/TerminalRenderSource.swift`、`TerminalStateGuard.swift`、`TerminalViewport.swift`、`TerminalEventCollector.swift`、新 `ST/Concurrency/TerminalRender{Invalidation,Frame*,Images*}.swift`；`ST/Terminal.swift`、`ST/KittyGraphics.swift`、`ST/Buffer.swift`、`ST/SixelDcsHandler.swift` 中**仅限**颜色写入路径、erase 标记、图片回调与版本钩子的小范围修改（逐处列出）；对应测试 |
| B · 场景 | `TerminalRowModel`、`TerminalRowCache`（逻辑字形键，有界 LRU）、`TerminalRenderScene`、共享排字（两端统一连字规则）、光标与 IME overlay、选区与搜索、程序化字形几何、CoreText 栅格器 | 新 `ST/Apple/Rendering/Model/**`、`ST/Apple/{BlockElement,BoxDrawing,ProceduralGlyph,ProceduralGeometricAndSextant}Renderer.swift`、`ST/Apple/ProceduralGlyphCanvas.swift`、`ST/Apple/Metal/CoreTextGlyphRasterizer.swift`、`MetalColorSpace.swift`（只抽纯颜色计算）；对应测试 |
| C · GPU 与调度 | 窗口渲染线程（`Thread` + RunLoop + 常驻 `CFRunLoopSource`）、`TerminalRenderSurface`、`TerminalFrameScheduler`（自适应刷新率、清屏合并、闪烁）、`TerminalMetalRenderer`（资源准备、编码、提交、离屏截图）、纹理缓存（M2 图片按字节预算）、故障恢复 | 新 `ST/Apple/Rendering/{Scheduling,Metal}/**`、`ST/Apple/Metal/GlyphAtlas.swift`（阶段 0 修复后）、`MetalAtlasAndTextureStore.swift` 中可共享部分；对应测试 |

- A 用真实 guard 测试，B 用固定帧测试，C 用固定场景与注入的 GPU 后端测试；**任何子任务不得以等待另一子任务的具体实现作为开始条件**。主 agent 最后做真实链路集成。
- 只读：`App/**`、`mesh/**`、`Packages/SSHMonKit/**`、`ST/Mac/**`、`ST/iOS/**`、`ST/Apple/AppleTerminalView.swift`、`ST/Checkpoint/**`（M2 恢复时失效图片若必须改，先写「质询」）、`scripts/**`、契约与其他卡。需要越界时停下写进 progress 的「质询」。
- 并行注意：P2-11 正在改连接层，P2-02b-1a 稍后也会改，二者不碰 SwiftTerm；P2-02b-1b 之后会在 SwiftTerm 加 `resetParserState` 与选区快照，放在独立扩展文件，不改本卡的文件。构建目录只用 `.build/p2-04-*`；`./scripts/test-all.sh` 只在最后跑。

## 硬性要求
- 新代码 Swift 6 严格并发（单独的严格检查命令与证据，不要求旧 UI 在本卡迁移）；单文件 ≤ 500 行，按职责拆分；不得轮询、不得用 sleep 等待、不得用 `try?` 吞掉决定结局的错误；不新增依赖；不 commit。
- 渲染线程不访问活 `Terminal` 或视图树；排字、拷贝、编码、提交都不在主线程；窗口渲染线程不同步等待 GPU。
- 不依赖 drawable 对象身份做断言。已知不稳定测试 `testMetalDisplayLinkFramesRotateDrawablesAcrossSmoothScroll` 在旧路径存在期间保留。

## 验收（全部要有证据）
独立宿主链路：测试字节 → 专用串行解析队列 → 真实 `TerminalStateGuard.feed(_:budget:)` + `drainEvents` + DEC 一次性定时 → `TerminalRenderSource` → 窗口渲染线程 → Surface → RowModel → 场景 → Metal → `CAMetalLayer`。不得只用手工拼装的帧。

1. **线程**：记录解析、拷贝、排字、编码、呈现的线程 ID；每窗口一线程（两窗口、一窗口三窗格）；主线程阻塞 200 ms 时渲染照常；渲染线程人为阻塞时主线程滚动、输入与解析照常；排字阶段注入延迟时解析与主线程视口操作照常推进。
2. **公平性**：同窗口三窗格——A 持续大量输出并触发 atlas 扩容、B 持续滚动、C 光标闪烁或键盘回显；注入 A 的 GPU 背压与图片资源延迟，B / C 仍持续得到绘制机会。
3. **增量与缓存**：冷帧、重复帧、单行变化、滚动一行、全屏重排；行缓存命中、淘汰、再访问符合 LRU 且有界；四个反例（`dirtyLines` 为空但光标移出连字；缓存淘汰后非脏行重建；atlas 增长 / 重置后无错误纹理坐标；仅子行偏移变化时不重新排字但位置变化）。
4. **唤醒**：暂停后新输出、DEC 结束 / 超时、恢复存档、resize、滚动、选区、搜索、呈现参数变化都能唤醒；暂停与通知同时发生不丢；解绑后旧代次不再生效；`copyFrame`、`drainEvents`、`readContent` 不产生通知。
5. **DEC 与清屏**：跨片开启、清屏、局部输出、结束，中间态不上 GPU；超时 150 ms 不续期、无需后续输出；非 DEC 分段清屏不闪白且等待有上限；单独 `clear` 无后续输出按最大窗口呈现。
6. **呈现矩阵**：契约 §5.2.1 行为矩阵每一行各一个测试；字体 / scale 切换由已有帧重建；IME 在隐藏光标的程序中定位正确；搜索当前命中切换不重建索引，平滑滚动余量行也有高亮。
7. **调色板**：OSC 4/10/11/12 改色、`installPalette`、重置、存档恢复都更新快照；一次事务多次改色只发布一次；OSC 查询返回值与显示一致。
8. **图片（M2）**：Kitty（含 Unicode 虚拟 placement）、Sixel、iTerm 行内图片真实进入帧并上屏；同 ID 替换、placement 原地修改、删除、历史裁行、恢复存档、设备重建后无残影、无旧图复活；GPU 纹理字节预算生效；大量不可见图片时拷贝锁不受影响。
9. **刷新率**：注入时钟测 499 / 500 / 501 ms 暂停；光标闪烁单独唤醒且不触发长时间 120 Hz；窗口隐藏时挂起，恢复可见主动重绘。
10. **恢复**：注入在途帧满、资源分配失败、command buffer 失败、表面尺寸为零、设备失效，最新场景不丢、恢复后无需新输出即重绘、持续失败有上限退避不空转；旧代次完成回调不覆盖新状态；提交、GPU 完成、实际呈现分别记录，实际呈现用 `addPresentedHandler` 与非零 `presentedTime` 关联场景序号。
11. **截图**：Metal 离屏截图与屏幕走同一场景与编码路径。
12. **视觉**：固定字体与确定性输入下，两端行布局、字形位置、颜色、图片顺序与实例严格一致；程序化几何与纯色区域像素严格比较；系统字体、CJK、emoji 用各平台 golden 与预先定义的容差。
13. **锁与性能**：benchmark 专用记录锁内结束时间，分别给出等待锁、实际持锁、锁外整理、CPU 帧耗时、呈现延迟的 P50 / P95 / P99 / 最大值与超限次数；拷贝持锁 ≤ 0.5 ms。基准语料：大视口全量冷拷贝、每行大量组合字符与超链接、每帧只改调色板、大量不可见图片而视口少量图片、同 ID 图片反复替换删除、多窗格同时快速滚动与上传纹理、大图解析期间的解析持锁与主线程等待。
14. **体验**：见下方「体验验收」12 项。

命令：
- `swift test --disable-sandbox --package-path Packages/SwiftTerm --scratch-path .build/p2-04-spm`
- 严格并发：对新文件的 Swift 6 严格检查（命令写进结果）。
- TSan：`swift test --disable-sandbox --package-path Packages/SwiftTerm --scratch-path .build/p2-04-tsan --sanitize=thread --filter 'TerminalRow|TerminalRenderScene|TerminalFrameScheduler|TerminalWindowRenderThread|TerminalRenderSurface|TerminalRenderIntegration|TerminalRenderFrame|TerminalRenderInvalidation|TerminalGuardScroll'`
- Release：`AIRTTY_P203_BENCH=1 swift test --disable-sandbox --package-path Packages/SwiftTerm --scratch-path .build/p2-04-release -c release --filter 'TerminalFeedBenchmarkTests|TerminalGuardScrollTests|TerminalRenderIntegration'`（不用 `--build-system native`）
- iOS Simulator 与 iOS Device 构建、最小宿主测试；开启 Metal API Validation 跑一次集成测试。
- `./scripts/check-unwired-hooks.sh`；最后 `./scripts/test-all.sh`，结论须为 PASS。
没有 Metal 设备时如实记录，GPU 测试跳过不算通过。

## 体验验收
依据契约 §5.2.1「体验语义」与 §9。本卡在独立宿主（Release、可见窗口、固定 ASCII/CJK 混合语料、固定字体与 scale）验收渲染内核的用户可感知行为；真实 App 冷启动、PTY 端到端输入、网络、平台手势、系统输入法、VoiceOver 与实机功耗由 P2-05 / P2-06 接线、P2-08 验收，**不得用宿主结果替代**。以下 T 为实际显示节拍（120 Hz 为 8.33 ms，60 Hz 为 16.67 ms）。

阶段 0 额外冻结：`TerminalPresentedSnapshot`（像素 ↔ 文字唯一映射）、`TerminalLayoutSnapshot`、历史锚点形式的选择请求、Surface 策略状态（可见、焦点、功耗、辅助功能偏好）、输入事件到呈现的关联字段。

1. **实际呈现**：每窗格记录输入序号、内容 / 交互 / 布局版本、场景序号、绑定代次与非零 `presentedTime`；重复内容、闪烁、其他窗格的提交不计入有效帧。
2. **首帧**：新建渲染环境至首份有效内容上屏 P95 ≤ 50 ms（预热与冷启动分开统计）；已有窗口新增窗格、恢复可见且已有内容时 P95 ≤ 2T；无需新终端输出即恢复绘制。
3. **交互延迟**：可见回显字节进入解析链路至对应字符实际上屏 P95 ≤ 1T、P99 ≤ 2T；滚动与拖选输入至对应画面 P95 ≤ 2T、P99 ≤ 3T；分别测空闲 500 ms 后首个输入、连续交互、同窗格大量输出、同窗口其他窗格大量输出。
4. **连续性**：10 万行历史 + 50 MiB 输出并发滚动，持续交互最差 1 秒在实际 120 / 60 Hz 分别 ≥ 110 / 55 个有效帧；P99 帧间隔 ≤ 2T；最长相邻有效帧间隔 ≤ 4T；超过 50 ms 的停顿 0 次。拿不到目标刷新率的硬件如实记录实际节拍，不得以定时器结果冒充。
5. **阅读与选择**：命中、选择、链接、复制只经 `TerminalPresentedSnapshot`；新输出、满缓冲裁行、子行滚动、反向拖选、重排时选区不漂移、不指向复用行，复制结果与选中内容一致；「鼠标按下后历史被裁」时请求明确失效；指针与选区误差 ≤ 1 物理像素。
6. **布局稳定**：连续 resize、分屏拖动、字体与 scale 变化无非等比拉伸、空白闪烁、错误裁剪、行列来回跳动、松手后尺寸丢失；单调扩大列数不回退；行列数未变不重排。组合测试：DEC 2026 开启 → 清屏 → resize → 局部输出 → 结束；快速反向拖动；跨 1× / 2× scale；10 万行历史重排（记录 resize 持锁与交互等待）。
7. **文字与输入**：固定语料 `你好，AirTTY`、`中文ABC中文`、`é`、`👩🏽‍💻`、`👨‍👩‍👧‍👦`、`🇨🇳`、`✈️`、`=>  !=  ===  ->  >=`、Powerline、Box / Block，在行尾最后两列与自动换行处列宽正确；Box / Block 在不同 scale、字号、行高下相邻无缝；光标所在 cell 打断连字、离开后下一有效帧恢复，闪烁与选区变化不重新排字；IME 映射（字簇、UTF-16、显示列、矩形）在隐藏光标时正确，预编辑不进入内容与复制结果。
8. **视觉一致**：字体切换普通视口 P95 ≤ 50 ms，复杂字体首次 ≤ 100 ms；深浅色切换在得到新外观参数后 P95 ≤ 2T，同一帧内前景、背景、选区、搜索、光标颜色一致（不混用新旧主题，无白闪）；图片替换、删除、延迟解码与 GPU 故障下无闪烁、错图、旧图复活。
9. **会话隔离**：两个内容与背景色明显不同的 Surface，注入旧提交延迟后快速切换、重新绑定、跨窗口迁移 100 次，逐帧检查错误会话像素为 0；同一会话恢复不出现空帧。
10. **自适应与空闲**：按契约「Surface 策略」表逐行测试（可见聚焦、可见失焦、不可见、尺寸为零、60 Hz、120 Hz、低电量）；保留 499 / 500 / 501 ms 边界；活跃窗口内无变化时不复制帧、不排字、不提交；零星更新单帧唤醒；光标规则（焦点 / 按键立即亮、按键后保持 500 ms、失焦静态、非闪烁偏好）；空闲 60 秒关闭闪烁 GPU 提交为 0、开启闪烁约 120 次、隐藏窗格提交与唤醒为 0。
11. **可访问性接口**：`TerminalPresentedSnapshot` 与最后有效场景一致，可查询可见文本、逻辑行、选区、输入位置、文字矩形，无需访问活 `Terminal`、等待 GPU 或重新排字；`TerminalAccessibilityPreferences` 各项生效（增大对比度只改 AirTTY 自有颜色，不改 ANSI / OSC 色；当前搜索命中有非颜色形态）。
12. **诊断**：契约列出的 signpost 全部打点；宿主提供 Debug 性能 HUD（默认关闭，≤ 4 Hz，不触发终端失效）；按窗格报告显示节拍、实际呈现、丢帧、锁等待、持锁、排字、编码、GPU 完成、交互延迟、缓存占用的 P50 / P95 / P99 / 最大值、样本量、超限次数；正常负载、故障注入、诊断模式分开统计；确认诊断不记录终端文本与输入。

正式性能数据在 Release、HUD 关闭、Metal Validation 关闭时采集；Validation、TSan、故障注入单独跑。暂无实机条件的指标标记「待 P2-08」，凡本卡能独立验证的都必须有测试和证据。

## 交付
`docs/refactor/cards/P2-04.result.md`：阶段 0 冻结的接口、M1 / M2 各做了什么（按子任务）、删了什么（逐个符号）、线程与锁走向、测试命令与输出摘要、锁与帧耗时统计、永久保留文件与 P2-05 可删除文件的逐项清单（并验证新实现不依赖待删类型）、交给 P2-05 / P2-06 的接线与删除清单（含旧测试与 `TerminalPerformanceBaselineBench` 的迁移点、截图调用替换点、旧系统版本判断的清理点）、每个子 agent 改的文件、未完成项。证据放 `docs/refactor/phase-2-evidence/p2-04-*`。
