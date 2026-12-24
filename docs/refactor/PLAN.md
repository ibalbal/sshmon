# AirTTY（原 SSH Mon）分层重构方案：连接 → 终端 → Agent CLI → Bots/编排 → 页面

> 执行方：Codex 6.1（high，Go/协议侧）+ Antigravity agy Neon（xhigh，Swift/渲染/页面侧）；大脑与审查：Claude（本会话）。分工见第 3 节，功能验收见第 4 节，页面与操作设计规范见第 5 节。每个阶段结束必须过审查门（第 2 节）才能进入下一阶段。
> 基线提交：`338fd38`（2026-12-08）。本文件即执行规格，执行方不得自行扩大范围。

---

## 0. 背景（为什么重构）

12-06 至 12-08 共 107 个提交、+22.7 万行，按 `docs/AIRTTY-MASTER-PLAN.md` 一次性铺满 M0–M5。审查发现：

1. **大量功能只有界面**：Worktree 的 create/sleep/wake/close 回调从未赋值，创建只插入假路径（`App/macOS/Workbench/Worktree/WorktreeWorkbenchStore.swift:76`）；Autopilot 的 `startRunHandler/launchRaceHandler/cancelRunHandler` 未赋值，Go `autopilot.Engine` 无生产调用；DAG 只记账不启动 Agent（`mesh/dispatch/dag.go:704`）；iOS 审批收件箱无人写入（netd 从不 POST `/api/v1/events/ingest`），iOS 调用的 `/api/v1/autopilot/runs` 服务端不存在；`sshcore.ReverseHookTunnel` 无调用方。
2. **同一件事做了多遍**：Mac 有 3 套 SSH 引擎（进程内 Go / netd IPC / 系统 ssh），引擎选择梯子在终端、监控、SFTP 各复制一份；主机信任 5 处、认证提示 4 处、重连 6 处、保活 5 处、链路状态枚举 7 种；终端会话 3 个类、输出合并器 2 份（另一处没有）、渲染器 macOS Metal 与 iOS CoreGraphics 各一套；Agent 输出解析、配额解析、PATH 增强、引擎目录在 Swift 与 Go 各一份。
3. **没有核心领域对象**：工作台是「节点→终端会话」，没有 Project/Workspace/Task；diff 批注、CI 修复、AIOps 都通过 `sendTextToActiveWorkbenchTerminal`（`WorkbenchM3Wiring.swift:291`）发给「当前选中终端」，会发错 Agent。
4. **本机 Agent 在 App 进程内 fork**（`LocalPTYProcessTransport.swift:107`），App 退出即终止；netd 的 `/v1/agent/local-pty` 未被使用。
5. **测试**：Go 1 个稳定失败（`mesh/server` `TestInboxAndAPNsReviewHardeningRegressions`），macOS App 至少 2 个失败（`testForkPTY…`、`testCommandPaletteSnippets…`，后者因 ⌘K 被 Bot 占用而过期）。

**目标**：按用户指定顺序逐层重构——每层只保留一套实现，上层只依赖下层的公开接口；未接通的功能删除后在新内核上重做，第 4 层对标开源项目 Orca（https://github.com/stablyai/orca ，MIT）。

### 已锁定决策（用户确认）

| 决策 | 结论 |
| --- | --- |
| SSH 引擎 | Mac 唯一引擎 = **netd 守护进程 + Go `sshcore`**；系统 OpenSSH 仅作兼容回退（用户 ssh_config 含 ProxyCommand、FIDO2/智能卡、GSSAPI 时），且回退也由 netd 托管、走同一连接模型。iOS 与 MAS 轨道用同一 Go 代码进程内运行（cbridge），对 Swift 暴露同一接口 |
| 半成品功能 | **删除后重做**，对标 Orca 的行为与信息架构 |
| Agent CLI | **5 个全部一等支持**：claude、codex、gemini、agy、opencode |
| 终端渲染 | **共享行模型 + macOS/iOS 都用 Metal** |
| 系统网络 | **绝不修改系统路由/DNS/代理配置**，TUN 绕过只做端到端（单 socket 绑定） |

---

## 0.1 分层与职责边界（全项目审阅后补，用户 2026-12-12 同意）

```text
macOS App / iOS App                    Windows App（暂不安排迁移）
        │                                   │
 SSHMonKit · Apple 平台共享业务核心           C# 客户端
        │                                   │
 SwiftTerm 分叉 · 解析与渲染                  原生终端渲染
        │                                   │
        └──────── 统一的版本化 IPC 契约 ───────┘
                          │
             netd / 进程内 Go runtime（cbridge）
                          │
       ┌──────────────────┼──────────────────┐
  conn / sshcore       ptyhost          Agent / Scheduler
   连接与信任         进程与回放       审批、任务、工作树
                          │
                 服务端与跨设备同步
```

| 层 | 应当负责 | 不得做 |
| --- | --- | --- |
| App（macOS / iOS） | 平台生命周期、导航、交互、系统能力（通知、剪贴板、Keychain 界面） | 自行重连、拼 CLI 参数、解析配额、持有连接或会话的真相 |
| SSHMonKit | Apple 平台共享的会话编排、状态、存档、连接客户端 | 持有跨机器的业务真相；重复 netd 已有的决策 |
| SwiftTerm 分叉 | 字节解析、终端状态、渲染、输入编码 | SSH、账号、审批、任务逻辑；依赖 AirTTY 业务模型 |
| netd | 连接、进程托管、执行、本机权威状态 | 平台界面规则；让一个模块的故障拖垮其他模块 |
| 服务端 | 身份、授权、同步、可靠投递、设备目录 | 与 Broker 各自裁定同一项审批 |
| Windows 客户端 | 使用同一套契约，提供平台原生体验 | 长期维护另一套连接决策 |

- 层与层之间只通过版本化契约（Go 路由 / JSON / Swift protocol）交互；契约由 Claude 的接口卡定义，跨语言用同一批 golden 验证。
- 协议版本与能力协商见 P2-11：客户端按能力决定行为，不按字段有没有出现来猜。
- netd 保持单进程部署，内部按「连接」「进程托管」「Agent 与调度」三个生命周期划分故障范围（见 BACKLOG，P3-00 一并设计）。

## 1. 执行总则（所有阶段适用）

1. **不打补丁**：每项重构 = 新建统一实现 → 迁移所有调用方 → 删除旧实现，三步在同一阶段内完成。禁止「新旧并存 + 开关」长期留存（单个提交内的过渡除外）。
2. **只做本阶段范围**：发现范围外问题，记入 `docs/refactor/BACKLOG.md`，不动手。
3. **公开接口先行**：每阶段第一步先提交接口定义（Go `interface`/proto 结构、Swift `protocol`）与测试替身，经审查后再实现。
4. **零假按钮**：新增 CI 门禁脚本 `scripts/check-unwired-hooks.sh`——扫描 `App/` 中 `@ObservationIgnored var on*/…Handler: (…)?` 闭包属性，生产代码（排除 `Tests/`）中未被赋值即失败；UI 动作若只修改 `statusNotice` 文本而无后端调用，需在审查中说明。
5. **每阶段完成定义（DoD）**：
   - `go vet ./... && go test ./...`（`mesh/`）、`swift test`（`Packages/SSHMonKit`）、`./scripts/test-all.sh` 全绿；
   - 本阶段列出的端到端验证全部执行，附命令输出或真机录屏/截图到 `docs/refactor/phase-N-evidence/`；
   - 删除清单逐项完成，`git grep` 旧符号为 0；
   - 提交一份 `docs/refactor/phase-N-report.md`：改了什么、删了什么、迁移了哪些调用方、遗留项。
