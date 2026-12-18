# 一、就绪审查结论

**结论：原卡需要重写。可以提前派发 SwiftTerm 独立准备段，Core 集成段暂不具备开工条件。**

本次只读核查的 HEAD 是 `faef5dd`，已确认包含 `1bd457e`，且合入后 `SSHMonCore/Terminal` 与 SwiftTerm 没有新的提交差异。

当前最大的风险有三个。

- 原卡将第 i 段已经实现的控制事件和反馈机制再次列为新建任务，容易形成重复实现。
- §14.2 合并进来的职责只追加了一段说明，没有相应的实现边界、测试矩阵及删除清单。
- ii 与 Q1/Q2 尚未合入，直接实施 Core 部分会同时遇到接口缺失和文件冲突。

以下先给出审查依据，再给出可直接转发给 agy 的完整派发卡。

---

## 1. 原卡与当前实现的冲突、过时项

以下路径使用缩写。

- `原卡` = `docs/refactor/dispatch/P2-02b2-codex.md`
- `契约` = `docs/refactor/cards/P2-00-interface.md`
- `Core/` = `Packages/SSHMonKit/Sources/SSHMonCore/Terminal/`
- `ST/` = `Packages/SwiftTerm/Sources/SwiftTerm/`
- `Tests/` = `Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/`

| 优先级 | 原卡位置 | 当前事实与证据 | 定稿处理 |
|---|---|---|---|
| P0 | 原卡:1、47 | 第 1 行声称整个 2b-1b 已提交。`TASKS.md:46`、`cards/ACTIVE.md:5` 表明仅 i 已合入，ii 正在执行。第 47 行又要求等待 ii、Q1/Q2 | 执行方统一改为 agy，明确两段启动条件 |
| P0 | 原卡:5–6、47 | 原白名单允许修改整个 Core，同时把 SwiftTerm 限制在按键和进度。契约:1725–1726 已扩大到③④⑥；ii 同时占用 Core | 改为分段文件白名单，禁止提前修改共享文件 |
| P0 | 原卡:9、21 | 当前事件是 `controlDenied(reason:kind:)`，见 `Connection/AirTTYTerminalEvent.swift:144–155`。`Core/TerminalSessionEventHandler.swift:193–206` 已区分写入和关闭拒绝 | 删除旧事件签名描述，保留关闭裁定隔离 |
| P0 | 原卡:21–23 | `Core/TerminalSessionEventHandler.swift:193–206、224–236、281–290` 已保存角色、控制状态、排队字节以及拒绝、丢弃、满队列事件 | 改为复用并回归验证，禁止重复映射 |
| P0 | 原卡:22 | `Core/TerminalSessionInputGate.swift:59–61、112–121、203–235` 已有代次和失权序号，但没有完整的持续写权限判定。失权事件使旧请求失效，不保证随后提交的新请求被拒绝 | 在现有 gate 实施权限准入，覆盖普通输入、自动应答和业务投递 |
| P0 | 原卡:14、22、28 | `Core/TerminalPTYTransport.swift:4–12`、`TerminalSessionTransportWriter.swift:46–57` 仍使用旧写入签名，未提供 `claimControl` | 等 Q1/Q2 合入，禁止本卡自行解冻 |
| P0 | 原卡:24、43 | 原卡完成便写「可接入」。契约:1729、1745–1753 要求共享接口全部完成，平台接入另受前置任务及原型审批约束 | 改为有条件交接，不能提前宣布生产可接入 |
| P1 | 原卡:13–14 | `Core/TerminalSessionTypes.swift:18–22` 只有 `.text/.bytes`；`TerminalSessionCore.swift:272–289` 在主线程形成普通写入数据；`TerminalSessionInputs.swift:6–41` 已有解析队列准入和粘贴编码路径 | 扩展现有输入路径，避免新增编码任务队列 |
| P1 | 原卡:13 | P2-04 已通过，见 `TASKS.md:48`。当前真正需要避让的是 ii、Q1/Q2，尤其是 `TerminalStateGuard+Session.swift` | 删除等待 P2-04 完成的过期前提，仍检查实际占用 |
| P1 | 原卡:17–18 | `ST/Terminal.swift:300–316、2046–2088` 已解析 OSC 9;4，但进度载荷缺少显式 `Sendable`；`ST/Concurrency/TerminalStateGuard.swift:26–31`、`TerminalEventCollector.swift:9–86` 缺事件和收集；`Core/TerminalSignal.swift:3–14` 也缺 `.progress` | 一次贯通现有解析、收集、信号及插件 |
| P1 | 原卡:17 | `Core/ActivityDetector+Signals.swift:63–86` 已实现 `applyProgressReport`，`ActivityDetector+Plugin.swift:11–75` 尚未接入 | 复用已有状态机，删除失效分支，保留被接通的方法 |
| P1 | 原卡:26–33 | 没有 RED-first、TSan、实际测试数量、direct 结论、门禁来源、证据要求 | 增加完整验收章节 |
| P1 | 原卡:40–44 | 交接没有覆盖搜索、配置、语义、指定写入、跟随，也没有精确删除清单 | 按 §14.3 重新划分交接对象和验收结果 |

### 还有四处容易漏掉的实际冲突

**① 搜索现有实现无法表达新契约。**

- `Core/TerminalSessionTypes.swift:46–55` 的摘要只有 `matchCount/truncated`。
- `Core/TerminalSessionParserDriver.swift:301–320` 将过期请求、清空查询等情况折叠成相同摘要。
- `Core/TerminalSessionTextAndSearch.swift:269–276` 将非法正则折叠为空结果。
- `ST/Concurrency/TerminalViewport.swift:425–478` 已支持高亮和当前命中，但没有完成导航及原子定位。
- `Tests/TerminalSessionViewportAndSearchTests.swift:130–140` 仍按旧摘要构造器断言。

必须迁移现有搜索实现和测试，不能另外新增一套搜索器。

**② 主题和运行中配置不能简单调用现有调色板安装方法。**

`ST/Terminal.swift:800–815` 的 `installPalette` 会清空显式 ANSI 覆盖，`1199–1206` 的 OSC 110/111 重置使用固定默认色。二者均需要对照 §13.4 的「保留 OSC 覆盖，重置恢复最新主题」要求处理。

`Core/TerminalSessionParserDriver.swift:232–260` 现有 resize 路径会直接转发远端尺寸，也需要统一到配置提交路径。

**③ 端口提示存在真实的旧规则冲突。**

`Core/TerminalScreenActivityProbe+Patterns.swift:22–25、36–46` 目前只接受两至五位、范围 `1024…65535` 的端口。

`Packages/SSHMonKit/Tests/SSHMonCoreTests/TerminalScreenActivityProbeTests.swift:235–249` 明确测试忽略 22、80、443。这个测试位于原卡测试白名单之外。

契约:1343 规定范围为 `1…65535`。定稿采用完整范围，明确允许迁移这一处测试。

**④ 输入跟随存在需要审查者知晓的确认边界。**

现有 `Connection/ConnectionService.swift:220–225` 的输入反馈只有累计排队量、补发量、丢弃量和拒绝量；Q1 补定后的普通 `write` 仍返回 `Void`。

`Connection/AirTTYPTYActivity.swift:159–192` 还允许 Q40 接纳部分字节并对剩余字节报告队列满。

因此，Core 的写入环接纳成功和 Q40 实际接纳成功是两个不同的时点。仅靠当前普通写入签名，不能保证在任意并发交错下准确判定每一笔 Q40 输入的最终接纳结果。

定稿要求对这一点单独做确定性测试。如果无法在冻结接口内证明 §13.7 的要求，必须列入质询，由 Claude 裁定，不能自行改变 Connection，也不能把本地入环当作全部链路成功。

---

## 2. §14.2 合并后的职责覆盖情况

**原卡尚未提供完整的可验收条目。** 第 47 行只列了职责名称和契约引用。

