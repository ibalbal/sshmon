VERDICT: REVISE_DESIGN  
**P0 × 0 ｜ P1 × 4 ｜ P2 × 3**

基线已核对为 `c6db4e22`。RC1 存在明确的布局反馈路径，应优先消除。RC2–RC4 存在合理的闪屏触发条件，但现有源码不足以证明每次切换必然出现旧帧或拉伸。F1、F3 需要重新确定状态所有权和验收终点，F2 需要补齐平台证据，F4 可以有条件推进。

| 编号 | 级别 | 审查发现 |
|---|---|---|
| D1 | P1 | `outputSize` 不提供逐请求确认，`.converging` 可能永久滞留 |
| D2 | P1 | 仅由 parserQueue 发布 fit 状态会破坏观察者即时响应，且 GPU 与交互可能采用不同变换 |
| D3 | P1 | 全量顶部 overlay 会遮挡终端内容与交互区域 |
| D4 | P1 | present-then-reveal 存在回调覆盖、旧帧误认及不可呈现时无法保证完成的问题 |
| D5 | P2 | 全量隐藏挂载将窗口 resize 放大到后台会话 |
| D6 | P2 | F2 对图层坐标方向及实际拉伸行为的证据不足 |
| D7 | P2 | F4 的零引用结论不成立，且只修改 install 遗漏其他挂载入口 |

---

## Q1　CommitSize 语义与 F1 状态机

### D1 · P1　`outputSize` 不能作为 resize ACK

**结论：三类连接均不能建立「一次提交对应一次按序回显」的契约。**

| 场景 | 实际语义 | 代码依据 |
|---|---|---|
| 相同尺寸重复提交 | 不新增尺寸边界，不唤醒附件 | `mesh/ptyhost/size.go:60-77,301-308` |
| 同一输出偏移多次 resize | 覆盖最后一个边界，恢复前值时甚至删除该边界 | `size.go:78-89` |
| clamp | 记录实际生效尺寸，可能与请求不同，也可能与上次相同 | `size.go:31-50,301-308` |
| apply 失败 | 保持原权威尺寸，输入流继续运行 | `size.go:289-300`、`attach_input.go:128-136` |
| 暂时断开 | deferred 只推进 intent，等待以后真正应用 | `size.go:26-29,289-295` |
| 被抢占、附件失效 | 可直接返回 nil，不产生尺寸事件 | `size.go:184-214` |
| 初次 attach | 按起始输出游标公告有效尺寸 | `size.go:122-151`、`attach.go:175-198` |
| resume | controller 登记延迟 refresh，受后续尺寸意图约束 | `attach.go:345-349`、`size.go:202-224` |

`outputSize` 的顺序依据是**输出字节偏移**。附件只需要知道当前位置对应的有效尺寸。`attach.go:390-418` 还表明输入读取与输出 pump 分离，不能把提交返回当作输出已经送达。

**分路径核查**

- **Hosted PTY**：`stream_pty_hosted.go:46-50,81-95` 明确由 `AttachStream` 承担尺寸提交，复制 desired size 本身不产生公告。
- **直连 SSHCore**：`stream_pty.go:47-49,72-73` 在创建 PTY 时请求尺寸，`stream_pty_ssh_open.go:78-101` 在握手期间只记录最新意图，`:241-267` 在重连时将 `WindowChange` 与 shell 替换串行化。这里也没有逐请求 ACK。
- **Peer PTY**：`stream_pty_peer.go:171-198,227-236,258-289` 通过 relay 转发输出，重连时使用最新尺寸和控制权重新打开。白名单没有 relay 函数体，无法证明额外确认机制存在，更不能依赖它。

另外，Swift 自身已经合并配置。`TerminalSessionConfiguration.swift:34-65,78-86,100-101` 明确 `.applied` 只证明本地配置提交。`TerminalSessionEventHandler+Size.swift:33-34` 还会直接忽略相同尺寸事件。

