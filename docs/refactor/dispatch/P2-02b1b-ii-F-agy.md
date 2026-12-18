# 四、可直接派发的实施卡全文

以下建议保存为主工作区：

`docs/refactor/dispatch/P2-02b1b-ii-fence-agy.md`

前提是 Claude 先批准并冻结上面的 P2-00 增补，更新 ACTIVE 中本卡文件归属。

---

# P2-02b-1b-ii-F · 存档事务、统一授权栅栏与渲染撤权

你是 AirTTY 重构执行代理 agy，负责 P2-02b-1b-ii 的重新设计实施。

在指定 worktree：

```text
/Users/y/data/ios/sshmon-wt/p2-02b1b-ii
```

基于该目录当前收尾 1 之后的全部现有实现继续。

不得重新从旧基线开始，不得丢弃已有未提交实现和有效测试。

## 0. 卡片性质

这是 P2-00 契约修订后重新派发的独立实施卡。

原 ii 卡三轮审查已确认正常存档、冷恢复以及真实 netd 主链路成立。

本卡统一重做：

1. 存档操作资格和生命周期授权。
2. 删除、忘记、撤权和删除失败重试。
3. 目录事务与中断恢复。
4. 恢复发布及实际 transport 启动。
5. SwiftTerm Q3 渲染撤权。
6. 显式、周期、最终保存的有界调度。

禁止继续增加局部资格豁免或独立修复分支。

## 1. 唯一规格及输入

先读取：

```text
GEMINI.md
docs/refactor/PLAN.md
docs/refactor/TASKS.md
docs/refactor/cards/ACTIVE.md
```

主工作区绝对路径：

```text
/Users/y/data/ios/sshmon/docs/refactor/
```

以主工作区以下最新文件为准：

```text
cards/P2-00-interface.md
dispatch/P2-02b1b-ii-agy.md
dispatch/P2-02b1b-ii-review-codex.last.md
dispatch/P2-02b1b-ii-r1review-codex.last.md
dispatch/P2-02b1b-ii-c1review-codex.last.md
```

P2-00 必读：

```text
§1 全部
§2 全部及启动授权增补
§3、§3.1、§4
§5.1、§5.2.1 及 Q3
§6 全部
§8.1
§13.8、§13.9、§13.10
§14 最新解冻清单
```

当前 worktree：

```text
docs/refactor/cards/P2-02.progress.md
docs/refactor/cards/P2-02.result.md
```

原卡行为要求继续有效，发生冲突时以最新 P2-00 和本卡为准。

## 2. 执行约束

- 主代理及全部子 agent 使用本次派发指定的同一模型和推理档位。禁止切换模型。
- 最多三个子 agent，不使用 monitor。
- 不 commit、不 push、不建分支。
- 不读取 `.git` 文件、目录或内部元数据，不自行执行 Git 查询或修改命令。
- 主工作区只读。
- 不修改系统网络配置。
- 不上传代码、日志、证据、截图或存档。
- 不新增第三方依赖。
- Swift 6 严格并发。
- 单个 Swift 文件不超过 500 行，按职责拆分。
- 不使用固定 sleep、概率循环、重复运行碰运气证明正确性。
- 不使用 `try?` 或空 catch 吞掉影响结局的失败。
- 不降低测试断言，不删除有效行为测试，不关闭现有验收步骤。
- 遇锁屏或系统弹窗只记录，不等待。
- 规格缺口记录「质询」，仅停止受影响部分，继续其他独立工作。
- 检查 ACTIVE 文件占用。与 P2-09、Q1/Q2、2b-2 或其他任务冲突时不得覆盖。

全量验收必须使用原有 `./scripts/test-all.sh`，不得修改、替换或绕过其源码一致性检查。该脚本内部调用 Git 的限制见本卡 §11。

## 3. 文件归属与并行

主代理先写共享内部类型和状态转换约定，写入 progress，再启动三个子 agent。

### 主代理

独占：