| 合并职责 | 当前代码基础 | 原卡验收覆盖 |
|---|---|---|
| 原第 1 项，按键编码 | 已有 Kitty 编码器，Core 无 `.key` | 部分覆盖 |
| 原第 2 项，OSC 9;4 | 已有解析器和活动状态机 | 部分覆盖 |
| 原第 3 项，控制权限制 | 已有角色、反馈、写入环和代次基础 | 部分覆盖，部分要求重复 |
| §13.1 ① Core 申请控制 | 缺少 Core 申请接口及请求合并 | 缺失 |
| §13.3 ③ 搜索导航 | 已有搜索和高亮，缺导航及身份失效 | 缺失 |
| §13.4 ④ 引擎配置 | 已有 resize、图片度量和调色板基础 | 缺失 |
| §13.6.1 ⑥ 语义、模式、完成事件、端口 | 已有部分 SwiftTerm 和探测能力 | 缺失 |
| §13.6.2 ⑥ `deliver` | 已有写入环，缺可确认投递 | 缺失 |
| §13.7 ⑦ 输入跟随 | Store 尚无该偏好 | 缺失 |
| §14.4 三项裁定 | 仅第 47 行提及粘贴 | 缺失 |
| 用户体验裁定 A/B/D/E 的相关回归 | 依赖 ii 和平台后续接线 | 缺失 |

---

# 二、依赖与并行拆分

## 1. 可以拆，但只有 SwiftTerm 独立准备段能保证文件零重叠

契约 §14.3 明确要求 ii、Q1/Q2、2b-2 的共享接口按顺序落地，并且不新增执行卡。

建议仍保留一张 **P2-02b-2**，内部划为 A、B 两段。

- **A 段**：提前完成独立的 SwiftTerm 按键编码及相关测试，不改 Core，不改变现有解析事件枚举。
- **B 段**：ii、Q1/Q2 合入后，基于实际合入版本完成全部接线、迁移、删除和验收。

A 段属于同一张卡的提前准备工作，不单独合入、不单独宣告完成，不改变 §14.3 的正式集成顺序。

### 为什么 A 段不直接加入 `.progress`

`ST/Concurrency/TerminalStateGuard.swift:26–31` 的 `TerminalParseEvent` 是枚举，`Core/TerminalSessionEventHandler.swift:70–112` 对它执行穷举匹配。

如果只在 SwiftTerm 增加 `.progress`，又不允许同期修改 Core，当前 SSHMonKit 将无法完成编译。

因此进度事件必须与 Core 消费端一起放入 B 段。

## 2. 各项依赖

| 职责 | 依赖 ii | 依赖 Q1/Q2 收尾卡 | 可提前执行 |
|---|---|---|---|
| 平台无关按键模型及编码 | 无 | 无 | A |
| OSC 9;4 完整事件链 | 恢复及回放副作用边界 | Q3 提示基线及共享 Core 文件 | B |
| 控制权限制及申请 | 恢复、只读、关闭状态 | Q1、① transport、Q4 | B |
| 搜索导航 | `.historyOnly`、恢复后的历史 | Q2 逻辑行和代次 | B |
| 引擎配置 | 恢复发布顺序、只读布局 | Q2 裁行和重排失效 | B |
| 语义读取及完成事件 | 恢复与回放边界 | Q2 逻辑行、Q3 提示基线 | B |
| 指定写入 | 附着、关闭、只读身份 | Q1 写入代次、Q4 排空 | B |
| 输入跟随 | 恢复、只读、备用屏 | Q1、Q4、最终输入准入 | B |

## 3. 白名单交集核验

核对依据：

- `dispatch/P2-02b1b-ii-agy.md:58–88`
- `dispatch/P2-02b1b-q12-agy.md:5–23`
- `cards/ACTIVE.md:5–7`

| 文件集合 | 与 ii | 与 Q1/Q2 |
|---|---|---|
| A 段指定的 SwiftTerm 按键文件及独立测试 | 零重叠，ii 明确禁止修改 SwiftTerm | 零重叠，Q2 的 SwiftTerm 修改限定为 `TerminalStateGuard+Session.swift` 及其测试 |
| A 段独立证据前缀 `p2-02b2-a-*` | 零重叠 | 零重叠 |
| B 段 Core、Core 测试 | 存在交集 | 存在交集 |
| B 段共用 progress/result 文件 | 存在交集 | result 存在交集 |
| B 段指定的 SwiftTerm 文件 | 零重叠 | 排除 Q2 专属文件后零重叠 |

**不能诚实地确认 B 段与两张前置卡在静态文件集合上零重叠。** ii 的白名单直接覆盖整个 `SSHMonCore/Terminal/**` 和对应测试目录，Q1/Q2 也需要修改 Core 写入及选区路径。

能保证的是 A 段静态零重叠，B 段等前置卡合入并释放文件后执行，从而保证执行期间没有并发写入冲突。

另需提醒调度方，ii 卡正文 `:110–112、961` 仍保留旧版 `forget async Void` 和暂不增加保存反馈的描述。这些已被契约 `:1518、1522–1535、1558、1633–1664` 覆盖。B 段启动应核对实际交付的⑧⑨接口，不能只检查 ii 是否显示为已合入。

---

# 三、可直接派发给 agy 的定稿卡全文

---

# P2-02b-2 · 终端共享输入、控制权与平台接入接口收尾

你是 AirTTY 重构执行代理 **agy**，负责 **P2-02b-2**。

这是 P2-02b 的最后一张执行卡。在已合入的 `TerminalSessionCore` 上完成按键编码、OSC 9;4 进度、控制权、搜索导航、运行中引擎配置、共享语义、指定会话写入和输入跟随。

本卡包含 A、B 两个执行段，只有一次最终交付和审查。不得另建执行卡，不接入生产 App。

## 0. 前置条件

### 0.1 必读

按顺序阅读以下文件。

1. `GEMINI.md`
2. `docs/refactor/PLAN.md`
3. `docs/refactor/TASKS.md`
4. `docs/refactor/cards/ACTIVE.md`
5. `docs/refactor/cards/P2-00-interface.md`，重点阅读 §1、§2 全部补定、§3、§3.1、§4、§5.2.1、§5.3、§6、§7、§13、§14，以及用户体验裁定 A/B/D/E。
6. `docs/refactor/cards/P2-02.result.md` 中 2b-1a、第 i 段、返工和最终收尾记录。
7. `docs/refactor/dispatch/P2-02b1b-ii-agy.md` 及其实际交付记录。
8. `docs/refactor/dispatch/P2-02b1b-q12-agy.md` 及其实际交付记录。
9. `docs/refactor/cards/P2-03.result.md`、`P2-04.review.md`。

接口冲突时，以冻结契约中较新的补定及 §14.4 裁定为准。

### 0.2 执行环境

- 在 Claude 派发的独立 worktree 执行，主工作区只读。
- 使用 Gemini 4 Neon (XHigh)，最多三个子 agent，不使用 monitor。
- 不 commit、不 push、不建分支。
- 不修改任务总表、ACTIVE、接口契约和其他派发卡。
- 遇系统弹窗或锁屏只记录，不等待。
- 不修改系统网络配置，不上传代码、日志、存档或截图。
- 构建目录使用 `.build/p2-02b2-*`，全量门禁使用脚本自身目录。

### 0.3 A 段启动条件

确认 `1bd457e` 已包含在当前基线，P2-04 已释放按键相关文件。

A 段仅执行第 3 节中的 SwiftTerm 独立编码工作和对应测试。可以与 ii 并行。

禁止提前修改 Core、Core 测试、共享进度文件、共享结果文件及 `TerminalParseEvent`。

### 0.4 B 段启动条件

逐项核对并记录前置提交及实际接口。

| 前置 | 必须具备 |
|---|---|
| ii | 完整存档及冷恢复、`TerminalCheckpointStatus`、`TerminalForgetOutcome`、可信归属及托管资格、`.historyOnly`、`state.isHistoryOnly` |
| P2-09 | 已合入，Connection 文件已释放 |
| Q1 | `write(_:expectedGeneration:)`、`writeImmediately(_:forSessionID:expectedGeneration:)` 已替代旧签名，全部实现和调用方已迁移 |
| Q2 | 只读逻辑行、折行、缓冲及重排代次、锚定选区公开入口已合入 |
| ① transport | `claimControl(forSessionID:expectedGeneration:size:) async throws -> Bool` 已可调用 |
| Q3 | 真实提示指纹、同屏多个提示基线及分类变化回归已完成 |
| Q4 | 未启动即 detach/close 的反馈排空及最终发布已完成 |

确认相关 worktree 已释放共享文件。

缺少其中任何必要接口时，停止对应集成工作，记录质询。不得自行修改前置卡实现范围，不得创建兼容协议、占位实现或第二条路径。

---

## 1. 目标与交付范围

完成以下八项。

