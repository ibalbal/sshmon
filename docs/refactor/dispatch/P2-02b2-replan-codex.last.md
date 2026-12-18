# P2-02b-2 B 段重新规划对照

**结论：八项均未在主线完整闭环。** A 段编码已独立完成，B 段应保留八项目标，重写前置条件、写入契约引用、授权边界和文件归属。建议拆成 B1、B2 两卡，B1 有一项需要先裁定的契约缺口。

以下为静态核对。未运行 git、未读取 `.git`、未改文件、未跑测试。文件名省略 `.swift`，`TS` 代指 `TerminalSession` 前缀。

## 一、§1 八项及 §3–§11 对照

| 项目 | 已完成 / 已过时 | 仍需做、规模、主要文件 |
|---|---|---|
| ① §3 按键 | ✅ **仅 A worktree** 已实现 `Terminal.encode`，报告记录 20 项测试通过。主线 `TSCore:306` 只有 text、bytes。 | **中**。增加 `.key`，预留预算、解析队列读取实时模式、空编码不产生副作用。`TSTypes`、`TSCore`、`TSInputs`、`TSWriteQueue`。 |
| ② §4 OSC 9;4 | ✅ `Terminal:2046` 已解析，`ActivityDetector+Signals:63` 已有忙碌状态机。 | **中**。补 Sendable、collector → ParseEvent → Signal → Plugin 全链及回放隔离。`Terminal`、`TerminalEventCollector`、`TerminalStateGuard`、`TSEventHandler`、`TerminalSignal`、`ActivityDetector+Plugin`。 |
| ③ §5.1–5.3 写权限 | ✅ `TSEventHandler:189` 保存角色、区分关闭拒绝。⚠️ 旧代次写入方案已被 `TerminalWriteToken` 替换。 | **中**。`TSInputGate:64,252` 仍主要检查生命周期与代次一致，缺未知角色、独占旁观者的真实准入拒绝及派生属性。补自动应答、反馈去重。`TSInputGate`、`TSWriteQueue`、`TSControl`。 |
| ③ §5.4 申请控制 | ✅ `AirTTYTerminalAttachment+Input:73` 已实现申请、并发合并及失效。`TSRestoration:143` 已冷恢复 observe。 | **中，含平台则大**。补 Core `requestControl()`、结果映射、迟到失效、显式申请入口及等待状态。`TSControl`、`TSCore`、两端会话控制器。 |
| ④ §6 搜索 | ✅ `TSViewportAndSearchTests:249` 已覆盖基础搜索和上限，`TerminalViewport:466` 已有当前高亮。⚠️ 搜索入口现位于 `TSScope:141`，选区已有 Q2 锚定机制。 | **大**。补六态 summary、循环导航、最小滚动、裁行/重排失效、原子提交。`TSScope`、`TSTextAndSearch`、`TSSearch`、`TerminalViewport`。 |
| ⑤ §7 引擎配置 | ✅ `TSParserDriver:327` 已有 resize 合并，`TerminalGuardResize:237` 有锚点映射。 | **大**。完整 revision 调度、校验与合并、动态历史、图片度量、主题及 OSC 覆盖、OSC52、恢复顺序。`TSConfiguration`、`TSParserDriver`、`TerminalGuardPalette`、`TerminalGuardResize`、`Buffer`。 |
| ⑥ §8 语义、模式、端口 | ✅ `TerminalSemanticAndModeTests:88` 已有 OSC133 块与输出提取，`TSProbes:22` 已限频 4 Hz。 | **大**。补版本化快照、五模式、实时完成事件、端口发布与撤销。`TSSemantics`、`TSPlugin`、`TSEventHandler`、`TSProbes`、`TerminalScreenActivityProbe+Patterns`。 |
| ⑦ §9 指定投递 | ✅ `TSTextAndSearch:330` 已有粘贴清理和包装。⚠️ §9.3 的 `expectedGeneration` 已过时，改用捕获的 token。 | **大**。补目标、结果、同 FIFO 结算和取消清理。`TSTransportWriter:51` 目前 `try?` 丢弃结果。改 `TSDelivery`、`TSWriteQueue`、`TSTransportWriter`。 |
| ⑧ §10 输入跟随 | ✅ 已有 guard 滚动及输入预留。`TSCore:335`、`TSInputs:28`。 | **中，契约待裁定**。Store、MainActor 回调、用户来源、滚动优先级及 Q40 部分接纳。`TerminalAppearanceStore`、`TSInputFollow`、`TSCore`、`TSTypes`。 |