```text
Packages/SSHMonKit/Sources/SSHMonCore/Terminal/
    TerminalCheckpointTypes.swift
    TerminalSessionCore.swift
    TerminalSessionLifecycle.swift
    TerminalSessionRestoration.swift
    TerminalSessionStreamReader.swift
    TerminalSessionTextAndSearch.swift
    TerminalPTYTransport.swift
    新增统一 Authority、Permit 和生命周期状态机文件

Packages/SSHMonKit/Sources/SSHMonCore/Connection/
    AirTTYTerminalAttachment.swift
    仅必要的启动撤权及终止接线文件

Packages/SSHMonKit/Sources/SSHMonCore/Testing/
    FakeTerminalPTYTransport.swift

Packages/SSHMonKit/Benchmarks/TerminalSessionBench/main.swift
Packages/SSHMonKit/Package.swift
Packages/SSHMonKit/Tests/Fixtures/TerminalCheckpointClient/**

Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/
    TerminalCheckpointNetdFixture.swift
    TerminalCheckpointNetdIntegrationTests.swift
    所有 transport 替身定义文件
    新增启动、撤权和跨模块集成测试

docs/refactor/cards/P2-02.progress.md
docs/refactor/cards/P2-02.result.md
docs/refactor/phase-2-evidence/p2-02b1b-ii-fence-*
```

主代理负责共享授权状态机、transport 实际启动、跨模块状态发布、合并、全部验收、真实进程故障注入及证据准确性。

### 子代理 A：目录事务与存档 Store

独占：

```text
TerminalCheckpoint.swift
TerminalCheckpointStore.swift
TerminalCheckpointCoordinator.swift
TerminalCheckpointCatalog.swift
TerminalCheckpointRemoval.swift
新增目录事务、恢复、文件系统抽象文件

TerminalCheckpointStoreTests.swift
TerminalCheckpointStoreConcurrencyTests.swift
TerminalCheckpointReworkGroupATests.swift
TerminalCheckpointClosureGroupATests.swift
TerminalCheckpointClosureGroupCTests.swift
新增目录事务及身份删除测试文件
```

负责完整身份校验的目录接线、公开操作迁移、精确删除、事务、恢复、读取隔离、容量和初始化。

只调用主代理定义的授权状态机，不增加独立业务资格表。

### 子代理 B：快照版本、保存调度和结算

独占：

```text
TerminalSessionCheckpointController.swift
TerminalSessionCheckpointScheduler.swift
TerminalSessionParserDriver.swift
TerminalSessionEventHandler.swift
TerminalSessionFeedback.swift
TerminalSessionInputGate.swift
必要的 TerminalSessionTransportWriter.swift
新增有界保存调度文件

TerminalCheckpointPolicyAndSchedulingTests.swift
TerminalCheckpointDriverTests.swift
TerminalCheckpointLifecycleTests.swift
TerminalCheckpointReworkGroupBTests.swift
TerminalCheckpointReworkGroupCTests.swift
TerminalCheckpointClosureGroupBTests.swift
新增保存、有界压力及解析状态测试
```

负责完整快照变化、周期时机、显式保存、最终保存、逆序结算、原资格失效和构造期挂钩。

不得修改主代理或子代理 A 的文件。

### 子代理 C：SwiftTerm Q3

独占：

```text
Packages/SwiftTerm/Sources/SwiftTerm/Concurrency/
    TerminalStateGuard.swift
    TerminalRenderSource.swift
    新增渲染访问状态文件

Packages/SwiftTerm/Sources/SwiftTerm/Apple/Rendering/
    Scheduling/TerminalRenderSurface.swift
    Scheduling/TerminalRenderSurfaceTypes.swift
    Scheduling/TerminalRenderSurfaceMailbox.swift
    Scheduling/TerminalSessionIsolation.swift
    Scheduling/TerminalSurfaceSubmitter.swift
    Metal/TerminalMetalRenderer.swift
    Metal/TerminalMetalOffscreenCapture.swift
    Q3 必要契约和状态文件

Packages/SwiftTerm/Tests/SwiftTermTests/
    对应渲染撤权、场景隔离和 GPU 测试
```

不得修改 Kitty 按键、Q2 选区工作、其他 P2-04 性能调度或平台页面。

### 归属补充

未明确列出的现有测试调用点，由主代理在启动前逐文件分配并登记。

任何文件同时只能有一个编辑者。

每名子 agent 返回实际修改文件、删除符号、RED/GREEN 对照和未完成项。

## 4. 状态机与事务审查前置

编码前在 progress 写明：

1. 完整身份键及非法身份处理。
2. UUID 槽位冲突和真实 PTY 替换规则。
3. 所有状态转换、fence 推进和操作权限表。
4. 保存、删除、发布、启动和渲染的实际提交点。
5. 目录事务文件布局和每个中断点的恢复方向。
6. 锁顺序、actor 边界和禁止跨锁等待的规则。
7. 在途保存、待处理批次和内存上界。
8. 各文件唯一归属。