**确定性反例**

```text
当前权威尺寸 A
本地提交 B
Host 在同一输出 offset 收到 B → A
尺寸边界被合并
附件最后公告仍是 A
客户端没有收到 B 的 outputSize
```

即使网络完全可靠，也无法证明 B 曾经生效。若最后一次请求失败或被 clamp，等待 `remote == target` 同样可能永远不结束。

### 修订方案：取消依赖回显的 pending 状态

最简方案是将 `.converging` 定义为**正在进行的本地交互展示策略**，不赋予它协议确认语义。

| 优先级 | 条件 | 派生结果 |
|---|---|---|
| 1 | 未连接、恢复中、历史模式、已结束 | 不参与 live fit 判定，沿用对应生命周期展示 |
| 2 | 权威网格等于本地容量 | `.matched` |
| 3 | 无当前 resize 权限 | `.constrained(remote, .notResizable)` |
| 4 | 有 resize 权限且正在进行窗口或分隔条交互 | `.converging(target)` |
| 5 | 其余尺寸不一致 | `.constrained(remote, .differentGrid)` |

交互结束立即重新求值，无需等待网络事件。权限变化、断开、换壳按当前生命周期自然作废。不能从尺寸不一致推断 `.failed` 或 `.clamped`，现有协议提供不了这种信息。

`SSHShellView.swift:267-277,396-405` 已有交互边界，`SSHShellView+LiveResize.swift:12-14` 已有统一判定入口。

这一方案的代价是慢网络下，拖拽结束后可能暂时进入 constrained。若产品要求结束后继续保持原比例直到确定提交结果，则需要另立协议接口卡，提供带关联标识的明确结算结果。当前协议无法同时保证无限期等待成功与永不卡死。

### D2 · P1　Core 独占整个 viewportFit 的前提需要修改

现有状态已有天然所有者。

- `TerminalSessionInputGate.swift:77-80,180-217,261-280` 持有发送意图、revision 和提交进度。
- `TerminalSessionEventHandler+Size.swift:27-53` 持有权威解析网格。`TerminalSessionConfiguration.swift:211-227` 禁止本地布局改写远端网格。
- `MacTerminalHostBinding.swift:25-27,116-120,188-192` 持有本地可视容量。
- `SSHShellView.swift:143-149` 同步更新容量，`SSHShellView+LiveResize.swift:65-75` 才异步提交配置。

只在 parserQueue 发布新的 `viewportFit` 会产生两个问题。

1. `MacTerminalViewportPanningTests.swift:345-391,393-423` 要求 frame 或字体变化后，SSH 和本地 observer 均能同步更新。等待 Core 发布会直接破坏这项行为。
2. `TerminalSessionConfiguration.swift:213-230` 在远端网格不变、其他配置也不变时不保证发布快照。仅仅增加一个派生字段无法保证触发发布。

**建议**：Core 保留网格、权限和连接事实。定义一份无状态 `ViewportFit.resolve(...)` 规则，由 macOS host 使用当前权威快照、本地容量和交互状态同步求值。删除 SSH、Local 两份 mismatch 判断，不增加第二份可变 fit 缓存。

还须区分 observer 与 resize 权限。`attach_input.go:124-132` 允许 shared writer 调整尺寸，`TerminalSessionEventHandler+Size.swift:56-70` 的主动同步却围绕 controller。不能仅凭 `role` 或 `canWrite` 猜测 writer 的实际准入条件。

**GPU 必须同步迁移。** `TerminalViewportTransform.swift:84-106` 当前默认自动缩放，manual scale 优先。`MacTerminalSurfaceView+Layout.swift:24-36` 又会独立计算 pan 边界，`MobileTerminalView+ViewportTransform.swift:37-77` 还有 iOS 手动缩放路径。

应让渲染、pan、鼠标命中、IME 使用同一份有效 transform，保持 iOS pinch 优先级。`.converging` 使用自然比例时仍要计算溢出与可平移边界，不能直接返回 `.identity`。