1. §3.1 跨平台按键编码及 Core `.key`。
2. §3.1、§4 OSC 9;4 进度完整链路。
3. §2、§3、§13.1 控制权派生、实际写入限制及用户明确申请控制。
4. §13.3 搜索结果、当前命中、导航和视口定位。
5. §13.4 完整引擎配置及运行中偏好。
6. §13.6.1 共享语义、模式、真实命令完成事件和端口提示。
7. §13.6.2 指定会话的可确认业务投递。
8. §13.7、§14.4-3 输入自动跟随，包含用户粘贴。

第 i 段已有角色保存、反馈分类、活动插件、解析队列、写入环和反馈发布机制全部复用。

---

## 2. 文件白名单

以下使用路径缩写。

```text
K = Packages/SSHMonKit/Sources/SSHMonCore/Terminal
KT = Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal
S = Packages/SwiftTerm/Sources/SwiftTerm
ST = Packages/SwiftTerm/Tests/SwiftTermTests
E = docs/refactor/phase-2-evidence
```

### 2.1 A 段允许修改

仅以下文件。

```text
S/KittyKeyboardEncoder.swift
S/KittyKeyboardProtocol.swift
S/TerminalKeyEvent.swift                         新增
S/Terminal+KeyEncoding.swift                    新增
ST/TerminalKeyEncodingTests.swift               新增
ST/TerminalKeyEncodingKittyTests.swift          新增
E/p2-02b2-a-*
```

优先通过新增独立文件复用现有 Kitty 实现。已有文件只允许做必要的类型可见性、并发安全和统一编码调用调整。

不得修改 `Terminal.swift`、`TerminalStateGuard.swift`、`TerminalEventCollector.swift`、`TerminalStateGuard+Session.swift`、平台视图及 SSHMonKit。

A 段进度和交接临时记录在 `E/p2-02b2-a-handoff.md`，B 段统一汇总。

### 2.2 B 段允许修改

B 段包含 A 段白名单，并增加以下文件。

**Core 现有文件**

```text
K/TerminalSessionCore.swift
K/TerminalSessionTypes.swift
K/TerminalSessionPlugin.swift
K/TerminalSessionInputGate.swift
K/TerminalSessionInputs.swift
K/TerminalSessionWriteQueue.swift
K/TerminalSessionTransportWriter.swift
K/TerminalSessionParserDriver.swift
K/TerminalSessionEventHandler.swift
K/TerminalSessionTextAndSearch.swift
K/TerminalSessionProbes.swift
K/TerminalSessionScreenReader.swift
K/TerminalSessionFeedback.swift
K/TerminalSignal.swift
K/TerminalAppearanceStore.swift
K/ActivityDetector.swift
K/ActivityDetector+Plugin.swift
K/ActivityDetector+Signals.swift
K/TerminalScreenActivityProbe.swift
K/TerminalScreenActivityProbe+Patterns.swift
```

若前置卡已按职责移动上述实现，先记录原文件、新文件及对应符号，确认释放后仅修改相同职责的新位置。

**Core 新增文件**

```text
K/TerminalSessionControl.swift
K/TerminalSessionDelivery.swift
K/TerminalSessionSearch.swift
K/TerminalSessionConfiguration.swift
K/TerminalSessionSemantics.swift
K/TerminalSessionInputFollow.swift
K/TerminalEngineConfiguration.swift
K/TerminalSemanticSnapshot.swift
K/TerminalDeliveryTypes.swift
```

允许按实际职责合并或省去不必要的新文件，不得创建空文件。

**SwiftTerm 现有文件**

```text
S/Terminal.swift
S/Buffer.swift
S/SemanticShellIntegration.swift
S/SemanticCommandBlock.swift
S/Concurrency/TerminalStateGuard.swift
S/Concurrency/TerminalEventCollector.swift
S/Concurrency/TerminalViewport.swift
S/Concurrency/TerminalGuardResize.swift
S/Concurrency/TerminalGuardPalette.swift
S/Concurrency/TerminalGuardImageRelayout.swift
S/Concurrency/TerminalRenderFrameTypes.swift
```

仅限按键、进度事件、搜索定位、配置、颜色、只读语义及模式能力。优先复用已有实现，确有需要才修改这些文件。

**SwiftTerm 新增文件**

```text
S/Concurrency/TerminalStateGuard+Search.swift
S/Concurrency/TerminalStateGuard+Configuration.swift
S/Concurrency/TerminalStateGuard+Semantics.swift
S/Terminal+EnginePalette.swift
```

**测试和交付**

```text
KT/TerminalSession*Tests.swift
KT/TerminalSessionTestHelpers.swift
KT/TerminalSessionTestGates.swift
KT/TerminalAppearanceStoreTests.swift
KT/ActivityDetectorTests.swift
KT/ActivityDetectorSessionTests.swift
KT/TerminalPluginTests.swift

Packages/SSHMonKit/Tests/SSHMonCoreTests/TerminalScreenActivityProbeTests.swift

ST/TerminalKeyEncoding*Tests.swift
ST/TerminalProgressEventTests.swift
ST/TerminalSearchNavigationTests.swift
ST/TerminalEngineConfigurationTests.swift
ST/TerminalSemanticSnapshotTests.swift
ST/TerminalSemanticAndModeTests.swift
ST/TerminalGraphicsLigaturesAndSearchTests.swift
ST/TerminalSyncAndViewportTests.swift
ST/TerminalSliceTests.swift

docs/refactor/cards/P2-02.progress.md
docs/refactor/cards/P2-02.result.md
E/p2-02b2-*
```

已有测试只在迁移被替代接口、补齐真实前置条件和新增回归时修改。不得删除有效断言以取得通过。

新增确定性 transport 测试替身或包装器放在 `KT/` 的本卡测试文件中，复用 Q1/Q2 已交付的 Fake。

### 2.3 禁止修改

```text
App/**
mesh/**
Packages/SSHMonKit/Sources/SSHMonCore/Connection/**
K/TerminalPTYTransport.swift
K/TerminalCheckpoint*.swift
K/TerminalInputDispatcher.swift
Packages/SSHMonKit/Sources/SSHMonCore/Testing/**
Packages/SSHMonKit/Package.swift
Packages/SSHMonKit/Benchmarks/**
Packages/SwiftTerm/Package.swift
S/Concurrency/TerminalStateGuard+Session.swift
ST/TerminalSessionGuardExtensionTests.swift
S/Checkpoint/**
S/Mac/**
S/iOS/**
S/Apple/**
scripts/**
```

同时禁止修改：

- Q1/Q2 的接口定义、逻辑行读取实现和锚定选区算法。
- ii 的存档协议、生命周期裁定、可信身份及保存策略。
- 其他卡的进度、结果及证据。
- 所有未列入白名单的文件。

如确需扩展白名单，记录具体文件、符号及原因，交 Claude 裁定。

---

## 3. A 段及 B 段按键接线 · 原第 1 项

### 3.1 SwiftTerm 公开模型

实现契约 §3.1。

```swift
public struct TerminalKeyEvent: Sendable, Equatable
```

```swift
extension Terminal {
    public func encode(_ key: TerminalKeyEvent) -> [UInt8]
}
```

覆盖：

- 普通字符、Unicode、功能键。
- 普通及应用光标模式。
- Home、End、Page Up、Page Down、Insert、Delete、F 键。
- Return、Tab、Escape、Backspace。
- Shift、Control、Alt、Super 等修饰键组合。
- 按下、重复、抬起。
- Kitty `disambiguate`、`reportEvents`、`reportAlternates`、`reportAllKeys`、`reportText`。
- 普通文本、组合输入和已提交 IME 文本的区分。
- 与现有模式相关的控制字符及退格行为。

复用 `KittyKeyboardEncoder`、已有 `EscapeSequences` 及现有按键协议类型。

禁止依赖 `NSEvent`、UIKit、AppKit 或平台视图。

无需向 PTY 发送内容时返回空数组。不得把没有对应输出的抬键或预编辑转换为普通字符。

### 3.2 行为对照

以现有以下位置为对照来源。

```text
S/Mac/MacTerminalView.swift:1514–1777
S/Mac/MacTerminalView.swift:1782–1925
S/Mac/MacTerminalView.swift:2090–2645
S/iOS/MobileTerminalView+HardwareKeyboard.swift
S/iOS/MobileTerminalView+TextInput.swift:348–401
```