必须严格落实已冻结的 P2-00 §13.10。不得由执行代理自行调整授权和失败语义。

## 5. 实现要求

### 5.1 统一授权

建立每个规范化目录唯一的授权状态机。

所有保存、公开存档写入、单项删除、显式忘记、账号撤销、损坏档清理、淘汰、恢复发布和 transport 启动均消费同一机制签发的不可变授权。

不允许根据存档中的账号、宿主字符串自行建立新授权。

不允许旧任务重新签发最新令牌。

同 UUID 不同归属进行完整槽位校验。

### 5.2 删除和撤权

遵循 P2-00 §13.8.2、§13.9、§13.10。

删除失败使用精确操作记录。每次尝试、失败和完成推进栅栏。

不允许基于 Core ID 的授权豁免。

彻底区分未指定 PTY、非法显式 PTY、受验证的 inProcess 和真实托管 PTY。

账号退出时同步封闭全部旧生命周期，包括没有磁盘存档的会话。

保留宿主真实退出结局以及拒绝后的合法保存能力。

### 5.3 目录事务

采用完整意图记录、全部旧档备份、prepared / committed 原子标记和幂等恢复。

`load`、`all`、容量、所有归属判断、初始化、跨 Store 及跨进程接管必须使用同一已提交目录视图。

恢复失败禁止删除唯一旧档、禁止登记失败的新档、禁止跳过恢复。

启动恢复先于普通扫描、容量收敛和孤儿清理。

### 5.4 渲染及发布撤权

落实 SwiftTerm Q3 全部条款。

Core 冷恢复在授权发布之前暂停渲染。

撤权同步关闭所有既有渲染入口，不依赖 parser 清屏。

发布快照、反馈、文本读取、选择、搜索、呈现快照、截图及实际 GPU 提交均遵循授权失效。

### 5.5 实际启动

迁移 `TerminalPTYTransport`、生产 attachment 和全部测试、基准替身。

启动 permit 在 attachment actor 的实际 `.opening` 提交位置消费。

四条恢复分支和普通新建均通过唯一启动路径。

撤权后的打开任务、迟到 handle 和重连任务必须收敛。

保持 2b-1a 有序事件、Q40、L1/L2/L3 背压及唯一重连实现。

### 5.6 保存调度

每 Core 最多两个在途保存批次和一个待处理批次。

保存合并同时验证完整快照版本、原操作当前有效性、生命周期、身份、fence、槽位及顺序。

必须处理直接 `.shellReplaced`、恢复首次附着发现换代、同 PTY 重附着发现换代。

保持：

- 静默 2 秒。
- 持续输出 30 秒。
- 唯一解析队列片间捕获。
- 完整状态结算后返回。
- 排空后的最终保存。
- 实际成功与最新尝试双水位。
- 合成输出不推进真实偏移。
- 仅真实输出决定已解析 `shellGeneration`。

## 6. 必须删除的生产符号与路径

以下旧实现全部移除，不保留兼容开关。

```text
TerminalCheckpointAccountBinding
TerminalCheckpointSaveTicket
TerminalCheckpointRestoreToken
globalSessionInvalidationGen
ownedSessionInvalidationGen
accountInvalidationGen
activeRemovalOwnerID
hasAuthorizedSession
enforceRequiredPTY
isCurrentOrRetry
issueSaveTicket
issueBoundSaveTicket
isTicketValidLocked
isControllerEligibleLocked
captureRestoreToken
isRestoreTokenValid
authorizeStart
InFlightExplicitSave
ExplicitCaptureBox
ExplicitSaveSettlementBox
rollbackEvictionFailureLocked
```

同时移除：

- 可选宿主字段导致的资格跳过。
- Controller 独立业务授权 epoch。
- `isStillEligible: { true }`。
- 显式保存等待后重新签发票据。
- 通过文件名无条件删除备份。
- 恢复失败后基于可变布尔值决定删除。
- 逐显式请求创建独立 `Task.detached`。
- Reader 作为最终启动授权点。
- 仅异步 parser 清屏承担撤权。
- 旧无凭据 Store 写入、删除入口。

使用限定生产目录的 `rg` 核对残留。结果文件列出实际查询命令及输出。

## 7. RED-first 确定性测试

必须在修改对应生产行为前，针对当前收尾 1 补丁执行新增测试并保留原始日志。

对于新增接口尚不存在的测试，先通过现有公开行为、可控替身、故障注入或仅供测试的屏障复现缺陷。单纯编译错误不得作为行为 RED。

