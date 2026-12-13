# P3-00 Agent 层接口契约审阅建议

**审阅结论：可以提前起草 P3-00，但建议先解决六个契约问题，再让 agy 开始实现。**

本次以当前工作区为准，Git HEAD 为 `6d40fb8`。已对照 PLAN、TASKS、上次全项目审阅、P2-00 与 P2-11 契约，以及 Go、Swift、服务端现有代码。全程只读，没有修改文件、运行测试或启动实际 Agent。涉及 CLI 能力的判断区分了已有源码、阶段 0 采集的参数和仍需真实进程验证的部分。

| 优先级 | 必须提前确定的事项 | 我的建议 |
|---|---|---|
| P0 | Session、Run、Attempt 的关系 | 三者独立身份，P3 就引入执行尝试 ID |
| P0 | Claude Code 的真实审批入口 | 优先打通阻塞式 PreToolUse，验证两种执行方式的失败行为 |
| P0 | 审批最终决定权 | 唯一 Broker 裁定，服务端负责持久化提交与重投 |
| P0 | 审批与事件恢复 | 持久化事件日志、状态快照、可重放游标、业务回执 |
| P0 | 远端托管承诺 | 本机加三种远端部署方式，分别定义保证 |
| P1 | P3 与 P4 删除边界 | 把 P3 仍需的 M5 能力迁出，再允许 P4 删除旧模块 |

现有代码的复用价值很高。五个 Go Adapter、PolicyEngine、Broker、部分结构化协议解析器、审批签名、服务端 inbox 和 APNs outbox 都已有基础。主要缺口是**统一的运行时、持久化身份、实际执行调用链，以及跨设备一致性**。

---

# 一、最小领域模型

对应 `PLAN.md:307–314、355–369`，以及上次审阅 M1、M4。

## 1.1 建议冻结的关系

```text
Account / LocalProfile
 ├─ Location
 │   └─ Project
 │       └─ Workspace
 │           └─ Session
 │               └─ ExecutionAttempt
 │                   ├─ PTY binding
 │                   ├─ Structured process / RPC binding
 │                   ├─ AgentEvent
 │                   └─ Approval
 │
 └─ Run
     └─ Task
         └─ TaskAttempt
             └─ Workspace + Session + ExecutionAttempt
```

这里我建议补一个 PLAN 中尚未明确的概念：**ExecutionAttempt，单次进程或 RPC 执行实例**。

原因是三个生命周期确实不同。

- 用户可以在同一个 Claude 会话中连续讨论三天。
- Claude 可以因额度耗尽退出，之后恢复原对话。
- 同一个编排任务可以重试，也可以同时派给五个引擎。

如果这三种行为共用一个 Run ID，审批、取消、恢复和迟到结果都会出现歧义。

### 建议直接写入契约

| 实体 | 身份与核心字段 | 生命周期 | 权威持有者 |
|---|---|---|---|
| Location | `locationID`、`kind`、`hostRef`、可选 `nodeID` | 注册、可达、不可达、移除 | 管理该位置的 netd |
| Workspace | `workspaceID`、`ownerID`、`locationID`、`projectID?`、`rootPath`、`revision` | active、sleeping、archived | Workspace 所在位置的管理 netd |
| Session | `sessionID`、`workspaceID?`、`engine`、`executionMode`、`ownerNodeID`、`vendorSessionRef?` | created、active、suspended、ended、failed | 托管该逻辑会话的 netd |
| ExecutionAttempt | `attemptID`、`sessionID`、`executionLocationID`、`brokerNodeID`、`processGeneration`、`launchRequestID` | starting、running、waiting、stopping、exited、failed、lost | 实际执行宿主及其管理 netd |
| Run | `runID`、`coordinatorNodeID`、`triggerID?`、`ownerID` | pending、running、waiting、completed、failed、cancelled | 发起编排的协调 netd |
| Task | `taskID`、`runID`、依赖、目标、重试策略 | 沿用 PLAN §4.1 | 协调 netd |
| TaskAttempt | `taskAttemptID`、`taskID`、`workspaceID`、`sessionID`、`executionLocationID`、租约与结果 | dispatched、accepted、running、completed、failed、cancelled、lost | 协调 netd 持有调度记录，执行 netd 持有执行事实 |

### P3 的最小实现范围

我建议 P3 只实现前三个核心业务实体、ExecutionAttempt，以及简单 Run 身份。

- 普通手动 Agent 会话允许 `runID = nil`。
- 一次明确发起的 headless 工作可以创建一个简单 Run。
- P3 预留 `taskID`、`taskAttemptID`，不提前实现 DAG。
- P4 的 TaskAttempt 可以关联一次或多次 ExecutionAttempt。例如同一任务因额度耗尽恢复进程，仍属于原任务尝试。
- 重新派发任务、更换执行机器、同题竞赛，必须创建新的 TaskAttempt。

这样 P3 不需要提前建设一个调度器，也能够避免 P4 再次迁移审批身份。

## 1.2 必须分离的六种 ID

| ID | 含义 | 重新附着 | CLI 退出后恢复 |
|---|---|---|---|
| `sessionID` | AirTTY 逻辑会话 | 保持 | 可以保持 |
| `attemptID` | 当前执行实例 | 保持 | 新建 |
| `ptySessionID` | PTY 宿主资源 | 保持 | 通常新建 |
| `shellGeneration` | PTY 内实际进程代次 | 原进程保持 | 替换时递增 |
| `vendorSessionRef` | Claude、Codex 等厂商的对话标识 | 保持 | 按厂商能力恢复 |
| `runID` | 用户交付目标或一次编排 | 保持 | 同一目标可以保持 |

`terminalTabID`、`paneID` 和 SwiftUI 的 `UUID` 都是客户端展示身份，不参与审批授权。

建议 AirTTY 生成的持久化 ID 使用统一 UUID 字符串规范。当前服务端对多个标识有 64 字符限制，见 `mesh/server/handlers_inbox.go:245–256`。厂商 ID 单独设上限和编码规则，不直接当成 AirTTY 主键。

### 当前代码已经有一个明显冲突

`App/macOS/Workbench/Bots/WorkbenchBotStore+Execution.swift` 中：

- `110` 行选择关联终端 Session。
- `139–146` 行在 Swift 创建临时 `runID`。
- `217` 行使用 `primaryCLISessionRef` 恢复厂商会话。
- `239` 行却拿 `bot.id` 去获取 Broker 的会话环境。

也就是说，目前一轮 Bot 工作已经可能同时存在四个不同 ID，其中审批身份还可能是 Bot ID。

这个问题必须在 P3 统一解决。

## 1.3 Workspace 与普通目录

PLAN §4.1 把 Workspace 定义为一个 Git worktree，但 P3 必须支持用户直接在普通目录启动 Claude。

我的建议是：

- 正式 Workspace 继续代表 Git worktree。
- Session 的 `workspaceID` 暂时允许为空，同时保存经过验证的 `workingDirectory` 与 `locationID`。
- 普通目录会话允许单次审批。
- 没有 Workspace 身份时禁止建立 Workspace 级永久授权。
- 普通目录以后转为正式 Workspace 时，通过显式绑定操作完成，原 Session 身份保持。

不要用目录哈希生成永久 Workspace ID。

当前 `mesh/worktree/manager.go:208–212、228` 的 `WorktreeID()` 从路径生成短哈希。它适合定位现有 worktree，但目录更名、删除后同路径重建时无法表达业务身份变化。

建议保留它作为内部定位信息，增加独立的持久化 `workspaceID`。

## 1.4 账号、节点与持久化

建议分四个字段表达归属。

```text
ownerID              账号或本机独立身份
ownerNodeID          持有业务记录的节点
executionLocationID  实际运行 CLI 的位置
brokerNodeID         唯一审批裁定节点
```

四者允许不同。尤其零安装 SSH 场景，实际执行机器根本没有 AirTTY Node ID。

### 持久化位置

| 数据 | 本机 netd | 远端 netd | 服务端 |
|---|---|---|---|
| 本机会话、执行实例 | 权威 | — | 可选脱敏索引 |
| Mesh 远端会话、执行实例 | 缓存 | 权威 | 可选脱敏索引 |
| 零安装 SSH 会话 | 权威管理记录 | 无 | 可选脱敏索引 |
| 跨机 Run / Task | 协调节点持有 | 被派发部分 | 路由与必要投递记录 |
| 审批 | Broker 所在节点权威 | 同左 | 脱敏副本、提交、投递、回执 |
| 厂商会话引用、完整命令、进程环境 | 受保护的本地存储 | 所在执行节点 | 默认不保存 |

P3 应提前建立 netd SQLite 的最小 schema，至少覆盖：