6. **提交粒度**：按「接口 / 实现 / 迁移 / 删除」分提交，提交信息说明删除的符号；不再使用「feat + fix review findings」成对模式掩盖未接通问题。
7. **文件行数门禁**：保留 500 行上限，但拆分必须按职责（类型/协议边界），禁止 `+Part2` 式机械拆分；`check-apple-standards.sh` 增加对 `+Execution/+Resume` 类按行切分命名的人工审查提示（非阻断）。
8. **品牌**：代码新符号一律用 `AirTTY`/`airtty` 前缀；旧 `SSHMon` 名在第 5 阶段统一处理，之前不做零散改名。
9. **返工上限**（2026-12-12 全项目审阅后补）：每张卡最多返工一轮；第二轮仍不通过时不再返工，改为重新拆卡或修订契约。
10. **进度文件**：跨模块的大卡统一写 `cards/<卡>.progress.md`，随时可从中断处续跑。至少包含：源码版本与已改文件、已完成的行为及对应测试、尚未闭合的调用链、已裁定的契约问题、下一条可直接执行的验证命令、失败日志与待处理问题。
11. **高风险接口先审状态机**：涉及身份、权限、续接、审批、存档的接口，先审状态机与失败场景（含竞态与中断），通过后再投入大规模编码。
12. **状态分明**：任务状态区分「已派发 / 已实现待审 / 审查通过且已提交」，通过状态须对应到提交哈希与验收证据。

---

## 2. 审查门（Claude 负责）

每阶段分两次审查：
- **接口审查**：阶段第一步的接口/数据模型提交，检查是否覆盖所有调用方、是否引入新重复。
- **完成审查**：对照 DoD、删除清单、证据目录；运行测试与 `check-unwired-hooks.sh`；抽查关键路径代码。未通过则列出阻断项，执行方修复后复审。

---

## 3. 执行分工与协作流程

| 角色 | 承担者 | 负责 |
| --- | --- | --- |
| 大脑 / 审查 | Claude（本会话） | 拆任务卡、定接口、审查每个提交与阶段、仲裁两个执行方的冲突、维护本方案 |
| 执行 A | **Codex 6.1（high）** | Go 与协议侧：`mesh/conn`、`sshcore`、`netd`（PTY 托管、SessionManager、EventBus、领域模型与 SQLite）、`mesh/agent` 5 个 Adapter、hook-bridge、服务端审批链、`airtty` CLI、Go 测试与基准 |
| 执行 B | **Antigravity agy（Neon，xhigh）** | Swift 与体验侧：`ConnectionService`/`TerminalSessionCore` 的 Swift 实现与迁移、SwiftTerm 共享行模型与 Metal 渲染（macOS/iOS）、全部页面与交互、iOS/iPad、设计原型与截图证据 |

协作规则：
1. **接口先行解耦并行**：每阶段第一份任务卡由 Claude 给出接口（Go 结构/HTTP·IPC 路由/Swift protocol）与契约测试；Codex 与 agy 各自在独立 worktree 分支（`refactor/pN-go`、`refactor/pN-swift`）实现，契约测试双方都必须通过。
2. **任务卡格式**（`docs/refactor/cards/PN-XX.md`）：目标、输入（依赖的接口/卡）、要改的文件、要删的符号、DoD、验证命令、证据要求。执行方只做卡内内容。
3. **交接**：执行方完成后提交 PR（或分支）+ `docs/refactor/cards/PN-XX.result.md`（做了什么、测试输出、未完成项）；Claude 审查后合并或退回。两个执行方不直接改对方负责的目录，需要对方改动时向 Claude 提需求卡。
4. **Agent 规则文件**：仓库根新增 `AGENTS.md`（Codex 读取）与 `GEMINI.md`（agy 读取），内容一致：本方案链接、执行总则、目录归属、禁止事项（不改系统网络、不留假按钮、不打补丁）、设计规范入口（第 5 节）。

---

## 4. 功能总表（用户视角，每阶段验收以此为准）

技术重构必须落到用户能感知的功能上。每阶段完成审查时逐条演示（录屏入证据目录）。

| 阶段 | 完成后用户能做到 |
| --- | --- |
| 1 连接 | 添加主机只填地址/账号，App 自动选最佳路由（局域网 > Mesh 直连 > 中继 / 直连 / 跳板）并在界面显示当前路由与延迟；开着 Clash/Surge TUN 也能直连且不影响系统其他流量；NAT 后机器免公网可达；主机指纹变化有清晰的确认与重置；休眠唤醒、换网自动恢复；复杂 ssh_config 主机也能连 |
| 2 终端 | 终端打开即用、滚动顺滑不跳、翻看历史不被拉回底部；大量输出不卡 UI；App 退出或崩溃后本机与远端会话都还在，重开即接回；Mac 与 iPhone/iPad 终端观感一致；分屏、搜索、复制粘贴、中文输入、vim/tmux/claude 全部正常 |
| 3 Agent | 5 个 CLI 自动发现并显示版本/登录/额度；一键在本机或任意主机启动受管 Agent；Agent 要执行敏感操作时 Mac 内联审批、手机锁屏审批、手表审批任一端完成；同一个 AI 可登记多个号，额度按号显示，用尽时一键换号或自动换号、同一件事接着干上下文不丢（全部用尽才等待、重置后自动续跑；账号安全不比手动切号多出风险）；零安装的远端主机上的 Agent 审批也能回到 Mac/手机 |
| 4 Bots/编排 | 从分支/PR/Issue 一键建 Workspace（真实 worktree），多 Agent 并行互不串线；审 diff、行批注发回对应 Agent、提交推送开 PR、CI 失败一键交给 Agent；创建有名字与记忆的 Bot，定时/webhook/告警自动干活，可钉在服务器 24h 运行；让主控 Agent 拆任务、跨机派发、关键点手机确认；同题多引擎竞赛选优 |
| 5 页面 | 整个 App 一眼能看懂：先看到要处理的事，再看到正在跑的 Workspace，监控作为伴生信息安静存在；键盘可完成全部操作；浅色/深色、动态字体、减弱动效都正确 |

---

## 5. 页面与操作设计规范（第 4、5 阶段强制执行，第 2 阶段终端视觉同样适用）

### 5.1 依据与工具
- **Apple Human Interface Guidelines**（developer.apple.com/design/human-interface-guidelines）为最高依据；macOS 遵循 Mac 惯例（菜单栏可达全部命令、侧边栏 ≤2 级、工具栏放当前视图动作），iOS 遵循 iPhone/iPad 惯例（标签栏只导航不执行动作、一次只出一个 sheet 且有非「完成」的退出方式）。
- **apple-design-skill**（https://github.com/dickwu/apple-design-skill ，MIT；其中 HIG 文本版权归 Apple）：安装到仓库 `.claude/skills/apple-design`（Claude 审查用），并在 `AGENTS.md`/`GEMINI.md` 加入「页面设计与审查遵循 `.claude/skills/apple-design/SKILL.md`」使 Codex 与 agy 同样遵守。每个页面实现前后都跑一次该技能的五个审查维度：可访问性、平台惯例、排版/颜色/材质、交互反馈、文案；报告中 **Critical 与 High 必须为 0** 才能过审。