已闭合行为本来就通过的，标为基线回归，不得伪称 RED。

使用以下编号建立完整矩阵。

### A. 归属、删除与栅栏

| 编号 | 操作及断言 |
|---|---|
| A01 | 磁盘 PTY-A，显式空 PTY，未 start 即 forget，A 字节及有效资格不变 |
| A02 | 纯空白 PTY 同上 |
| A03 | `restoring:nil`，附着 PTY-B，尚未保存即 forget，不删 A |
| A04 | PTY-B 普通保存不得覆盖已有 PTY-A |
| A05 | 实际 `replacedSession:true` 可以完成受控迁移，旧保存迟到无效 |
| A06 | 同 UUID、不同账号，A 在途保存，B 占用磁盘，A forget 不影响 B，A 不得复活 |
| A07 | 同 UUID、同账号、不同宿主执行相同交错 |
| A08 | 同 UUID、同归属 remove 后重建，旧 Core 不得误删 |
| A09 | 首次 forget 删除 EACCES，期间公开保存，重试成功后不得复活 |
| A10 | 连续两次删除失败，第三次成功，每次旧令牌失效 |
| A11 | 删除失败后原文件被替换，旧重试不得删除新版本 |
| A12 | 文件不存在但有在途公开保存，forget 后不得生成文件 |
| A13 | 无法读取归属返回 removalFailed，恢复权限后精确重试 |
| A14 | 错误账号、错误宿主、无上下文、guest、错误恢复目标关闭均不影响合法归属 |
| A15 | 同账号退出后重新登录，旧 Core、旧公开保存及旧读取对象永久失效 |
| A16 | owner → guest → owner，第一次 owner 的旧保存仍失效 |
| A17 | 实际 PTY 替换与最终提交并发，两个串行顺序均验证磁盘 |
| A18 | Core 释放与最终提交并发，迟到操作不得写入 |
| A19 | 首次 dirty 后尚未取得快照时 removeAll，无新输出仍不得复活 |
| A20 | 显式、周期、最终保存分别停在排队、捕获、staging 和最终提交前撤权 |
| A21 | 删除重试不重复发送 close，保留自然退出及非零退出码的真实结局 |
| A22 | close 拒绝后保持附着与合法保存，未知结局不删除 |
| A23 | 同目录路径别名共享授权及槽位版本 |
| A24 | Authority 重建、序列边界及旧 permit 重放均被拒绝 |
| A25 | removeAll 清理失败后仍封闭旧账号，重新登录不能展示待清理旧档 |

### B. 恢复、发布和实际启动

以下四条恢复路径必须分别运行关键交错：

```text
正常托管档
托管损坏内层 → restore(0)
非托管损坏内层 → 合法 opening
无存档显式 restore
```

| 编号 | 操作及断言 |
|---|---|
| B01 | 恢复解析完成、MainActor 应用前撤权，旧标题、目录、偏移和 restored 不发布 |
| B02 | 损坏档异步清理期间撤权，不执行回退启动 |
| B03 | 损坏档被另一个合法保存替换，清理不得删除新档 |
| B04 | Reader 排队后、进入启动前撤权，零启动 |
| B05 | Reader 已完成旧检查，attachment actor 尚未提交 opening 时撤权，零 opening、零 openPTY |
| B06 | attachment actor 已进入但停在最终消费 permit 之前，撤权后拒绝启动 |
| B07 | opening 先提交，撤权后取消打开任务，迟到 handle 不安装、资源释放 |
| B08 | 撤权后旧重连尝试、重建尝试及迟到 attached 不恢复资格 |
| B09 | 普通合法 `.new` 仍能启动，未验证存档不能向其注入恢复参数 |
| B10 | 构造与账号撤销并发，不丢失撤权，覆盖挂钩安装前后 |
| B11 | 恢复解析阻塞时释放最后一个 Core 引用，不迟到启动 |
| B12 | 构造后尚未 start 时 send、paste、远端 resize 被正确阻止 |
| B13 | historyOnly 允许本地交互，禁止连接、远端 resize、输入及自动应答 |
| B14 | 旧普通快照、搜索、选择、文本读取和反馈在撤权后到达，不重新发布内容 |
| B15 | 撤权与实际发布分别先发生，证明两种结果符合串行顺序 |
| B16 | 多次 start、取消、detach、forget 和 Core 释放只产生一次最终结算 |

B05、B06 必须提供 actor 内部的确定性屏障。不得复用位于 Reader 授权检查之前的旧测试作为证明。