---

## Q2　顶部 chrome 与 overlay

### D3 · P1　拒绝全量迁入 overlay

RC1 的反馈路径成立。

- `WorkbenchLocalTerminalPane.swift:35-50,119-130` 根据尺寸差异插入布局内横幅，并对整个 VStack 应用动画。
- `TerminalSessionStatusBanner.swift:55-65,109-138` 根据相同条件创建或删除占高内容。
- `TerminalStageView.swift:118-163`、`TerminalSplitTreeView.swift:59-90` 将这些组件置于 canvas 上方。
- `WorkbenchRootView+Stage.swift:29-78` 在更外层继续叠加 Netd、handoff、autopilot、approval 和 reconnect。

但全量 overlay 会使终端仍按完整高度计算网格，导致第 1 行、光标、选区、右侧滚动区域实际被遮挡。即使关闭命中测试，视觉遮挡依然存在。包含接管、重试或确认按钮的组件更不能整体禁用命中。

### 推荐布局边界

| 内容 | 处理方式 | 几何约束 |
|---|---|---|
| 本地尺寸 HUD、复制成功、短时无操作提示 | 非交互浮层，优先使用已有 chrome 空间 | 不改变网格，避开光标和交互区域 |
| 可写状态下的尺寸差异 | 现有顶部 chrome 内的尺寸信息 | 不单独创建或删除占高行 |
| observer、接管、历史只读、checkpoint 操作 | 紧凑顶部功能栏 | 由角色或生命周期决定占位，尺寸文案变化不改变占位 |
| sticky command | 已分配的顶部区域或独立固定槽 | 不允许滚动位置决定网格高度 |
| Netd、审批、广播安全、多行粘贴、handoff | 保留可操作布局区域 | 允许真实业务状态变化导致一次布局调整 |
| autopilot 等可展开面板 | 保留明确的面板布局 | 用户展开、收起时正常调整可用空间 |

关键不变量是 **任何由网格差异或终端滚动位置派生的内容，都不能反向改变决定该差异的可用高度**。常驻功能栏若需要 inset，应由布局所有者一次计算，禁止用动态 banner 高度回写后再次触发自身显隐。

已有先例见 `MacTerminalSurfaceView+Layout.swift:173-197` 和 `MacTerminalSurfaceView.swift:396-417`，find bar 将顶部保留区域同时用于网格及裁剪。不能再在 SwiftUI 和 Metal 两处重复扣减。

另外，`MacTerminalHostBinding.swift:243-264` 表明 sticky 具有跳转、复制行为。`MacTerminalHostBinding+Chrome.swift:40-55` 的粘贴确认绑定了原始目标，迁移时必须保留。

**验收不可削弱**

- `NetdNoticeVisibilityUITests.swift:202-228,260-311` 要求健康时零高度、420pt 下正确换行、按钮可用、AX 不越界。移动位置未必直接令现有测试失败，但这些测试也没有证明终端顶行未被覆盖。
- `NetdNoticeCallout.swift:171-208` 使用可换行文本、固定按钮和最小高度，不能强压成单行。
- `MacTerminalViewportPanningTests.swift:209-272` 已验证左上角鼠标坐标、inset、IME 映射。新增真实组合布局测试，覆盖顶行光标、拖选、滚动条、AX frame 和操作按钮。

动画只作用于 chrome 内容的 opacity，禁止整个 canvas 布局随状态动画插值。

---

## Q3　contentsGravity 与坐标方向

### D6 · P2　F2 目前没有充分依据批准统一 `.topLeft`

**白名单内可以确认的事实**