### §11 与前置机制修订

| 条款 | 判定及改写 |
|---|---|
| §0.4 Q1、P2-09 | **已过时**。`TerminalPTYTransport:8–10` 两种写入均使用 token，只有 `claimControl` 保留 expectedGeneration。认证沿用 v2 按需拉取，见 `AirTTYProviderEvents:295`，B 段不重做 Connection。 |
| §11 A 存档失败 | **已完成基础机制**。`TerminalCheckpointReworkGroupCTests:37`。改为复用 `TerminalCheckpointAuthority`，新增配置和输入不得覆盖 checkpoint 状态。补回归，**小**。 |
| §11 B 历史只读 | **已完成基础机制**。`TerminalColdRestoreAuthorizationTests:119`。新搜索、语义、配置必须沿用 `TSScope.canRead` 和 `TerminalRenderAccess` 撤权。补回归，**中**。 |
| §11 D 关闭 | **已完成**。`TerminalCheckpointLifecycleTests:191,280,313` 已覆盖确认退出、写拒绝隔离、独立结算。保持 `forget(terminating:)`，平台确认交接仍需做，**小**。 |
| §11 E 分屏 | **已完成 UUID 基础**，`TSCore:54`。多 Core 切焦后投递、申请、关闭仍命中原目标需补测试，**小**。叶子数量和布局仍归平台卡。 |

## 二、§12 删除及 §13 测试对照

### §12 删除清单

| 条款 | 判定 |
|---|---|
| 12.1①②③④ | **仍需做·中**。删除旧 summary、统一空结果、非法正则吞错、仅首项高亮路径。`TSTypes:47`、`TSScope:141`、`TSTextAndSearch:207,393`，迁移 `TSViewportAndSearchTests:265` 等。 |
| ⑤ | **仍需做·中**。删除 `TSParserDriver.ResizeState`、`drainPendingResize()`，统一配置调度，保留公开 resize。 |
| ⑥ | **已完成现有 Core 通路**。`TSInputs:28`、`TSTransportWriter:46`。新增按键和投递继续走同一环，平台旧路径按迁移范围处理。 |
| ⑦ | **仍需做·小**。进度接线后清理失效代码及 `TSTypes:18` 待接入注释。 |
| ⑧ | **仍需做·小**。`TerminalScreenActivityProbe+Patterns:46` 仍限 1024，正则仍为两位起。迁移 `TerminalScreenActivityProbeTests:235`。 |
| ⑨ | **仍需做·中**。拆清普通输入、自动应答、业务投递的结算语义，修正 writer 吞错。 |
| ⑩ | **交付审计·小**。新增实现完成后检查临时桥接、重复状态及索引。 |
| 12.2 | **已完成，审计文字过时**。旧签名已删除，增加检查无 expectedGeneration 版普通写入残留。 |
| 12.3 | **保留**。原保护清单继续有效，增加 token、锚定选区、统一存档授权、渲染撤权及提示基线。 |

### §13 R1–R9

| 测试 | 已有证据 | 尚缺 |
|---|---|---|
| R1 | A 段 `TerminalKeyEncoding*Tests` | **中**。Core 模式变化、空编码及活动/跟随。 |
| R2 | `Terminal.oscProgressReport` | **中**。五态完整链路、拆包、事件顺序和回放。 |
| R3 | `TSSession` 输入相关既有测试，尤其 `TerminalSessionRework1Tests:186`、`TerminalSessionPreStartTests:9`、`TerminalSessionBaselineTests:190` | **中**。完整权限矩阵、真实 controlChanged 夹具、拒绝与丢弃区分，保留 Q3/Q4。 |
| R4 | `AirTTYGenerationAdmissionTests:48,117` | **中**。Core 请求结果、并发、用户意图、迟到及平台反馈。 |
| R5 | `TerminalSessionViewportAndSearchTests:249` | **大**。六态、导航、定位、失效、历史只读。 |
| R6 | `TerminalRenderStateReworkTests:67` | **大**。完整配置矩阵、主题覆盖、远端副作用和竞争。 |
| R7 | `TerminalSemanticAndModeTests:88,146` | **大**。版本、完成事件去重、端口范围及撤销。 |
| R8 | `AirTTYGenerationAdmissionTests:7` | **大**。指定投递全部结果、目标、预算、取消与精确结算。 |
| R9 | `TSAdmissionTests:69` 仅覆盖本地预算 | **中**。完整触发矩阵、主线程时序、Q40 接纳归因。 |