### C. SwiftTerm Q3

| 编号 | 操作及断言 |
|---|---|
| C01 | 恢复已经安装，parser 停在 `beforePublishRestore`，removeAll 返回后旧 renderSource 立即无内容 |
| C02 | 同一 guard 的两个既有 source、一个撤权后新建 source 全部封读 |
| C03 | 复用包含敏感内容的 frame，撤权后清空并返回 true |
| C04 | 多个不同旧 frame 分别清空，禁止仅第一次全局读帧有效 |
| C05 | 读帧已进入 viewport lock 时撤权，验证串行顺序 |
| C06 | viewport lock 已释放、行物化未完成时撤权，禁止旧结果重新交付 |
| C07 | DEC 2026 活跃、无脏行及持有旧画面时仍强制失效 |
| C08 | guard 正在 readContent、序列化或 staged resize 时撤权，无解析重叠崩溃 |
| C09 | Surface 已持有 latestScene、prePrepareCache 和保留场景，撤权后不得重用 |
| C10 | 已呈现快照、离屏截图及迟到截图回调不泄漏旧内容 |
| C11 | GPU 编码后提交前撤权，旧命令不得提交 |
| C12 | GPU 提交后撤权，旧 layer 被隔离，旧完成及 presented 回调不得恢复旧内容 |
| C13 | 隐藏、后台、零尺寸、GPU 满载、设备重建后不复活旧画面 |
| C14 | 撤权重复调用幂等；旧 guard 不得重新授权，新授权新 Core 可正常显示 |
| C15 | 普通断线、正常回放和 shell 换代不误触发撤权空帧 |
| C16 | 首次恢复授权发布前不得从已取得渲染入口读取待发布画面 |

### D. 目录事务

所有覆盖项都使用真实目录和真实有效 v2 文件，比较实际文件集合、逐文件字节摘要、读取结果及容量。

| 编号 | 操作及断言 |
|---|---|
| D01 | staging 短写、空间不足、文件同步失败，旧集合完整 |
| D02 | 创建第一个及中间备份失败，正式路径不变 |
| D03 | intent 写入失败、prepared 建立失败，正式路径不变 |
| D04 | 目标 rename 失败，目标及所有 victim 完整 |
| D05 | 第二个 victim 删除失败，第一个 victim 恢复 |
| D06 | 第三个 victim 删除失败，前两个全部恢复 |
| D07 | victim 回滚 rename 自身失败，唯一备份保留，重建可恢复 |
| D08 | 原目标回滚失败，新档不得被 load、all 或账本暴露 |
| D09 | 目标原先不存在，删除新目标失败，未经提交的新档不可见 |
| D10 | 替换后、淘汰中、回滚中并发 load/all，只允许完整已提交集合 |
| D11 | 提交标记切换失败，恢复全部旧档 |
| D12 | 提交标记切换后清理失败，保留完整新集合，重建继续清理 |
| D13 | 事务恢复过程中再次中断，第二次恢复结果相同 |
| D14 | 缺失必要备份、损坏 intent、错误摘要，隔离不误删 |
| D15 | 不可判定的旧版备份不得仅凭文件名删除 |
| D16 | 正在使用的 staging、无关隐藏文件和 other.tmp 保留 |
| D17 | 同目录两个 Store 并发首次创建，恢复完成前不能执行容量提交 |
| D18 | 路径别名、跨进程接管和活动事务排他 |
| D19 | 淘汰计划生成后新登记 displayed，最终提交不得淘汰受保护项 |
| D20 | 淘汰与目标或 victim 的撤权、删除及写入并发，验证全部令牌 |
| D21 | 无完整可行淘汰方案，所有既有档案逐字节不变 |
| D22 | 净增长、最旧成功写入次序、同时间稳定次序、读取不刷新 |
| D23 | 重新打开时已有超限集合，事务性收敛，失败可恢复 |
| D24 | 目标、事务文件及备份权限，备份排除和 iOS 文件保护 |
| D25 | 删除、账号清理及损坏档清理在事务准备后撤权，不得扩大目标 |
| D26 | 提交结果不明确时，不允许同时发布新档和报告确定失败 |

### E. 保存合并与结算

