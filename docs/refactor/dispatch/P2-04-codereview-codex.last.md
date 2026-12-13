# P2-04 只读审查结论

**结论：退回修改，暂不批准 M1 / M2 完成，也不建议 P2-05、P2-06 按现状接线。**

我审查了基线 `c3dfe10` 以来的工作区改动、未跟踪的新渲染内核、派发卡、接口契约、结果文件、测试源码和已有证据。全程只读，未修改文件，未重新运行会产生构建文件的测试。以下区分已有实测结果与静态分析发现的风险。

最重要的四个结论是：

- **所谓 4T 平台下限没有成立。** 探针证明了特定实验配置下的异常延迟，无法证明 macOS 的最低延迟，更无法证明内核没有额外引入延迟。
- **存在跨会话显示旧内容、错误复用图片纹理的路径。** 这是接线前必须解决的正确性问题。
- **恢复机制存在永久丢失最新画面的路径。** 三次重试上限还掩盖了这一问题。
- **验收报告明显高估覆盖程度。** 全量门禁 PASS 属实，但多项独立宿主验收没有达到契约要求，部分测试的断言甚至没有验证报告所声称的性质。

下文 Swift 文件以唯一文件名标注，均位于 `Packages/SwiftTerm/`。证据文件位于 `docs/refactor/phase-2-evidence/`。

---

# 一、阻断

## B1. 4T 平台下限的结论不成立

**证据**

- `p2-04-displaylink-floor-probe.txt:2–29`
- `P2-04.result.md:174–175,180,301`
- `TerminalRenderIntegrationObservers.swift:318–322,341–394`

把探针原始数字重新拆开，可以看到不同的结论。

| `preferredFrameLatency` | 轮次 | 首次 callback | 首次有效呈现 | 有效帧 callback → 呈现 |
|---|---:|---:|---:|---:|
| 2.0 | 0 | 7.1 ms | 71.4 ms | 31.0 ms |
| 2.0 | 1 | 3.8 ms | 70.3 ms | 32.9 ms |
| 1.0 | 0 | 2.5 ms | 69.0 ms | 32.8 ms |
| 1.0 | 1 | 2.1 ms | 68.6 ms | 32.9 ms |

### 1.1 探针本身的问题

**第一，唤醒没有花费 4T。**

`unpause → callback` 只花了 2.1–7.1 ms。约 69 ms 是从解除暂停到首个有效呈现的总时间，其中包括两个 `presentedTime == 0` 的 drawable。

因此，至少需要把唤醒延迟、drawable 丢弃、合成排队三个阶段分开研究。

**第二，所谓稳态样本实际是暂停前的最后一帧。**

`p2-04-displaylink-floor-probe.txt:4,15–22`

每轮只跑四次 tick，随后暂停。以 latency=1.0 第一轮为例：

- tick 2 从 36.2 到 69.0 ms，耗时 32.8 ms。
- tick 3 从 52.5 到 119.0 ms，耗时 66.5 ms。

tick 3 恰好处于实验结束边界，不能用来代表持续运行的稳态。四轮原始记录也都是前两帧为零，没有展示第三帧被丢的样本。

**第三，探针没有留下可独立复现的完整脚本。**

证据只有方法描述和四组输出，缺少以下关键控制变量。

| 条件 | 当前证据 | 审查判断 |
|---|---|---|
| 前台应用、key window | 未证明 | `swift -e` 进程与正常前台 App 运行条件可能不同 |
| 窗口实际可见性 | floating、unlocked | 不足以证明未遮挡、未被系统降级 |
| Layer 层次 | `CAMetalLayer` 子层 | 需要与直接 backing layer 对照 |
| `displaySyncEnabled` | 未记录 | 应明确记录并以 true 为正式基线 |
| `maximumDrawableCount` | 未记录 | 应分别测 2、3 |
| `presentsWithTransaction` | 未记录 | 应明确设置 false 并记录实际值 |
| colorspace、EDR、透明度 | 未记录 | 无法排除额外合成路径 |
| direct-to-display | 未证明 | 普通浮动窗口不满足可直接推断直出的条件 |
| 实际刷新节拍 | `maximumFramesPerSecond = 60` | 仍需从持续呈现轨迹确认 |
| 主 RunLoop | 探针在主线程 | 与内核专用渲染线程配置不同 |