## 三、建议拆卡

| | B1 输入 | B2 显示 |
|---|---|---|
| 目标 | ①③⑦⑧，R1/3/4/8/9，含显式申请控制的平台接线 | ②④⑤⑥，R2/5/6/7，含授权撤销及恢复回归 |
| 独占 Core 文件 | `TSCore`、`TSInputGate`、`TSInputs`、`TSWriteQueue`、`TSTransportWriter`、`TSFeedback`、`TerminalAppearanceStore`，新增 Control、Delivery、InputFollow、DeliveryTypes | `TSScope`、`TSParserDriver`、`TSEventHandler`、`TSTextAndSearch`、`TSPlugin`、`TSProbes`、`TSScreenReader`、`TerminalSignal`、ActivityDetector、ScreenActivityProbe，新增 Search、Configuration、Semantics 及模型 |
| 其他归属 | A 段六个 Swift 文件。Mac `TerminalConnectionDriver`、iOS `MobileTerminalSessionController` 及对应申请入口 | SwiftTerm `Terminal`、`Buffer`、`Concurrency/**` 相关 guard、collector、palette、viewport、语义文件 |
| 测试归属 | 输入、准入、投递、控制、反馈、Store、平台测试 | 搜索、配置、语义、进度、端口、SwiftTerm 渲染测试 |
| 依赖 | A 合入、Q40 裁定、平台范围解冻 | ii、Q2 已满足。公共接口拆出后可与 B1 并行 |

**建议先做一次公共接口拆分。** 由 Claude 接口卡处理 `TerminalSessionTypes.swift` 中输入、搜索和 `TerminalSessionPlatformCallbacks` 的职责拆分，预置两个回调及必要接口。B1 负责状态控制派生扩展，B2 负责显示状态字段。两卡各写独立结果文件，避免共改。

**两个必须写进新卡的边界**

1. **Q40**。`AirTTYPTYActivity:168–184` 支持部分入队，普通 `write` 返回 Void，事件没有逐笔身份。现契约无法可靠证明 R9 的逐笔跟随。建议 Claude 裁定逐笔接纳结果，禁止从累计 queued 推断。
2. **平台接线**。原 §2.3 禁改 App，§18 将接线交给 05C/06C。当前两端仍直接使用 `TerminalSessionInputAdmission`，尚未托管于 Core。若 B1 必须实接控制申请，需明确解冻平台文件并前移必要的 Core 会话接入，避免另建控制通路。

**两卡验收命令**（分别使用独立 scratch 目录，实际执行补齐原 §16 的参数）

```sh
swift test --disable-sandbox --package-path Packages/SSHMonKit
swift test --disable-sandbox --package-path Packages/SwiftTerm
swift test --disable-sandbox --package-path Packages/SSHMonKit --sanitize thread --filter 'TerminalSession|TerminalAppearanceStore|TerminalScreenActivityProbe|ActivityDetector|TerminalCheckpoint|TerminalColdRestore|AirTTYTerminalAttachment'
swift test --disable-sandbox --package-path Packages/SwiftTerm --sanitize thread --filter 'TerminalKeyEncoding|TerminalProgressEvent|TerminalSearchNavigation|TerminalEngineConfiguration|TerminalSemantic|TerminalGuard|TerminalSlice|TerminalSyncAndViewport|TerminalGraphicsLigaturesAndSearch|TerminalRenderAccess'
swift build --disable-sandbox --package-path Packages/SSHMonKit -c release --product TerminalSessionBench
./scripts/check-unwired-hooks.sh
./scripts/test-all.sh --track direct
./scripts/test-all.sh --track mas
```

**A 段合入风险较低。** 对照 worktree 报告及两侧文件，重点检查 `KittyKeyboardEncoder.swift`、`KittyKeyboardProtocol.swift` 两个已有文件。新增 `TerminalKeyEvent.swift`、`Terminal+KeyEncoding.swift` 及两份编码测试在主线均无同名文件。A 未修改 `Terminal.swift`、guard 或 SSHMonKit，因此 ii 与 Q1–Q4 的主要变更没有直接文件重叠。未检查提交历史，无法断言三方合并一定无冲突。