### 5.2 「灵魂」：AirTTY 的设计主张（每个页面都要体现）
1. **终端是主角**：工作台的视觉重心永远是终端/Agent 输出，其余界面退为功能层；功能层可用材质（Liquid Glass 仅用于功能层，内容层保持实色），内容层不加装饰。
2. **一眼知道谁需要我**：全局只有一种「需要你」的视觉语言（一个强调色 + 图标 + 文字），出现在侧边栏行、菜单栏、Dock 角标、iOS 收件箱、锁屏通知，含义完全一致（「一种颜色只代表一件事」）。
3. **审批是招牌时刻**：审批卡是全 App 打磨最细的组件——命令原文等宽显示、风险等级、目录、所属 Workspace、超时倒计时；允许/拒绝/本工作区总是允许三选一；Mac、iPhone、Watch 三端同一结构；处理后其余端同步消失并有轻微确认动效。
4. **路由可见、网络无感**：每个会话标题旁一个路由徽标（局域网/直连/中继/跳板 + 延迟），链路切换时徽标平滑变化而终端不中断——把「Mesh 免公网 + 绕过 TUN」的技术优势变成可感知的安心感。
5. **监控是安静的伴生**：资源信息在底栏与位置列表中低对比常驻，只在异常时升级为「需要你」；不抢终端的注意力。
6. **键盘优先、触控友好**：Mac 上全部命令在菜单栏与命令面板（⌘K 归命令面板，Bot 指令栏改用其他快捷键）可达；iOS 控件 ≥44pt，常用操作单手可达。
7. **动效克制且有意义**：只用于状态变化（Agent 从工作中→等你、审批处理完成、路由切换），短促、可被减弱动效设置关闭；高频操作无动画。

### 5.3 页面产出流程（每个页面/主要流程）
1. **流程与操作说明**（agy 编写，Claude 审）：用户目标、入口、主路径步骤、空/加载/错误/离线状态、键盘与手势、文案。
2. **SwiftUI 原型**：用 SwiftUI 写页面（假数据、不接后端，`#Preview` + 快照测试），导出 PNG 到 `docs/refactor/design/<页面>/`（本机文件，不上传）：macOS + iPhone（必要时 iPad）× 浅色/深色 × 默认字号/大字号。原型代码放在 `App/**/Prototypes/` 或对应页面目录，审批通过后直接接上真实数据成为正式实现（不重写）。仅复杂流程草图（如编排任务图）可先用 HTML 草稿。**原型通过 Claude 与用户审批前不得接线实现。**
3. **设计审查**：apple-design-skill 报告（Critical/High = 0）+ Claude 对照 5.2 主张审查。
4. **实现**：SwiftUI/AppKit 原生控件优先，颜色用系统语义色 + `AirTTYPalette` 少量品牌色，字号走动态字体（Mac 最小 10pt、iOS 最小 11pt），对比度 ≥4.5:1。
5. **验收截图**：实现后真实 App 截图与原型快照并排入证据目录，再跑一次设计审查。

### 5.4 信息架构定稿（第 4 阶段页面依此实现，第 5 阶段打磨）
- **macOS 主窗口**：`NavigationSplitView` 三栏——
  - 侧边栏：收件箱（需要你的数量）→ 项目（展开为 Workspace，行内显示分支、Agent 状态点、未读）→ Bots → 编排 → 位置（这台 Mac、服务器、Mesh 节点，行内路由徽标与资源摘要）。
  - 内容区：选中 Workspace 时为标签页（终端分屏 / Diff / Git·PR / Checks / 文件）；选中位置时为该机终端与监控；选中 Bot 为 Bot 主页；选中编排为 Run 视图。
  - 检查器（可隐藏）：当前会话的 Agent 信息、额度、审批历史、资源。
  - 工具栏：新建 Workspace、启动 Agent（引擎选择）、路由徽标、分享到手机。
  - 菜单栏额外：待处理数 + 快速审批；监控坞作为可选浮窗保留。
- **iPhone**：标签栏 收件箱 / Workspace / 设备 / 设置；终端全屏页含快捷键栏与常用回复；审批从通知直达审批卡。
- **iPad**：三栏同 macOS，支持终端 + Diff 并排、外接键盘全部快捷键。

---

## 阶段 0 · 冻结与基线（约 2–3 天）

- 打标签 `pre-refactor-338fd38`；建立 `docs/refactor/`。
- 修正**过期测试**而非产品代码：`TerminalArchitectureUpgradeTests+PaletteAndSplits.swift:178` 的 ⌘K 期望改为当前菜单映射（第 5 阶段会重新定义快捷键）；`mesh/server/inbox_test.go:1797` 只读 5 条消息的问题先查明——若为测试缺陷则修测试，若为产品缺陷记入第 3 阶段（审批链重建时一并解决，不单独打补丁）。
- `testForkPTY…` 仅记录失败断言，不修（第 2 阶段整体替换本机 PTY）。
- 新增 `AGENTS.md`、`GEMINI.md`（第 3 节第 4 条）；安装 apple-design-skill 到 `.claude/skills/apple-design`；建立 `docs/refactor/{cards,design,BACKLOG.md}`。
- 加入 `scripts/check-unwired-hooks.sh`（当前应报出 Autopilot/Worktree 等，用 allowlist 文件 `scripts/unwired-allowlist.txt` 暂存，后续阶段删除对应功能时清空）。
- 记录性能基线（供第 2 阶段对比）：`cat` 50MB 文本到终端的耗时与掉帧、10 万行 scrollback 滚动 FPS、5 会话并行时 App 内存/CPU。脚本放 `scripts/bench/terminal-bench.sh`。

**DoD**：CI 全绿（allowlist 生效）；基线数据入库。

---

## 阶段 1 · 连接层：内网 / 外网 / Mesh / 绕过 TUN（约 3–4 周）

### 目标架构

一个 Go 连接内核 + 一个 Swift 客户端接口，Mac（netd 守护进程）、iOS、MAS（进程内 cbridge）共用同一 Go 代码。

```
Swift  ConnectionService (protocol, SSHMonCore)
        ├─ DaemonConnectionService   → netd 控制 socket（macOS 直装版）
        └─ InProcessConnectionService → cbridge（iOS / MAS）
Go     mesh/conn (新包，收拢路由与拨号)
        ├─ Target / RoutePlan / RouteInfo（唯一路由模型）
        ├─ Planner：直连 / 局域网 / Mesh 直连 / Mesh 中继 / 跳板 / HOST_SSH / OpenSSH 回退
        ├─ Dialer：统一拨号，TUN 绕过作为拨号选项
        ├─ TrustStore：唯一主机信任（known_hosts 格式，App 私有文件）
        ├─ PromptBroker：唯一认证提示通道
        └─ Lifecycle：唯一重连/保活/恢复策略
       mesh/sshcore（保留：SSH 协议、连接池、转发、SFTP）
       mesh/netd（守护进程：只做宿主——IPC、PTY 托管、Mesh magicsock）
```