```text
workspaces
agent_sessions
execution_attempts
runs
approval_requests
approval_decisions
agent_events
delivery_outbox
launch_requests
```

P4 在同一套数据库迁移机制上增加 Project、Task、TaskAttempt、Bot、Automation 等实体。

**账号切换必须是存储隔离边界。** 建议本机未登录使用不可混同的 `localProfileID`，跨设备审批只允许已登录、已经完成设备授权的身份。登录后不得自动把上一身份的本机会话、审批或授权合并到新账号。

## 1.5 当前实现合并与删除清单

以下缩写用于后文。

- `Core/` = `Packages/SSHMonKit/Sources/SSHMonCore/`
- `MacKit/` = `Packages/SSHMonKit/Sources/SSHMonSSHMac/`
- `Persistence/` = `Packages/SSHMonKit/Sources/SSHMonPersistence/WorkspaceStore/`
- `WB/` = `App/macOS/Workbench/`

| 现有概念与源码 | 合并建议 | 处理阶段 |
|---|---|---|
| `mesh/agent/adapter.go:86–122`，ProbeResult、SessionLaunchSpec、SessionLaunchPatch | 保留为执行准备参数，补身份和位置 | P3 |
| `mesh/agent/transport/transcript.go:179–187、229–236`，SessionContext、TranslationResult | 从 ExecutionAttempt 派生，保留协议转换 | P3 |
| `mesh/proto/agent_protocol.go:440–454`，AgentEvent | 扩充身份、游标、事件类型 | P3 |
| `mesh/ptyhost/session.go:10`、`mesh/proto/pty_info.go:10–30` | 保留 PTY 资源身份，建立 Session 绑定 | P3 |
| `mesh/ptyhost/route.go:17–39` | 保留 shellGeneration，作为执行代次校验依据 | P3 |
| `mesh/worktree/manager.go:54–87、208–212` | 保留 Git 操作和 ResumeRecord，替换路径主键语义 | P3/P4 |
| `mesh/netd/workspace_control.go:178–201、363–388` | worktree API 对齐正式 Workspace 身份 | P4 |
| `mesh/server/inbox_models.go:39–76`，WorkspaceModel | 保留为脱敏同步投影，统一生命周期映射 | P3/P4 |
| `mesh/server/inbox_models.go:102–121`，SessionEventModel | 保留为跨设备事件投影 | P3 |
| `mesh/agent/resume_scheduler.go:324、362、446–466` | 保留策略，ScheduledResumeTask 改为续跑计划，避免与编排 Task 混用 | P3 |
| `mesh/autopilot/plan.go:46、153`，RunSpec、RunPlan | 能力迁移后删除 | P4-00 |
| `mesh/dispatch/dag.go:148–169、208–226、239–262` | 提取现有 DAG 行为与测试，拆出 TaskAttempt | P4 |
| `mesh/netd/orchestration_control.go:186–337` | 由新 Run / Task API 取代 | P4 |
| `mesh/server/orchestration_models.go:27–65`，DecisionGateModel | 保留决策门语义，与工具审批分开建模 | P4 |
| `Persistence/WorkspaceStoreModels.swift:57、122、165、240` | Node、Project、Workspace、Session 降为缓存或迁移后删除 | P4 |
| `Persistence/WorkspaceStoreEventModels.swift:12、75、134` | Run、Approval、Event 的独立真相迁至 netd | P3/P4 |
| `Persistence/WorkspaceOrchestrationModels.swift:11、50` | 删除旧 DAG、决策门持久化 | P4 |
| `Core/Orchestration/DAGOrchestrationModels.swift:85、241` | 由新契约 DTO 替换 | P4 |
| `Core/Bot/WorkbenchBotModels.swift:93、125`、`WorkbenchBotConversationModels.swift:154、270` | Bot 只引用正式 Session ID，终端关联作为展示信息 | P3/P4 |
| `Core/Bot/WorkbenchBotPersistence.swift:40` | Bot 数据迁移后删除 | P4 |
| `WB/WorkbenchModels.swift:110、141` | PendingApproval、SessionItem 变成只读展示投影 | P3 |
| `WB/WorkbenchBrokerCoordinator.swift:171、189、212–221` | 删除对任意业务 ID 的 UUID 哈希转换 | P3 |

另有一条必须提前解决的路径：

`WB/WorkbenchM3Wiring.swift:81–97、178–182、291–317`。

Diff、CI、AIOps 目前可以把文本发送到当前选中终端，甚至回退到第一个本机终端。

P3-00 应增加正式的 `SessionManager.Send` 契约。P4 页面接线时删除 `sendTextToActiveWorkbenchTerminal`。目标不存在、代次变化、失去控制权时返回结构化错误并保留草稿。

---

# 二、五引擎能力矩阵

对应 PLAN §3.0、§3.1 和上次审阅 M2。

## 2.1 当前已经有什么

Go 已经注册全部五个 Adapter。

- `mesh/agent/adapters/builtins.go:21–55`
- `mesh/agent/adapter.go:170–176`
- `mesh/agent/adapter.go:497`，`Registry.SelectTier`
- `mesh/agent/path_resolver.go:47–64`

现有统一接口只包含：

```go
Manifest()
Probe(...)
PrepareSession(...)
TranslateInbound(...)
TranslateDecision(...)
```

缺少完整的启动、结构化进程驱动、持续事件读取、恢复和配额采集。

另一个容易产生误判的地方是 `mesh/agent/transport/catalog.go:41–92、140–172`。它已经声明五个结构化传输，但主要通过 `--version` 判断可用性。成功识别二进制无法证明对应 RPC、审批、恢复能力可用。

## 2.2 五引擎建议矩阵

下表中的启动参数取自仓库阶段 0 CLI help 和当前 Swift 构造器。RPC、阻塞审批和恢复仍须在目标版本实际验证。

| 引擎 | 交互模式 | Headless / RPC | 事件来源 | 审批入口 | 恢复 | 配额 |
|---|---|---|---|---|---|---|
| Claude Code | `claude` + 临时 `--settings` | `-p --verbose --output-format stream-json` | hooks、NDJSON | PreToolUse、PermissionRequest | `--resume <id>` | statusLine、hook JSON、终端限额提示 |
| Codex | `codex` + 会话级 hooks | `exec --json`，优先验证 app-server | hooks、exec JSONL、JSON-RPC | PreToolUse、PermissionRequest、app-server requestApproval | `resume <id>`、`exec resume` | 本机或远端 sessions JSONL |
| Gemini CLI | `gemini` + 临时设置 | `--output-format stream-json`，或 `--acp` | hooks、NDJSON、ACP | BeforeTool、ACP permission request | `--resume`，需验证明确目标 | 终端提示，结构化来源待验 |
| agy | `agy`，必须解决配置隔离 | `--print=… --output-format stream-json`，或 `agy acp` | hooks、NDJSON、ACP | PreToolUse、ACP permission request | `--resume` / conversation | 终端提示，结构化来源待验 |
| OpenCode | `opencode` + loopback server | `run --format json`，或 ACP / HTTP API | JSON、HTTP SSE、ACP | `permission.asked` + reply API | `--session <id>` | 终端提示，供应商能力待验 |

### 能力需要分维度声明

建议 P3-00 定义以下运行时能力集合。

```text
interactivePTY
headlessStream
bidirectionalRPC
structuredEvents
blockingApproval
explicitDeny
failClosedOnBridgeFailure
singlePromptApproval
workspaceGrant
resumeByExactID
reattachLiveProcess
quotaWindows
quotaResetTime
quotaLimitDetection
```

能力判断的缓存键至少包含：

```text
engine + executable + version + locationID + executionMode
```

每项返回 `supported / unsupported / unknown`、原因和验证来源。安装、登录、可运行、可真实审批是四个独立结果。

**禁止无人值守任务自动降级为普通终端。**

交互式用户可以明确选择普通终端。Bot、自动续跑、跨机编排要求的能力不足时，应在启动前返回 `capabilityUnavailable`。

当前 `mesh/agent/adapter.go:288–330` 会因为隧道不可用或 L1 失效降到 L2/L3，需要增加调用方要求的最低能力约束。

## 2.3 每个引擎已有实现和缺口

### Claude Code

| 能力 | 现有源码 | 状态 |
|---|---|---|
| 临时设置、环境和清理 | `mesh/agent/adapters/claude/adapter.go:195–322` | 可复用 |
| hooks 配置 | 同文件 `344–401` | 需要修正接线 |
| 厂商事件翻译 | 同文件 `499–630` | 可复用 |
| 审批请求和动作分类 | 同文件 `633–686` | 需要加强身份绑定 |
| 审批结果翻译 | 同文件 `766–918` | 可复用，需真实 CLI 验证 |
| stream-json | `mesh/agent/transport/claude_stream.go:15–51、326–398` | 部分完成 |
| 配额 | `mesh/agent/quota.go:559–665` | 有解析器，需采集接线 |
| 无界面参数、恢复 | `Core/Bot/BotCLIInvocationBuilder.swift:56–74` | 迁到 Go |