| 项目 | 结论 | 依据 |
|---|---|---|
| macOS 外层 surface | `isFlipped == true` | `MacTerminalSurfaceView.swift:61-63` |
| macOS 实际 Metal 层 | 安装在独立的 `MacTerminalDirectMetalBackingView` 中 | `MacTerminalSurfaceView+Layout.swift:253-282` |
| macOS 坐标转换 | 使用 top-down 逻辑坐标 | `MacTerminalSurfaceView+Layout.swift:357-366` |
| iOS Metal 层 | 独立创建 `CAMetalLayer`，插入 UIView 的 layer | `MobileTerminalView.swift:154-165,185-189` |
| 两端图层配置 | 共用 `apply(to:)`，未设置 gravity | `TerminalDisplayCadenceClock.swift:11-26` |
| 替换图层 | clone 已复制 `contentsGravity` | `TerminalMetalLayerSwapDriver.swift:174-189` |
| 事务呈现 | 默认 `presentsWithTransaction = false` | `TerminalGPUBackendContracts.swift:89-123` |

**无法确认的事实**：实际 macOS backing view 的翻转设置、两端安装后的 `CAMetalLayer.isGeometryFlipped`，均不在给定源码中。尤其不能由 UIKit 的坐标方向直接推出独立 Metal 子层 `isGeometryFlipped == true`。

`NSView.isFlipped`、图层几何翻转、图层内容定位属于不同问题。仅凭外层 `isFlipped` 选择 `.bottomLeft`，与直接统一 `.topLeft` 一样缺少证据。

**修订 F2**

1. 保留共享 `apply(to:)`，由平台 backing host 明确提供经过验证的内容锚定策略。
2. 在真实 macOS、iOS 图层安装后记录有效 gravity 和 geometry flip，覆盖首次安装与 layer swap。
3. 使用四角不同色标记的旧 drawable，控制下一帧延迟，分别扩大、缩小高度，验证左上标记物理位置和尺寸保持不变。两端独立裁定 `.topLeft` 或 `.bottomLeft`。
4. 在证据出现前不改 iOS 默认行为，不翻转整层几何，也不顺手开启 transaction presentation。

`MacTerminalSurfaceView+Layout.swift:299-311` 确认主线程直接更新 geometry，`TerminalMetalLayerSwapDriver.swift:227-242` 确认 drawable 获取独立进行。二者存在异步窗口，但“至少拉伸一帧”仍需要实测。gravity 也无法解决已经提交的错误网格内容。

---

## Q4　隐藏挂载及 present-then-reveal

### D5 · P2　拒绝所有后台 tab 实时同步几何

**后台 resize 扩散路径成立。**

```text
TerminalContainer.layout
  → SSHShellView.setFrameSize / layout
  → recomputeLayoutAndCommitIfNeeded
  → applyConfiguration
  → InputGate 更新 layout revision
  → writer.notifyLocalLayoutChanged
```

依据为 `TerminalContainer.swift:246-265`、`SSHShellView.swift:371-390`、`SSHShellView+LiveResize.swift:34-75`、`TerminalSessionConfiguration.swift:143-149`。

还有第二条入口。`MacTerminalSurfaceView+Layout.swift:334-348` 通知 delegate，`SSHShellView+EventDelegate.swift:267-273` 再次提交配置。

`isHidden` 只影响渲染可见性，见 `MacTerminalSurfaceView+Layout.swift:83-92,351-355`。上述尺寸提交路径没有对应的隐藏判断。

因此，**所有被实时调整 frame 且具备 resize 准入条件的后台会话，都可能收到 resize**。不能断言每个拖拽事件必然产生一次 SIGWINCH，因为还有配置合并、网格去重、权限与操作系统差异。对远程 TUI 而言，多余的重排和输出仍然是真实风险。

| 方案 | 窗口拖拽成本 | 后台 PTY | 切换成本 |
|---|---|---|---|
| 全量挂载并同步几何 | 随全部 tab 增长 | 持续产生尺寸意图 | 较低 |
| 保留隐藏 view，冻结几何 | 仍保留层和对象 | 可避免多数无效调整 | 激活时更新 |
| **仅挂载可见窗格，激活时一次同步** | **随可见窗格增长** | **保持后台尺寸** | 一次布局及重新呈现 |