| 编号 | 操作及断言 |
|---|---|
| E01 | 显式保存 A 停在 beforeCommit，remove，无新输出保存 B，A stale、B committed |
| E02 | 同 E01，B 为最终 detach 保存 |
| E03 | 显式 A 在途，直接 shellReplaced，无新输出保存 B，标题与目录清空 |
| E04 | 首次恢复附着发现换代和同 PTY 重附着发现换代分别覆盖 E03 |
| E05 | resize、streamGap、synthetic、中间解析续态、标题和目录单独变化均不能错误合并 |
| E06 | 同一快照的多个并发请求只提交一次，所有调用者等待同一次结算 |
| E07 | 首个合并批次在准入期间失效，新合法请求不得加入 |
| E08 | 在途保存与待处理批次跨注销、删除及 PTY 替换均明确失效 |
| E09 | 持续输出和大量并发显式保存，慢磁盘下最多两个在途批次、一个待处理批次 |
| E10 | MainActor 暂停时，不产生逐请求无限完成回调 |
| E11 | 旧成功晚于新编码失败，lastSavedAt 更新、保留新失败 |
| E12 | 旧真实 rename 失败已发生但结算被阻塞，新成功先结算，旧失败不得覆盖 |
| E13 | 提交成功后降权再结算，保持实际磁盘时间，不恢复旧资格 |
| E14 | 捕获后新输出保持 dirty，待处理最新快照最终落盘 |
| E15 | 静默 2 秒、持续 30 秒、同时截止一次保存、无变化不重复 |
| E16 | 周期、显式及最终保存同时发生，不重复、不遗漏最终排空结果 |
| E17 | 中途半截 synthetic CSI 保存再恢复，后续真实字符、偏移及代次正确 |
| E18 | 快照序列化失败、容量失败及 I/O 失败后所有等待者均完成 |
| E19 | 等待者取消、Core 释放、重复 detach 和永久撤权无等待泄漏 |
| E20 | 较早快照迟到 Store 不覆盖较晚已成功提交的快照 |

E12 必须阻塞已经产生的 I/O 失败结算，不能用提交前被判定 `.stale` 冒充旧失败。

E09 必须记录实际峰值，包括捕获任务数量、在途快照数量、后台提交任务数量、待处理批次数量以及保存相关 MainActor 完成数量。

### F. 证据与故障注入

| 编号 | 要求 |
|---|---|
| F01 | 独立客户端 stderr 读取错误直接使测试失败 |
| F02 | stderr 归档失败直接使测试失败 |
| F03 | 若结果声称原子归档，代码实际使用原子写入 |
| F04 | R3 记录 Core 实际解析前后游标，禁止只复制记录器的 lastKnownOffset |
| F05 | 确认 observer 已实际暂停，记录 L2 容量等待 |
| F06 | 编号记录检查严格顺序、恰好一次及完整性 |
| F07 | 原 71/84 项及收尾 1 回归矩阵重新映射到真实测试方法 |
| F08 | iOS 文件保护运行时验证与编译验证分开记录 |

## 8. 真实进程验收

保留并重跑：

### R1 连续两次冷恢复

必须证明：

- 同一真实 netd。
- 同一 PTY ID。
- 同一宿主 PID。
- 两次独立磁盘重载与非空回放。
- 已解析偏移准确。
- 编号严格有序且恰好一次。
- shell 数量保持一个。

### R2 离线回放缺口

必须证明：

- 请求偏移落后于真实缓冲起点。
- 只出现应有的有序 gap。
- 清理半截解析状态。
- 新存档采用真实恢复偏移。
- 第二次续接不重复产生已经处理的缺口。

### R3 在线溢出、synthetic 与 SIGKILL

保留独立 observer 子进程。

必须记录：

- 已实际暂停。
- L2 容量等待。
- 宿主真实缓冲溢出。
- `streamGap` 及合成段。
- 实际解析器处理 synthetic 前后的偏移和输出代次。
- 存档真实提交。
- 独立进程被 SIGKILL。
- 同一宿主存活。
- 新客户端磁盘重载和后续正确续接。
- 子进程 stderr 及 TSan 检查。

不得通过第二个 transport 消费者记录事件。

### R4 新增：目录事务真实中断恢复

使用同源真实 netd、独立测试客户端、真实有效存档和真实目录。

测试客户端通过只在测试构建启用的故障屏障，通知父进程当前发生的真实文件系统阶段。

父进程收到明确通知后发送 SIGKILL，确认客户端实际因信号退出。保留 netd 和宿主进程。

至少覆盖下列中断位置：