### Codex

- `mesh/agent/adapters/codex/adapter.go:8–45、1030–1129` 已有临时 `-c hooks...` 隔离方案。
- `1556–1614、2093` 已有 PreToolUse、PermissionRequest 解析与回复。
- `mesh/agent/transport/codex_rpc.go:94–131、272–329` 已有 app-server 审批请求解析与回复构造。
- `Core/Bot/BotCLIInvocationBuilder.swift:77–104` 已实现 exec 与 exec resume 参数差异。
- `Core/Bot/BotCLIStreamParser+Adapters.swift:4–124` 已有 exec JSONL 解析。
- `mesh/agent/quota.go:291、471` 已能读取和解析 Codex sessions JSONL。

**缺口**：Go 的 app-server JSON-RPC 解析器不能直接替代 `codex exec --json` 解析器。还需驱动 initialize、thread、turn、cancel、resume、RPC 请求关联和进程退出。

建议受管 headless 优先验证 app-server，保留 exec JSON 作为另一项明确能力。

还需注意 `codex_rpc.go:105–108` 把 Workspace 范围映射成 `acceptForSession`。厂商随后可能不再逐次询问，必须先证明授权范围不会扩大。

### Gemini CLI

- `mesh/agent/adapters/gemini/adapter.go:13–43` 已记录毫秒超时、超时放行和二次确认问题。
- `432` 已有临时 settings 注入。
- `924、977、1266` 已有 BeforeTool 解析与决定翻译。
- `mesh/agent/transport/acp.go:111、146、174、234、453–559` 已有 ACP 初始化、权限回复、事件解析。
- `Core/Bot/BotCLIStreamParser+Adapters.swift:125–185` 有独立 stream-json 解析。

**缺口**：BeforeTool 返回 allow 后，默认模式下仍可能在终端弹出权限确认。必须把 `singlePromptApproval` 单独验收。不能为了消除重复询问自动打开 `--yolo`。

### agy

- `mesh/agent/adapters/agy/adapter.go:71–83、1597、2113` 已有事件匹配、转换与决定回复。
- `256–261、382–423` 会创建 `.agents/plugins/airtty` 文件，并修改 Git `info/exclude`。
- `Core/Bot/BotCLIInvocationBuilder.swift:122–136` 已处理 `--print` 参数。
- `Core/Bot/BotCLIStreamParser+Adapters.swift:264–277` 已有流解析。
- `docs/refactor/phase-0-evidence/cli-help/agy.txt:36–41` 记录了 `--resume`、会话级 `--settings` 和 ACP。

**这里与 PLAN 有直接冲突。** 现有插件方案即使最后可以清理，也会修改用户仓库配置。

建议先验证会话级 settings 是否真的支持注入审批 hooks。若不支持，优先采用 ACP。无法满足隔离要求时，该版本不得声明受管 L1 可用。

删除现有安装插件目录、修改 Git 排除项的生产路径。

### OpenCode

- `mesh/agent/adapters/opencode/adapter.go:295–376` 有本机 loopback server 启动补丁。
- `488–550、711、850` 已处理 `permission.asked` / `permission.replied`。
- `mesh/agent/adapters/opencode/sse_client.go:372、612、694` 已支持事件监听、回复和 API 路由探测。
- `Core/Bot/BotCLIInvocationBuilder.swift:138–157` 已有 `run --format json` 与 `--session`。
- `Core/Bot/BotCLIStreamParser+Adapters.swift:186–263` 已有 JSON 解析。

这部分是现有五个 Adapter 中值得充分复用的一套实现。

需要新增真实 server 生命周期、首次 handshake、断线后查询未决权限、SSE 重订阅、执行会话映射和进程清理。

不能默认 `opencode run --format json` 也拥有嵌入式 server 的审批能力。

---

## 2.4 Claude Code 首个完整闭环

这是我建议 Claude 起草 P3-00 时优先审查的部分。

### 现有两个确定的断点

#### 断点 A：默认 HTTP hook 路由没有接上

`mesh/agent/adapters/claude/adapter.go:35–43、344–370` 生成的默认原生 HTTP hook 包括：

```text
/hooks/claude/permission-request
/hooks/claude/pre-tool-use
/hooks/claude/post-tool-use
...
```

当前 netd hook listener 在 `mesh/netd/agent_broker_control.go:127–134` 只注册：

```text
POST /v1/events
POST /v1/approvals/wait
```

这两端不能直接通信。

建议首版本统一采用现有 `airtty-hook-bridge` 命令方式，显式指定经过验证的 bridge 路径。原生 HTTP 路径只有在增加完整的厂商协议处理器并通过测试后才开放。

#### 断点 B：命令桥中的 PreToolUse 当前是非阻塞事件

- `mesh/agent/adapters/claude/adapter.go:388–398` 将 PreToolUse 配成 `turn.working`，命令方式还使用普通事件超时。
- `mesh/cmd/airtty-hook-bridge/adapter_dispatch.go:105–138` 将这种组合解析成非阻塞 `InboundToolBefore`。
- `mesh/agent/adapters/claude/adapter.go:554–567` 只有收到 `InboundApprovalRequest` 才构造审批。

因此现有代码能够显示工具活动，不足以证明它已经拦截工具调用。

### 推荐最小实现

```text
SessionManager.Create
  → Discover + CapabilityCheck
  → 持久化 Session / Attempt / LaunchRequest
  → 启动专属 Hook 授权
  → PrepareSession 临时 settings
  → PTY 或 Headless Process
  → PreToolUse 阻塞进入 Broker
  → PolicyEngine
  → 自动决定或手机/Mac 决定
  → TranslateDecision 返回 CLI
  → PostToolUse / 结构化结果
  → 持久化事件并更新 Session
```

具体建议：

1. **交互与 headless 共用阻塞审批路径。** 首选显式 `--adapter claude --event PreToolUse`。PermissionRequest 仅用于能可靠识别和关联的补充审批，防止同一个工具出现两张卡。
2. **Headless 使用 `-p --verbose --output-format stream-json`。** 首轮先关闭 partial messages，完成稳定解析后再扩展。
3. **命令桥必须随发行包提供。** 验收使用安装后的实际 bridge 路径，不能依赖开发机器 PATH。
4. **审批配置失败时拒绝受管启动。** 不允许出现只注入 `AIRTTY_HOOK_TOKEN`，却没有安装实际 hook 的受管会话。
5. **为每次 Attempt 分配独立授权。** 仅允许事件上报和等待审批，不能读取其他会话、提交决定或取得控制权。
6. **保存厂商会话引用。** 在初始化和结构化结果中提取真实 `session_id`，仅由 Adapter 内部使用。
7. **真实执行结果独立确认。** 允许后由 PostToolUse、失败事件、结构化结果确认工具状态。
8. **取消、超时或桥失联必须实测工具未执行。** 单元测试返回 deny JSON 不能代替这项验收。

### 特别注意 Claude 的失败语义

当前 `mesh/agent/adapters/claude/manifest.json:9–19` 已声明 `failModeOnTimeout: fail_open`。