推荐第三种。Core 保持会话和输出，Stage 只负责当前可见 pane 集合。切换时按最终分屏矩形同步目标 pane，保留现有按需解绑能力。

`SSHShellView+EventDelegate.swift:71-89` 已有保留 driver 的 `unbindSurface` 和 `rebindSurfaceIfNeeded`。`TerminalRenderSurface.swift:77-105` 已有跨 session 隔离，优先复用这条生命周期。

**GPU 成本**：`TerminalGPUBackendContracts.swift:103-115` 默认最多三个 drawable。假设 4 B/像素，2880×1800 的三个完整颜色缓冲约为 **59.3 MiB/层**，十个约 593 MiB。这是容量估算，不能当作实测常驻内存。`TerminalMetalLayerSwapDriver.swift:227-242` 按需获取 drawable，隐藏可能减少分配，但并不提供立即释放保证。

此外，隐藏状态下几何同步仍经过 `MacTerminalSurfaceView+Layout.swift:119-155,299-348`，涉及字体度量、布局快照和图层属性更新。

### D4 · P1　present-then-reveal 当前方案不可直接实施

**① 单播覆盖**

`MacTerminalSurfaceView.swift:184-190` 已使用 `surface.onPresentedSnapshot` 同步无障碍信息。

`TerminalRenderSurface.swift:62-64` 和 `TerminalRenderSurfaceMailbox.swift:23-24,77-80` 只有一个回调槽。Stage 直接赋值将覆盖现有 AX 回调。捕获旧闭包再链式恢复也会引入生命周期竞争。

**② 收到 snapshot 不等于目标画面已就绪**

- `TerminalRenderSurfaceMailbox.swift:240-269` 允许 simulator 非屏幕完成发布 snapshot。
- `:277-310` 真实呈现只校验 ticket、generation eligibility 与 scene revision，未验证 Stage 本次选择和所需布局。
- `:311-320` 丢帧不会通知 observer。
- `TerminalRenderSurface.swift:421-425` 明确指出 presentation 可能永远不被报告。

反例为 A→B→C。B 的旧提交迟到，如果回调仅检查“B 已触发 snapshot”，就可能在 C 已选中后错误隐藏当前画面。即使 A→B→A，单凭 sessionID 也排除不了第一次 A 的旧提交。

**③ 2-vsync 不是可靠完成条件**

`TerminalRenderSurface.swift:115-121,213-223` 会在不可渲染时抑制唤醒或暂停 display link。`MacTerminalSurfaceView+Layout.swift:351-355` 还要求没有隐藏祖先。窗口最小化、不可渲染或没有后续 tick 时，等待两个 tick 没有确定完成保证。固定延时强行揭示又会重新暴露旧帧。

### 推荐重构

首选删除跨 tab 的双活 reveal 机制。

- Stage 在 MainActor 持有唯一当前选择，立即撤销旧 pane 的输入、焦点、AX 和挂载资格。
- 新 pane 按最终有效几何挂载，使用已有 surface 隔离和背景清屏机制，禁止展示其他会话或已作废绑定的内容。
- 同一 pane 跨 SwiftUI 模式变化时尽量保留稳定宿主身份。`WorkbenchRootView+Stage.swift:151-183,259-287`、`TerminalStageView.swift:164-205`、`TerminalSplitTreeView.swift:86-121,182-200` 均存在结构身份切换点。统一叶节点宿主，保留分屏树和未启动状态的业务差异。
- 不可见时无需等待呈现，恢复可见后按当前目标重新申请渲染。

如果实测仍需首帧门控，由 `MacTerminalSurfaceView` 作为唯一回调消费者，在原有 AX 更新后处理当前挂载的首帧资格。资格至少关联当前选中宿主、binding generation、surface generation、目标布局及本次激活后的提交。选择变化或解绑直接销毁该资格。