建立独立的输入向量与预期字节表。测试预期不得直接调用被测编码器生成。

平台事件提取、快捷键拦截、IME 系统处理仍归平台。

### 3.3 B 段 Core 接线

扩展现有 `TerminalInput`。

```swift
case key(TerminalKeyEvent)
```

`send(.key(...))` 通过既有输入预算预留，在解析队列片间读取当前终端模式并执行 `Terminal.encode`。

编码成功、准入成功后，才进入现有 writer，并在适用时向插件交付 `.userInput`。

`.text` 保持文字及 IME 提交语义，`.bytes` 保持原始字节语义。

不得使用 MainActor 上可能滞后的 `state.modes` 决定实际输出字节。

旧平台编码路径本卡只登记，交 P2-05C、P2-06C 删除。

---

## 4. OSC 9;4 进度 · 原第 2 项

使用当前 SwiftTerm 的 `oscProgressReport`、`parseProgressReport`。

完整链路：

```text
OSC 9;4
→ Terminal.ProgressReport
→ TerminalEventCollector.progressReport
→ TerminalParseEvent.progress
→ TerminalSessionParserDriver.processParseEvents
→ TerminalSignal.progress
→ ActivityDetector
→ TerminalSessionState.activity
```

实现：

```swift
case progress(Terminal.ProgressReport)
```

```swift
case progress(state: TerminalProgressState, percent: UInt8?)
```

要求：

1. 跨线程进度状态和载荷符合 `Sendable`，保留 `Equatable`。
2. 保留 `.remove/.set/.error/.indeterminate/.pause` 五种状态。
3. 沿用既有解析器对缺省百分比、非法输入和 `0…100` 范围的处理。
4. `.set/.indeterminate` 进入忙碌判断。
5. `.remove/.pause/.error` 清除进度忙碌信号，只有 `.remove` 按显式移除处理。
6. 复用 `ActivityDetector.applyProgressReport` 及已有迟滞机制。
7. 进度与其他解析事件保持顺序。不得另建 collector、解析器或轮询循环。
8. 恢复、回放和合成输出允许反映真实画面状态，禁止重放外部通知、响铃、审批、配额及命令完成副作用。
9. 检查所有 `TerminalParseEvent`、`TerminalSignal` 穷举分支，不得使用兜底 `default` 隐藏缺失映射。

删除接线后失效的临时分支、占位注释和确定不可达的进度代码。不得删除已经接通的活动状态机逻辑。

---

## 5. 控制权与输入准入 · 原第 3 项及 §13.1 ①

### 5.1 复用第 i 段

继续使用：

```text
TerminalSessionInputGate
WriteAdmissionStamp
TerminalSessionWriteQueue
TerminalSessionTransportWriter
TerminalFeedbackBatch
TerminalSessionFeedbackEvent
TerminalFrameDelivery
```

保持唯一 `runEventReader`、唯一 coalescer 和唯一解析队列。

保留 `state.controlState`、`state.controlRole`，增加：

```swift
public var writeMode: String? { get }
public var canWrite: Bool { get }
public var controllerDeviceName: String? { get }
```

优先复用 `AirTTYPTYControlState` 的已有判定。

### 5.2 写权限规则

| 状态 | 普通输入与粘贴 | 自动应答 | `deliver` |
|---|---|---|---|
| 已确认 controller | 允许 | 允许 | 有效在线附着时允许 |
| shared observer | 允许 | 允许 | 有效在线附着时允许 |
| exclusive observer | 拒绝 | 拒绝 | 拒绝 |
| 角色未知或交接中 | 拒绝 | 拒绝 | 拒绝 |
| 符合 Q40 的同会话断线 | 仅经既有 Q40 处理 | 禁止补发 | 拒绝 |
| 历史只读、已分离、终态 | 不发送 | 不发送 | 拒绝 |

普通输入包含 `.text/.key/.bytes`。

写权限不授予关闭权限。

准入时同步捕获已交付的身份和代次，复用 `delivered/parsed` 屏障。写入前再次校验附着、代次、失权序号和生命周期。

必须覆盖首次无角色、失权后立即恢复、同代换附着、Q44 新开、旧应答迟到等交错。

禁止仅通过 `state.canWrite` 的可观察快照控制真实准入。

### 5.3 反馈规则

- 发起时无权，产生一次 `.denied(reason:)`，不传给 transport。
- 已接纳后失效，按未发送字节产生一次 `.discarded(bytes:)`。
- 满队列拒绝，产生一次 `.queueFull(bytes:)`。
- 宿主 `inputDropped` 和 Q40 丢弃继续由既有 `.input(.discarded)` 路径交付。
- 保留 `.queued/.flushed` 的 `pendingInputBytes` 计算。
- 已由 transport 报告的提示不得再次生成。
- `.controlDenied(reason:kind:.write)` 不结算关闭请求。
- `.controlDenied(reason:kind:.close)` 只结算对应关闭请求，保留既有 `TerminalCloseOutcome` 和 ii 的 `TerminalForgetOutcome`。
- 重复反馈沿用有界聚合，保留次数、累计字节、最近原因和独立关闭结果。
- 保留 Q4 首帧前终态反馈排空保证。

Q4 已有的未启动预留、满环和排空测试必须保留。若其旧测试前提与「未知角色不写入」冲突，区分本地预算预留与真实发送，并保留两者独立验证。不得放宽真实写权限。

### 5.4 Core 申请控制

实现：

```swift
public func requestControl() async -> TerminalControlRequestResult

public enum TerminalControlRequestResult: Sendable, Equatable {
    case alreadyController
    case submitted
    case unavailable
    case superseded
    case failed(AirTTYConnError)
}
```

规则：

1. 冷恢复保持 `.observe` 和 `controlLease: nil`。
2. 只有明确用户意图调用。首次键入、获得焦点、切换标签、回放结束均不申请控制。
3. 已是 controller 返回 `.alreadyController`，不发送。
4. 未附着、角色未知、交接中、关闭中、已分离、只读或终态返回 `.unavailable`。
5. 捕获当前连接身份、可写代次和有效尺寸。
6. 调用 Q1/Q2 已交付的 `claimControl(forSessionID:expectedGeneration:size:)`。
7. 申请不受普通输入 `canWrite` 限制，不进入 Q40，不跨附着补发。
8. 同一附着上的并发申请合并为一次发送。
9. transport `true` 返回 `.submitted`，`false` 返回 `.superseded`，明确错误返回 `.failed`。
10. 不自动重试，旧请求不得修改新附着状态。

**§14.4-1 为硬性边界。** 只有随后有序的真实 `.controlChanged` 可以改变授权状态。`.submitted` 只表示控制帧已发送。

平台随后显示「正在申请控制…」，直到角色变化或拒绝。不得伪造申请成功回执、专用请求 ID 或授权状态。

运行中的 lease 继续由 Connection 管理，不写入日志、存档、布局或平台持久化状态。

---

## 6. 搜索、导航及定位 · §13.3 ③

按契约原样实现：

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

```swift
public func search(
    _ query: TerminalSearchQuery?
) async -> TerminalSearchSummary

public func moveSearch(
    _ direction: TerminalSearchDirection,
    generation: UInt64
) async -> TerminalSearchSummary
```

实现要求：

1. 在现有搜索实现上升级，每次查询和清除都产生新代次。
2. 保持大小写及正则语义，非法正则返回 `.invalidRegex`。
3. 按文档顺序最多收录 10,000 项。第 10,001 项存在时才设置 `truncated`。
4. 首次有效查询选中第 0 项。
5. 上一项、下一项循环导航，连续导航按调用顺序完成。
6. 当前命中已完整可见时不滚动，否则采用最小滚动量。
7. 普通高亮、当前命中及视口定位作为同一次有效提交。
8. guard 是唯一命中集合和当前命中的持有者。复用 `setSearchHighlights(_:current:)`、`setCurrentSearchHighlight(_:)` 及已有索引。
9. 切换当前项不得重建完整命中索引。
10. 使用 Q2 交付的历史身份和逻辑行能力，核对缓冲、裁行和重排代次。
11. 能确定性映射的命中可平移，无法证明仍有效时返回 `.stale` 并撤销失效结果。
12. 过期请求返回 `.superseded`，不能清除或覆盖新结果。
13. 空查询和无匹配清除高亮，不改变视口。
14. 历史只读及已结束会话继续支持搜索和导航。