Apple 明确说明 `preferredFrameLatency` 是期望的帧时间预算，macOS 窗口模式可能产生更高延迟。设置 1.0 合法，但没有一帧呈现保证。[Apple 官方说明](https://developer.apple.com/documentation/quartzcore/cametaldisplaylink/preferredframelatency)

此外，Apple 给出的直出条件包括全屏、完全不透明及相应显示条件。把 Metal layer 改为 backing layer 值得测试，也不能直接认定会进入直出模式。[Apple Metal 窗口优化说明](https://developer.apple.com/documentation/metal/managing-your-game-window-for-metal-in-macos)

`presentedTime == 0` 能说明该 drawable 没有获得有效呈现时间，无法单凭这个值确定由 WindowServer 以何种原因丢弃。[Apple presentedTime 文档](https://developer.apple.com/documentation/metal/mtldrawable/presentedtime)

### 1.2 Release 数据自身也反驳了「零额外帧延迟」

`p2-04-release-bench.txt:103–115`

- 冷启动 P95 为 **58.21 ms**，已经低于声称的 69 ms 最小值。
- 连续回显 P95 为 **66.36 ms**。
- 空闲后首键 P95 为 **132.78 ms**。
- 同窗格大量输出时回显 P95 为 **83.05 ms**。

空闲首键接近 **8T**，比探针首个有效呈现多约 4T。即使接受探针在该配置下的结果，仍有明显的额外时间需要解释。

### 1.3 必须怎样重测

建议建立一个完全独立的最小 Metal 宿主，保留完整源代码与逐帧原始记录。

1. 使用正常前台 `.regular` App、key window、实际可见且未遮挡窗口，主线程保持正常 RunLoop。
2. 对照 backing layer 与现有子层方案，固定 SDR、sRGB、不透明背景、关闭 EDR，优先 `framebufferOnly = true`。
3. 固定 `presentsWithTransaction = false`，分别测试 drawable 数量 2/3、latency 1/2。
4. 分别测持续运行至少 300 帧、空闲后单次提交、空闲后连续提交、持续运行期间随机相位输入。
5. 同时保留 callback、`targetTimestamp`、`targetPresentationTimestamp`、commit、GPU start/end、非零 `presentedTime`，记录所有零值与原因分类。
6. 使用 Instruments Metal / Core Animation / Display 轨迹核对合成路径与排队深度。

**在完成该对照实验之前，结果文件必须撤回「平台下限」「内核零额外帧」两项结论。** UX #2、#3、#8 应列为本卡未通过。只有真实 App、PTY 和缺少的实机条件可以延后。

---

## B2. 当前调度方式会放大离散交互延迟，建议先在现契约内优化

**证据**

- `TerminalMetalDisplayLink.swift:24–31,104–119`
- `TerminalRenderSurface.swift:177–184,195–205,223–225,261–264`
- `TerminalFrameScheduler.swift:117–122,141–155,229–239,274–298`
- `TerminalWindowRunLoopRuntime.swift:151–177`
- `P2-00-interface.md:460,482–493,772`

现有系统有两个值得保留的设计：

- 常驻 `CFRunLoopSource` 可以在 display link 暂停时独立唤醒渲染线程。
- 输入序号、输入时间推进和手势已经能够开启短时高刷新窗口。

所以并非每次连续按键都会重新 unpause。

但目前真正的 `copyFrame → RowModel → prepare → encode → submit` 工作仍集中在 display link 回调内。`renderTick` 甚至直接忽略了 `update` 提供的时间信息。解除暂停后第一份可用内容仍需要等待 drawable 回调，再开始主要工作。

### 方案比较

| 方案 | 现契约允许 | 建议 |
|---|---|---|
| 输入事件立即唤醒，提前准备最新场景 | 是 | **首选** |
| 连续输入期间保持 link 活跃，最长 500 ms | 是 | 保留并完善现有实现 |
| 直接使用 `CAMetalLayer` backing layer | 是 | 优先做 A/B |
| `presentsWithTransaction=false` | 是 | 明确设置，当前默认通常已为 false |
| drawable 数量 2 | 是 | 测试能否减少排队，注意资源不足风险 |
| drawable 数量 3 | 是 | 保留吞吐对照 |
| `preferredFrameLatency=1.0` | 是 | 保留，不能作为达标证据 |
| 永不 pause，只降低刷新率 | 否 | 违反静止暂停和空闲唤醒要求 |
| 输入时直接 `nextDrawable()` | 否 | 独立实验可比较，正式采用需要修改契约 |

### 我建议采用的内核路径

```text
真实输入事件
    ↓
常驻 RunLoopSource 立即唤醒
    ↓
开启有界交互窗口，恢复 display link
    ↓
收到实际回显内容失效
    ↓
渲染线程提前 copyFrame / 排字 / 准备资源
    ↓
Update.drawable 到达
    ↓
核对最新场景、绑定与设备代次
    ↓
编码、立即提交
    ↓
addPresentedHandler 确认真正呈现
```

关键点：

- 输入事件可以提前唤醒，不能预绘尚未收到的回显字符。
- 契约中的 `inputAnchor` 是逻辑光标位置，不能代替实际输入事件。
- 提前准备阶段仍在窗口渲染线程执行，按窗格限制工作预算，避免一个窗格独占。
- 没有视觉变化时保持零复制、零排字、零提交。
- 分开记录等待 display link 与实际 GPU 工作耗时。
- 不能依赖连续提交假帧来填满管线。

**这套方案无需修改契约，应该先做。** 但暂时无法承诺一定达到 2T，更不能据此宣称满足严格的回显 P95 ≤ 1T。

如果控制实验仍证明 `Update.drawable` 路径无法满足目标，再由 Claude 修改 `P2-00-interface.md:460` 的 drawable 唯一来源约束，评估事件驱动的直接提交。

直接 `nextDrawable()` 的最大隐患是可能阻塞，Apple 文档说明其可能等待约一秒。[Apple nextDrawable 文档](https://developer.apple.com/documentation/quartzcore/cametallayer/nextdrawable%28%29)

因此即使允许，也应使用受限的异步获取机制，每窗格最多一个待获取请求，不能让它阻塞主线程或共享窗口渲染线程。还应保持唯一 drawable 获取路径，避免两套调度器竞争同一个 layer。

Ghostty、iTerm2、Alacritty、kitty 可以作为对照宿主。没有同机、同显示器、同输入起点与呈现终点的测量前，不建议直接引用其帧数作为达标证据。

---

## B3. Release 延迟测试有真实 Metal 数据，但没有可靠关联对应画面

**证据**

- `TerminalRenderIntegrationUXLatencyBenchmarks.swift:51–81,121–170,227–348`
- `TerminalRenderIntegrationUXContinuityBenchmarks.swift:190–243`
- `TerminalRenderIntegrationLockBenchmarks.swift:19–40`
- `p2-04-release-bench.txt:92–96,102–115`

### 实测结果

| 指标 | 样本 | P95 | 目标 | 结论 |
|---|---:|---:|---:|---|
| 冷首帧 | 5 | 58.21 ms | 50 ms | 不通过 |
| 预热新增窗格 | 8 | 66.26 ms | 33.33 ms | 不通过 |
| 恢复可见 | 8 | 66.34 ms | 33.33 ms | 不通过 |
| 空闲回显 | 4 | 132.78 ms | 16.67 ms | 不通过 |
| 连续回显 | 15 | 66.36 ms | 16.67 ms | 不通过 |
| 同窗格洪峰回显 | 10 | 83.05 ms | 16.67 ms | 不通过 |
| 其他窗格洪峰回显 | 10 | 66.38 ms | 16.67 ms | 不通过 |
| 空闲滚动 | 4 | 132.97 ms | 33.33 ms | 不通过 |
| 连续滚动 | 15 | 66.37 ms | 33.33 ms | 不通过 |
| 同窗格洪峰滚动 | 10 | 83.07 ms | 33.33 ms | 不通过 |
| 其他窗格洪峰滚动 | 10 | 66.31 ms | 33.33 ms | 不通过 |
| 字体切换 | 10 | 66.34 ms | 50 ms | 不通过 |
| 主题切换 | 10 | 66.25 ms | 33.33 ms | 不通过 |

### 具体测量缺陷

**① 回显允许不同帧分别满足验收条件。**

`TerminalRenderIntegrationUXLatencyBenchmarks.swift:233–253`

`hasEvt` 验证存在输入序号对应的呈现事件，`hasText` 单独验证最新快照含 marker，最后又通过 `last(where:)` 选择同会话最后一个事件。

三者不保证属于同一份场景。最后一步甚至不再检查输入序号。

**修改建议：** 以 `submissionID` 关联不可变快照、输入序号、绑定代次和呈现事件，取**第一份真正包含目标 marker 的有效呈现**。起点紧贴实际字节入解析队列。

**② 滚动、主题和字体切换没有证明对应目标画面已经上屏。**

`TerminalRenderIntegrationUXLatencyBenchmarks.swift:256–280`、`TerminalRenderIntegrationUXContinuityBenchmarks.swift:190–243`

滚动只验证输入序号，没有验证目标视口位置。外观切换没有逐次匹配目标布局或外观版本。拖选没有对应完整基准。

**修改建议：** 逐样本验证预期 topLine、subrow、selection、layoutRevision、appearanceRevision 在同一呈现场景中的值。

**③ 样本太少，超时还能被静默丢弃。**

`TerminalRenderIntegrationUXLatencyBenchmarks.swift:283–348`

4、8、10、15 个样本采用当前分位数算法时，P95 和 P99 基本等于最大值。`if let` 会丢弃超时样本，末尾只检查两组非空。所谓连续交互也采用逐次等待上屏后再发下一次的方式，容易锁定显示相位。

**修改建议：** 每种条件按随机显示相位采样，建议直接按 §9.1 的 1,000 次规模建设宿主基准。明确报告发起数、成功数、超时数、丢弃数。超时不能从统计中消失。

**④ 宿主会阻塞主 RunLoop。**

`TerminalRenderIntegrationUXLatencyBenchmarks.swift:35–36,73,176–177,236`、`TerminalRenderIntegrationHost.swift:25–34`

`@MainActor` 上使用条件等待，不代表正常前台 App 的事件处理条件。冷启动计时也已提前创建部分宿主资源。

**修改建议：** 使用异步 XCTest 等待，保持主 RunLoop 可调度，并精确列出冷启动计时包含的对象创建范围。

---

## B4. 跨会话重绑可能把旧帧标成新会话，已有 GPU 提交也缺乏物理隔离

**证据**

- `TerminalRenderSurfaceMailbox.swift:83–115`
- `TerminalRenderSurface.swift:100–113,369–385,431–439`
- `TerminalSurfaceSubmitter.swift:123–126,161`
- `TerminalMetalRenderer.swift:263–268,293,332`
- `P2-00-interface.md:473`

存在一个可以确定构造的顺序：

1. A 会话已有完整帧。
2. 在渲染线程处理 mailbox 之前绑定 B。
3. 再次绑定 B。
4. 第二次绑定覆盖 `pendingRebind`，此时 `previousID == B`，所以 `isCrossSession == false`。
5. 渲染线程保留了此前实际属于 A 的 `frame`。
6. 如果 B 正处于 DEC 2026，`copyFrame` 返回 false。
7. `buildScene` 从最新 `sessionGate.current` 得到 B 的代次，却可能使用 A 的内容。

此时后续提交资格检查也可能通过，因为场景已经被错误地标记为 B。

另外，正在复制 A 的帧时发生重绑，也存在复制来源与构建时读取的代次不一致的问题。

`onCrossSessionIsolation` 为可选回调，现有提交资格检查无法撤回已经交给 GPU 的 drawable。

**修改建议：**

- 以渲染线程实际应用的 sourceID 判断是否跨会话。
- 一次取帧、构建、提交全程持有同一份不可变来源与代次。
- 在提交临界点再次检查资格。
- 跨会话切换必须有强制的 layer 隔离机制。旧 layer 立即失去展示资格，新 layer 先显示目标会话背景。
- 增加 `A → B → B`、复制中重绑、B 尚处于 DEC、旧帧已 commit 四类测试。

### 现有「100 次零错误像素」证据无效

`TerminalRenderIntegrationVisualAndM2Tests.swift:301–366`

100 次循环使用 `FakeTerminalGPUBackend` 和 `.headless`。上一轮提交已经在第 342 行完成，下一轮第 336 行再次尝试完成同一个旧提交，返回结果被忽略。快照为 nil 时也可能没有错误计数。

真正的 Metal 像素验证只在循环结束后分别截取 A、B 两张独立图片。

`TerminalRenderIntegrationPlatformHostTests.swift:205–230` 只做了一次迁移。

因此 `P2-04.result.md:181` 的“100 次迁移逐帧错误会话像素为 0”没有证据支持。

---

## B5. 图片缓存键跨会话碰撞，M2 存在错图与旧图复活风险

**证据**

- `TerminalGuardImages.swift:9–14,41–43,76–88`
- `TerminalImageTextureCache.swift:59–63,118–134,172–179`
- `TerminalMetalSceneEncoder.swift:228–239`

每个独立 guard 都从 `sourceGeneration = 1`、`resourceID = 1`、`revision = 1` 开始。

两个会话的第一张 Kitty 图片可以同时得到：

```swift
ImageResourceKey(sourceGeneration: 1, resourceID: 1, revision: 1)
```

纹理缓存命中使用 `entries[key]`，没有同时检查 sessionID。共享 renderer 下，B 可能直接获得 A 的纹理。异步解码集合、pin、退休资源也有同类问题。

**修改建议：** 在 renderer 内部建立完整缓存身份，至少包含 `sessionID/sourceID + ImageResourceKey + deviceGeneration`，所有查找、异步任务、pin/unpin、退休与淘汰统一使用。无需修改已冻结的公开 `ImageResourceKey` 即可实现内部隔离。

补测两个真实 guard 同时上传相同局部 ID、不同纯色图片，交替绘制并逐帧检查实际像素。

### 异步解码和预算还有三个问题

`TerminalImageTextureCache.swift:145–159,285–318,355–398,449–461`

- 删除或解绑后，旧异步任务可能因为索引已不存在而通过校验，随后重新插入纹理。
- 超预算图片异步解码完成时 `pinForInFlight=false`，可能返回 ready 却没有保留纹理，唤醒后再次解码。
- 全部候选纹理被 pin 时，淘汰无法释放足够空间，后续仍可能直接增加 `activeBytes`。

**修改建议：** 最终插入时原子检查当前有效资源版本与绑定代次，删除保留失效信息。预算按解码后的字节管理，对超大资源提供受限的一次性交接。无预算时明确返回背压，禁止静默同步解码阻塞同窗口其他窗格。

---

## B6. 三次重试会永久丢失最新画面，GPU 恢复不完整

**证据**

- `TerminalRenderSurfaceMailbox.swift:261–293,308–349`
- `TerminalRenderSurface.swift:215–246,302–315,339–350,388–402,431–449`
- `TerminalSurfaceSubmitter.swift:222–229`
- `TerminalFrameScheduler.swift:169–171,248–259`
- `TerminalRenderSurfaceTests.swift:456–484`

### 6.1 第四次被丢弃后，没有恢复保证

提交成功后 `needsPresentation` 已经被清除。连续三个 presented retry 用完，第四次 `presentedTime == 0` 不再安排重试。

如果用户只输入了一次，之后没有新输出，最新内容可以永久没有上屏。

重试次数还是整个 mailbox 共用，较旧提交的成功呈现也能重置新场景的重试状态。

**修改建议：** 保留最新尚未有效呈现的目标版本。前三次可以快速重试，随后采用有上限的指数退避。只有该目标或更新目标真正呈现后才能清除。隐藏时停止计时，恢复可见时主动重试。

### 6.2 旧代次完成可能释放槽位却不唤醒新会话

`TerminalRenderSurfaceMailbox.swift:266–282`

旧提交完成先从 `activeSubmissionIDs` 删除，随后因代次过期直接返回 false，跳过 `waitingForInFlightRelease` 唤醒处理。

当 A 占满在途槽位、B 等待、A 回调过期时，B 可能停在等待状态。

**修改建议：** 资源容量释放通知独立于场景发布资格。旧回调不能发布画面，但必须能够通知当前等待者资源已可用。

### 6.3 退避期间可能丢失主题或变换更新

`TerminalRenderSurface.swift:215–246,388–402,431–449`

呈现状态先写入 `appliedPresentation`，随后若处于 backoff 直接返回。下一次取得的 delta 已经为空，可能继续提交旧场景。

**修改建议：** 将待构建版本、待变换版本保存到持久状态，直到场景实际应用成功。

### 6.4 异步失败与设备重建缺少闭环

`TerminalFrameScheduler.swift:169–171`、`TerminalMetalRenderer.swift:308–318,337–364,409–415`、`TerminalGlyphAtlasManager.swift:337–345`

每次提交就重置退避，持续异步失败可能始终停留在最短退避。设备重建失败只递增代次，未证明能恢复到有效资源。macOS 设备失效通知接入也没有完整证据。

单帧字形超出全部 atlas 页上限后，确定性的容量耗尽仍被当作临时失败重试，同一个场景可能永远画不出来。

**修改建议：** 成功完成后再重置退避，区分永久容量不足与临时分配失败。容量不足采用确定性分批编码方案。设备重建成功后统一切换资源并唤醒所有受影响 Surface。

---

## B7. 提交、GPU 完成、实际呈现三种数据仍然混用

**证据**

- `TerminalMetalRenderer.swift:279–328`
- `TerminalRenderSurfaceMailbox.swift:308–323`
- `TerminalSurfaceSubmitter.swift:165–183`
- `TerminalRenderSurface.swift:271–274,290–295`
- `TerminalRenderDiagnostics.swift:344–369`

真实 macOS drawable 使用了 `addPresentedHandler`，这是正确的。

但还有四个问题：

1. 模拟器与 headless 在 GPU 完成时直接生成正值 `CACurrentMediaTime()`，作为 `presentedTime` 发出。
2. 真实呈现回调把 handler 执行时间填入 `gpuCompletedTime`。
3. mailbox 交互延迟使用该 `gpuCompletedTime` 或当前时间计算，未按实际 `presentedTime` 计算。
4. `submittedTime` 使用 tick 开始时间，内容快照变化也直接标为有效画面变化。

因此，生成快照、统计交互延迟、有效帧计数都可能偏离 §9.1 的定义。

`TerminalRenderIntegrationPlatformHostTests.swift:269–287` 的 iOS 宿主实际使用 `FakeTerminalDisplayLink` 和 `.headless`。这能验证一部分真实 Metal 编码，不能证明 UIKit 屏幕呈现链路。

**修改建议：** 明确区分模拟完成、离屏完成、GPU 完成、真实呈现事件。只有真实非零呈现才能更新正式呈现快照和有效帧计数。使用提交 ID 关联各阶段时钟，按实际可见变化去重。

---

## B8. 锁预算已经出现实测超限，部分 benchmark 名称与计量边界不符

**证据**

- `P2-00-interface.md:51–55`
- `p2-04-release-bench.txt:48–56,94–95`
- `TerminalRenderIntegrationLockBenchmarks.swift:133–135,276,294–327,342–387`
- `TerminalRenderIntegrationUXContinuityBenchmarks.swift:257–277`

C5 同 ID 图片替换删除：

| 指标 | 数值 |
|---|---:|
| 样本量 | 100 |
| P95 | 0.0233 ms |
| P99 | 0.0301 ms |
| 最大值 | **1.6035 ms** |
| 超过 0.5 ms | **1 次** |

契约规定持锁上限 0.5 ms。当前断言主要检查 P95，无法据此判定硬上限通过。

另外：

- C1 部分 CPU 耗时包含离屏 GPU 等待和读取。
- C6 只调用 `prepareResources`，没有完成三窗格持续真实提交和呈现。
- C7 大图测试未充分覆盖真实大图裁剪、解码与重排路径。
- 10 万行 `resize_reflow_hold` 把整个 `resizeSync` 调用耗时作为持锁时间，`scroll_wait` 同样包含操作执行时间。

10 万行滚动等待实测 P99 **45.35 ms**，最大 **69.71 ms**，值得单独定位。

`TerminalStateGuard.swift:337–339,358–366`、`KittyGraphics.swift:1067–1097`、`TerminalGuardImageRelayout.swift:71–111` 还存在图片裁剪处理与历史扫描进入持锁路径的风险。

**修改建议：** 使用真正的锁获得、锁内结束、锁外整理三个时间点。绝对上限按最大值和超限次数验收。图片重处理移到锁外，裁剪优先表达为 UV 与 placement，重排按索引和预算执行。

---

# 二、应改

## S1. 窗口线程生命周期和截图 API 仍存在阻塞与并发风险

**证据**

- `TerminalWindowRenderThread.swift:44–55,73–105,138`
- `TerminalWindowRunLoopRuntime.swift:261,273–305,360`
- `TerminalRenderSurface.swift:320–322`
- `TerminalMetalOffscreenCapture.swift:58–59`
- `TerminalRenderIntegrationPlatformHostTests.swift:161–166,205–230`

主要问题：

- 调用线程创建 display link 并设置 `isPaused`，没有完全满足只由窗口渲染线程操作的约束。
- attach、detach、move 使用同步 semaphore 等待，渲染线程卡住时调用方也可能被阻塞。
- 多个并发停止调用可能同时等待，仅有一次 `stoppedSemaphore.signal()`。
- 公共截图方法直接访问渲染线程的 `latestScene` 与 scheduler，再同步等待 GPU。
- 迁移测试明确丢弃 `backend2`，迁移后仍使用原 renderer，潜在地让两个窗口线程共同操作可变 atlas。

**建议：** 生命周期操作采用异步命令与完成通知。明确 renderer 的窗口归属，迁移时原子切换资源所有者。截图在所属渲染线程冻结不可变场景，异步编码与读取，完成时检查代次。

正常屏幕渲染链路没有发现直接访问活 `Terminal` 或视图树的问题，这部分方向正确。

## S2. 历史锚点仍可能选中错误内容

**证据**

- `TerminalPresentedSnapshot.swift:326–361`
- `TerminalViewport.swift:221–261`
- `Terminal.swift:5725–5747`

`makeAnchoredSelectionRequest` 从当前 snapshot 重新填写 generation，没有充分核对起点和终点来自哪个快照。

历史裁行后，只要选区仍有一部分落在现有缓冲区，`applyAnchoredSelection` 就可能把已经被裁掉的起点夹到第 0 行并返回 `.applied`。

这违反“鼠标按下后历史被裁时明确失效”。

**建议：** 保留原始鼠标按下锚点及来源代次，分别校验两个端点。原始锚点已丢失时明确拒绝。reflow 后提供逻辑行与字符位置映射，无法映射时拒绝旧请求。

## S3. 绘制、命中测试、IME 尚未完全共用同一份几何映射

**证据**

- `TerminalOverlayBuilder.swift:39–69`
- `TerminalPresentedSnapshotBuilder.swift:35–53`
- `TerminalPresentedSnapshot.swift:326–371`
- `TerminalIMEGeometryBuilder.swift:41–46,63–72,182–186`
- `TerminalPresentationContracts.swift:264–283`
- `TerminalRowModel.swift:78–88,270–273`

DEC 双宽行绘制有额外水平变换，命中和字符矩形仍按通用网格计算。`clipRect` 的实际消费不足，IME 在底部换行时也可能得到视口外定位。

**建议：** 将实际行变换、裁剪范围、物理像素取整与字符映射写入呈现快照。绘制、IME、选择手柄、链接和无障碍查询统一消费。补尾列、双宽行、上下余量、反向拖选与跨 scale 像素测试。

## S4. 调色板使用 RGB 值判断默认色，无法保证 OSC 查询与显示一致

**证据**

- `TerminalColorResolver.swift:55–70,130–136`
- `TerminalRenderFrameTypes.swift:38–40`
- `TerminalGuardPalette.swift:19–31`
- `Terminal.swift:2214–2227,2257–2265`

例如浅色主题下，应用显式发送 OSC 11 设置黑色背景。显式黑色可能与引擎默认黑色 sentinel 完全相同，resolver 随后将其替换成外观背景。OSC 查询仍可能返回黑色。

增加对比度也可能改写一个恰好与主题默认色相等的显式 OSC 色。

**建议：** 由引擎统一记录默认色与显式覆盖的来源状态。即使 RGB 相等，来源状态变化也要正确失效。补 OSC 10/11/12、110/111/112 等于默认值的测试，直接比较查询值与输出像素。

## S5. Surface 策略表部分实现，隐藏、解绑和光标规则仍有缺口

**证据**

- `TerminalFrameScheduler.swift:117–155,212–218,226–298`
- `TerminalRenderInvalidation.swift:68–85,105–110`
- `TerminalWindowRunLoopRuntime.swift:63–68,86–103,117–131,264–270`
- `TerminalRenderSurface.swift:116–123,219,369–385,429`
- `TerminalBlinkAndEraseController.swift:20–55`
- `TerminalSurfaceSubmitter.swift:42–55`

| 契约状态 | 审查结果 |
|---|---|
| 滚动、拖选、缩放最高刷新率 | 有调度实现，缺完整真实手势负载证据 |
| 连续键盘输入立即唤醒 | 已有短时高刷新窗口，实际延迟失败 |
| 持续高速输出 | 有 burst 判断，需验证有效变化与真实公平性 |
| 零星离散更新 | 有单帧唤醒，丢帧恢复不完整 |
| 可见失焦 | 有 60 Hz 限制，焦点状态存在多来源 |
| 静止不闪烁 | 基本实现，解绑无完整场景时存在持续唤醒风险 |
| 静止闪烁 | 有 500 ms 定时，立即亮起转换存在缺口 |
| 隐藏、最小化、零尺寸、后台 | 能停止绘制，未保证零唤醒 |
| 低电量 | 有调度上限，需真实宿主覆盖 |
| 60 Hz 外接屏 | 有能力上限，需实际显示器迁移验证 |

隐藏后 guard 输出仍可能通过 invalidation 唤醒常驻 source，处理后又允许下一次唤醒。仅统计隐藏时提交为零不足以验收。

光标方面，`resetSolid` 可能在相位变化被观察前重置状态。输入序号单独改变又不构成视觉 delta。在关闭回显的程序里，按键时处于暗相位的光标可能没有立即重绘。

**建议：** 隐藏时保留 dirty 标记并抑制实际唤醒，恢复时一次性取最新状态。解绑清除定时器和待提交请求。把焦点、光标模式和辅助功能偏好归入唯一策略状态，按键、焦点、IME 开始明确产生亮相位绘制请求。

## S6. DEC、清屏和 `copyFrame` 细节需要修正

**证据**

- `TerminalRenderSource.swift:143,218`
- `TerminalBlinkAndEraseController.swift:103–133`
- `TerminalRenderSurface.swift:420–429`
- `TerminalRenderStateAndFrameTests.swift:225–336`

`copyFrame` Bool 与绘制需求分开的主要设计正确。DEC 活跃期间保留上一完整内容、普通和当前搜索命中、余量行处理也已有实际实现与测试。

剩余问题：

- DEC 早返回发生在清理本轮 `dirtyLines` 之前，调用方可能看见上一轮脏行。
- 清屏窗口从渲染线程收到提示的 `now` 开始计算，未利用 `lastMutationTime` 扣除已经经过的时间。
- 保留旧清屏场景的重复提交可能被错误标成有效内容变化。

**建议：** 清空本轮增量后再执行 DEC 判断。清屏硬截止从实际 mutation 时间起算，到达时已超过上限就直接呈现。测试增加渲染线程延迟接收提示以及单独 clear。

## S7. 选区、主题变化仍会触发重新排字，行缓存存在引用环

**证据**

- `TerminalRowModel.swift:106–123,148–187,463–481`
- `TerminalRowCache.swift:48–52,106–124`
- `TerminalRowShapingAndOverlayTests.swift:30–37`

`selectionColumns`、搜索、外观、调色板都进入完整行缓存键。任何一项改变都可能重新调用 `shapeRow`。测试主要验证输出键值，没有充分断言底层排字次数。

逻辑光标位置也来自可见 `frame.cursor`，隐藏程序光标时可能丢失连字拆分所需的逻辑位置。

LRU 节点 `prev`、`next` 都持有强引用，缓存销毁时存在引用环风险。

**建议：** 排字键只保留文字、布局、字体与逻辑连字断点。颜色和交互覆盖独立更新。使用独立逻辑光标位置。LRU 反向链接改为弱引用或销毁时明确拆链。

## S8. `TerminalFrameLineBuilder` 帧级缓存可以保留

**证据**

- `TerminalFrameLineBuilder.swift:17–60,141–185`
- `TerminalRenderSource.swift:374–386`
- `TerminalRenderIntegrationLockBenchmarks.swift:152–155`

缓存按单帧存在，配合锁外整理，整体方向合理，没有发现明显的跨会话长期缓存问题。

但它只能改善重复字符、重复属性或链接场景中的成本。不能据此认定高基数字符串、每行不同组合字符与链接的最坏情况已经达标。

**建议：** 保留实现，新增高基数反向语料，并分别报告锁内分配、锁外整理以及峰值临时内存。不要用重复语料的 P95 代替硬预算。

## S9. 可访问性、signpost 和 HUD 的完成度被高估

**证据**

- `TerminalPresentationContracts.swift:9,109`
- `TerminalRenderDiagnostics.swift:101–120,126–171`
- `TerminalRenderIntegrationHost.swift:258–293`
- `TerminalRenderIntegrationVisualAndM2Tests.swift:370–383`
- `P2-04.result.md:183–184`

已有不可变快照、搜索当前命中的非颜色形态和部分对比度实现。

尚未看到 `reduceMotion`、系统强调色变化的完整消费路径。`ParseSlice`、`ResizeReflow` 存在名称声明，但没有充分证明实际阶段都产生了对应 interval。

当前 HUD 主要是 Debug 条件下的格式化与节流对象，测试验证了字符串行为，没有完整宿主可见 HUD 及全部统计项的证据。

**建议：** 补齐十个阶段实际 signpost，给出 Instruments 轨迹和 Debug 宿主截图。验证辅助功能每个字段的消费者，保证外观变化不触发全屏重新排字。

---

# 三、共享、删除和工程边界

## 3.1 没有发现禁止目录被修改

依据 `P2-04-agy.md:29–43` 和实际工作区改动，未发现本卡修改：

- `App/**`
- `Packages/SSHMonKit/**`
- `mesh/**`
- `ST/Mac/**`
- `ST/iOS/**`
- `ST/Apple/AppleTerminalView.swift`
- `ST/Checkpoint/**`
- `scripts/**`

未发现新增运行时新旧渲染开关。

## 3.2 Shader 与共享底层方向通过

**证据**

- `Package.swift:8,16`
- `MetalPipelineLibrary.swift:96–107`
- `MetalAtlasAndTextureStore.swift:23–34,50,138`
- `TerminalGlyphAtlasManager.swift:110–117,197,211`
- `TerminalRenderingAndMetalTests.swift:236–262`

认可以下处理：

- `.process` 构建期处理单份 `Shaders.metal`。
- 删除旧 shader 文本副本和运行时源码编译回退。
- 原 shader 一致性测试改为真实 library、function、pipeline 验证。
- 共享底层 `GlyphAtlas`、栅格化和程序化字符几何。
- 新 renderer 和旧 renderer 保持隔离。

**没有发现需要以“新旧并存”为由直接否决的额外渲染入口。** 当前两套高层 renderer、scheduler 的保留是 `P2-00-interface.md:452–457,778–795` 明确允许的阶段安排，删除责任属于 P2-05/06。

但是，atlas 容量耗尽恢复、迁移时的 renderer 归属仍须按 B6、S1 修正。

## 3.3 文件职责和行数

新增渲染文件整体按 Contracts、Model、Metal、Scheduling 拆分，命名基本合适，新增文件满足 500 行限制。

已有修改文件中仍有超过 500 行的情况，例如 `BoxDrawingRenderer.swift:656`、`TerminalRenderingAndMetalTests.swift:603`。建议区分历史超长文件与新增职责，避免继续扩大旧文件。

---

# 四、测试真实性审查

## 4.1 已有门禁结果

| 项目 | 已有证据 | 审查判断 |
|---|---|---|
| 全量 `test-all` | `p2-04-test-all-summary.txt:2–12` | PASS 属实 |
| SwiftTerm Debug | `p2-04-swiftterm-debug.txt:438` | 164 项，跳过 7 |
| TSan | `p2-04-tsan.txt:301` | 108 项，跳过 5 |
| Metal Validation | `p2-04-metal-validation.txt:139` | 48 项，跳过 5 |
| Release | `p2-04-release-bench.txt:133` | 25 项，零跳过 |
| Swift 6 严格检查 | `p2-04-strict.txt:1–5` | 有成功退出记录，复现证据不足 |
| iOS Simulator | `p2-04-ios-sim.txt:7–8,48–49` | 有 Metal 测试，屏幕路径为模拟 |
| iOS Device | `p2-04-ios-dev.txt:39` | 构建证据，不能代替实机执行 |

全量门禁对应 `.build/test-all/20261213-164032-40964/summary.txt`，结论有效。

## 4.2 实际跳过的测试

`p2-04-swiftterm-debug.txt:21,55,181–223`

Debug 多跳过以下两个既有 benchmark：

- `TerminalCheckpointTests.testBenchmark`
- `TerminalFeedBenchmarkTests.testFiftyMiBWith120HzDisplay`

Debug、TSan、Metal Validation 中共同跳过的五个 Release 基准：

- `testLockAndFrameCorporaAllSeven`
- `testUXContinuity100kLinesAnd50MiBConcurrentScroll`
- `testUXFontThemeSwitch100kResizeReflowAndVisibleIdle`
- `testUXColdAndWarmFirstFrameAndResumeLatency`
- `testUXInteractionLatencyFourConditions`

这五项在 Release 有执行记录。没有发现 macOS 因缺失 Metal 设备而整体跳过 GPU 测试的证据。

## 4.3 没有做到零轮询

**证据**

- `TerminalRenderIntegrationUXContinuityBenchmarks.swift:270–275`
- `TerminalRenderIntegrationLockBenchmarks.swift:320–327,371–379`
- `P2-04.result.md:7`

存在 `while !resizeDone`、`while !renderDone`、反复检查 `parseDone` 的主动循环。部分循环兼有生成负载的目的，仍然没有满足报告中的“零轮询”。

应改为有界事件驱动负载、明确同步屏障和完成通知。需要真实经过 500 ms 的测试可以使用一次性计时事件，避免阻塞主线程。

## 4.4 断言和 fake 的判断

没有发现全面削弱既有测试或者以常数直接伪造全部性能结果的证据。`TerminalGuardScrollTests.swift:68–70` 的余量行调整具有契约依据，原 shader 测试的改造也合理。

但下面几项足以导致验收结论失真：

- `TerminalRenderIntegrationUXLatencyBenchmarks.swift:338–347` 主要打印性能，不断言预算。
- `TerminalRenderIntegrationLockBenchmarks.swift:276` 用 P95 判断硬上限。
- `TerminalRenderIntegrationVisualAndM2Tests.swift:301–366` 用 fake 重绑和两张独立截图声称 100 次逐帧像素隔离。
- `TerminalMetalRenderer.swift:319–328` 人工合成正值呈现时间。
- `TerminalMetalRendererTests.swift:127–137` 对合成呈现结果作正值断言。
- `TerminalRenderIntegrationUXContinuityBenchmarks.swift:83–158` 有效帧数量的断言不足以证明完整持续性指标。

Swift 6 严格检查只有五行摘要，`P2-04.result.md:193` 也没有完整可执行的文件列表与编译参数。应补完整命令和原始诊断。TSan 通过无法排除尚未被测试触发的生命周期竞争。

---

# 五、14 项功能验收逐项核对

判定标准以 `P2-04-agy.md:46–61` 为准。“部分”表示已有实现或局部测试，但尚不能签署该项验收。

| # | 功能 | 判定 | 证据与缺口 |
|---|---|---|---|
| 1 | 线程 | 部分 | `TerminalRenderIntegrationThreadAndFairnessTests.swift:75–145` 有线程和阻塞注入，生命周期同步等待仍在 |
| 2 | 公平性 | 部分 | 同文件 `:217–247`，手动 tick 为主，缺真实三窗格图片延迟、扩容与滚动组合 |
| 3 | 增量与缓存 | 部分 | `TerminalRowModelTests.swift:7–175` 有缓存和重建测试，缺超容量与真实像素验证 |
| 4 | 唤醒 | 部分 | `TerminalRenderStateAndFrameTests.swift:18–107,282–336` 覆盖基本绑定和只读操作，解绑代次、隐藏唤醒有缺口 |
| 5 | DEC 与清屏 | 部分 | `TerminalRenderIntegrationThreadAndFairnessTests.swift:293–359` 有组合测试，等待起点仍有问题 |
| 6 | 呈现矩阵 | 部分 | `TerminalRenderSurfaceTests.swift:69–142`，退避变化、选区排字未满足 |
| 7 | 调色板 | **不通过** | `TerminalColorResolver.swift:55–70` 显式颜色与默认色混淆 |
| 8 | 图片 M2 | **不通过** | `TerminalRenderImagesM2Tests.swift:64–410` 覆盖协议解析，纹理隔离与生命周期失败 |
| 9 | 刷新率 | 部分 | `TerminalFrameSchedulerTests.swift:7–227` 有边界测试，隐藏零唤醒和真实策略组合不足 |
| 10 | 恢复 | **不通过** | `TerminalRenderSurfaceMailbox.swift:266–349` 存在永久停止恢复路径 |
| 11 | 截图 | **覆盖** | `TerminalMetalOffscreenCapture.swift:35–45` 与屏幕共用 encoder，公共调用方式仍需异步化 |
| 12 | 视觉 | 部分 | `p2-04-parity.txt:2–5` 仅程序几何摘要和少量颜色，缺完整实例比较与平台 golden |
| 13 | 锁与性能 | **不通过** | `p2-04-release-bench.txt:52` 已有硬预算超限 |
| 14 | 体验 | **不通过** | 见下表 |

**合计：覆盖 1 项，部分 8 项，不通过 5 项。**

---

# 六、12 项体验验收逐项核对

依据 `P2-04-agy.md:73–90`。

| # | 体验 | 判定 | 主要原因 |
|---|---|---|---|
| 1 | 实际呈现 | **不通过** | `TerminalMetalRenderer.swift:279–328` 合成呈现与计时混用 |
| 2 | 首帧 | **不通过** | `p2-04-release-bench.txt:103–105` 三组全部超标 |
| 3 | 交互延迟 | **不通过** | 同文件 `:108–115` 全部超标，缺拖选，关联不可靠 |
| 4 | 连续性 | 部分 | 同文件 `:87–89` 节拍数据良好，实际有效画面与负载重叠未充分证明 |
| 5 | 阅读与选择 | **不通过** | `TerminalViewport.swift:242–261` 裁掉原始锚点后仍可能应用 |
| 6 | 布局稳定 | 部分 | `TerminalRenderIntegrationUXContinuityBenchmarks.swift:257–277` 缺准确持锁测量和完整实际像素验证 |
| 7 | 文字与输入 | 部分 | `TerminalRowModel.swift:148–187` 选区重新排字，逻辑光标及尾列 IME 有缺口 |
| 8 | 视觉一致 | **不通过** | `p2-04-release-bench.txt:92–93` 字体、主题均超标，图片恢复有漏洞 |
| 9 | 会话隔离 | **不通过** | `TerminalRenderIntegrationVisualAndM2Tests.swift:301–366` 测试与声明不符，存在实际跨会话路径 |
| 10 | 自适应与空闲 | **不通过** | `TerminalRenderIntegrationUXContinuityBenchmarks.swift:279–301` 真实观察仅 1.2 秒与 0.8 秒，隐藏唤醒没有验收 |
| 11 | 可访问性 | 部分 | `TerminalPresentationContracts.swift:9,109` 部分偏好缺乏实际消费，映射仍有误差 |
| 12 | 诊断 | 部分 | `TerminalRenderDiagnostics.swift:101–171` signpost、HUD、时钟和真实统计不完整 |

**合计：部分 5 项，不通过 7 项。**

其中 UX #4 值得单独肯定。60 Hz 日志确实观察到 177 个呈现事件、最差一秒 59 帧、P99 间隔 16.67 ms、最大间隔 49.9999 ms。现阶段可以认可**呈现节拍表现良好**。还需要证明每一帧有效变化、50 MiB 输出真实持续重叠，以及所有滑动一秒窗口均满足要求。

---

# 七、可选改进

### O1. 减少重复设置 display link 参数

`TerminalWindowRunLoopRuntime.swift:151–177`

缓存最后一次实际应用的刷新率范围，仅在策略变化时写入。降低每帧不必要的 QuartzCore 属性更新，也有助于排查异常调度。

### O2. 将测试专用同步入口收紧

`TerminalWindowRenderThread.swift:60–105`、`TerminalRenderSurface.swift:177–184,320–322`

把手工 tick、同步 drain、同步截图等测试能力限制到内部接口。P2-05/06 应主要接触绑定、不可变呈现状态、策略更新、异步生命周期与最终呈现快照。

### O3. 为下游提供统一的呈现关联记录

`TerminalSurfaceSubmitter.swift:165–183`

建议每个提交记录统一包含输入事件、来源、绑定、设备、布局、实际内容、场景、提交及呈现信息。让 P2-05/06 直接使用该记录进行 IME、选择、迁移和性能验收。P2-07 的未读行状态也应来自对应会话的有效快照，避免重复解释视口状态。

---

# 八、建议退回 agy 的修复顺序

| 顺序 | 修复内容 | 重新验收条件 |
|---|---|---|
| 1 | 会话、图片资源隔离 | 两真实 guard、延迟旧提交、100 次真实迁移逐帧无错误内容 |
| 2 | GPU 恢复和生命周期 | 连续丢弃超过三次、旧代次占满、异步持续失败均可无新输出恢复 |
| 3 | 呈现关联与测试真实性 | 去掉合成上屏证据，逐事件关联实际场景与非零 `presentedTime` |
| 4 | 最小 Metal 对照探针 | 提交完整源码、控制变量、逐帧原始数据与 Instruments 轨迹 |
| 5 | 离散输入调度优化 | 先在当前契约内实测，再决定是否需要 Claude 调整 drawable 契约 |
| 6 | 锁预算、选择、颜色、IME、闪烁 | 对应反例全部进入可复现测试 |
| 7 | 完整性能与视觉验收 | 重跑 Release、TSan、Metal Validation、iOS 宿主和全量门禁，更新结果文件 |

**最终意见：保留当前分层架构和大部分实现，退回完成正确性与性能闭环。** 特别不要让“60 Hz 平台下限”成为推迟交互延迟整改的依据。现有证据尚未排除窗口合成配置、暂停恢复、drawable 排队、丢帧重试以及测量关联造成的额外延迟。上述问题均可以在 P2-04 独立宿主中继续验证。