不得以背景清屏本身作为无闪屏验收通过依据，仍须验证切换时不存在明显空白帧。

**锁纪律**：沿用 `TerminalRenderSurfaceMailbox.swift:277-320` 的模式，锁内只取状态与待通知对象，解锁后执行回调。Metal、图层属性、AppKit、MainActor 调度和观察者调用全部放在锁外。无需为 Stage 新建一套 mailbox 或全局观察者表。

---

## Q5　F4 死代码与挂载顺序

### D7 · P2　可以收敛所有权，但不能宣称零生产引用

| 符号 | 核查结论 |
|---|---|
| `syncWindowRenderThreadBinding` | 有调用，见 `TerminalContainer.swift:136,149,182,251,283` |
| `attachedRenderThread`、`attachedSurfaceID` | 定义于 `:24-25`，被绑定函数及 `:159-163,188-192` 使用 |
| `managesOwnRenderThreadHandoff` | 协议要求和默认 false 位于 `SSHShellView+EventDelegate.swift:15,25-26`，生产 surface 返回 true，见 `MacTerminalHostContracts.swift:34-38` |
| `macWindowRenderThreadProvider` | 定义于 `MacTerminalHostContracts.swift:8-18`，容器在 `TerminalContainer.swift:87` 使用，白名单不足以证明其他地方零引用 |

生产 `MacTerminalSurfaceView` 已经独占 handoff。`MacTerminalSurfaceView.swift:203-206,236-238` 创建和释放 coordinator，`MacTerminalSurfaceView+Layout.swift:204-228` 负责解析窗口与迁移线程。

因此可以删除容器里的第二套协调机制，包括调用点、存储、默认实现及误导性注释。协议删除由接口卡先定，实施前对其他 conformer、测试替身做限定符号核查。此次审查不能越过白名单签署全仓零引用保证。

### 挂载顺序必须统一

仅修改 `install` 不够。

| 入口 | 依据 |
|---|---|
| 初始化 | `TerminalContainer.swift:27-37` |
| 替换 terminal | `:146-184` |
| 实际 addSubview | `:198-215` |
| layout reclaim | `:246-265` |
| 鼠标 reclaim | `:271-289` |

将所有入口收敛到同一个挂载函数，先确认归属和目标有效 bounds，保存原焦点，按最终矩形设置 frame，再挂载、恢复焦点和更新 gutter。

注意 `:29` 初始化使用的是旧 terminal.frame，不能把它当成已经确定的目标容器尺寸。跨窗口移动也要避免仍属于旧窗口时，提前按旧 backing scale 提交目标尺寸。保留 `geometrySuspended`、最小尺寸及 `shouldClaimTerminal` 的多窗口约束，见 `:173-180,217-230`。

---

## 收敛后的 F1–F4 实施清单与无重叠并行文件拆分表

### 最终实施清单

| 修复 | 收敛方案 |
|---|---|
| **F1** | 消除尺寸反馈，统一纯派生 fit 规则，交互结束确定退出，保留观察者同步响应，统一渲染与输入变换 |
| **F2** | 先做双平台实际图层锚定验证，再配置 gravity，并覆盖 layer swap |
| **F3** | 仅挂载可见 pane，后台冻结尺寸，稳定叶节点宿主，切换复用现有 binding 隔离，删除双活与 2-vsync 依赖 |
| **F4** | SwiftTerm 独占线程 handoff，删除容器重复协调，统一所有挂载入口的几何与焦点顺序 |

### Neon 文件归属建议

以下使用目录缩写，集合互不重叠。

- `C` = `Packages/SSHMonKit/Sources/SSHMonCore/Terminal/`
- `R` = `Packages/SwiftTerm/Sources/SwiftTerm/Apple/Rendering/`
- `M` = `Packages/SwiftTerm/Sources/SwiftTerm/Mac/`
- `T` = `App/macOS/Terminal/`
- `W` = `App/macOS/Workbench/`
- `X` = `App/Tests/SSHMonAppTests/`