### 1.1 唯一路由模型（先提交，过接口审查）
- 在 `mesh/proto` 定义 `RouteKind`：`local | direct | lan | meshDirect | meshRelay | jump | hostSSH`，`Engine`：`sshcore | openssh`，`RouteInfo{Kind, Engine, Via[], RTTms, BypassTUN bool, ObservedAt}`；Swift 侧对应 `AirTTYRoute`（SSHMonCore）。
- 替换并删除：Go `proto.LinkType` 的对外用途（magicsock 内部 `pathTier` 可保留为私有实现）、`TransportMode/PeerRoute`（`mesh/mobile`）；Swift `MeshLinkType`、`SSHEngineMode`、`MobileChannelTransport`、`WorkbenchNodeTier`、`FleetNodeConnectionTier`、`WorkspaceNodeTier`。
- 「是否局域网」只由 Go 判定（magicsock 命中 `Kind:"lan"` 端点 / 私网地址直连），删除 `AppModel+Workbench.swift:303` 的 `.local` 后缀判断与 `FleetNodeTierBadge.swift:46` 的私网判断。

### 1.2 统一规划与拨号（`mesh/conn`）
- `Planner.Plan(Target) RoutePlan`：输入主机配置（地址、跳板链、peerNodeID、用户 ssh_config 解析结果），输出有序候选路由；规则集中在此，替代：Swift 三处引擎梯子（`TerminalConnectionDriver.startConnection`、`ConnectionController`/`SSHCoordinator`、`SSHSFTPSession+ConnectionAndNavigation`）、Go `resolveTransportMode` 与 `buildMobileSSHCoreDialOpts`（`mesh/mobile/manager.go:347`）。
- `Dialer.Dial(ctx, RoutePlan) (net.Conn, RouteInfo)`：收拢 `sshcore.dialTransportForLane`（`pool.go:161`）与 `mesh/mobile/ssh_client.go:85 dialTCPForLane`；合并 `netd/sockopt_*` 与 `sshcore/sockopt_*` 为 `mesh/conn/sockopt_*`。
- **OpenSSH 回退**：Planner 解析 `ssh -G` 结果（现 `SSHAppSupport.swift:17` 的逻辑迁入 Go），命中 ProxyCommand/FIDO2/GSSAPI 等不可内置能力时产出 `Engine=openssh` 计划；由 **netd 在自己的 PTY 管理器中**启动 `/usr/bin/ssh`（附 `netd direct-dial` ProxyCommand 以保留 TUN 绕过与 Mesh 跳转）。Swift 不再直接拼 ssh 参数：`SSHArguments.swift`、`SSHJumpTransport.swift`、`SSHInteractiveConnection` 的逻辑迁入 Go 后删除。
- 删除：Mac 进程内引擎在**直装版**中的使用（`MacInProcessCoreBridge` 仅 MAS 轨道编译）；`bootstrapDirectClientSSHIfNeeded()` 8 处调用；`resolvesToBypass(globalEnabled:)` 8 处计算；三份 `SSHSFTPClient` 变体合为一个基于 `ConnectionService` 的实现。

### 1.3 TUN 绕过（只改结构，不改原则）
- 现实现已满足「不改系统路由」：单 socket `IP_BOUND_IF`/`IPV6_BOUND_IF`（`tun_bypass_darwin.go`）、Windows `IP_UNICAST_IF`，只读路由表与 `scutil --dns`。保持。
- 迁入 `mesh/conn/bypass`，作为 `Dialer` 的选项，绕过开关只有**一个来源**：netd 配置 `netPrefs.BypassTUN`（每主机可覆盖），Swift 三个来源（`RuntimeOptions.preferredSSHBypassTUNEnabled`、`services.options.sshBypassTUNEnabled`、`sshBypassTUNProvider`）删除，改读 `ConnectionService.preferences`。
- 删除死代码：`parseNetstatRoutes`/`parseNetstatDefaultPhysicalInterfaces`（`tun_bypass.go:618-757`）、生产代码中的 `SetDirectDialForTest`（改为测试构建标签）。
- 新增不变量测试 `mesh/conn/bypass/no_os_mutation_test.go`：静态扫描本包及 netd 禁止出现 `route add/delete`、`networksetup -set`、`pfctl`、`netsh … set`、`CreateIpForwardEntry`、写 `/etc/resolv.conf` 等调用。
- 更新 `docs/archive/reviews/WINDOWS-TUN-BYPASS-REVIEW.md` 的过期行号与 netstat 描述（移到 `docs/refactor/tun-bypass.md`）。

### 1.4 信任、认证、生命周期各收敛为一份
- **TrustStore**：Go 唯一实现（合并 `sshcore.buildHostKeyCallback`、`knownhosts_ops.go`、`mesh/mobile` 的 `HostKeyTrustStore`）；文件为 App 私有 known_hosts（兼容只读 `~/.ssh/known_hosts`）；OpenSSH 回退通过 `UserKnownHostsFile` 指向同一文件。删除 Swift `SSHKnownHostsStore` 的写入职责与 `SSHCoordinator.resetHostTrust`，UI 通过 `ConnectionService.trust.*` 操作。
- **PromptBroker**：Go 唯一实现；netd 通过控制 socket 推送提示事件（替代轮询 `native_ssh.go:606,631`），cbridge 用回调；Swift 只保留一个 `AuthPromptPresenter`（UI）。删除 `InProcessSSHPromptBridge`、`NativeSSHPromptBridge`、`NativeSSHPromptMapping`；askpass 仅供 OpenSSH 回退，由 netd 调起 `SSHMonAskpass` 并转发到同一 PromptBroker。
- **Lifecycle**：Go 唯一的重连/退避/保活策略（统一 `ReconnectPolicy` 参数：1/2/4/8/16s，稳定 30s 重置，认证/主机身份错误不重试），会话级断线续连复用 `resumable_*.go`。删除 Swift `ReconnectPolicy`（`SessionPolicy.swift:6`）、`SSHTerminalSession+Connection.swift:72-170` 自动重连、`TerminalConnectionDriver+Health` 唤醒探测、iOS `probeSSHLiveness`；系统休眠/网络变化事件由 Swift 转发给 Go 一个入口 `ConnectionService.notifyEnvironment(.wake/.networkChanged)`。
- `ReverseHookTunnel`（`sshcore/reverse_hook_tunnel.go`）保留，第 3 阶段远端 Agent 会使用；本阶段补上端到端测试。

### 1.5 Swift 侧收敛
- `ConnectionService` 方法：`plan(target)`、`openPTY(target, options) -> PTYHandle`、`openSFTP`、`openExec`、`openMonitor`、`startForward/stopForward`、`trust.*`、`prompts`（AsyncStream）、`routeUpdates(sessionID)`（AsyncStream<RouteInfo>）、`notifyEnvironment`。
- 迁移所有调用方：终端、监控（`ConnectionController`）、SFTP、端口转发（`AppModel+TerminalFeatures.swift:369-448`）、测试/生成密钥/部署（`AppModel+NativeSSH.swift`）、iOS `MobileBridgeClient*`。
- 删除 `SSHCoordinator` 的三路引擎分支、`InProcessSSHMonitorRunner/NativeSSHMonitorRunner/SSHMonitorRunner` 三选一（合为一个 runner）。