禁止将整个命中数组复制到 Core 或平台长期保存。禁止失效后自动重新搜索并跳到其他命中。

---

## 7. 引擎配置 · §13.4 ④

按契约实现以下公开类型及同名同型的公开初始化器。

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

```swift
public func applyConfiguration(
    _ configuration: TerminalEngineConfiguration
) async -> TerminalConfigurationResult
```

### 7.1 顺序及合并

- 每个 Core 使用完整配置的单调 revision。
- 不以 `TerminalAppearanceStore.version` 作为唯一配置代次。
- 解析片间依序处理 cell metrics、网格、颜色、光标和 scrollback。
- 允许有界合并，最后一份有效配置必须落地。
- 被替代请求必须完成 `.superseded` 结算。
- 相同有效配置返回 `.unchanged`，不重复发送 resize。
- 保留公开 `resize(_:)`，进入同一有序配置路径。
- 复用既有远端 resize 单槽合并机制。

### 7.2 校验和历史

- `cols ≥ 2`，`rows ≥ 1`，均能由现有 UInt16 PTY 协议表达。
- cell 度量和 scale 合法、有限，像素转换不能溢出。
- `ansi16.count == 16`。
- `scrollbackLines` 范围为 `1,000…100,000`。
- 非法完整配置不得部分应用。
- 格数未变化时不重新排字、不发送 PTY resize。
- 度量变化仍更新图片占位及布局。
- 运行中改变 scrollback 立即作用于主缓冲区。
- 备用屏不获得独立 scrollback。
- 裁行保留有效阅读锚点，锚点消失时停在最近可用历史。
- 对受影响选区和搜索命中执行规定的失效处理。

### 7.3 恢复及副作用

- 冷恢复先发布真实存档尺寸、视口及历史，再协调最新平台配置。
- 恢复、回放及历史只读允许适用的本地布局调整。
- 只有有效在线附着才能产生远端尺寸副作用。
- 不允许历史尺寸事件造成远端 resize。
- 本地尺寸变化不得通过 `.sizeChanged` 再次回送形成循环。

### 7.4 颜色及偏好

- 使用现有 16 位 `TerminalFrameColor` 和 `TerminalFramePalette`。
- 更新主题只替换默认色，保留 OSC 4、10、11、12 显式覆盖。
- OSC 104、110、111、112 重置恢复最新主题默认值。
- 256 色、颜色来源、显式覆盖和 palette revision 统一由引擎维护。
- OSC 查询结果与实际帧颜色一致。
- `osc52Policy` 变更对后续实时事件生效，沿用 `.allow/.confirmToast/.block` 语义。确认界面仍归平台。
- 恢复、回放及合成输出禁止剪贴板副作用。

`.applied` 只证明本地引擎配置提交完成。禁止宣称远端已确认尺寸。

---

## 8. 共享语义、模式和端口 · §13.6.1 ⑥

### 8.1 公共接口

按契约 §13.6.1 原样实现：

```swift
TerminalModeSnapshot
TerminalSemanticSnapshot
TerminalSemanticReadError
TerminalCommandCompletion
```

全部字段、类型和枚举值按冻结定义，不自行删减。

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

`TerminalSessionPlatformCallbacks` 增加：

```swift
public var commandFinished:
    (@Sendable (TerminalCommandCompletion) -> Void)?
```

### 8.2 语义读取

- 复用 SwiftTerm `SemanticCommandBlock`、现有 OSC 133 跟踪和命令文本提取能力。
- 保留命令阶段、命令文本、行范围、退出码及时间。
- 快照包含 Core UUID、语义版本、缓冲代次、重排代次和历史裁行基准。
- 同一快照的全部坐标和代次来自同一时点。
- 只有命令结构或定位关系发生实质变化时推进语义版本。
- 不随每段输出扫描全部历史。
- `commandOutput` 验证当前 Core、版本和命令块身份。
- 版本过期返回 `.stale`，命令不存在或已裁掉返回 `.notFound`，无法读取返回 `.unavailable`。
- 保留软折行、硬换行、有效空格和宽字符语义。
- 禁止将复用行当作旧命令输出。
- 保留现有业务脱敏和长度限制，不在本卡接线 Bot 或 Diff。

模式快照完整覆盖备用屏、bracketed paste、鼠标报告、光标隐藏、同步输出。

实际输入和粘贴始终重新读取解析队列上的当前模式。

### 8.3 实时命令完成

仅在真实实时输出导致命令首次进入 finished 阶段时，按解析顺序交付一次 `commandFinished`。

验证：

- 一片内多个命令按顺序交付。
- 重复完成标记不重复交付。
- 恢复、回放、合成输出和迟到探测不交付。
- 换 PTY、换代后不误用旧命令身份。
- 不通过屏幕猜测伪造命令完成。

禁止逐个完成事件重新扫描全部历史。

### 8.4 端口提示

复用 `TerminalScreenActivityProbe` 和既有最高 4 Hz 调度。

- 支持契约规定的 `1…65535`。
- 同步修正原有两位起匹配和 `1024` 下限。
- 非法端口不得出现。
- 无有效结果返回 `nil`。
- 恢复、回放及迟到探测不产生新提示。
- 换代、换 PTY 或有效结果消失时撤销旧提示。
- 端口提取不依赖当前是否分类为 AI 忙碌。
- 不访问端口，不创建转发，不增加扫描器或轮询。

迁移白名单中的旧特权端口排除测试，保留 IPv4、IPv6、最近有效结果和非法端口覆盖。

---

## 9. 指定会话可确认写入 · §13.6.2 ⑥

按以下冻结定义实现。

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

```swift
public var writeTarget: TerminalWriteTarget? { get }

public func deliver(
    _ request: TerminalDeliveryRequest,
    to target: TerminalWriteTarget
) async -> TerminalDeliveryResult
```

### 9.1 身份与准入

严格区分：

| 字段 | 来源 |
|---|---|
| `sessionID` | `TerminalSessionCore.id` |
| `attachmentID` | 当前 `attached.sessionID` |
| `generation` | 已交付的可写 shell 代次 |

禁止以托管 PTY ID 替代连接身份，也禁止以已解析输出代次替代可写代次。

无有效可写附着时 `writeTarget == nil`。

调用方确定目标后，不得根据焦点、标签、分屏或最近活动会话替换目标。

在准入、排队和实际写入前检查目标、附着序号、可写代次、失权序号和生命周期。即使失权后重新获权，也不得放行已经失效的旧投递。

### 9.2 编码

- `.text` 按文字语义处理。
- `.bytes` 保持原样。
- `.paste` 复用已有注入标记清理、换行规范化和单次 bracketed paste 包装。
- 清理后为空返回 `.empty`。
- 多行内容明确要求 bracketed paste 且终端未开启时，返回 `.bracketedPasteRequired`。
- 禁止拆分成多次普通输入，禁止擅自附加回车。

### 9.3 顺序、预算及结果

与普通输入和自动应答共享唯一写入环、字节预算和 FIFO。

保留现有 64 KiB、128 项预算及既有空闲单笔大粘贴规则，不引入第二份排队。

使用 Q1 的：

```swift
writeImmediately(
    _:forSessionID:expectedGeneration:
)
```

- 不进 Q40。
- 不自动重试。
- 完整编码结果获得 `true` 后返回 `.written(bytes:)`，计入协议包装的真实字节数。
- 能明确判定的拒绝返回对应的 `.rejected`。
- transport 返回 `false` 且原因不可可靠区分时返回 `.notSent`。
- 可能部分写出的传输错误返回 `.indeterminate`，保留原始错误。
- 不从提示字符串或迟到事件推测业务投递结果。
- 失效清理、取消、关闭、detach 和对象释放时，所有等待中的请求必须恰好结算一次。
- 既有 writer 的自动应答错误处理不得用于吞掉业务投递错误。

**§14.4-2 为硬性边界。** `.written` 只证明客户端连接通道完成写出。宿主仍可能随后报告 `inputDropped`，不得将此结果表达为命令已经执行或 Agent 已经处理。

---

## 10. 输入自动跟随 · §13.7 ⑦

### 10.1 Store 和平台回调

补齐：

```swift
public var scrollToBottomOnInput: Bool
```

默认 `true`，沿用 `TerminalAppearanceStore` 的持久化、去重和版本递增规则。

`TerminalSessionPlatformCallbacks` 增加：