| 子卡 | 独占文件集合 | 任务 |
|---|---|---|
| N1 · Core 规则 | `C/TerminalSessionConfiguration.swift`、`C/TerminalSessionEventHandler+Size.swift`、`C/TerminalSessionInputGate.swift` | 统一尺寸事实与准入规则，按需提供纯派生接口，禁止新增 ACK 等待状态 |
| N2 · Host 投影 | `T/Host/MacTerminalHostBinding.swift`、`T/Session/SSHTerminalSession+StateForwarding.swift`、`W/LocalPTYSession.swift`、`T/TerminalView/SSHShellView.swift`、`T/TerminalView/SSHShellView+LiveResize.swift` | 同步 fit 求值、交互生命周期、删除重复 mismatch |
| N3 · Stage 与 chrome | `W/WorkbenchRootView+Stage.swift`、`W/WorkbenchLocalTerminalPane.swift`、`T/Views/TerminalStageView.swift`、`T/Views/TerminalSplitTreeView.swift`、`T/Views/TerminalSessionStatusBanner.swift` | 同时承担 F1 布局与 F3 可见宿主，避免两卡争改 Stage |
| N4 · SwiftTerm 几何 | `R/Contracts/TerminalViewportTransform.swift`、`M/MacTerminalSurfaceView.swift`、`M/MacTerminalSurfaceView+Layout.swift` | 有效比例、pan 一致性、可见性与必要的首帧资格 |
| N5 · 图层配置 | `R/Metal/TerminalDisplayCadenceClock.swift`、`R/Contracts/TerminalGPUBackendContracts.swift`、`R/Scheduling/TerminalMetalLayerSwapDriver.swift` | 双平台 gravity 验证后实施 F2，复用已有 clone 机制 |
| N6 · 容器收敛 | `T/Host/MacTerminalHostContracts.swift`、`T/TerminalView/SSHShellView+EventDelegate.swift`、`T/Views/TerminalContainer.swift` | F4 全部删除与挂载入口统一 |
| N7 · 行为验收 | `X/MacTerminalViewportPanningTests.swift`、`X/NetdNoticeVisibilityUITests.swift` | 保留原行为断言，迁移删除符号引用，增加尺寸及组合布局反例 |

**派发前置条件**：由 Claude 接口卡先冻结 fit 输入、渲染策略传递及宿主生命周期契约。N7 先建立 RED。N1–N6 在接口明确后并行，N3 统一负责 Stage 文件。Go 协议、本次 mailbox 及 Netd 组件原则上不改。

**白名单质询**：实际 GPU transform 消费者、resize writer 准入实现、`LocalTerminalHostChrome` 定义、`TerminalEmulatorSurface` 的 representable 生命周期、实际 Metal backing view 定义，以及新增跨层测试文件均未完整包含在此次范围内。需要统筹补充精确归属后才能宣布全部实施闭环，禁止通过调用点特例绕过。

### 交付终点

1. 尺寸相同、连续合并、延迟、失败、clamp、抢占、断线均无永久 pending。
2. 正常拖拽无尺寸横幅反馈，observer 即时响应，顶行内容、鼠标、IME、AX 正确。
3. 拖拽窗口时后台 tab 的 resize 提交增量为零，可见分屏正常更新。
4. A→B→C、A→B→A、最小化恢复、跨窗口移动均无错误会话画面、错误输入目标或等待卡死。
5. 双平台真实 drawable 锚定证据、直接版与 MAS 双轨门禁 PASS。

本次为严格只读设计审查，未修改文件、未运行构建或门禁、未启动其他审查代理。执行开始时使用了只读 `git rev-parse` 核对基线，随后读到 `AGY-CODE-RULES.md` 的禁用 Git 要求，未再执行 Git。上述运行时现象均按静态证据分级，未将推测记作实测结论。