### 验证
- 单测：Planner 决策表（每种 RouteKind + ssh_config 回退场景）、Dialer 绕过开/关、TrustStore 变更检测、Lifecycle 退避序列。
- 端到端（证据入库）：① 公网主机直连；② 单跳与两跳跳板；③ 局域网 Mesh 节点（同一 Wi-Fi，路由显示 `lan`）；④ NAT 后节点 4G 直连与强制中继；⑤ 开启 Clash/Surge 类 TUN 时直连主机成功且 `RouteInfo.BypassTUN=true`，系统路由表前后 `netstat -rn` 完全一致；⑥ ssh_config 含 ProxyCommand 的主机走 OpenSSH 回退；⑦ Mac 休眠唤醒后终端与监控自动恢复。
- `git grep` 下列符号为 0：`MeshLinkType`、`SSHEngineMode`、`MobileChannelTransport`、`resolvesToBypass`、`bootstrapDirectClientSSHIfNeeded`、`NativeSSHPromptBridge`、`dialTCPForLane`、`parseNetstat`。

---

## 阶段 2 · 终端层：会话、渲染、滚动（约 3–4 周）

### 目标架构
```
SSHMonCore/Terminal（跨平台）
  PTYTransport (protocol)：read stream / write / resize / signal / exit
     └─ 唯一实现来源：ConnectionService.openPTY（netd 托管或 cbridge）
  TerminalSessionCore：transport → 唯一 TerminalOutputCoalescer → 解析队列 → 快照 → 视图
     插件：ActivityDetector、TitleResolver、DirectoryTracker、ApprovalHint、QuotaHint
SwiftTerm 分叉
  TerminalRowModel + GlyphAtlas + MetalTerminalRenderer（macOS/iOS 共用）
  平台视图仅负责输入、手势、无障碍
```

### 2.1 会话统一
- **本机终端改由 netd 托管**：使用已存在的 netd `/v1/agent/local-pty`（Go `pty_sessions.go`，支持多端附着、仲裁、`PEER_PTY_CTRL`），App 只附着；App 退出/崩溃后本机 shell 与 Agent 继续运行，重启后列出并重新附着。删除 `LocalPTYProcessTransport.swift`、`LocalPTYMasterIO.swift`、`LocalPTYSession.swift` 中的 fork/exec 与读写（`testForkPTY…` 随之迁移为 Go `pty_sessions` 测试：控制终端、Ctrl+C→SIGINT→130、无僵尸）。
- **OpenSSH 回退会话**同样由 netd PTY 托管（阶段 1.2），Swift 不再使用 SwiftTerm `LocalProcess`；删除 `LocalProcess.swift:175-260` 的私有合并器。
- 合并 `SSHTerminalSession`、`LocalPTYSession`、`MobileTerminalSessionController` 的公共部分为 `TerminalSessionCore`；平台层只保留外观、菜单、焦点。外观/字体/主题统一到一个 `TerminalAppearanceStore`（合并 `SSHTerminalSession+Appearance.swift` 与 `LocalPTYSession.swift:148-275`）。
- 分屏：一个跨平台 `TerminalSplitTree` 模型（源自 `TerminalSplitNode`），macOS 与 iPad 共用；删除 iOS `TerminalSplitWorkspaceView` 的独立模型。
- 活动/AI 状态：`TerminalActivityStateMachine` 下沉 SSHMonCore，三端共用；删除 iOS `+BridgeAndPreview.swift:243-350` 的重复迟滞逻辑。注意：结构化 Agent 状态以第 3 阶段 hooks 为准，屏幕识别仅作无 hooks 时的提示。
- 重连只来自 `ConnectionService` 的会话恢复；删除 iOS `PersistentPTYSessionStore` 自管的 12h 重附着（由 netd/Go 会话 ID 负责）。

### 2.2 解析与渲染
- **解析移出主线程**：每个会话一个串行解析队列，`Terminal.feed` 在其上执行；渲染读取不可变的「已提交视口快照」（分叉已有 committed-viewport 机制，扩展为跨线程）。主线程只做输入、选择、绘制提交。语义行号槽（`refreshSemanticCommandGutter`）与屏幕探测改为在解析队列按节流运行。
- **共享渲染**：从 `MacTerminalView`/`AppleTerminalView`/`MetalTerminalRenderer` 抽出平台无关的 `TerminalRowModel`（行缓存 LRU、连字、程序化字形 Box/Block、搜索高亮、选择、DEC 2026 同步输出门控）与 `MetalTerminalRenderer`（`MTKView` 在 iOS 同样可用）。
- iOS：用基于 `MTKView` 的新 `MobileTerminalView` 替换 CoreGraphics 全量重绘版；删除 `MobileTerminalRowShaper`、`MobileProceduralGlyphRenderer` 及 `draw(_:)` 路径。手势滚动物理（`MobileTerminalView+ScrollPhysics.swift`）保留并改为驱动共享视口。
- 帧调度：一个 `TerminalDisplayScheduler`（现 macOS 版）跨平台使用，CADisplayLink 驱动。

### 2.3 滚动
- scrollback 统一由 `TerminalAppearanceStore` 设置（默认 10,000，上限 100,000），iOS 不再硬编码 5,000。
- 「阅读历史时不被拉回底部」只依赖引擎 `userScrolling` 与满缓冲平移；删除 iOS `MobileTerminalView.feed` 保存/恢复 `yDisp` 的做法（`MobileTerminalView.swift:296-304`，满缓冲时导致漂移）。
- 新输出提示、「回到最新」按钮三端一致。

### 2.4 「断线无感」= 用户不用猜（P2-07 与第 5 阶段落实）
终端附近以轻量、持续的方式显示当前状态；路由、RTT、传输引擎等放在展开详情里。

| 状态 | 表达 |
| --- | --- |
| 原进程仍在 | 已恢复会话 |
| 网络暂时中断 | 正在重新连接 |
| 只能显示存档 | 上次画面 · 会话已结束 |
| shell 已替换 | 已建立新终端 |
| 其他设备持有控制权 | 正在旁观 |
| 部分历史丢失 | 部分输出未能恢复 |

### 验收门（2026-12-12 全项目审阅后拆分）
阶段 2 分两道门，各自独立验收、互不等待：
- **门 1 · 托管与恢复**：P2-01（netd 托管、会话列表与续接）、P2-02b（会话核心与存档）、P2-05 中的会话部分。证明：App 被杀、netd 存活时原进程与输出连续；shell 被替换时旧输入不进新进程；缓冲溢出后再强退偏移正确并提示缺口；共享到期与撤销按时结束。
- **门 2 · 渲染与性能**：P2-03、P2-04、P2-06、P2-07。证明下文基准与跟手指标。