```swift
public var inputFollowRequested:
    (@MainActor @Sendable () -> Void)?
```

### 10.2 触发矩阵

以下采用 §14.4-3 最终裁定，覆盖 §13.7 中关于用户粘贴的旧建议。

| 输入 | 开启跟随 | 关闭跟随 |
|---|---|---|
| 普通键入文字 | 回底 | 保持 |
| IME 最终提交 | 回底 | 保持 |
| 实际编码为非空输入的键盘按键 | 回底 | 保持 |
| 用户主动粘贴 | 回底 | 保持 |
| 单独修饰键、IME 预编辑 | 保持 | 保持 |
| 复制、选择、点击、搜索 | 保持 | 保持 |
| 自动终端应答 | 保持 | 保持 |
| 回放、合成输出、Q40 补发 | 保持 | 保持 |
| Diff、Bot、命令槽等 `deliver` | 保持 | 保持 |
| 无权、失效、编码为空、整笔拒绝 | 保持 | 保持 |

`.bytes` 作为既有原始宏及片段输入，不根据字节内容猜测用户键盘意图。键盘和 IME 调用方通过 `.key/.text` 表达真实来源。

### 10.3 跟随提交

- 只在用户输入成功准入后触发。
- 同一笔用户输入最多触发一次。
- 符合 Q40 且被接纳的输入在准入时处理一次，恢复补发不得再次触发。
- 实际回底和 `inputFollowRequested` 在同一次 MainActor 处理中完成。
- 平台回调只负责取消惯性及清零子行偏移。
- Core 通过现有 guard 完成视口滚动。
- 用户随后主动发起的新滚动优先，迟到跟随不得覆盖。
- 备用屏不破坏主屏历史阅读位置。
- 不新增第二份视口状态。

### 10.4 Q40 特别验收

分别证明 Core 本地写入环接纳、Q40 接纳、Q40 整笔拒绝以及部分接纳的行为。

普通 `write` 返回 `Void`，现有 `.queued/.queueFull` 没有逐笔请求 ID。禁止自行假设累计字节变化与某个输入请求存在一一对应关系。

如冻结接口无法可靠区分上述情况，必须在结果文件列出最小复现、现有事件序列和需要 Claude 裁定的接口边界。该项未证明时不得标记全部通过。

---

## 11. 恢复、关闭与用户体验裁定回归

本卡消费 ii 的接口，禁止重新实现存档或关闭裁定。

### A. 存档失败

- 保存失败仍可输入、解析、搜索和申请控制。
- 新配置及状态发布不得覆盖 `state.checkpoint`。
- 持续失败不产生逐帧重复反馈。
- 保存成功后清除失败。
- 敏感、访客、无资格会话保持策略性禁用，不显示成保存失败。
- 低干扰提示及最近成功时间由 05C/06C 呈现。

### B. 历史只读

`.historyOnly` 支持滚动、搜索、复制和本地布局调整。

禁止启动 transport、普通输入、自动应答、申请控制、业务写入和远端 resize。

历史只读不证明原进程已经结束。显式重新连接由平台创建新 Core。

### D. 关闭标签

沿用 ii 的 `forget(terminating:)` 和正式返回值。

- 活跃标签经用户确认后调用 `forget(true)`。
- 已结束标签调用 `forget(false)`。
- 关闭拒绝保留附着和存档。
- 未确认退出不能解释为宿主进程已经结束。
- `.write` 拒绝不干扰 `.close` 裁定。
- 不从 `lastCloseOutcome` 推断某次异步请求结果。
- 不把普通关闭标签改为无条件 `detach()`。

### E. 分屏及目标身份

保持每个终端叶子独立的 Core UUID。

验证多个 Core 同时存在、焦点和活动窗格改变时，已指定的业务投递、控制申请、关闭仍作用于原目标。

Mac、iPad 最多 8 个终端叶子，iPhone 最多 2 个。平台布局、原型和交互接线交后续任务，本卡不改分屏模型。

---

## 12. 必须删除及迁移清单

本卡完成前，删除所有被替代的实现和调用方。

### 12.1 本卡必须删除

1. `TerminalSearchSummary.init(matchCount:truncated:)` 旧构造器及使用它的源码、测试。
2. `TerminalSessionParserDriver.search` 中将清除、无匹配、非法正则和过期查询统一返回零结果的旧分支。
3. `performSearch` 中将非法正则直接转换为普通空结果的实现。
4. 旧搜索仅安装首个高亮、没有可靠定位和身份校验的提交路径。
5. `TerminalSessionParserDriver.ResizeState`、`drainPendingResize()` 及原独立网格更新路径，由统一配置调度取代。若保留内部提交入口，只允许委托统一配置实现。
6. 将按键、粘贴或应答绕过现有 gate 或有界 writer 的写入实现。
7. 进度接线后确实不可达的旧分支、占位代码和「2b-2 待接入」注释。
8. 端口识别的 `1024` 下限及两位起匹配限制，迁移对应旧断言。
9. 将普通用户输入、自动应答或业务投递混为一种结果语义的旧实现。
10. 本卡引入后又被新实现替代的临时桥接、重复模型、重复索引和重复状态。

每个删除项在结果中列出实际文件、符号和验证命令。

### 12.2 前置卡删除成果必须保持

检查并确认没有重新引入：

```swift
TerminalPTYTransport.write(_:)
TerminalPTYTransport.writeImmediately(_:forSessionID:)
```

旧签名删除和迁移属于 Q1/Q2，本卡只做回归审计。

### 12.3 本卡禁止误删

- `send(_:)`、`paste(_:)`、`resize(_:)` 和原有选择入口。
- `controlState`、`controlRole`、`inputNotice` 和反馈聚合。
- `ActivityDetector.applyProgressReport`。
- `KittyKeyboardEncoder` 的有效统一编码实现。
- 既有 guard、搜索区间索引和渲染失效机制。
- 既有 Q40、重连、恢复及关闭实现。
- App、Mac、iOS 的旧视图和旧编码调用点。
- `Terminal.guardedParser` 及旧引擎兼容分支。

旧平台编码、旧渲染和生产调用方迁移分别交 05C、06C，按契约规定由相应平台任务删除。

不得为了满足 grep 清单而删除仍有有效职责的公共接口。

---

## 13. RED-first 测试清单

每组先写失败测试，再修改生产实现。保留失败日志、失败原因和通过后的相同测试输出。

新增接口尚不存在时，可记录预期的编译失败作为第一步 RED。已有逻辑缺陷必须另外提供能够执行的行为失败断言。

使用已有 Fake、手动调度器、明确屏障和测试钩子。禁止通过 `sleep`、轮询或随机时序证明正确性。

### R1 · 按键编码

- 普通光标与应用光标输出逐字节一致。
- Home、End、功能键、Control/Alt/Shift 组合。
- Kitty 五类标志分别启用和组合。
- 按下、重复、抬起、纯修饰键。
- 中文、Unicode、IME 预编辑和最终提交。
- 按键提交后、编码前模式变化，使用解析队列当前模式。
- 空编码不写入、不产生用户活动、不触发回底。

### R2 · 进度

- 五类 OSC 9;4 状态完整往返。
- 缺省值、百分比上下限、非法输入、跨段拆分。
- 活动忙碌、显式移除、暂停及错误。
- 进度、标题、OSC 133、DEC 2026 有序组合。
- 回放及合成输出不产生外部副作用。

### R3 · 写权限和反馈

- controller、shared observer、exclusive observer、角色未知、交接中分别覆盖 `.text/.key/.bytes/paste` 和自动应答。
- 独占旁观者无 transport 写入、无断线入队、仅一次拒绝提示。
- shared observer 可写，关闭仍可被拒绝。
- 初始 `.attached` 到 `.controlChanged` 之间不能写入。
- 首写阻塞期间失权再获权、换 shell、换附着和 Q44。
- 已接纳后失效只报告实际丢弃字节。
- 写入环满、空闲大粘贴、阻塞时超限粘贴。
- 宿主 `inputDropped` 和 Q40 丢弃各恰好一次。
- 回放期间控制事件正常更新，终端应答不写回。
- 保留 Q3、Q4 的全部回归。

更新 `TerminalSessionCoreTests.swift` 中仅注入 `.attached` 却期待成功写入的旧测试夹具。成功路径必须先交付真实 `.controlChanged`，另保留未知角色拒绝用例。

### R4 · 申请控制