Claude Code 当前官方文档也说明，PreToolUse 超时或错误默认可能继续进入正常权限流程，支持的版本可以通过 `onFailure: "block"` 加强约束。PermissionRequest 的触发还取决于权限模式和宿主。详见 [Claude Code Hooks 官方参考](https://code.claude.com/docs/en/hooks) 和 [Headless 官方说明](https://code.claude.com/docs/en/headless)。

**不能据此直接认定仓库记录的 2.1.337 具有全部这些行为。** P3-01 必须针对真实版本做故障注入，包括杀 bridge、杀 Broker、返回无效输出、超时，以及已有用户配置允许该工具的情况。

如果 CLI 无法保证失败时阻止动作，该运行方式不能公布为强制审批模式。

### 另一个容易遗漏的解析缺口

`mesh/agent/transport/claude_stream.go:15–30` 有意忽略了 `session_id`、`usage` 等字段。`371–398` 对未知类型返回错误，并且全流解析会累积所有结果。

而 Swift 当前在 `Core/Bot/BotCLIInvocationBuilder.swift:57–68` 开启了 `--include-partial-messages`。

迁到 Go 时要补：

- `stream_event`、真实返回的其他记录类型。
- 每行增量消费和有界缓冲。
- 厂商会话引用提取。
- 可识别的限额和使用量字段。
- 未知观察事件的兼容处理。
- 审批相关未知消息的安全拒绝。

---

# 三、审批状态机

这是 P3-00 风险最高的部分。

## 3.1 当前审批链的实际状态

| 环节 | 当前证据 | 问题 |
|---|---|---|
| Broker 本地审批 | `mesh/agent/broker.go:465–637` | 已有自动策略、等待和超时 |
| Broker 单次裁定 | 同文件 `643–716` | 单进程互斥有效，缺持久化恢复 |
| Mac 决定 | `WB/WorkbenchBrokerCoordinator.swift:121–148` | 直接调用本地 Resolve |
| Mac 本地规则 | `App/macOS/App/AppModel+WorkbenchSessions.swift:246–302` | 可在后端确认前移除审批和记录授权 |
| 服务端决定 | `mesh/server/handlers_inbox.go:791–914` | 先写 approved / denied，再下发 |
| WS 下发 | `mesh/server/signal.go:240–253` | 已有发送端 |
| netd WS 接收 | `mesh/netd/daemon.go:3237–3247、3337–3396` | 未见 `approval_decision` 消费分支 |
| iOS 提交 | `App/iOS/Cockpit/MobileServerAPIClient+Cockpit.swift:66–101` | 所有 2xx 均视为 accepted |
| iOS 展示 | `App/iOS/Cockpit/CockpitInboxStore.swift:157–179` | accepted 后立即显示已允许或拒绝 |
| inbox ACK | `mesh/server/handlers_inbox.go:1067–1121` | 只记录命令 ACK，缺少 Broker 裁定结果 |

此外，当前 Go 生产代码中可以找到 `/api/v1/events/ingest` 的服务端处理器，但未找到 netd 对应的完整上报调用链。

所以 P3-04 的实际工作量包括**生产发送端、接收端、可靠投递、业务回执，以及两端状态迁移**。

## 3.2 唯一裁定者

建议契约明确规定：

> 每个 Approval 在创建时绑定唯一 `brokerNodeID`。任何设备、服务端、通知处理器、调度器只能提交决定建议。只有绑定的 Broker 能提交最终裁定。Broker 身份在该项审批生命周期内不可变。

服务端不得根据以下信息推断裁定节点：

- 执行位置。
- 当前在线的 Mac。
- 发起审批的客户端。
- Workspace 所在机器。
- 最后一次连接的节点。

`PLAN.md:328` 和 `TASKS.md:172` 中“目标为运行 Agent 的节点”的旧表述应统一修订为 `brokerNodeID`。

## 3.3 建议状态机

保留 PLAN 指定的主状态，补上每个状态的精确定义。

```text
                         ┌─ Applied
Pending ── DecisionSubmitted ── Rejected
   │                     ├─ Expired
   │                     └─ SessionEnded
   │
   ├─ Expired
   └─ SessionEnded
```

| 状态 | 意义 | 谁能确认 |
|---|---|---|
| Pending | 存在真实等待中的动作 | Broker |
| DecisionSubmitted | 决定已可靠保存，等待 Broker 处理 | 服务端或本地提交入口记录 |
| Applied | Broker 接受该决定并完成对应审批处理 | Broker |
| Rejected | 决定因上下文失效、撤销等不可恢复原因未被采用 | Broker |
| Expired | 未在截止时间内获得有效裁定 | Broker |
| SessionEnded | 原执行实例结束或无法重新绑定 | Broker |

**建议把用户拒绝与协议拒绝分开。**

```text
status = Applied
decision = deny
```

表示用户拒绝已经生效。

```text
status = Rejected
reason = staleAttempt
```

表示提交的决定不能应用到当前动作。

另设：

```text
toolExecution = unknown | started | succeeded | failed | blocked
```

Broker 已经允许该请求，不能证明厂商 CLI 已经执行了命令。对于命令桥，写出回复后也可能发生进程退出或传输中断。只有收到真实工具事件，才能显示执行结果。

建议自动策略也走同一个裁定记录和审计机制，但直接完成的自动决定无需生成手机待办。

### 撤销规则

- 停止 Session、结束 Attempt、账号失效、撤销主机授权时，使未决审批立即不可用。
- 撤销 Workspace 授权只影响后续尚未裁定的动作。
- 撤销一项已提交但未裁定的决定，需要 Broker 按同一版本条件处理。
- 已经生效的批准不能承诺撤回已产生的文件或命令副作用。
- 决定被其他设备抢先采用时，失败提交记录为 `alreadyDecided`，不得覆盖原终态。

## 3.4 审批 wire 最小字段

建议扩展 `mesh/proto/agent_protocol.go:522–542、593–603`。

```text
ApprovalEnvelope
  approvalID
  ownerID
  brokerNodeID
  brokerEpoch
  executionLocationID
  workspaceID?
  sessionID
  attemptID
  runID?
  taskAttemptID?
  processGeneration
  actionDigest
  actionKind
  toolName
  previewRedacted
  riskLevel
  policyTier
  allowedScopes
  nonce
  createdAt
  expiresAt
  revision
  status
```

```text
DecisionSubmission
  submissionID
  approvalID
  expectedRevision
  brokerNodeID
  attemptID
  actionDigest
  nonce
  decision
  requestedScope
  actorDeviceID
  signedAt
  signature
```

```text
BrokerReceipt
  receiptID
  approvalID
  submissionID
  brokerNodeID
  attemptID
  finalStatus
  effectiveDecision
  effectiveScope
  reasonCode
  resolvedAt
  revision
```

`actionDigest` 应对规范化的完整动作计算，覆盖工具、参数、工作目录、目标及必要上下文。建议用带随机性或密钥保护的摘要，避免服务端从低熵动作摘要猜测原命令。

### 当前签名需要升级

`mesh/server/inbox_models.go:336–351` 和 `App/iOS/Cockpit/ApprovalDecisionSigner.swift:55–58` 当前签名覆盖审批 ID、allow、scope、nonce、时间戳。

建议新签名域 `airtty-approval-v2` 同时绑定：

- 账号与设备。
- Broker。
- 会话和 Attempt。
- 动作摘要。
- 截止时间与版本。
- 唯一提交 ID。

服务端验证设备授权，Broker 重新验证绑定关系与决定合法性。`brokerNodeID` 对应节点必须真实存在、属于该账号、已经批准。

当前 `mesh/server/handlers_inbox.go:95–129` 对不存在的可选 Node 或 Workspace 会返回成功。审批路由不能直接复用这个宽松语义。

## 3.5 手机与 Mac 同时决定

建议采用**至少一次投递，单次业务裁定，幂等返回原结果**。

示例：

```text
10:00:00.000  Broker 创建审批 A，revision=1

10:00:01.000  手机提交 allow，submission=M
10:00:01.010  Mac 提交 deny，submission=D

10:00:01.020  Broker 事务接受 D
10:00:01.021  审批 A 已裁定，revision=2
10:00:01.050  M 到达 Broker，返回原裁定及 alreadyDecided

最终
  手机显示已由 Mac 拒绝
  Mac 显示拒绝已生效
  CLI 只收到一次有效拒绝
```

裁定顺序按 Broker 成功提交事务的顺序，不能按手机时间戳、APNs 时间或服务端首先收到哪一个请求决定。

建议 SQLite 事务同时完成：

1. 校验账号、节点、权限、Attempt 和动作摘要。
2. 校验截止时间与等待上下文。
3. 对审批当前状态执行条件更新。
4. 写入唯一决定与审计事件。
5. 写入回执 outbox。

事务失败不允许向 CLI 回复 allow。

相同 `submissionID` 重试必须返回原处理结果。相同 ID 携带不同内容应拒绝。不同提交竞争同一审批，只允许一项被采用。

### Mac 离线审批

我建议允许 Broker 所在 Mac 在服务端不可达时，通过本地认证 IPC 提交决定。

这需要在契约中明确为统一 `SubmitDecision` 的本地传输方式。它与手机决定进入同一 Broker 事务，恢复联网后补发最终回执。

如果坚持所有决定必须经过服务端，则必须明确服务端断线期间 Mac 也无法完成审批。这个选择需要用户确认。

## 3.6 事件不丢失与重新同步

当前实现存在三个独立问题。

### 问题一：Broker 订阅缓冲满会丢事件

`mesh/agent/broker.go:399–409`：

```go
select {
case sub.ch <- cloneAgentEvent(ev):
default:
    sub.dropped.Add(1)
    b.totalDropped.Add(1)
}
```

netd 的二级 ring 也只有 512 条。

- `mesh/netd/agent_broker_control.go:25–28、258–292`
- `mesh/netd/agent_broker_control_test.go:469–500`
- `docs/refactor/BACKLOG.md:33`

如果事件在到达二级 ring 前已经丢失，扩大 ring 没有解决永久遗漏问题。

### 问题二：当前序号存在冲突

- `mesh/agent/adapters/claude/adapter.go:540–546` 创建事件时没有设置 Seq。
- `mesh/proto/agent_protocol.go:463` 允许 Seq 为 0。
- `mesh/agent/broker.go:445–456` 只对大于 0 的序号做序列去重。
- `mesh/server/inbox_models.go:102–108` 有 `(userID, sessionID, seq)` 唯一索引。
- `mesh/server/handlers_inbox.go:344–355` 遇到同一序号直接判定重复。

如果后续直接把多个 Seq 为 0 的 hook 事件投递给服务端，同一 Session 的事件可能互相覆盖语义。

### 问题三：按 Session 查询与全局查询使用不同游标

`mesh/netd/agent_broker_control.go:303–332`：

- 全局查询使用 `streamSeq`。
- Session 查询使用 `event.Seq`。
- 缺口判断主要在全局查询执行。

序号为 0 的事件还可能被 Session 查询直接跳过。

### 推荐方案

先写事件日志，再通知订阅者。

```text
Session / Approval 状态变更
         │
         ▼
SQLite 事务
  ├─ 更新当前状态
  ├─ 写入 agent_events
  └─ 写入 delivery_outbox
         │
         ▼
EventBus 唤醒订阅者
  ├─ Mac / SSHMonKit
  ├─ 服务端投递器
  └─ 本机审计与配额
```

需要三个独立标识：

| 标识 | 用途 |
|---|---|
| `eventID` | 全局去重 |
| `sessionSeq` | 单个 Session 内严格递增，由 SessionManager 统一分配 |
| `streamCursor` | 订阅流恢复位置 |

厂商事件序号、RPC ID 和终端字节偏移都不得直接充当 AirTTY 事件序号。

现有 P2 SSE 已有可复用设计：

- `mesh/connsvc/http_events.go:17–52`，`Last-Event-ID` 与 epoch。
- `mesh/connsvc/events.go:191–225`，原子注册订阅、快照和游标恢复。

建议沿用相同的游标和快照语义，Agent 使用独立的持久化事件来源，并按 P2 的连接客户端统一管理订阅生命周期。

具体规则：

- 缓冲满时可以关闭慢订阅，客户端从最后确认游标续接。
- 游标过旧、实例变化时返回 `snapshotRequired`。
- 快照至少包含当前 Session、活跃 Attempt、全部未决审批、最近终态和配额。
- 只有 `snapshotEnd(watermark)` 完成后客户端才能提交新游标。
- 审批和终态必须保留到可靠投递及对账完成。
- 普通过程日志允许按保留策略压缩，必须明确告知历史缺口。
- 磁盘写入失败时暂停需要可靠审批的任务，不允许丢弃后继续执行。

这样可以同时满足内存有界和关键状态不永久遗漏。

## 3.7 服务端 inbox 与时钟

BACKLOG 中的时钟问题已在当前代码再次确认。

| 文件 | 当前行为 |
|---|---|
| `mesh/server/server.go:163–174` | 提供 `nowUTC()` 和测试注入时钟 |
| `mesh/server/handlers_inbox.go:299、560、724、1015、1079` | HTTP 路径使用注入时钟 |
| `mesh/server/signal.go:382、408` | WS 重连使用 `time.Now().UTC()` 并传入补发 |
| `mesh/server/handlers_inbox.go:1124–1140` | 按传入时钟判断命令过期，最多查询 64 条 |
| `mesh/server/inbox_test.go:959–1094` | 已有在线 WS、离线 pull、重连补发用例 |

建议保留现有路由，调整业务语义。

| 接口 | 建议行为 |
|---|---|
| `POST /api/v1/events/ingest` | 幂等写入脱敏事件，验证 Broker 归属 |
| `GET /api/v1/inbox/pending` | 返回待处理、已提交待裁定、必要的终态增量 |
| `POST /api/v1/approvals/{id}/decide` | 返回 202 和 submissionID，表示已可靠提交 |
| `GET /api/v1/nodes/{id}/inbox` | 分页拉取未完成投递 |
| `POST /api/v1/nodes/{id}/inbox/{cmdId}/ack` | 仅表示接收方已持久化命令 |
| 新增 Broker receipt 接口 | 由绑定 Broker 提交正式裁定，幂等更新服务端投影 |

统一时间规则：

- 服务端 HTTP、WS 重连、定期补发和清理统一使用 `s.nowUTC()`。
- Broker 拥有最终审批截止时间判断权。
- 客户端时间仅用于签名校验和倒计时。
- 建议保持默认审批时限 5 分钟，CLI 外层超时必须严格大于 Broker 时限及通信余量。
- 当前 `mesh/server/inbox_models.go:22` 命令 TTL 为 15 分钟。决定可执行期限必须受审批截止时间限制，过期后仍允许查询和回传原结果。
- WS 发送成功只表示进入发送队列。未收到持久化 ACK 继续补发，未收到最终回执继续对账。
- 超过 64 条要持续翻页，不能等下一次重连。
- 账号撤销、设备删除、Broker 被替换时禁止旧命令继续生效。

`mesh/server/handlers_inbox.go:563–572` 目前会在读取 inbox 时直接写审批Expired。建议改成服务端的“已过提交期限”投影，等待 Broker 终态，避免离线期间已批准的动作被服务端错误覆盖。

## 3.8 Workspace 授权与通知隐私

这里发现两个值得单独列为高风险的问题。

### Workspace 授权目前键值没有 Workspace ID

`WB/WorkbenchModels.swift:123–127`：

```swift
"\(nodeID.uuidString):\(agentKind.rawValue):\(toolName.lowercased())"
```

这会把不同 Workspace 中的同类工具混到一起。

`App/macOS/App/AppModel+WorkbenchSessions.swift:246–252、272–275` 还在客户端自行保存和匹配授权。

`WB/Bots/AppModel+WorkbenchBots.swift:339–347` 可以同时将 Bot 切到 autonomous。

建议全部删除客户端策略裁定。Workspace 授权只能由 Broker 创建、查询和撤销。

Go 也需要进一步收紧：

- `mesh/agent/broker.go:694–708` 当前对非 Shell 工具可能只匹配工具名称。
- `mesh/cmd/airtty-hook-bridge/adapter_dispatch.go:254–268` 传给 Broker 的 Command 是脱敏预览。
- `mesh/agent/policy.go:116、175、197` 已有字面授权、撤销和策略执行基础。

**不得用截断后的预览作为批准动作的精确匹配依据。** 应使用完整动作生成的内部授权指纹，并限制在账号、Workspace、引擎、工具和允许的资源范围内。Tier C 及高风险请求强制单次审批。

### APNs 当前仍可能携带命令预览

`mesh/server/apns.go:246–263、289–300` 会把预览放入通知正文或 payload，仅在部分高风险配置下清空。

建议所有风险等级统一：

- 锁屏显示通用提醒、风险级别和必要的非敏感标识。
- APNs 不携带完整命令、脱敏命令、路径或可直接复用的审批授权材料。
- 打开通知后重新鉴权并拉取当前审批。
- Watch 只开放明确支持的低风险决定。
- 高风险动作要求进入 App 查看上下文。

---

# 四、远端运行模式

这里需要纠正一个分类。

**PLAN 定义的是三种远端模式，加上本机共四种部署方式。**

依据：

- `PLAN.md:312–314、322–324`
- `TASKS.md:61、167–169`
- `docs/refactor/cards/P2-00-interface.md:20、591–596`

## 4.1 建议模式矩阵

| 项目 | 本机 | 远端已有 netd | 零安装 SSH | SSH + 远端托管程序 |
|---|---|---|---|---|
| 建议枚举 | `local` | `remoteNetd` | `sshEphemeral` | `sshHosted` |
| CLI 进程所在 | 本机 | 远端 | 远端 | 远端 |
| 生命周期宿主 | 本机 netd | 远端 netd | SSH 通道关联进程 | 远端托管程序 |
| Session 权威 | 本机 netd | 远端 netd | 发起 Mac netd | 远端托管运行时或其管理 netd |
| Broker | 本机 | 远端 | 发起 Mac | 取决于托管程序能力 |
| Mac App 被杀 | 保持 | 保持 | Mac netd 存活时可保持 | 保持 |
| Mac 睡眠 | 本机执行暂停 | 继续 | 无持续保证 | 远端进程继续 |
| SSH 断线 | 不适用 | 不依赖发起端 SSH | 无持续保证 | 可重附着 |
| 手机独立审批 | 本机 Broker 须在线 | 可以 | Mac Broker 须在线且隧道正常 | 需独立审批通道 |
| 恢复原进程 | netd 存活时 | 远端 netd 存活时 | 不承诺 | 核验宿主和进程身份后 |

### 模式 A：本机

复用：

- `mesh/netd/agent_local_pty_control.go:62–140`
- `mesh/ptyhost/launch.go:20–25、79–104`
- `mesh/ptyhost/process_unix.go:39–49`

当前 `/v1/agent/local-pty` 接受任意命令、环境变量和可选 Hook 注入。它适合作为迁移起点。

正式受管 Agent 必须通过 SessionManager 构造启动参数，普通 shell 继续走 P2 的 PTY API。

`mesh/netd/agent_broker_control.go:458–460` 已限制 iOS 和 sandbox in-process 运行本机 hooks。P3 需要明确能力差异。iOS/MAS 可以作为客户端管理远端受管会话，不能默认拥有与 Direct 版相同的本机 CLI 托管能力。

### 模式 B：远端已有 netd

这是最完整的远端形态。

```text
Mac / iPhone
     │ Mesh
     ▼
远端 netd
  ├─ SessionManager
  ├─ PTY / Structured Process
  ├─ Broker
  ├─ SQLite
  └─ 服务端同步
```

必须保证：

- 发起 Mac 离线不影响远端运行。
- 手机可以直接决定远端 Broker 的审批。
- 远端引擎探测使用远端环境。
- 配额读取使用远端 CLI 的账号与配置。
- 两台设备附着时仍遵守 P2 控制权。
- 远端 netd 被杀后重新核验原进程，不伪造恢复。

### 模式 C：零安装 SSH

现有 `mesh/sshcore/reverse_hook_tunnel.go:40–62、133–144、247–262、351–398` 已有反向转发基础。

```text
远端 Claude
   │ Hook
   ▼
远端 127.0.0.1 临时端口
   │ SSH -R
   ▼
Mac netd Broker
   │
服务端 → 手机
```

这里有一个 PLAN 尚未解决的实际依赖：

**远端没有 `airtty-hook-bridge` 时，谁负责执行 Hook？**

仅建立 `-R` 无法让远端自动拥有命令桥。

Claude 首版可以选择：

1. 在 Mac Broker 增加 Claude 原生 HTTP 的专用翻译路由，远端通过临时 settings 直接调用反向端口。
2. 经 SSH 上传经过验证的临时 bridge，结束后清理，不常驻、不安装服务。

我更推荐第一个方案用于 Claude 的严格零安装模式，但必须实测该版本 HTTP hook 的拒绝、超时和失败行为。若无法满足可靠拦截，应明确降低能力或拒绝受管启动。

另外，当前反向隧道默认空闲超时为 6 分钟，见 `reverse_hook_tunnel.go:22–23`，而 Claude manifest 默认 hook 超时是 600 秒。两者必须由统一超时预算约束。

验收应覆盖：

- 禁止 SSH 端口转发。
- 远端 CLI 未安装、未登录。
- 远端没有可执行临时目录。
- 审批等待中 SSH 断开。
- Mac 睡眠。
- 原进程是否仍存在无法确定。
- 重连后新进程不得接收旧审批或旧输入。

零安装模式对 SSH 断开后的结果应允许 `lost / unknown`，禁止直接自动重启可能已执行过的任务。

### 模式 D：SSH + 远端托管程序

这是 P2-00 U4 明确要求的第三种远端模式。

现有 `mesh/ptyhost/handle.go:3–11` 接口可以作为进程接入边界。建议复用远端 netd 的进程管理组件，通过 SSH exec 使用 P2 帧协议。

还要分清两项保证：

1. **远端进程持续运行。**
2. **Mac 离线后，手机仍能批准新的动作。**

只在远端增加 PTY 托管程序可以完成第一项。第二项需要远端独立 Broker 和可到达服务端的认证通道，或者其他独立可信转发节点。

建议首版明确分级：

| 托管能力 | 保证 |
|---|---|
| `hostedProcess` | 远端保存进程、身份、回放，SSH 重连后重新接管 |
| `hostedApproval` | 远端可独立等待与裁定，具备可验证的跨设备投递路径 |

如果远端托管程序没有设备身份，建议 `brokerNodeID` 仍归管理 Mac，并明示离线期间审批暂停、等待重连或超时拒绝。

不能把没有身份、只有 SSH 通道的临时程序虚构成 Mesh 节点。

### 托管程序独立验收

除正常执行外，还应单独验证：

- 首次部署、签名或校验、按主机禁用。
- 受限用户、目录权限和版本不兼容。
- SSH 断开、Mac 睡眠、iPhone 被杀后的重附着。
- 远端托管程序被杀、远端重启。
- 等待审批期间断线。
- 升级和卸载不会误杀长期任务。
- 账号注销、设备撤销和旧接管令牌失效。

---

# 五、P3-00 应交付哪些接口

`TASKS.md:157–158` 已经明确主要产物。我建议在此基础上把接口按职责再拆清楚。

## 5.1 Adapter

以下为讨论用接口轮廓，具体 Go 类型和 Swift protocol 由 Claude 契约卡确定。

```go
type AirTTYAgentAdapter interface {
    Descriptor() EngineDescriptor
    Discover(ctx context.Context, target Target) (Discovery, error)
    Capabilities(ctx context.Context, target Target) (Capabilities, error)

    PrepareSession(spec LaunchSpec) (LaunchPlan, error)
    ParseStream(line []byte, ctx EventContext) (Translation, error)
    TranslateInbound(raw []byte, kind InboundKind) (Translation, error)
    TranslateDecision(ctx ReplyContext, d Decision) (Reply, error)

    PrepareResume(spec ResumeSpec) (LaunchPlan, error)
    ReadQuota(ctx context.Context, target Target) (QuotaResult, error)
}
```

`LaunchPlan` 必须区分交互 PTY、结构化 stdio、双向 RPC、嵌入式 server。

Adapter 负责厂商协议与参数翻译。SessionManager 负责分配身份、进程托管、取消、恢复和清理。

现有 `mesh/agent/transport` 已依赖 `mesh/agent`。设计接口时要避免让 `agent` 反向导入 `transport` 造成 Go 循环依赖。建议共享 DTO 放在 `mesh/proto` 或低层独立契约包，具体组装放在 netd 或独立 runtime 包。

## 5.2 SessionManager

| 操作 | 最小语义 |
|---|---|
| `Create` | 使用 clientRequestID 幂等创建 Session 与初始 Attempt |
| `List` / `Get` | 按账号、Location、Workspace、状态查询 |
| `Attach` | 附着已存活执行实例，校验身份与代次 |
| `Detach` | 释放客户端附着，保留运行 |
| `Send` | 指定 Session 和预期 Attempt，返回实际接收层级 |
| `CancelTurn` | 取消当前工作轮次 |
| `Stop` | 停止指定执行实例并终止未决审批 |
| `Resume` | 使用明确厂商引用创建新的 Attempt |
| `Reconcile` | 重启后核验 durable record 与实际进程 |
| `Subscribe` | 获取快照与可恢复事件流 |

Create、Resume、Stop、Send 都需要请求幂等键和明确的目标身份。

尤其要区分：

- Transport 已接受输入。
- PTY 宿主已接受输入。
- Agent 已确认收到消息。

通过 PTY 粘贴文本只能证明前两个层级时，客户端不得显示“Agent 已收到”。

## 5.3 EventBus 与版本协商

建议扩充现有 `mesh/proto/agent_protocol.go:189–198` 的六类固定事件：

```text
session.created
session.stateChanged
attempt.started
attempt.exited
attempt.lost
turn.started
turn.updated
turn.completed
turn.failed
approval.requested
approval.submitted
approval.resolved
tool.started
tool.completed
tool.failed
quota.updated
resume.scheduled
resume.started
resume.failed
```

事件载荷采用明确版本的类型化 union。保留原有 transcript 作为展示数据，逐步移除以 transcript ring 推导业务事实的路径。

复用已存在的：

- `mesh/connsvc/control_protocol.go:12–35`
- `mesh/netd/connsvc_hooks.go:31`
- `docs/refactor/cards/P2-11-interface.md:19–27`

在同一个 `/v1/conn/hello` 上增加 Agent 能力，例如：

```text
agent.sessions
agent.headless
agent.events.resume
agent.approval.v2
agent.quota
agent.remoteHosted
```

控制面协议版本、Agent 事件版本、审批签名版本以及厂商协议版本需要分别表达。

没有经过能力协商的旧客户端不得提交新审批协议的决定。

## 5.4 P3-00 需要附带的测试替身和 golden

建议接口卡本身就交付以下夹具约定：

- FakeClock。
- FakeProcessHost。
- FakePTYHandle。
- FakeStructuredTransport。
- FakeBrokerDelivery。
- FakeEventStore。
- 五引擎原始事件与预期规范化结果。
- Go / Swift 共享审批签名和序列化向量。
- 过期、相反决定、重复投递、迟到回执、错误 Attempt。
- 旧客户端、新字段、未知枚举和协议版本错误。

这样后续实现卡可以真正并行，减少依赖真实 CLI 调试整个系统。

---

# 六、建议重新切分执行顺序

当前 `TASKS.md:58–67` 的方向正确，但 P3-02、P3-03、P3-04 单卡跨度明显过大。P3-05 的并行安排也与用户选定的 Claude 纵向闭环顺序有冲突。

我建议保留当前主编号，在下面拆子卡。

## 第一组：本机 Claude 完整运行

| 卡号 | 唯一目标 | 依赖 | 关键验收 |
|---|---|---|---|
| P3-00 | 契约与共享 golden | P2-08，允许提前起草 | 四项前置、状态机、失败场景通过审查 |
| P3-01a | 唯一 Catalog、发现和能力探测 | 00 | Claude 版本、登录、路径、能力准确 |
| P3-01b-1 | Claude 临时配置与 bridge | 01a | 真实 Hook 抵达，配置无残留 |
| P3-01b-2 | Claude headless 流和恢复引用 | 01a | 真实 NDJSON 一轮、失败、明确恢复 |
| P3-02a | SQLite 身份与幂等启动记录 | 00 | 重复请求不重复启动 |
| P3-02b | 本机交互 PTY SessionManager | 01b-1、02a | 真实 Claude PTY，App 重启可附着 |
| P3-02c | Headless 进程托管 | 01b-2、02a | 流式输出、取消、退出、无僵尸进程 |
| P3-02d | 持久化 EventBus 和快照 | 02a | 溢出、断线、实例变化均可恢复 |

可并行：

- P3-01a 与 P3-02a。
- P3-01b-1 与 P3-01b-2。
- P3-02b、02c、02d 在共享接口冻结后分文件实施。

**第一道门**：真实 Claude 在本机交互、headless 均完成一轮，所有事件携带真实 Session 与 Attempt 身份。

## 第二组：真实审批与手机闭环

| 卡号 | 唯一目标 | 依赖 |
|---|---|---|
| P3-04a | Broker 持久化、唯一裁定与授权隔离 | 02a |
| P3-04b | Claude 两种执行方式真实拦截与结果翻译 | 02b、02c、04a |
| P3-04c | 服务端提交、inbox、ACK、receipt 和统一时钟 | 00 |
| P3-04d | netd 事件上报、WS 消费与可靠重投 | 02d、04a、04c |
| P3-06a | SSHMonKit Agent 客户端、订阅和投影 | 00 |
| P3-06b | Mac Claude 创建、附着和实际决定 | 02b、02c、06a |
| P3-07a | Mac、iPhone、Watch 审批卡原型审查 | 00 |
| P3-07b | Mac、iPhone 真实审批和通知接线 | 04d、06a、07a |
| P3-04e | 竞态、溢出、断线、重启综合验证 | 04b、04d、07b |

服务端、Swift 客户端、审批原型可以在 Go 本机实现期间独立推进。原型依旧按 PLAN §5 流程审批。

**第二道门**：

- Mac 发起工具调用，iPhone 锁屏进入审批，允许后真实执行。
- 拒绝后验证实际副作用不存在。
- 手机离线时 Mac 可以处理。
- 手机与 Mac 同时给出相反答案，只生效一次。
- 重启、丢回执、重复提交、旧事件重放都不产生第二次执行。

## 第三组：Claude 远端

| 卡号 | 唯一目标 | 依赖 |
|---|---|---|
| P3-03a | Mesh 远端 SessionManager | 第二道门 |
| P3-03b | 零安装 SSH + ReverseHookTunnel | 第二道门 |
| P3-03c | 远端托管程序部署与 PTY Handle | 第二道门 |
| P3-03d | 托管模式审批、恢复和接管 | 03c |
| P3-03e | 四种部署方式故障验收 | 03a、03b、03d |

03a、03b、03c 可以由不同文件归属的执行代理并行。

**第三道门**：Claude 本机两种执行方式、手机审批、断线恢复和远端模式全部完成。

用户决定中的“远端两种模式”建议解释为远端 netd 和零安装 SSH 两条主要启动路径。P2 U4 的远端托管程序仍需在 P3 单独验收，不应因此消失。

## 第四组：扩展四引擎

建议把原 P3-01b 改成独立验收门和四张实现卡，避免一张卡同时承担验收与扩展。

| 卡号 | 目标 |
|---|---|
| P3-01c | Codex Adapter + app-server |
| P3-01d | Gemini Adapter + ACP |
| P3-01e | agy Adapter + 无仓库修改的隔离方案 |
| P3-01f | OpenCode Adapter + HTTP/SSE 审批 |
| P3-01g | 五引擎能力矩阵与一致性验证 |

四个 Adapter 可以并行，前提是：

- 从 Claude 闭环中提炼出的共享接口已冻结。
- ACP 客户端等共享文件由一个子任务独占。
- 其他 Adapter 不自行扩展公共契约。
- 每个引擎都提交真实允许、拒绝和恢复证据。

## 第五组：配额、续跑、迁移与删除

| 卡号 | 唯一目标 |
|---|---|
| P3-05a | Go 配额归一化、目标账号隔离 |
| P3-05b | CLI 原生来源和远端采集 |
| P3-05c | 真正调用 SessionManager.Resume |
| P3-05d | 调度器崩溃、重复启动和跨引擎交接验证 |
| P3-06c | 全量迁移 Swift Bot、发现、配额调用方 |
| P3-06d | 删除旧实现、清理相关 allowlist |
| P3-07c | Watch 能力与最终三端验收 |
| P3-08 | 五引擎冒烟、端到端、故障矩阵和阶段报告 |

配额字段和订阅 schema 可以提前确定。实际自动续跑实现放在 Claude 闭环和四引擎扩展之后，更符合用户已定顺序。

---

# 七、计划还缺少的高风险事项

## 7.1 调度器崩溃后的重复启动

当前：

- `mesh/agent/resume_scheduler.go:650–695` 先设置 Dispatched 并持久化，再执行回调。
- `mesh/netd/resume_control.go:155–178` 回调仅发布合成思考事件。

未来直接把回调替换成启动进程仍然存在两个崩溃窗口。

```text
已记录派发 → 尚未启动 → 崩溃
已启动进程 → 尚未记录成功 → 崩溃
```

建议使用：

```text
launchRequestID
  → 持久化启动意图
  → 执行宿主按相同 ID 启动或返回已启动实例
  → 记录实际进程句柄和身份
  → 提交 running
```

重启后先 `Reconcile`。无法确认原进程状态时，进入 `unknown`，禁止自动重复执行。

此项必须进入 P3-02a 的基础设计，不能等到 P4 才补。

## 7.2 配额与续跑身份

`mesh/netd/quota_control.go:38–41` 当前配额键只有 `nodeID + agentKind`。

同一机器可能存在：

- 不同 AirTTY 账号。
- 不同 CLI 用户。
- 多个配置目录。
- 同一引擎不同供应商或订阅账号。

建议最少使用：

```text
ownerID + locationID + engine + credentialProfileID
```

配额结果需要区分：

- 权威剩余窗口。
- 重置时间。
- 上下文使用量。
- 会话成本。
- 仅检测到限流。
- 无法读取。
- 过期快照。

没有真实窗口数据时不能显示伪造的百分比。终端文字识别只作为提示，未经二次确认的提示不得直接触发自动续跑。

## 7.3 netd 故障隔离与升级

上次 M9 仍然成立。

`mesh/netd/agent_broker_control.go:462–473` 初始化 Broker 时也会初始化 ResumeScheduler。调度器初始化失败会关闭 Broker。

`App/macOS/Mesh/MeshDaemonController+HotUpgrade.swift:165–205` 主要按活动 PTY 判断是否允许升级。

建议 P3-00 定义三个独立运行生命周期：

```text
ConnectionRuntime
ProcessHostRuntime
AgentRuntime
```

AgentRuntime 内部继续区分 Broker、事件存储和调度器的资源与失败处理。

升级排空条件至少包括：

- 活动 PTY。
- 活动 headless 进程。
- 等待审批。
- 正在处理的决定。
- 尚未持久化的关键事件。
- 未完成的启动与续跑。
- P4 后续工作树事务。

保持 netd 单进程部署，但明确同一进程内无法隔离所有致命崩溃。杀 netd 的验收必须依据实际进程存活情况，不承诺所有任务都能原地恢复。

## 7.4 P4-00 删除 M5 可能误删 P3

这是本次审阅中另一个需要提前修订的地方。

`mesh/netd/m5_control.go:154–160` 当前注册：

```text
/v1/agent/transports
/v1/agent/sessions/.../transcript
/v1/agent/quotas
/v1/agent/quotas/report
```

`245–282` 还承担 Broker 事件到 transcript 的转换。

而 `PLAN.md:353` 要求 P4 删除整个 `m5_control.go`。

所以 P3 结束前，应把以下职责迁入正式 Agent 层：

- transport 能力目录。
- 结构化 transcript。
- 配额路由。
- Agent 事件与订阅。
- 对应 Swift 模型。

Swift 侧 `Core/Ecosystem/StructuredTranscriptModels.swift:5、19、111、190` 和 `StructuredTranscriptSanitizer.swift:7` 同样包含 P3 仍需要的内容。P4 删除 Ecosystem 时不能整目录直接清除这些能力。

## 7.5 P3 Swift 删除清单需要补全调用方

| 删除或迁移项 | 关键文件与行 |
|---|---|
| Swift Catalog | `Core/Agent/AgentDiscoveryModels.swift:120–162` |
| 启动参数、权限映射、PATH | `Core/Bot/BotCLIInvocationBuilder.swift:30、204、334、399` |
| 流解析 | `Core/Bot/BotCLIStreamParser.swift:66、342`，`+Adapters.swift:6、127、188、266`，`+FieldHelpers.swift:3` |
| 本地与远端进程执行 | `MacKit/Bot/BotCLIRunner.swift:10、182、247`，`BotCLIRunner+Process.swift:9、140` |
| 本地发现 | `MacKit/Quota/LocalAgentDiscovery.swift:24、66、127` |
| 远端 PATH 拼装 | `MacKit/Quota/RemoteAgentDiscovery.swift:14–20` |
| 配额文本解析 | `Core/Diff/AgentQuotaTextParser.swift:5` |
| Codex 配额重复读取 | `MacKit/Quota/LocalCodexQuotaReader.swift:10`，`RemoteQuotaProbe.swift:42` |
| Mac 配额重复计算 | `WB/Quota/WorkbenchQuotaCoordinator.swift:197、257、288` |
| Mac 设置页重复计算与手工配置 | `App/macOS/Settings/General/AutonomyAndQuotaSettingsView.swift:24–32、77` |
| Broker 轮询 | `WB/WorkbenchBrokerCoordinator.swift:33、47–78` |
| Broker 环境暴露给 App | 同文件 `155–161`，`MacKit/MeshIPC/MeshIPCClient+AgentBroker.swift:190` |
| 普通 PTY 注入 Hook 环境 | `App/macOS/App/AppModel+WorkbenchSessions.swift:95–109` |
| Bot headless 旧入口 | `WB/Bots/WorkbenchBotStore+Execution.swift:214–251` |
| Bot 交互旧入口 | `WB/Bots/WorkbenchBotStore+TerminalSync.swift:30–40` |
| Bot 自行处理配额续跑 | `WB/Bots/WorkbenchBotStore+Resume.swift:81、191、326` |
| 屏幕审批注册表 | `App/macOS/Terminal/Session/TerminalApprovalRegistry.swift:10` |
| 屏幕提示与正式审批合并 | `App/macOS/App/AppModel+Workbench.swift:269–275` |
| Swift 自持 Workspace 授权 | `App/macOS/App/AppModel+WorkbenchSessions.swift:246–275` |
| iOS 不存在的 Autopilot 路由 | `App/iOS/Cockpit/MobileServerAPIClient+Cockpit.swift:104–122` |
| 未接线闭包 | `scripts/unwired-allowlist.txt:18–21` |

屏幕识别能力仍可以保留为 P2 `ApprovalHint`，但不能产生具有审批权限的正式卡片。

此外，`App/iOS/Cockpit/CockpitModels.swift:189` 对未知审批状态会回退到 `.pending`。升级审批协议时应一并修正。未知状态不可操作，避免旧客户端把已经处理的请求重新显示成可批准。

---

# 八、P3 验收矩阵建议

原 PLAN 文末故障矩阵应继续沿用，同时增加 Agent 特有场景。

| 故障场景 | 必须证明 |
|---|---|
| 杀 Mac App，netd 保持 | 交互与 headless 原执行身份保持 |
| 杀 netd | 能区分进程退出、仍存活、无法确认 |
| 杀 bridge | 危险动作不会因桥失联自动执行 |
| 关闭 Hook listener | 受管会话不会静默失去审批保证 |
| 同一动作重复 Hook | 只生成一个待裁定审批 |
| 同一 Session 并发两个工具 | 两项审批保持独立，互不清除 |
| 手机与 Mac 相反决定 | 仅一个最终裁定 |
| Broker 裁定后回执丢失 | 重投返回原结果，不重复执行 |
| Broker 重启后旧批准重放 | 新 Attempt 不接受旧决定 |
| 订阅溢出超过 512 项 | 所有未决审批和终态均可重建 |
| inbox 超过 64 项 | 持续分页完成，不依赖再次重连 |
| 服务端假时钟 | HTTP、WS、定时任务过期结果一致 |
| Workspace 同路径重建 | 原授权自动失效 |
| 切换账号 | 审批、执行记录和配额不串账号 |
| SSH 断线时等待审批 | 按运行模式恢复或安全结束 |
| Claude 达到限额 | 正确暂停，重置后真实恢复 |
| 恢复启动成功后调度器崩溃 | 不产生第二个进程 |
| 热升级时只有 headless 活动 | 不把节点误判为闲置 |
| 旧 Windows / Swift 客户端 | 明确协商失败或限制为只读 |

五引擎冒烟建议补一项共同测试：**允许和拒绝都通过实际可观察副作用验证**。例如在一次性测试工作区中创建指定标记文件，批准后检查文件存在，拒绝、超时和断线后检查文件不存在。

这样才能证明审批链真的控制了执行。

---

# 九、需要用户拍板的事项

以下是我认为需要产品决策的六项。其他接口细节可以由 Claude 和执行代理按契约解决。

| 编号 | 决策 | 我的推荐 |
|---|---|---|
| Q1 | 普通目录能否启动受管 Agent | 允许，Workspace 可空，禁止目录级自动永久授权 |
| Q2 | 服务端不可达时，Broker 所在 Mac 能否本地审批 | 允许，走统一 Broker，联网后补发回执 |
| Q3 | 零安装 SSH 是否承诺合盖继续运行 | 不承诺，明确提示依赖 SSH 与发起 Mac |
| Q4 | 远端托管程序是否必须支持 Mac 离线时手机独立审批 | 建议作为完整托管能力单独验收，允许首版仅提供可恢复进程，但必须明示能力 |
| Q5 | CLI 无法保证 hook 故障时拒绝执行，是否允许无人值守 | 禁止。仅开放明确标注的普通交互模式 |
| Q6 | Workspace 总是允许的有效期与范围 | 首版限定当前 Workspace、具体动作范围、可撤销，默认不跨账号与进程重建继承高风险权限 |

其中 **Q4 最影响工期和架构**。如果要求没有常驻 netd 的远端机器在 Mac 关机后仍能继续工作，并由手机独立审批，就需要额外的设备身份、授权和出站通信方案。仅靠 SSH 反向转发无法完成。

---

# 最终建议

我建议 Claude 将 P3-00 的交付物组织成以下九个章节：

```text
1. 身份、归属和持久化
2. Session / ExecutionAttempt / Run 生命周期
3. 五引擎能力矩阵与降级规则
4. Adapter、ProcessHost、SessionManager 接口
5. Approval 状态机、签名与 BrokerReceipt
6. EventBus、SQLite、重放与重同步
7. 本机及三种远端部署模式
8. 故障隔离、升级排空、P4 迁移边界
9. 跨语言 golden、测试替身与验收矩阵
```

**我最推荐的实施路线仍然是 Claude Code 先完成纵向闭环。** 但第一阶段的成功标准要提高到真实工具调用被拦截、手机决定能够影响 CLI、断线后状态可以对账、重复提交不产生第二次执行。

在这些保证成立之前，其他四个 Adapter 即使能够启动和解析输出，也不应计为一等受管支持。

最后，P3 原定的 3–4 周建议暂时视作初始估算。当前新增的审批持久化、真实进程恢复、第三种远端托管方式和跨设备可靠投递均有独立的工程量。等 Claude 本机和手机闭环通过后，再以实际完成速度重估剩余工作，会更可靠。