### 验证
- 单测：coalescer 背压、解析队列与快照一致性、满缓冲滚动不漂移（含 iOS）、分屏树操作、本机 PTY（Go 侧）信号与回收。
- 基准（对比阶段 0）：50MB `cat` 吞吐 ≥ 基线且主线程占用下降；10 万行 scrollback 滚动 macOS ≥ 120fps（ProMotion）/ iPhone ≥ 60fps；5 会话并行内存不高于基线。
- 端到端：vim/htop/tmux/claude 交互、中文输入、粘贴确认、Kitty 键盘协议；App 强退后重启，本机与远端会话全部可重新附着且输出连续。
- `git grep` 为 0：`LocalPTYMasterIO`、`LocalPTYProcessTransport`、`MobileTerminalRowShaper`、`PersistentPTYSessionStore`、SwiftTerm `LocalProcess` 在 App 中的引用。

---

## 阶段 3 · Agent CLI 适配层：5 个引擎一等支持（约 3–4 周）

### 目标架构
Go 是唯一事实来源，Swift 只消费 netd/cbridge API。

```
mesh/agent
  Catalog：5 引擎元数据（唯一，删除 Swift AgentCLICatalog）
  Adapter interface（每引擎一个实现）：
    Discover(location) → 二进制路径、版本、登录状态、配额来源
    LaunchInteractive(spec) → argv + env + 临时 hooks 配置（不改用户全局/仓库配置）
    LaunchHeadless(spec) → 结构化流式 argv（stream-json / exec --json / run --format json）
    ParseStream(line) → 统一 AgentEvent（复用 mesh/agent/transport 现有解析器）
    TranslateHook / TranslateDecision（现有）
    ApprovalModeArgs(mode)（唯一映射，删除 Swift claudePermissionMode 等）
    ReadQuota()（唯一，删除 Swift AgentQuotaTextParser、LocalCodexQuotaReader）
  Broker + PolicyEngine（现有，保留）
  SessionManager（新）：create/list/attach/stop 会话 = 在某位置的 PTY 中按 Adapter 启动 Agent
  EventBus（新）：会话事件、审批、配额 → 订阅流（SSE/WS），替代 Swift 轮询
```

### 3.0 契约前置与执行顺序（2026-12-12 全项目审阅后补）
P3-00 契约必须先定下面四项，再开始实现：
1. **最小领域模型**：Workspace、Session、Run 的身份与归属（从 P4-01 提前），阶段 3 的会话从一开始就挂在这些身份上，避免阶段 4 再迁移。
2. **五引擎能力矩阵**：每个引擎支持哪些能力（交互、headless、hooks、结构化事件、权限接口、配额来源）。SessionManager 同时支持两种执行方式：交互 PTY，以及结构化进程 / RPC（如 app-server、JSON 流）。
3. **审批状态机**：`Pending → DecisionSubmitted → Applied | Rejected | Expired | SessionEnded`。每项审批有唯一的 `brokerNodeID`（与 Agent 执行位置分开），绑定会话、运行尝试、动作内容与截止时间；服务端持久化决定并可靠重投，最终状态以实际 Broker 的处理结果为准；事件支持重同步，缓冲溢出不得造成永久遗漏；APNs 只做提醒，通知不带敏感命令。
4. **远端运行模式**：有 netd 的远端、零安装（仅 sshd）、远端托管程序三种模式分开定义、分开验收（断线、Mac 睡眠、审批等待、重新接管各自的保证）。

执行顺序：先用**一个引擎**做完整纵向闭环——本机交互 + headless → 真实审批 + 手机决定 + 断线恢复 → 远端两种模式——闭环验收通过后，再扩展到其余四个引擎，最后做配额与续跑。

### 3.1 启动路径收敛为两种，且都经过 SessionManager
- **交互式**：`SessionManager.Create{location, workspacePath, engine, mode:interactive}` → netd PTY（本机或远端），Adapter 注入 hooks 临时配置与 `AIRTTY_HOOK_*` 环境变量。用户在普通终端里手动敲 `claude` 不受管（可在终端提示「转为受管会话」）。
- **无界面（Headless）**：同一 `Create{mode:headless}`，输出经 Go `transport` 解析为 `AgentEvent`；供 Bot/编排使用。
- 删除 Swift：`BotCLIInvocationBuilder`、`BotCLIStreamParser(+Adapters/+FieldHelpers)`、`BotCLIRunner`、`LocalAgentDiscovery`/`RemoteAgentDiscovery` 的 PATH 拼装（4 份）、`AgentQuotaTextParser`、`LocalCodexQuotaReader`。Go 侧删除 `path_resolver` 以外的重复 PATH 逻辑，`PrepareSession`/`SelectTier` 由 SessionManager 实际调用（否则删除）。
- 版本与参数：每个 Adapter 携带「已验证版本区间 + 能力探测」（启动前 `--help`/`--version` 探测关键参数），不满足时降级为纯终端会话并在 UI 标明。当前本机已验证：claude 2.1.337、codex 0.169.0、gemini 0.68.0；agy、opencode 由执行方补验并记录。

### 3.2 远端主机 Agent
- 有 netd 的远端：直接调用远端 netd SessionManager（经 Mesh）。
- 零安装远端（仅 sshd）：SessionManager 经 sshcore 在远端 PTY 启动，hooks 通过已存在的 `sshcore.ReverseHookTunnel`（`-R` 反向隧道）回到本机 Broker。补齐端到端测试。

### 3.3 唯一审批链（含手机）
- 流程：hook-bridge → Broker → PolicyEngine →（自动决定 | 挂起）→ EventBus → ① Mac UI；② netd 将脱敏审批事件 POST `/api/v1/events/ingest` → 服务端 inbox → APNs → iOS；③ 任一端决定后经服务端 WS 下发到 netd → `Broker.Resolve`，并广播「已处理」使其余端消失。
- 阶段 0 记录的 inbox 测试问题在此一并解决（补发逻辑与目标节点：审批决定的目标应为运行 Agent 的节点）。
- 删除：Mac 对 `/v1/agent/approvals/pending` 的轮询（改订阅 EventBus）；iOS 对不存在的 `/api/v1/autopilot/runs` 的调用；`TerminalApprovalRegistry` 与 broker 之外的审批状态。

### 3.4 配额与续跑
- 配额只在 Go 计算（终端文本、JSONL、headless 流三种来源），经 EventBus 推送；Swift 只显示。
- `resume_scheduler` 触发时**真正重新启动/续跑会话**（`SessionManager.Resume`），删除 `resume_control.go:155` 只发合成事件的做法。
- **多账号换号（用户 2026-12-21 提出，2026-12-22 确认方案；完整规格 [`design/P3-account-switching.md`](design/P3-account-switching.md)）**：同一个 AI 可登记用户自己的多个号，额度用尽时**一键换号**或**自动换号**，同一件事接着干、上下文不丢；账号安全上不比手动切号多出额外风险。
  - 模型：**号池** `(执行节点, 引擎, 工作域)` 由执行节点 netd 独占，池内同一时间只有一个当前号，池内所有 Run 共用；额度用尽时**整池切换**（冻结启动 → 旧号执行清零 → 原子更新当前号 → 各 Run 独立恢复）。Run 持有任务上下文，Attempt =「运行尝试」（§3.0，审批绑定于此），Profile 只代表登录身份。
  - 上下文：默认**交接续接**（持久化 AgentEvent + 用户长期约束 PinnedConstraint + 任务检查点 + git 状态生成交接视图）；同号恢复额度后优先官方原生 resume；跨号原生续接只作实验。
  - 硬约束：只用官方 CLI 登录与运行；AirTTY 不读、不存、不复制、不跨机传输凭据；号池内单号；只在官方信号确认额度用尽时换号（429 / 断网 / 登录失效 / 5xx 不换）；不后台轮询额度；重置后续跑加随机延迟；跨工作域交接须用户按 Workspace 授权。开启自动换号前在产品内展示条款风险说明并由用户确认。
  - 执行安全：启动前持久化 Attempt；以「输入已交付」为执行边界，之后结果不明禁止自动重放；关闭 Attempt 即终止其全部待审批；换号只提交一次，单个 Run 失败不回滚整池。
  - 融合：会话头部当前号与额度环；换号确认、跨域授权、结果不明均为收件箱「需要你」项，确认卡属于审批卡组件（P3-07）；位置页显示各节点号的额度摘要；原「暂停 → 重置后续跑」即号池的等待状态。
  - 每个 CLI 的配置目录、钥匙串隔离、登录状态命令、额度信号、跨号续接在 P3-00 用真实 CLI 实测，不凭记忆。
  - API Key 额度（预算上限、费用统计）与 Bot 选号池并入阶段 4 P4-04。