- 冷恢复只观察，不自动申请。
- 键入、获得焦点、结束回放不申请。
- 已是 controller 不发送。
- 未附着、交接、关闭、历史只读、终态不可申请。
- 当前 observer 可明确申请，参数身份、代次、尺寸准确。
- 并发申请只发送一次。
- `true/false/throw` 分别对应规定结果。
- `.submitted` 后角色不变，收到真实 `.controlChanged` 后才更新。
- 在途申请期间换代或关闭，迟到结果不改变新附着。
- `.write/.close` 拒绝与申请结果互不冒充。

### R5 · 搜索

- 大小写、普通文本、有效正则和非法正则。
- 0、1、10,000、10,001 个命中。
- 首次选中第 0 项。
- 前后循环导航，连续快速导航顺序正确。
- 已可见不滚动，超出可见区只做最小滚动。
- 导航不重建区间索引。
- 旧查询迟到返回 `.superseded`。
- 清空、无匹配不改变视口。
- 满缓冲裁行、重排、切换备用屏、复用行。
- 宽字符、组合字符和 UTF-16 坐标映射。
- 历史只读及已结束会话仍可搜索导航。

### R6 · 引擎配置

- 有效配置、非法配置、同值配置、过期配置、关闭后配置。
- 非法尺寸、非法色板数量、非有限度量、越界 scrollback。
- 高并发配置合并，最后有效配置落地。
- `resize` 与完整配置交错，顺序清晰，无重复发送。
- 单独变更 cell metrics 不产生 PTY resize，图片布局正确更新。
- OSC 4/10/11/12 覆盖保留，104/110/111/112 重置到最新主题。
- OSC 查询结果与渲染帧一致。
- 运行中 scrollback 增减，阅读锚点、选区及命中失效正确。
- 备用屏不增加独立历史。
- 冷恢复先呈现存档尺寸，再协调配置。
- 历史只读和回放不引起远端 resize。
- OSC52 策略切换及历史副作用隔离。
- 并发解析、配置、渲染拷贝不产生不一致状态或竞争。

### R7 · 语义及端口

- OSC 133 A/B/C/D、退出码、完成及未完成命令。
- 同一片多个命令按顺序交付。
- 重复结束标记只产生一次完成事件。
- 回放、恢复、合成输出和迟到探测零完成事件。
- 命令版本过期、块不存在、裁行复用、切屏、重排。
- `includeCommand` 开关、软折行、硬换行、有效空格。
- 五种模式快照正确。
- 端口 1、22、80、443、1023、1024、65535、0、65536。
- IPv4、IPv6、localhost、多个候选及无匹配。
- 端口提示最高 4 Hz，DEC 2026 期间受控。
- 回放端口不因后续无关实时更新重新提示。
- 换代、换 PTY、提示消失后旧端口撤销。

### R8 · 指定投递

- 命中正确 Core、错误 Core、同 Core 错误附着、错误代次。
- 焦点切换后仍写入原目标。
- 无权限、未附着、关闭、历史只读。
- 失权后恢复、同代换 handle、Q44、过期目标。
- 文字、原始字节、单行及多行粘贴。
- 清理后空内容和 bracketed paste 必需条件。
- 包装只执行一次，不自动附加回车。
- 与普通输入和自动应答共享 FIFO 和预算。
- transport `true/false/throw` 的确切结果。
- 已写出后再收到宿主丢弃提示。
- 断线不进 Q40，不重试。
- 取消、失效、满队列、关闭、detach、对象释放时无悬挂 continuation。

### R9 · 输入跟随

- Store 默认开、持久化、同值不增加版本。
- 开关两种状态覆盖普通文字、回车、退格、IME 最终提交、按键及用户粘贴。
- 预编辑、选择、复制、点击、搜索、纯修饰键不跟随。
- 自动应答、程序化投递及 Q40 补发不跟随。
- 无权、空编码、整笔拒绝及失效不跟随。
- Q40 接纳、部分接纳、整笔拒绝分别验证。
- 同一用户输入只触发一次回调。
- 回调在 MainActor 执行，与 guard 回底同次完成。
- 后续用户滚动优先于迟到跟随。
- 备用屏退出后主屏阅读位置保持。

### R10 · 综合回归

- ii 恢复、存档失败、历史只读、关闭拒绝。
- Q1 写入代次交错。
- Q2 锚定选区及软折行复制。
- Q3 提示基线。
- Q4 未启动即结束反馈。
- 多 Core 并行、切换目标、阻塞写入和连续配置。
- L3 有界背压、解除等待、终态反馈排空。
- DEC 2026 正常结束及超时。
- 单调代次、无重复副作用、无悬挂任务。
- 结合既有真实 transport 测试，证明控制申请和指定写入确实到达生产 Connection 实现。

不得仅用返回固定成功值的 Fake 宣称生产链路已接通。

---

## 14. 并行子 agent 文件归属

主代理先固定公共类型、函数签名、测试辅助接口和文件归属，再启动子任务。

任何时刻一个文件只允许一个执行方修改。

| 执行方 | 独占职责及文件 |
|---|---|
| 主代理 | `TerminalSessionCore.swift`、`TerminalSessionTypes.swift`、`TerminalSessionPlugin.swift`、`TerminalSessionParserDriver.swift`、`TerminalSessionEventHandler.swift`、`TerminalSessionFeedback.swift`、`TerminalSignal.swift`、`TerminalAppearanceStore.swift`、新增公共值类型、共享测试辅助、前置检查、集成、总验收和交付文档 |
| 子 agent A | 全部白名单内 SwiftTerm 源码及 SwiftTerm 测试。先做 A 段按键，再做 B 段进度、搜索、配置、语义所需 guard 能力 |
| 子 agent B | `TerminalSessionInputGate.swift`、`TerminalSessionInputs.swift`、`TerminalSessionWriteQueue.swift`、`TerminalSessionTransportWriter.swift`、新增 `TerminalSessionControl/Delivery/InputFollow.swift`，R3、R4、R8、R9 独立测试文件 |
| 子 agent C | `TerminalSessionTextAndSearch.swift`、`TerminalSessionProbes.swift`、`TerminalSessionScreenReader.swift`、`ActivityDetector*.swift`、`TerminalScreenActivityProbe*.swift`、新增 `TerminalSessionSearch/Configuration/Semantics.swift`，R2、R5、R6、R7 的 Core 独立测试及原端口测试 |

主代理负责 R1 的 Core 接线测试、R10、旧测试调用点迁移及各子任务之间的接口协调。

A 段只启动无需修改共享文件的子任务。B 段开始后再并行执行完整分工。

各子 agent 完成时提交实际修改文件清单、测试名、失败与通过摘要。禁止两个 agent 同时修改共享类型或平台回调定义。

---

## 15. 工程硬性要求

1. Swift 6 严格并发要求，跨线程只传递不可变值和安全引用。
2. 新增 Swift 文件及 SSHMonKit 源码文件不超过 500 行，按职责拆分。
3. SwiftTerm 已有超长上游文件只允许最小必要接线，新增逻辑放入职责独立的文件，禁止借此扩大重构。
4. 禁止 `+Part2` 机械拆分。
5. 不新增依赖。
6. 不增加第二个解析器、guard、collector、coalescer、transport 消费者、输入队列、重连循环或搜索命中状态源。
7. 不轮询、不使用 `sleep` 等待、不使用 `try?` 吞掉决定结果的错误。
8. 不在锁内执行平台回调、等待异步结果、扫描完整历史或释放大批资源。
9. 保持解析片预算 ≤ 2 ms 或 64 KiB，主线程滚动、选择及渲染拷贝短锁预算 ≤ 0.5 ms。
10. 沿用每帧最多一次状态发布，以及现有有界反馈聚合。
11. 保留解析偏移、可写代次、输出代次和交付屏障的独立语义。
12. 没有实际测试及证据的项目不得标记完成。

---

## 16. 验收命令

在本卡独立 worktree 根目录执行。

### 16.1 A 段

先运行新增按键测试并保留 RED，再实现。

```sh
swift test --disable-sandbox \
  --package-path Packages/SwiftTerm \
  --scratch-path .build/p2-02b2-a-swiftterm \
  --filter 'TerminalKeyEncoding'
```

```sh
swift test --disable-sandbox \
  --package-path Packages/SwiftTerm \
  --scratch-path .build/p2-02b2-a-swiftterm
```