| 子场景 | SIGKILL 位置 | 重启结果 |
|---|---|---|
| R4.1 | staging 已写，prepared 前 | 完整旧集合 |
| R4.2 | prepared 已同步，替换前 | 完整旧集合 |
| R4.3 | 目标已替换，尚未淘汰 | 完整旧集合 |
| R4.4 | 第一项 victim 已移除 | 完整旧集合 |
| R4.5 | 全部 victim 已移除，提交标记前 | 完整旧集合 |
| R4.6 | 提交标记完成，清理前 | 完整新集合 |
| R4.7 | 已提交，清理部分备份 | 完整新集合 |
| R4.8 | 回滚已开始，仅恢复部分 victim | 完整旧集合 |
| R4.9 | 启动恢复进行到一半再次 SIGKILL | 再次启动后完整旧集合 |
| R4.10 | 原目标已存在且回滚前发生恢复失败 | 唯一备份保留，恢复后原目标字节一致 |

覆盖目标原先存在和不存在两种情形，至少两项 victim。

每个场景保存：

```text
事务 ID 和阶段
新旧档案测试标识
文件长度及脱敏摘要
SIGKILL 退出证明
重启后已提交集合
load/all 实际结果
容量
恢复前后目录清单
再次初始化结果
PTY ID 和宿主 PID
恢复后的真实输出连续性
子进程 stderr
```

不得使用两字节假备份、正常保存后缩容、正常 detach 或进程内重新初始化代替独立进程真实中断。

### R5 新增：真实启动撤权

真实 attachment 在 actor 内启动提交前暂停。

完成账号撤销后放行，证明：

- 没有发起新的 PTY 打开。
- 不新增托管 shell。
- 不安装旧 handle。
- 旧 renderSource 不返回旧画面。
- 不发布旧标题、目录或恢复状态。

另跑打开先提交、撤权后到达 handle 的对照场景，证明资源收敛。

## 9. 构建与测试命令

在指定 worktree 根目录执行。

### 9.1 SSHMonKit 全量

```sh
swift test --disable-sandbox \
  --package-path Packages/SSHMonKit \
  --scratch-path .build/p2-02b1b-ii-fence-spm
```

### 9.2 SwiftTerm 全量

```sh
swift test --disable-sandbox \
  --package-path Packages/SwiftTerm \
  --scratch-path .build/p2-02b1b-ii-fence-swiftterm
```

### 9.3 SSHMonKit 定向 TSan

```sh
swift test --disable-sandbox \
  --package-path Packages/SSHMonKit \
  --scratch-path .build/p2-02b1b-ii-fence-tsan \
  --sanitize thread \
  --filter 'TerminalCheckpoint|TerminalColdRestore|TerminalSession|AirTTYTerminalAttachment'
```

### 9.4 SwiftTerm 定向 TSan

```sh
swift test --disable-sandbox \
  --package-path Packages/SwiftTerm \
  --scratch-path .build/p2-02b1b-ii-fence-swiftterm-tsan \
  --sanitize thread \
  --filter 'TerminalStateGuard|TerminalRender|TerminalSurface|TerminalSessionIsolation|TerminalMetal|TerminalCheckpoint'
```

按实际新增类名扩展过滤器。

不得以匹配零项、跳过新增测试或只检查父进程日志作为通过。

全部关键撤权、授权、初始化和读帧交错必须进入 TSan，零竞态告警。

### 9.5 真实 netd

```sh
bash scripts/build-netd-fixture.sh \
  "$PWD/.build/p2-02b1b-ii-netd-fixture"
```

```sh
swift test --disable-sandbox \
  --package-path Packages/SSHMonKit \
  --scratch-path .build/p2-02b1b-ii-fence-spm \
  --filter 'TerminalCheckpointNetdIntegrationTests|TerminalCheckpointTransactionCrashTests|TerminalCheckpointStartRevocationTests'
```

实际新增类名不同时调整过滤器并记录。

R1–R5 必须使用本次源码构建的夹具。不得复用无法验证来源的历史二进制。

记录夹具及独立客户端 SHA-256、构建命令、退出状态和全部 stderr。

确认 TSan 运行中的独立客户端实际由启用对应检查的配置构建。

### 9.6 Release Bench

```sh
swift build --disable-sandbox \
  --package-path Packages/SSHMonKit \
  --scratch-path .build/p2-02b1b-ii-fence-release \
  -c release \
  --product TerminalSessionBench
```

只验证现有基准调用方和新契约的 Release 编译，不改变指标或基准方法。

### 9.7 未接线检查

```sh
./scripts/check-unwired-hooks.sh
```

### 9.8 全量 direct 验收