### 验证
- 每引擎 golden 测试（现有 fixtures 保留）+ 本机真实 CLI 冒烟（`scripts/agent-smoke.sh`：5 引擎 × {交互启动、headless 一轮、一次需审批的命令、拒绝、配额读取}）。
- 端到端：Mac 发起 → 手机锁屏通知审批 → Agent 继续；手机离线时 Mac 审批；两端同时点击只生效一次；过期审批被拒；零安装远端主机上的 claude 审批回到 Mac。
- `git grep` 为 0：`BotCLIInvocationBuilder`、`BotCLIStreamParser`、`BotCLIRunner`、`AgentQuotaTextParser`、`LocalCodexQuotaReader`、`mergedPATHPrefix`。

---

## 阶段 4 · Bots 与编排 + 操作页面（对标 Orca，约 5–6 周）

### 4.00 里程碑与顺序（2026-12-12 全项目审阅后调整）
阶段 4 拆成三个里程碑，前一个验收通过再开下一个：
1. **Workspace 主链路**：创建 Workspace → 启动 Agent → 查看 Diff → 批注 → 修复 → 提交 → PR。
2. **长期 Bot**：Bot、Automation、收件箱。
3. **跨机编排**：Run / Task / TaskAttempt、`airtty` CLI、`--on` 跨机、同题竞赛。

删除顺序：**先**定替代契约（P4-01）、列出能力清单与需要保留的测试、写数据迁移方案，**再**执行 4.0 的删除。生产代码仍只有一份实现，迁移期允许测试夹具与行为对照存在。

### 4.0 删除半成品（在 P4-01 契约之后）
Swift：`App/macOS/Workbench/{Autopilot,Orchestration,Ecosystem,Worktree}/`、`WorkbenchM3Wiring.swift` 中对应 store、`App/iOS/Cockpit` 的编排/AIOps 部分、`SSHMonCore` 中 M4/M5 编排与生态模型。Go：`mesh/autopilot`、`mesh/dispatch`、`mesh/aiops`、`mesh/connectors`、`mesh/sandbox`（若第 3 阶段未采用）、`netd/orchestration_control.go`、`netd/m5_control.go`、`netd/workspace_control.go` 中 autopilot 部分、`cmd/airtty` 的 autopilot/orchestration/ecosystem 子命令。服务端与 Web：M5 团队治理、审计链、多区域中继、协作共享、HA 运维包（`mesh/server` 与 `mesh/web` 对应模块）。保留：Diff（已接通）、SourceControl（已接通）、`mesh/worktree`（实现可复用，接口按 4.1 重定）。清空 `scripts/unwired-allowlist.txt`。

### 4.1 核心领域模型（Go netd 持有，SQLite；先过接口审查）
```
Location（本机 / 主机 / Mesh 节点）
Project（某 Location 上的 Git 仓库；可多仓库分组）
Workspace（= 一个 git worktree：分支、起点、路径、状态 active/sleeping/archived、关联 PR/Issue）
Session（第 3 阶段的 Agent 或 shell 会话，属于某 Workspace）
Event / Approval（第 3 阶段 EventBus）
Bot（名字、所在 Location、默认引擎、记忆目录、技能、权限策略、自动化）
Automation（触发器：cron/RRULE、GitHub webhook、CI 失败、监控告警、手动 → 产生 Run）
Run（一次编排：Task 图、消息、决策门）
Task（Run 内节点：pending/ready/dispatched/completed/failed/blocked）
TaskAttempt（Task 的一次执行尝试：独立的 Workspace、Session、执行位置与结果；重试、超时、迟到结果、跨机失联、取消都按尝试归属；同题竞赛 = 一个 Task 的 N 个尝试）
```
- 所有「发给 Agent」的动作（diff 批注、CI 修复、编排消息）都以 **Session ID** 为目标；删除 `sendTextToActiveWorkbenchTerminal` 及其调用。
- `SSHMonPersistence` 中闲置的 `WorkspaceProjectRecord` 等与本模型对齐或删除；Swift 端不再自持久化 Bot JSON（`WorkbenchBotPersistence` 删除），一切以 netd 为准。

### 4.2 对标 Orca 的功能清单（独立实现；如复用 Orca 代码须保留其 MIT 版权声明）
- **Workspace / worktree**：从分支、提交、远程分支、PR、Issue 创建；后台创建带进度可取消；`.worktreeinclude` 拷贝忽略文件；APFS 克隆共享目录；休眠/唤醒/归档/删除（脏目录与未合并分支保护、强制删除确认）；发现外部 `git worktree add` 创建的工作树；多仓库项目组。
- **多 Agent**：一个 Workspace 内多会话（终端分屏）；状态工作中/空闲/阻塞；完成通知、未读、Dock 角标；按工作区静音。
- **审查与交付**：基于起点的完整 diff（已存在实现迁移到以 Workspace 为单位）、按块暂存、图片 diff、行批注 → 发给该 Workspace 的指定 Session；提交、推送、开 PR、看 checks、「修复失败检查」发给 Agent。
- **Bots**：Bot = 有名字与记忆（`SOUL.md`/`MEMORY.md`）的长期 Agent，住在某 Location；自动化触发；每次运行在 worker worktree 中执行并生成 Run；「需要你」队列并入收件箱；可钉在服务器 24 小时运行（AirTTY 相对 Orca 的差异点）；Bot 设置可选号池，并支持 API Key 额度（每月 / 单次运行预算上限、费用统计，作为号池中的一种号，见 [`design/P3-account-switching.md`](design/P3-account-switching.md) §7）；**监控告警触发器**作为差异化能力（只读排查 + 修复需审批）。
- **编排**：`airtty` CLI（Orca `orca orchestration` 同类）：`task create|ready|dispatch|complete|fail|block`、`message send|ask|check --wait`、`worker start`（心跳，默认 5 分钟）、`gate ask|resolve`、`--on <location>` 跨机派发（经 Mesh）。**dispatch 必须通过 SessionManager 真正启动 Agent**。同题竞赛 = 编排配方（一个 Task 派给 N 个引擎，比较 diff 选一个）。
- 不做：编辑器、内置浏览器、插件市场、云 VM、电脑操控（与 Orca 拉开定位，保持原生终端工作台）。