验证未破坏当前 SSHMonKit 编译。

```sh
swift build --disable-sandbox \
  --package-path Packages/SSHMonKit \
  --scratch-path .build/p2-02b2-a-kit
```

A 段完成只允许报告「独立编码准备完成，等待 B 段」。

### 16.2 B 段 SSHMonKit 全量

```sh
swift test --disable-sandbox \
  --package-path Packages/SSHMonKit \
  --scratch-path .build/p2-02b2-spm
```

### 16.3 SwiftTerm 全量

```sh
swift test --disable-sandbox \
  --package-path Packages/SwiftTerm \
  --scratch-path .build/p2-02b2-swiftterm
```

### 16.4 SSHMonKit TSan

```sh
swift test --disable-sandbox \
  --package-path Packages/SSHMonKit \
  --scratch-path .build/p2-02b2-kit-tsan \
  --sanitize thread \
  --filter 'TerminalSession|TerminalAppearanceStore|TerminalScreenActivityProbe|ActivityDetector|TerminalCheckpoint|TerminalColdRestore|AirTTYTerminalAttachment'
```

### 16.5 SwiftTerm TSan

```sh
swift test --disable-sandbox \
  --package-path Packages/SwiftTerm \
  --scratch-path .build/p2-02b2-st-tsan \
  --sanitize thread \
  --filter 'TerminalKeyEncoding|TerminalProgressEvent|TerminalSearchNavigation|TerminalEngineConfiguration|TerminalSemantic|TerminalGuard|TerminalSlice|TerminalSyncAndViewport|TerminalGraphicsLigaturesAndSearch'
```

过滤器根据实际测试类名补齐，必须记录执行数量和具体覆盖组。零匹配、因环境原因未运行、TSan 报告数据竞争均不得标通过。

### 16.6 Release 调用方编译回归

```sh
swift build --disable-sandbox \
  --package-path Packages/SSHMonKit \
  --scratch-path .build/p2-02b2-release \
  -c release \
  --product TerminalSessionBench
```

保持既有基准入口可编译，不修改基准方法及指标。

### 16.7 删除和文件范围审计

```sh
git diff --check
git diff --name-only
git status --short
```

```sh
git grep -n -F 'TerminalSearchSummary(matchCount:' \
  -- Packages/SSHMonKit
```

```sh
git grep -n -w 'drainPendingResize' \
  -- Packages/SSHMonKit/Sources/SSHMonCore/Terminal
```

```sh
git grep -n -E 'func write\(_ data: Data\) async|func writeImmediately\(_ data: Data, forSessionID [^:]+: String\) async' \
  -- Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalPTYTransport.swift
```

上述旧符号与旧签名预期均为零匹配。

对改名或分行声明的实现另做源码核验。不得仅凭字符串未匹配即判定旧路径已经删除。

审计全部新增及未跟踪文件，确认没有越权修改。

### 16.8 未接线门禁与全量 direct 验收

```sh
./scripts/check-unwired-hooks.sh
```

```sh
./scripts/test-all.sh --track direct
```

默认轨道为 direct 时，也可以执行：

```sh
./scripts/test-all.sh
```

不得设置：

```text
TEST_RUNNER_AIRTTY_NETD_KILL_FIXTURE_DIR
AIRTTY_NETD_KILL_FIXTURE_DIR
```

最终验收必须使用本次完整运行生成的：

```text
.build/test-all/<时间戳>-<pid>/summary.txt
```

要求：

- 最终结论 `PASS`。
- 本次源码构建夹具。
- 规定的真实进程用例实际执行且通过。
- 运行期间源码版本和工作区状态满足脚本要求。
- 无 TSan 数据竞争。
- 新增必测用例没有跳过或零匹配。

`PARTIAL`、`NOT-ACCEPTANCE`、`STALE`、仅定向测试通过均不算验收通过。

---

## 17. 证据及结果交付

### 17.1 证据目录

```text
docs/refactor/phase-2-evidence/
```

至少提交以下证据。

```text
p2-02b2-a-red.log
p2-02b2-a-keyboard.log
p2-02b2-a-swiftterm.log
p2-02b2-a-kit-build.log
p2-02b2-a-handoff.md

p2-02b2-preconditions.md
p2-02b2-red-*.log
p2-02b2-keyboard-vectors.md
p2-02b2-progress.log
p2-02b2-control-matrix.md
p2-02b2-claim-control.log
p2-02b2-search.log
p2-02b2-configuration.log
p2-02b2-semantics.log
p2-02b2-delivery-matrix.md
p2-02b2-input-follow.log
p2-02b2-q40-admission.md
p2-02b2-restoration-regression.log
p2-02b2-lock-budget.log
p2-02b2-spm.log
p2-02b2-swiftterm.log
p2-02b2-kit-tsan.log
p2-02b2-st-tsan.log
p2-02b2-release-build.log
p2-02b2-unwired.log
p2-02b2-test-all-direct.summary.txt
p2-02b2-deletion-audit.txt
p2-02b2-file-ownership.md
```

允许按实际测试组织进一步细分。证据必须保留完整命令、退出码、执行数量、失败与通过摘要。

不得提交用户终端原文、真实凭据、控制租约、用户存档或敏感账号信息。

### 17.2 进度与结果

B 段维护：

```text
docs/refactor/cards/P2-02.progress.md
```

完成后追加：

```text
docs/refactor/cards/P2-02.result.md

## 2b-2 · 共享输入、控制权与平台接入接口收尾
```

结果必须包含：

1. A、B 两段实际基线及前置合入提交。
2. 主代理和各子 agent 修改文件清单。
3. 新增、修改、迁移及删除的符号。
4. 原第 1–3 项与 §13.1、§13.3、§13.4、§13.6、§13.7 对照表。
5. §14.4 三项裁定的实现及测试证明。
6. 输入权限、控制申请、业务投递及 Q40 的状态和交错矩阵。
7. 搜索代次、历史身份、导航定位及索引复用证明。
8. 配置顺序、OSC 覆盖、远端 resize 和恢复顺序证明。
9. 命令完成、提示基线和历史副作用隔离证明。
10. R1–R10 每项对应测试名称、RED、GREEN 及证据路径。
11. 双包全量、双包 TSan、Release、未接线检查、direct `PASS` 摘要及原始 summary 路径。
12. 删除审计、文件范围审计及锁预算证据。
13. 质询、失败、未完成项和平台交接条件。

---

## 18. 后续交接及完成条件

### 交 P2-05C

- macOS 使用共享按键编码并删除旧视图编码路径。
- 提供实际布局和字体度量。
- 接入控制申请、角色、拒绝提示和输入跟随回调。
- 迁移搜索、命令槽、Diff、Bot 至共享语义及 `deliver`。
- 同步迁移依赖旧同步 `Bool` 的业务回调至异步结果。
- 实施⑤本机创建及真实附着。
- 接入可信身份、存档及关闭用户体验。

### 交 P2-06C

- iOS/iPad 使用共享编码和输入跟随。
- 接入控制申请、搜索导航、端口提示及历史只读。
- 删除旧键盘、屏幕扫描和重复状态路径。
- 复用终端 Tab 的「正在进行」「上次画面」入口。
- 实施平台分屏约束和经审批的交互。

### 交 P2-07

- `scrollToBottomOnInput` 设置入口。
- 「回到最新」按钮、计数和最终交互。
- 惯性取消及子行偏移清零的真实平台验证。

### 最终完成条件

以下全部满足，才允许在结果中写明「P2-02 共享核心已具备交给 P2-05C / P2-06C 接线的条件」。

- ii、Q1/Q2 全部前置接口已合入并核验。
- 本卡八项职责全部实现。
- R1–R10 全部有可复核证据。
- §14.4 三项裁定全部满足。
- 已迁移全部本卡范围内调用方，删除旧实现。
- 双包全量及相关 TSan 通过。
- 全量 direct 门禁 `PASS`。
- 没有影响生产平台接入的未决质询。
- 未提前修改生产平台。

生产 App 正式接入仍须满足 P2-04、相关平台前置任务及原型审批要求。

完成后交 Claude 按 `docs/refactor/REVIEW.md` 审查，不自行标记 ✅，不 commit、不 push。

**派发卡正文结束。**

---

本次审查未修改任何文件，未执行会生成构建产物的测试或门禁。以上命令及 PASS 要求均为 agy 后续实施时的验收条件。