```sh
./scripts/test-all.sh
```

禁止设置：

```text
TEST_RUNNER_AIRTTY_NETD_KILL_FIXTURE_DIR
AIRTTY_NETD_KILL_FIXTURE_DIR
```

必须取得独立运行的 direct `PASS`。

引用：

```text
.build/test-all/<时间戳>/summary.txt
```

记录全部步骤、必跑真实用例、起止源码快照一致性及失败摘要。

`PARTIAL`、`NOT-ACCEPTANCE`、历史 PASS、只跑分包均不算通过。

## 10. 证据与结果

证据前缀统一：

```text
docs/refactor/phase-2-evidence/p2-02b1b-ii-fence-
```

至少包含：

```text
baseline-source-sha256.txt
red-authority.log
red-restore.log
red-render.log
red-transaction.log
red-scheduler.log
red-evidence.log
green-targeted.log
matrix.md
sshmonkit.log
swiftterm.log
tsan-core.log
tsan-swiftterm.log
netd.log
netd-r3-child-stderr.log
netd-r4-*.log
netd-r5-*.log
release.log
unwired.log
direct-summary.txt
symbols.txt
```

基线和完工源码摘要使用明确限定的源码路径计算，不读取 `.git`。

每个新增行为矩阵必须列出：

```text
编号
原审查项
测试方法
确定性屏障位置
修复前失败断言与日志行号
修复后结果及日志行号
TSan 覆盖
当前实现文件
```

已闭合项目注明基线已通过。新增接口测试、真实进程测试和无法生成行为 RED 的场景如实说明。

不得将编译失败、跳过、未执行或仅测试记录器推导的数据描述为已取得行为证据。

结果追加到：

```text
docs/refactor/cards/P2-02.result.md
```

新增章节：

```text
2b-1b-ii-F · 存档事务与统一授权栅栏
```

包括：

1. 实际修改及每名子 agent 文件清单。
2. 最终状态机、授权令牌和提交点。
3. 目录事务恢复表。
4. 渲染撤权及 GPU 隔离证据。
5. 有界保存峰值。
6. 原阻断逐项 RED/GREEN。
7. 三轮已闭合项目回归。
8. R1–R5 完整证据。
9. 删除符号查询结果。
10. 全量门禁结论。
11. iOS 运行时证据、平台仍待接入项及未完成事项。

## 11. Git 限制与验收责任

执行代理禁止主动读取 `.git` 及运行 Git 查询命令。

原有 `./scripts/test-all.sh` 内部通过 `scripts/lib/test_all_report.py` 调用 Git 生成源码快照，不能移除或伪造。

若派发环境允许标准验收脚本自身执行既有只读 Git 查询，由主代理直接运行原始脚本。

若环境对任何进程读取 `.git` 均绝对禁止，则由具备标准门禁执行权限的独立验收方在同一份冻结源码上运行原始脚本。执行代理完成其余全部工作并记录门禁待验收，拿到对应 PASS 后才允许结案。

不得用禁用 Git、伪造源码快照、修改脚本或历史 PASS 规避该要求。

## 12. 完成定义

以下全部满足才允许交付审查：

- [ ] P2-00 新增授权与 Q3 契约完整落实。
- [ ] P0-1、P0-2、P0-3、P1-2、P1-5 全部闭合。
- [ ] 原 B1–B9 及 P1-1、P1-3、P1-4 无退化。
- [ ] 不存在旧凭据、授权豁免和公开保存旁路。
- [ ] 全部操作在实际生效点复核授权。
- [ ] 所有真实目录中断点可以确定恢复方向。
- [ ] 回滚失败不丢唯一旧档，不暴露未提交新档。
- [ ] SwiftTerm 旧入口同步封读，缓存和旧 GPU 工作完成隔离。
- [ ] 显式保存合并具备完整资格判断和固定工作量上界。
- [ ] 新增测试具备可核验的 RED-first 或如实标明的基线回归记录。
- [ ] SSHMonKit 全量通过。
- [ ] SwiftTerm 全量通过。
- [ ] 两组定向 TSan 零竞态。
- [ ] 真实 netd R1–R5 全部通过。
- [ ] Release Bench 编译通过。
- [ ] unwired hooks 通过。
- [ ] `./scripts/test-all.sh` direct PASS。
- [ ] 结果、证据、删除清单完整。
- [ ] 不 commit、不 push、不切换模型。

本卡结束后交 Claude 独立审查。执行代理不得自行标记审查通过。

---