### 4.3 操作页面（本阶段内完成，按第 5 节流程：说明 → 原型 → 设计审查 → 实现 → 截图；第 5 阶段只做全局打磨）
- macOS：项目/Workspace 列表（状态、分支、未读）、Workspace 详情（终端分屏 / Diff / Git·PR / Checks / 文件）、Bot 列表与 Bot 主页（运行历史、下次运行、记忆）、编排 Run 视图（任务图 + 节点终端/diff/结论 + 决策门）、收件箱（审批、等待输入、需要你、失败）。
- iOS：收件箱、Workspace 列表与会话附着、只读 diff、决策门审批。
- 所有页面的状态来自 netd 订阅流，禁止页面本地伪造状态。

### 验证
- 端到端（证据入库）：① 新建 Workspace（真实 `git worktree list` 可见）→ 启动 claude → 审批 → diff 批注发回该会话 → 开 PR；② 同仓库 3 个 Workspace 并行、互不串线；③ Bot 定时运行（Mac 唤醒时本机运行，钉到服务器时客户端全离线 24h 仍运行）；④ 监控告警触发 Bot 只读排查并推送；⑤ 编排：主控 Agent 通过 `airtty` 拆出 3 个任务、其中 1 个 `--on` 派到远端节点、决策门在手机上确认；⑥ 同题竞赛 3 引擎。
- `check-unwired-hooks.sh` 无 allowlist 通过。

---

## 阶段 5 · 整体页面调整（约 2–3 周）

- 按第 5.4 节信息架构对全 App 做一致性打磨；全量页面过 apple-design-skill 审查（Critical/High = 0）与第 5.2 节「灵魂」逐条核对。
- 连接与会话状态按 2.4 节「断线无感」的状态表达表统一（终端附近持续显示，详情可展开）。
- 设计系统：统一 `AirTTYPalette`、字号、间距、状态色（同时有图标/文字，不只靠颜色）；对比度 WCAG AA。
- 快捷键表重定（解决 ⌘K 冲突），写入 `docs/refactor/shortcuts.md` 并同步测试。
- 像素精灵（PixelSpriteKit）：评估保留为可选装饰或移除，不得占用主信息位。
- 品牌统一：Bundle ID、target、目录、文案中的 SSHMon → AirTTY（集中在 xcconfig 与 Go 常量；迁移用户配置与钥匙串条目）。
- 删除 Workbench 旧壳中被新页面取代的视图；`AppModel` 拆分：Workbench 协调者独立（`WorkbenchCoordinator`），`AppModel` 只留应用生命周期与依赖装配。

### 验证
- 全部页面截图（浅色/深色、macOS/iPhone/iPad）入库；无障碍 VoiceOver 主流程走查；快捷键测试全绿；用户配置升级迁移测试（旧 SSHMon 配置 → AirTTY）。

---

## 关键文件索引（执行方起点）

- 连接：`mesh/sshcore/pool.go`、`mesh/netd/{tun_bypass*.go,magicsock*.go,lan_discovery.go,native_ssh*.go,host_ssh.go,daemon.go}`、`mesh/mobile/{manager.go,ssh_client.go,hostkeys.go}`、`App/macOS/Terminal/Session/TerminalConnectionDriver*.swift`、`App/macOS/App/{AppModel+NativeSSH.swift,MacInProcessCoreBridge.swift}`、`Packages/SSHMonKit/Sources/SSHMonSSHMac/`（SSHCoordinator、SSHArguments、SSHJumpTransport、SFTP 客户端）。
- 终端：`Packages/SwiftTerm/`（`AppleTerminalView.swift`、`MacTerminalView.swift`、`MetalTerminalRenderer.swift`、`TerminalDisplayScheduler.swift`、`UPSTREAM.md`）、`App/macOS/Terminal/`、`App/macOS/Workbench/LocalPTY*.swift`、`App/iOS/{MobileTerminalSessionController*.swift,Terminal/}`、`Packages/SSHMonKit/Sources/SSHMonCore/Terminal/`、`mesh/netd/pty_sessions.go`。
- Agent：`mesh/agent/{adapter.go,broker.go,policy.go,quota.go,resume_scheduler.go,path_resolver*.go,adapters/,transport/}`、`mesh/cmd/airtty-hook-bridge/`、`mesh/netd/{agent_broker_control.go,quota_control.go,resume_control.go}`、`mesh/server/handlers_inbox.go`、`App/macOS/Workbench/WorkbenchBrokerCoordinator.swift`、`Packages/SSHMonKit/Sources/SSHMonCore/Bot/`、`Packages/SSHMonKit/Sources/SSHMonSSHMac/{Bot,Quota}/`。
- 编排/页面：`App/macOS/Workbench/`（`WorkbenchState.swift`、`WorkbenchModels.swift`、`WorkbenchM3Wiring.swift`、`Bots/`、`Diff/`、`SourceControl/`）、`mesh/worktree/`、`mesh/diff/`、`mesh/cmd/airtty/`、`App/iOS/Cockpit/`。

## 端到端总验收（第 5 阶段后）

一台 Mac + 一部 iPhone + 一台公网 Linux + 一台 NAT 后 Linux（仅 sshd）：开启 TUN 代理 → 连接四类路由均成功且系统路由未变 → 在本机与 NAT 主机各建 Workspace 并启动不同引擎 → 手机锁屏审批 → App 强退重启后会话全部恢复 → diff 批注 → 开 PR → Bot 定时任务与告警触发各跑一次 → 编排跨机派发一次。全部测试与门禁脚本通过。

## 故障验收矩阵（跨阶段持续回归，2026-12-12 全项目审阅后补）

总验收覆盖主路径；以下故障场景单独验收，作为持续回归套件，每个阶段继承前一阶段的保证（各阶段验收卡列出本阶段相关的行）。

| 故障 | 必须证明 |
| --- | --- |
| 杀 App，netd 存活 | 原进程身份保持，输出正确续接 |
| 杀 netd | 明确哪些进程仍存活，不误报恢复成功 |
| 远端 shell 被替换 | 旧输入绝不进入新进程 |
| 回放缓冲溢出后再强退 | 偏移正确，明确提示缺口 |
| 两台设备同时附着 | 控制权明确，拒绝操作有反馈 |
| 共享到期、撤销、离线 | 在规定时限内停止访问和托管 |
| 切换账号 | 上一账号的设备立即失去全部访问（已附着的流、共享授权在内）；不展示上一账号的账号数据（同步主机、经 Mesh 的会话及其存档）；本机标签、本机代理及其审批属于本机，切号前后连续可用（Claude 2026-12-24 定，见 cards/ACCOUNT-1、ACCOUNT-2） |
| 手机与 Mac 同时审批 | 最终只有一个有效决定 |
| Agent 启动成功后调度器崩溃 | 重启不重复启动 |
| worktree 创建、删除中断 | 重启可恢复，不丢未提交内容 |
| netd 升级时有长期任务 | 不无提示终止任务 |
| Windows 与不同版本 netd | 明确兼容或给出可操作错误 |
