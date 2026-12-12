# AirTTY 阶段 2 待派发任务卡审阅

审阅基线为当前 HEAD `c70fb3d`，已包含 P2-01 的 `a22fe89…6d8c2d7`，以及夹具构建提交 `0cd7fba`。

已对照 PLAN §0.1、§1、阶段 2、TASKS、P2-00、P1-00 相关裁定及 P2-02/P2-03 交接进行静态审阅。**未修改任何文件，未运行构建或测试。** 以下测试结论均来自代码与已有审查记录，没有将历史测试结果当成本次复跑结果。

## 一、总体结论

| 任务卡 | 结论 | 主要原因 |
|---|---|---|
| P2-10 门禁升级 | **修改后派发** | 基础方向正确，但现状描述过期，夹具来源仍可被覆盖，验收证据不足 |
| P2-11 协议版本与能力握手 | **需要重写** | 缺少正式协议增量，遗漏多个实际客户端，能力协商与旧端行为尚未闭合 |
| P2-09 连接计划与凭据拆分 | **需要重写** | 凭据实际生命周期远超卡片范围，直接删字段会破坏认证、选路和连接复用 |
| P2-02b-1 会话核心 | **需要重写** | 现有线路无法提供回放终点，文件白名单无法完成任务，存档恢复与现有重连语义冲突 |

**最重要的发现是，当前不能按 `P2-02b-1 ∥ P2-11 → P2-09` 直接派发。**

2b-1 和 P2-11 必须共同处理 PTY 握手元数据、能力判定及控制帧；P2-09 又会改变 attachment 构造与认证材料的生命周期。建议先完成接口增量，再按文件实际归属拆分。

下文为减少重复，Swift 路径使用以下缩写。

- `Core/` = `Packages/SSHMonKit/Sources/SSHMonCore/`
- `MacKit/` = `Packages/SSHMonKit/Sources/SSHMonSSHMac/`
- `Tests/` = `Packages/SSHMonKit/Tests/SSHMonCoreTests/`
- `ST/` = `Packages/SwiftTerm/Sources/SwiftTerm/`

---

# 二、P2-10 · 门禁升级

**结论：修改后派发。**

四张卡中最接近可以直接执行的一张。建议保持单卡，修订后优先派发。

## 阻断 1 — 夹具已经接入，现有验收仍允许测错二进制

**卡片原文**　`P2-10.md:3,11,20,35`

> 真实 netd 测试依赖手动设置的夹具目录，目录里的 netd 不随源码更新。

这个描述在 P2-01 返工后已经过期。

**代码证据**

- `scripts/build-netd-fixture.sh:6–15` 已从源码构建 `sshmon-netd` 和 `connection-ssh`。
- `scripts/test-all.sh:69–70` 已自动调用构建脚本，并设置默认夹具目录。
- `App/Tests/SSHMonAppTests/AirTTYNetdKillTests.swift:21–24,270–272` 根据环境变量取得夹具。
- `App/Tests/SSHMonAppTests/AirTTYDaemonStatusTests.swift:164–167` 同样依赖该变量。
- `P2-01.review.md:48–53` 已记录不指定夹具目录时全量通过。

剩余漏洞在于：

```bash
export TEST_RUNNER_AIRTTY_NETD_KILL_FIXTURE_DIR="${TEST_RUNNER_AIRTTY_NETD_KILL_FIXTURE_DIR:-$ROOT/.build/netd-fixture}"
```

外部传入旧目录时，脚本仍然会构建新 netd，但 App 测试可以继续使用旧 netd。即使 summary 记录了新二进制的来源，也不能证明实际执行的是它。

**建议替换第 11、20、35 行**

> P2-01 已完成从源码构建夹具及默认接线。本卡消除全量门禁中夹具来源不一致的可能。正式全量运行必须使用本次构建的 `sshmon-netd` 与 `connection-ssh`，不得继承未经验证的外部夹具目录。允许开发者显式指定外部夹具进行调试，但该次运行必须标记为非正式验收。
>
> summary 同时记录构建目录、实际传给测试的目录、两个可执行文件的 SHA-256、源码版本与工作区摘要。验收时预设一个旧夹具目录，证明正式门禁拒绝它或强制使用本次构建结果，并附实际运行证据。

## 应改 2 — 两类真实 netd 测试需要分别验收

**卡片原文**　`P2-10.md:15–22,33`

**代码证据**

- `Tests/ConnectionNetdIntegrationTests.swift:195–220,271–290` 自行构建 Go 夹具，使用临时目录。
- `App/Tests/SSHMonAppTests/AirTTYNetdKillTests.swift:1,21,161,167,179` 有四项 Direct 轨道真实进程测试。
- `App/Tests/SSHMonAppTests/AirTTYDaemonStatusTests.swift:134–167` 区分 MAS 与 Direct。
- `scripts/test-all.sh:17–47` 已支持 `--track direct|mas`。

只要求 `xcodebuild` 退出 0，可能出现全部真实 netd 用例被跳过、其余测试通过的情况。

**建议替换验收第一项**

> Direct 全量门禁必须证明 SSHMonKit 的 `ConnectionNetdIntegrationTests`、App 的四项 `AirTTYNetdKillTests` 和真实 Unix socket daemonStatus 用例实际执行且通过。缺失、未发现或跳过任一必跑用例均判为失败。MAS 按其实际支持的 cbridge 用例独立验收，不把编译条件排除的 Direct 用例计为通过。保留 `--track` 与现有轨道选择规则。

## 应改 3 — 跳过项和源码摘要不能靠普通输出推断

**卡片原文**　`P2-10.md:17–23`

**代码证据**

- `scripts/test-all.sh:8` 使用 `set -euo pipefail`，任一步失败可能提前退出。
- `mesh/conn/proxycommand_unix_test.go:31,155` 存在环境条件跳过。
- `mesh/netd/metrics_test.go:552–557,656–659` 存在平台和 CGO 条件跳过。
- `Packages/SwiftTerm/Tests/SwiftTermTests/TerminalCheckpointTests.swift:12`、`TerminalFeedBenchmarkTests.swift:28` 有默认关闭的基准。
- `P2-01.result.md:128` 已出现构建时 HEAD 与收集证据时 HEAD 不同的情况。

普通 `go test ./...` 不足以收集全部跳过原因，并且可能命中缓存。只计算 `git diff` 的哈希还会漏掉暂存区和未跟踪源码。

**建议替换范围第 2–3 项**

> 为每次运行建立唯一记录目录。开始和结束时分别记录 HEAD、工作区状态、暂存与未暂存差异摘要、参与构建的未跟踪源码内容摘要。运行中源码发生变化时标记证据失效。
>
> 正式 Go 测试使用 `-count=1 -json`，保存原始输出并解析测试级结果。SwiftPM 与 Xcode 保留可追溯的测试日志及结果包，逐项列出跳过原因、未执行步骤和适用轨道。区分无测试包、环境跳过和主动关闭的基准。
>
> 使用统一的步骤执行器与退出清理逻辑，成功、失败和中断均生成 summary，保留真实退出码。分步执行明确标为 PARTIAL，只有默认全量通过才能标为 PASS。

## 应改 4 — “干净工作区验收”与当前派发流程冲突

**卡片原文**　`P2-10.md:24,27–35`

**代码证据**

- `TASKS.md:9–10` 执行方需要更新状态和结果文件，默认不得提交。
- `scripts/test-all.sh:59–85` 使用固定构建目录。
- `Tests/ConnectionNetdIntegrationTests.swift:206–213` 本身就需要 `/tmp` 临时工作目录。

执行方改完脚本后尚未提交，工作区自然有差异。当前审阅工作区也已有未跟踪的派发文件。

另外，临时修改真实 Go 测试或 netd 源码，容易与并行工作产生冲突。

**建议替换**

> 执行方在含本卡改动的工作区完成全量验收并准确记录差异；审查合入后由 Claude 在干净基线复跑。失败注入和夹具来源验证在隔离副本或专用测试入口完成，不修改共享工作区中的生产代码和既有测试断言。
>
> 脚本新增的持久产物统一置于 `.build/`，既有测试的系统临时目录按原生命周期清理。AGENTS.md、任务卡及验收说明由 Claude 统一更新。

## 建议 5 — 升级门禁后保留专业测试要求

**卡片原文**　`P2-10.md:18,24`

**代码证据**

- `P2-09.md:33` 要求 `./sshcore/...` 竞态测试。
- `P2-02b1-codex.md:56–57` 要求 release 吞吐和 TSan。
- `P2-03.result.md:108–124` 已有独立 TSan 和 release 基准流程。

**建议替换**

> 默认竞态范围增加 `./sshcore/...`。全量脚本只替代各卡重复的公共门禁命令。各卡特有的 TSan、release 基准、故障注入、跨版本互测、真实进程及真机证据继续独立执行。

**本卡推荐证据**除成功 summary 外，再保存失败注入、旧夹具覆盖、必跑用例缺失、分步运行四种结果。否则只能证明正常路径。

---

# 三、P2-11 · 协议版本与能力握手

**结论：需要重写。**

目标符合 PLAN §0.1，但当前卡把接口设计、协议实现、全部客户端迁移、对端协商和升级状态混成一次任务。按现有职责划分，执行方还没有权限自行决定其中多项契约。

## 阻断 1 — `ProtocolHandshake` 已有完整兼容性算法，现状描述不准确

**卡片原文**　`P2-11.md:9–14`

> 已有 ProtocolHandshake……但只用于 Agent 事件的版本标注。

**代码证据**

- `mesh/proto/agent_protocol.go:48–54` 已定义版本、最低版本、客户端类型、客户端版本和能力列表。
- `mesh/proto/agent_protocol.go:56–68` 的默认构造器绑定 Agent 协议常量。
- `mesh/proto/agent_protocol.go:73–125` 已实现版本格式校验、双方最低版本校验、主版本不兼容与次版本降级。
- `mesh/proto/agent_protocol_test.go:17–72` 已覆盖主要兼容性判定。
- `mesh/netd/agent_broker_control.go:682,736,753` 实际使用的是 Agent 版本常量。

现有 `ProtocolHandshake` 及其判定函数尚未接入实际控制面协商。Agent 事件标注与它是不同层次的东西。

如果执行方只实现“低于最低版本就拒绝”，实际上会绕开已有的双向判定。

**建议替换现状及范围第 1 项**

> `mesh/proto/agent_protocol.go` 已提供 `ProtocolHandshake`、`Validate`、`EvaluateCompat`、`EvaluateHandshake`，目前尚未接入控制面。复用这些类型与兼容性算法，禁止新增另一套 Go 版本比较器。
>
> 为控制协议独立定义当前版本与最低版本常量，保留 Agent 事件协议常量及原构造器语义。控制握手使用现有 `clientKind`、`clientVersion` 表达身份和构建版本。Swift 使用同一批兼容性 golden 验证等价行为。能力判定在版本兼容之后进行。

## 阻断 2 — `upgradeRequired` 尚未进入冻结错误体系

**卡片原文**　`P2-11.md:14,16,18–19`

**代码证据**

- `mesh/proto/agent_protocol.go:31–35` 的 `UpgradeRequired` 值是 `upgrade_required`，属于兼容性判定结果。
- `mesh/conn/wire.go:14–69` 冻结的连接错误码没有 `upgradeRequired`。
- `mesh/conn/errors.go:22–26` 没有升级目标字段。
- `mesh/connsvc/http_util.go:166–181` 没有对应 HTTP 状态映射。
- `Core/Connection/AirTTYConnectionErrors.swift:6–66` 没有该错误码，未知值解码失败。
- `Core/Connection/AirTTYConnectionHTTP.swift:85–93,112–114` 解码失败最终变成 `.internal`。
- `Tests/ConnectionInvariantTests.swift:353–376` 明确断言错误码数量和重试分类。
- `mesh/proto/stream_open.go:28–35` 将协议失败与授权拒绝分开设计。

此外，`policyDenied` 表达授权失败。将能力缺失统一映射成它，会导致 UI 把升级问题解释成权限问题。

**建议替换**

> 实施前由 Claude 发布控制协议增量，冻结 `upgradeRequired` 的 wire 拼写、HTTP 状态、`retryable=false`、升级目标（App / 本机 netd / 对端 netd）、所需版本和缺失能力字段，并同步 Go、Swift 错误模型、WIRE.md 及 golden。
>
> 版本或必需能力不兼容返回结构化升级错误；`policyDenied` 仅用于授权拒绝。可选能力的降级行为逐项列明。缺失影响输入安全或偏移正确性的能力时不得静默降级。

## 阻断 3 — 卡中没有覆盖所有实际客户端和服务入口

**卡片原文**　`P2-11.md:6,13–17,34`

卡片范围主要写了 `ConnectionClient`，但实际控制面存在多个入口。

| 调用链 | 代码证据 |
|---|---|
| 连接管理 HTTP、SSE、101 升级 | `Core/Connection/AirTTYConnectionHTTP.swift:26–44,69–82` |
| Agent macOS IPC | `MacKit/MeshIPC/MeshIPCClient.swift:200–228,241–269` |
| Agent 具体路由 | `MacKit/MeshIPC/MeshIPCClient+AgentBroker.swift:122,149,190` |
| CLI `term list` | `mesh/cmd/airtty/main.go:1007–1029,1147` |
| CLI transcript | `mesh/cmd/airtty/ecosystem.go:328–335`、`diff.go:108–117` |
| netd 连接与 Agent 路由分开注册 | `mesh/netd/control_routes.go:33–47` |
| 独立 cbridge HTTP 服务 | `mesh/mobile/runtime.go:47–60` |
| OpenSSH 内部 helper | `mesh/connsvc/openssh/helper.go:18–35,99–111` |

尤其需要注意，`mesh/netd/connsvc_hooks.go:255–268` 对内部 askpass/dial 使用独立认证边界。普通控制面 hello 不能直接作为 helper 的前置请求。

`mesh/mobile/mesh_client.go:150–168` 还明确禁止普通 meshControl 请求访问 `/v1/conn/*`。

**建议新增文件范围及迁移条款**

> 控制协议覆盖 `/v1/conn/*` 与 `/v1/agent/*` 的外部客户端入口。逐项迁移 ConnectionClient、SSHMonSSHMac/MeshIPC、CLI 两种控制请求构造路径、netd 路由、cbridge 的 SMConn_Connect 服务及相应测试替身。
>
> 普通 JSON、SSE、101 升级请求均通过共享的版本头构造逻辑。OpenSSH internal/askpass 与 internal/dial 保持原 helper 认证边界，由契约单独规定版本要求，不向 helper 下发普通控制令牌。
>
> 按路由列出适用范围，明确原本不支持 Agent 路由的平台行为，不因本卡新增平台业务能力。

## 阻断 4 — 握手启动、缓存失效和 SSE 重试没有状态机

**卡片原文**　`P2-11.md:14,17–18`

**代码证据**

- `Core/Connection/ConnectionClient.swift:10–15` 在初始化时立即启动 SSE。
- `Core/Connection/ConnectionEventStore.swift:206–230` 捕获非取消错误后进入重试。
- `Core/Connection/ConnectionEventStore.swift:238–257` 根据 epoch 和退避处理连接恢复。
- `mesh/connsvc/http_routes.go:45–71` 未注册路由返回 404。
- `P1-00-interface.md:207,209` 规定唯一的 SSE 重试节奏和 attachment 续接循环。

如果只在第一个业务请求前握手，SSE 可能已经抢先打开。如果握手失败进入已有的通用断线处理，还可能将永久版本不兼容变成无限重试。

另一个无法由卡片现文解决的问题是，**已经发行的旧 App 不具备新错误状态的解码与展示能力**。新版 netd 无法单方面让旧 App 显示新文案。

**建议新增**

> 握手状态至少区分未协商、协商中、兼容、降级、需要升级和暂时不可达。首个 SSE 与并发业务请求共享同一次协商；握手本身不递归触发握手。
>
> 服务连接失效或服务实例更换后，旧能力集失效，重新协商成功前不得继续依赖旧能力。暂时不可达复用既有 SSE 恢复机制。永久版本不兼容发布可观察状态，不转成 daemonUnavailable，不新增重连循环。
>
> 冻结旧 netd 不支持 hello、缺失版本头、非法头、客户端过旧、服务端过旧、双方最低版本冲突的行为。新 App 对旧 netd 验证升级状态；旧 App 对新 netd 验证新版服务端的兼容或拒绝行为，不要求未修改的旧 App 展示新增文案。

## 阻断 5 — 对端协商必须发生在创建 PTY 等副作用之前

**卡片原文**　`P2-11.md:16`

> netd 与对端 netd 之间……交换同一握手。

**代码证据**

- `mesh/netd/pty_inbound.go:109–115,139–143,189` 先创建或取得 PTY，之后才返回开流响应。
- `mesh/connsvc/http_pty_sessions.go:121–139` 打开 `PEER_PTY_CTRL` 后直接丢弃开流响应，随后发送操作。
- `mesh/connsvc/stream_pty_peer.go:88–97,128–149,218–240` 初次打开和流内重新附着均有自己的处理路径。
- `mesh/frame/jsonline.go:25–44` 使用普通 JSON 解码，旧端可能忽略新增字段。

若仅在现有 `StreamOpenRequest/Response` 里附加握手，旧端可能先创建 shell，再由新端发现不兼容。

**建议替换第 4 项**

> 对端能力必须在首次创建 PTY、接管控制权、重命名、结束会话等副作用之前得到确认。使用同一 `ProtocolHandshake` 及兼容性规则，定义经过原有身份与授权校验、无业务副作用的协商方式。
>
> `PEER_PTY` 与 `PEER_PTY_CTRL` 均消费已验证的能力；对端替换、重新建立连接和流内恢复时重新确认适用能力。不得将本机 netd 的能力当作对端能力。测试证明旧对端忽略未知字段时也不会意外创建或修改会话。

## 应改 6 — 不能仅用 grep 证明客户端按能力判断

**卡片原文**　`P2-11.md:15,17,27,34`

**代码证据**

- `Core/Connection/AirTTYClientPTY.swift:49–58` 有 `shellGeneration ?? 0` 和 `replayFrom` 回退。
- `Core/Connection/AirTTYPTYActivity.swift:184–195` 同样处理代次和缺失控制字段。
- `Core/Connection/AirTTYTerminalAttachment.swift:237–238` 仍有类型转换与默认值回退。
- `Tests/ConnectionPTYInputTests.swift:173–177` 已有代次缺失保护测试。
- `mesh/conn/WIRE.md:157–159` 明确规定了现有旧端回退行为。

把 `?? 0` 改成 `guard let` 就能改变扫描结果，但无法证明能力协商有效。

**建议替换验收第 34 行**

> 采用实际请求录制与能力矩阵测试。至少覆盖同版本、次版本降级、主版本冲突、双方最低版本冲突、缺失 hello、缺失或非法版本头、服务重启后能力变化、本机支持但对端不支持、声明支持却缺必填字段，以及未声明能力却携带对应字段。
>
> 代次无法验证时禁止补发旧输入。声明支持却缺字段时返回协议错误。未声明的可选能力不得因字段出现而自动启用。抓取普通请求、SSE、101 和 CLI 请求头。`git grep` 仅作为辅助审查证据。

## 应改 7 — golden 和测试文件清单不完整

**卡片原文**　`P2-11.md:19,30–35`

**代码证据**

- `mesh/conn/contract_test.go:190–199` 固定根目录 golden 数量为 76。
- `mesh/conn/pty_contract_test.go:13–39` 对 P2 目录做完整文件集校验。
- `Tests/ConnectionGoldenRoundTripTests.swift:50–69` 固定 104 项总数和分类数量。
- `Tests/ConnectionContractTestHelpers.swift:194–217` 维护类型注册表。
- `Tests/ConnectionSocketScript.swift:141–150` 收到未注册的 hello 请求会返回 500。

**建议替换**

> 明确 golden 目录并同步 Go/Swift 类型注册表、文件完整性断言、错误枚举断言和 ConnectionSocketScript。现有连接测试统一具备可配置的 hello 响应，保留显式旧端测试。除成功与升级错误外，新增降级判定、能力缺失、对端协商和畸形握手 golden。不得通过删除文件数量或未知字段检查解决测试失败。

### 推荐重新拆卡

| 子卡 | 单一目标 |
|---|---|
| P2-11a（Claude） | 控制协议、错误码、能力表、协商状态机、golden |
| P2-11b | 本机 netd、cbridge、Swift、CLI、Agent IPC 接线 |
| P2-11c | 对端协商、降级与 PTY 元数据验证 |

三张子卡共用一套协议和兼容性算法。

---

# 四、P2-09 · 连接计划与凭据拆分

**结论：需要重写。**

卡片定位的问题真实存在，而且严重程度较高。当前范围只覆盖了一部分泄漏路径，直接执行很可能出现“返回体干净了，长期对象仍持有口令”。

## 阻断 1 — 依赖和契约变更权限错误

**卡片原文**　`P2-09.md:3,14–21`

> 依赖 P2-01 合入；可与 P2-02b 并行。

**代码证据**

- `TASKS.md:52` 明确依赖 P2-01、P2-11。
- `P2-11.md:28` 明确要求 P2-09 后做并注册能力。
- `mesh/conn/target.go:20–25,47–77` 当前模型是冻结 wire 类型。
- `mesh/conn/testdata/contract/plan.response.json:8–24` 当前 golden 明确包含口令、私钥、证书等字段。
- `mesh/connsvc/http_util.go:18–34` 严格拒绝未知请求字段。

这是实质性的跨语言协议变更，必须先经过 PLAN §1 第 3、11 条要求的接口和状态机审查。

**建议替换开头**

> 依赖 P2-01、P2-11 合入。由 Claude 先冻结凭据拆分协议增量，包括安全能力名称、各路由请求与响应字段白名单、逐跳凭据绑定、旧端兼容行为、凭据生命周期、Go/Swift 接口及共享 golden。
>
> 未确认服务端支持安全凭据协议时，不向旧协议发送可被回显的原始凭据。执行方不得自行新增兼容 wire 格式或绕过能力检查。

## 阻断 2 — 卡中的三类型设计遗漏嵌套凭据及合法敏感交付

**卡片原文**　`P2-09.md:6,15–18`

**代码证据**

- `mesh/conn/target.go:65,70` 含 `ExternalKeys` 与 `[]sshcore.JumpConfig`。
- `mesh/sshcore/types.go:119–140` 外部密钥规格本身含 `Certificate`，每跳还有独立口令、PEM 和外部密钥。
- `MacKit/Credentials/AirTTYConnectionCredentials.swift:41–46` 将证书放进 `externalKeys[].certificate`。
- `mesh/connsvc/http_maint.go:48–58` 的 keygen 合法返回新生成的密钥对。
- `mesh/connsvc/http_internal.go:76–81` 的私有 askpass 接口需要返回认证应答。

仅删除 `Target.CertificatePEM`，证书仍可能通过 `externalKeys` 回显。另一方面，“任何响应都不能出现私钥或口令”会直接与 keygen 和 askpass 职责冲突。

**建议替换目标和范围第 1–2 项**

> 禁止将调用方提交的认证材料回显到普通控制响应、计划、票据、状态、事件、诊断和日志，禁止将其保留在认证生命周期以外的对象中。
>
> `ConnectionTarget` 及其每一跳只含无敏感材料的身份描述与引用，不复用含凭据字段的 `JumpConfig`。`externalKeys` 仅允许契约明确批准的公开字段；按本卡要求保护的证书内容同样移入一次性认证材料。
>
> 合法敏感交付仅限契约规定的专用操作，例如向原请求方返回新生成的 keygen 私钥、向通过独立认证的 OpenSSH helper 交付当次 askpass 应答。专用交付不得进入诊断、普通事件或长期缓存。

## 阻断 3 — ticket 并不执行认证，必须先定义凭据移交与销毁时机

**卡片原文**　`P2-09.md:16,19–20`

> 认证完成即清零释放。  
> ConnectionClient 只在发起认证的那一次请求中携带凭据。

**代码证据**

- `mesh/connsvc/http_plan_ticket.go:31–53` ticket 请求仅规划并签发票据。
- `mesh/connsvc/tickets.go:15–23,47–60` 未消费 ticket 生命周期为 60 秒，保存完整请求和计划。
- `mesh/connsvc/tickets.go:63–91` 后续才消费或过期。
- `mesh/connsvc/stream_pty_ssh_open.go:24–31,83,104–110` 真正建立 SSH 发生在开流时。
- `Core/Connection/ConnectionClient.swift:40–50,81–95` Swift 同样先取得 ticket，再升级流。

因此，“一次请求”与“当次认证”必须先定义对应关系。

**建议新增独立生命周期条款**

> `plan`、`engine-options`、信任查询/重置及纯托管续接不携带原始凭据。实际需要认证的 ticket 或维护操作使用契约规定的独立请求字段。
>
> ticket 如需暂存凭据，使用仅在服务端内存存在的一次性容器，与 ticket 和操作绑定，不进入 `RoutePlan`、`session` 或可序列化响应。消费时只移交一次。票据过期、主动取消、服务关闭、连接池命中、认证成功、认证失败及中断均有明确释放路径。
>
> 对自有可变缓冲执行清零并移除强引用，不承诺无法验证的 Go/Swift 所有字符串及运行时内部副本物理清零。认证完成后任何长期对象不得再能取得原始材料。

这是建议在编码前首先审查的状态机。

## 阻断 4 — 遗漏多个真正长期持有凭据的对象

**卡片原文**　`P2-09.md:3,11,18–20`

当前卡片将注意力集中在 `sshCorePTY.plan`，遗漏了以下位置。

| 持有位置 | 代码证据 | 问题 |
|---|---|---|
| 托管 SSHCore | `mesh/connsvc/stream_pty_reconnect.go:20–24`、`stream_pty_ssh_open.go:24` | 长期持有完整计划 |
| 转发恢复 | `mesh/sshcore/portforward.go:254,315–319`、`portforward_reconnect.go:214–220` | 保存完整请求并再次拨号 |
| 转发状态 | `mesh/connsvc/maintenance_forwards.go:203–210` | 手动清理三种字段，遗漏证书 |
| OpenSSH helper | `mesh/connsvc/helper_grant.go:15–27,49–53` | 保存 target、plan、secrets |
| OpenSSH 诊断 | `mesh/connsvc/openssh/process.go:14–18,55–56,119` | 进程生命周期持有脱敏用明文 |
| OpenSSH 临时密钥 | `mesh/connsvc/openssh/identity.go:25–29,51–55`、`stream_pty_openssh.go:63–71` | 现有清理可延续到进程退出 |
| Swift attachment | `Core/Connection/AirTTYTerminalAttachment.swift:56,79,168–185` | 生命周期中持有完整 target |
| Swift prompt 上下文 | `Core/Connection/AirTTYConnectionRequestContext.swift:21–33` | 同样遗漏证书等嵌套字段 |

**建议替换文件范围**

> Go 实现范围覆盖 conn 的规划与 wire 类型、connsvc 的票据/会话/流/维护/转发/错误处理、OpenSSH master/helper/进程和临时身份文件，以及 sshcore 的认证、连接池身份、跳板和转发恢复。
>
> 逐项列出认证材料的创建者、所有者、使用者、释放时机和测试。禁止为错误脱敏长期保留原始凭据。OpenSSH 的认证用临时材料与控制连接所需资源分别管理，认证完成或失败后尽快清理敏感材料。
>
> 现有按字段手工清理的长期对象全部迁移为无凭据类型，删除相应清理分支。

## 阻断 5 — 删掉凭据字段会影响 FIDO2 选路和 Q47 连接复用

**卡片原文**　`P2-09.md:15–17,24`

**代码证据**

- `mesh/conn/planner_target.go:65–68` 使用内联 PEM 判断是否显式指定身份。
- `mesh/conn/sshconfig.go:350–375` 使用私钥、证书内容判断 FIDO2 与 OpenSSH 回退。
- `mesh/sshcore/pool_fingerprint.go:41–76,87–108` 对目标和各跳凭据计算身份摘要。
- `mesh/connsvc/openssh/master_identity.go:15–23` 与 SSHCore 共用 `ConnectionFingerprint`。
- `P1-00-interface.md:210` 的 Q47 要求同一身份共用传输连接，并明确身份包括凭据摘要和跳板链。

如果先构造不含凭据的 target，再将它原样传给 fingerprint，可能把不同身份错误地合并到同一 SSH 连接。

**建议新增**

> 凭据拆分不得改变目标身份、跳板顺序、显式密钥优先级、FIDO2 判断、OpenSSH 回退及 Q47 复用语义。明确规划所需的无敏感身份元数据来源；需要读取认证材料才能确定的属性由统一认证/规划入口计算，不在 Swift 重复实现引擎选择。
>
> SSHCore 与 OpenSSH 继续共用同一身份摘要规则，摘要只用于内部连接身份，不进入可返回计划。验证相同身份跨 PTY/SFTP/monitor 复用，不同目标凭据或任一跳凭据不会误复用。

## 应改 6 — Keychain 不能假设由后台 netd 自行重新取得

**卡片原文**　`P2-09.md:19–20,25,30`

**代码证据**

- `Core/Connection/AirTTYTarget+Configuration.swift:3–34,74–112` 已有 `AirTTYConnectionCredentials`，只是随后又把材料复制到 target。
- `MacKit/Credentials/AirTTYConnectionCredentials.swift:50–99` 由 Swift 解析 Keychain、书签及已保存秘密。
- `App/iOS/Stores/FleetStore+Targets.swift:91–109,130–135` 由 iOS 读取 Keychain。
- `mesh/connsvc/stream_pty_ssh_open.go:117–199` 已有无附着时等待交互认证的机制。
- `mesh/connsvc/stream_pty_reconnect.go:156–203` 已有统一 lifecycle。

目前没有证据表明独立 netd 可以自行访问所有平台 Keychain 引用。

**建议替换**

> Swift 复用并拆分现有 `AirTTYConnectionCredentials` 与身份引用模型，在获准认证时解析材料。长期持有者只保存无敏感目标和引用。允许迁移 SSHMonSSHMac/Credentials、ConnectionService、ConnectionClient、FakeConnectionService、AirTTYTerminalAttachment、prompt 上下文、macOS/iOS 构造调用方及其测试，不改页面布局。
>
> netd 可直接访问且无需交互的身份文件或 agent 可自动恢复。需要平台 Keychain、书签授权或用户输入时，复用既有 SSHCore Lifecycle 和 PromptBroker；没有可交互附着方时进入等待，不额外创建重连循环，不将原始材料作为恢复缓存。

## 应改 7 — 现有 canary 和删除验收可被轻易绕过

**卡片原文**　`P2-09.md:29–36,39`

**代码证据**

- `mesh/connsvc/http_util.go:185–190` 已有脱敏列表，遗漏证书。
- `mesh/connsvc/stream_pty_restore_test.go:159–173` 现有等待密码测试首次连接使用空密码，后续才切换成需要口令的服务。
- `mesh/conn/contract_test.go:476–532` 当前测试要求原 Target 转换逻辑。
- `Tests/ConnectionNetdIntegrationTests.swift:42–43,154–158` 已有成功与错误密码路径。
- `mesh/sshcore/types.go:144–158,208` 某些合法认证与密钥生成类型仍需要敏感字段。

只扫描 canary 零命中，执行方可以不发送凭据、不启动真实认证，甚至错误地禁用全部功能。`git grep -w Password` 为零同样不成立，因为当次认证仍需要这些材料。

**建议替换验收条款**

> 每类凭据使用独立可识别测试材料，覆盖目标、两跳跳板、嵌套外部证书与交互答复。测试必须先证明材料实际到达指定认证入口，并完成成功或预期失败，再检查普通请求、响应、状态、SSE、错误、诊断、日志和长期对象。
>
> 扫描器设正向对照，故意向测试输出样本注入 canary，必须被检出。对 JSON 采用结构白名单与解码后内容检查，不能仅按原始文本 grep。证据只记录覆盖项及计数，不输出秘密本身。
>
> 首次认证实际使用一次性口令 A，保持服务端仍接受 A，分离并强制断开连接；验证无人附着时未再次提交 A，进入 authRequired；重新附着后只出现一次有效认证请求，取消时不启动新 shell。
>
> 删除清单以旧 Target、旧凭据持有路径及旧序列化结构为对象。新增结构测试证明可返回类型及其递归成员不包含禁止字段，保留合法认证输入和 keygen 类型。

### 推荐重新拆卡

| 子卡 | 单一目标 |
|---|---|
| P2-09a（Claude） | 无敏感目标、认证输入、能力及凭据生命周期契约 |
| P2-09b | Go 规划、wire、票据、认证与连接身份 |
| P2-09c | Go 托管恢复、转发、OpenSSH 与诊断材料生命周期 |
| P2-09d | Swift 凭据来源、客户端与全部调用方迁移 |
| P2-09e | 跨层泄漏、真实认证及断线恢复验收，删除旧路径 |

这些可以是同一大卡下的受审子任务，共用一个进度文件。不得把中间过渡状态当作 P2-09 完成。

---

# 五、P2-02b-1 · TerminalSessionCore 本体、背压与存档

**结论：需要重写。**

这是目前风险最高的一张卡。P2-02a 和 P2-03 已提供了相当完整的基础设施，但本卡对连接层能力的假设与实际实现存在多处差距。

## 阻断 1 — 线上协议没有回放终点，无法正确生成 `isReplay` 和 `replayEnded`

**卡片原文**　`P2-02b1-codex.md:29,34–36,47,54`

**代码证据**

- `mesh/ptyhost/attach.go:118–126,213,233–236` 在附着时已经取得 `CurrentOffset`。
- `mesh/ptyhost/attach_leg.go:77–96` 原子计算回放起点和当前终点。
- `mesh/connsvc/stream_pty_hosted.go:111` 只传递回放起点和 shell 代次。
- `mesh/connsvc/stream_pty_peer.go:96–97` 对端同样没有继续传递 `CurrentOffset`。
- `mesh/connsvc/stream_pty.go:92–99` 发出的 session 帧没有回放终点。
- `mesh/conn/wire_stream.go:136–142`、`Core/Connection/ConnectionWireTypes.swift:210–231` 两端模型都不存在这个字段。
- `mesh/conn/WIRE.md:153` 当前协议明确只有起点。

例如，存档偏移为 100，附着时 netd 已输出到 500。Swift 知道从 100 开始，但不知道接收到 500 后才进入实时输出。

通过查询 `ptySessions.list()` 获取 `currentOffset` 会产生竞态。通过输出暂时停止推断更不可靠。

**建议替换第 36 行，增加前置接口卡**

> 本卡依赖 Claude 冻结回放边界协议增量。优先复用 ptyhost 在附着锁内取得的 CurrentOffset，在 session 控制帧中提供 `replayUntil`，或定义等价的同序回放结束控制帧。本机、OpenSSH、SSHCore、对端 PTY 统一传递，并登记对应能力及 Go/Swift golden。
>
> 对续接回放区间按 `[replayFrom, replayUntil)` 标记。跨越边界的数据帧必须拆段交付。空回放也必须产生一次明确结束。禁止依赖列表查询、时间间隔、数据块数量或输出内容猜测边界。

还要覆盖 `mesh/connsvc/stream_pty_peer.go:128–149` 的流内重新附着。无缺口的对端重新附着目前只更新路由，仍然缺少新的回放边界。

## 阻断 2 — P2-00 的合成恢复字节定义本身互相矛盾

**卡片原文**　`P2-02b1-codex.md:29,36,54`

**契约冲突**

- `P2-00-interface.md:88–91` 规定 `bytes.count == offsets.count`。
- `P2-00-interface.md:100` 同时要求恢复字节不计入正常偏移，却又要求从新 baseOffset 开始作为带偏移的 output 交付。
- `mesh/conn/WIRE.md:159` 明确恢复序列不计入累计值，并可能跨多帧。

**代码证据**

- `mesh/ptyhost/budget.go:29–32` 定义合成的 `OverflowRecoverySequence`。
- `mesh/ptyhost/pump.go:145–175` 按顺序发送 reset、合成恢复序列、真实输出。
- `Core/Connection/AirTTYPTYActivity.swift:170–177,193–195` 已对 recoveryBytes 做扣除。

如果给合成字节分配普通偏移，就会与随后真实输出的偏移重叠。

**建议由 Claude 先替换契约第 100 行及卡片对应条款**

> 明确区分真实输出与合成恢复字节。普通输出携带真实连续偏移，字节数等于偏移跨度；合成恢复字节使用同一有序通道、同一合并器和解析器，具有显式合成标记，不占用真实流偏移，不触发外部副作用。
>
> `overflow_reset` 先提交此前字节，再处理缺口及解析器重置，随后按 recoveryBytes 消费合成前缀，真实输出从修正后的偏移继续。测试覆盖恢复序列跨帧、合成序列与真实输出位于同一帧、恢复中断以及再次恢复。

这里必须修契约。让执行方“按最合理方式继续”很可能产生第二套偏移语义。

## 阻断 3 — 文件白名单完全不足，attachment 看不到所需信息

**卡片原文**　`P2-02b1-codex.md:5–13,35–36`

当前只允许修改两个连接层文件。

**代码证据**

- `Core/Connection/AirTTYClientPTY.swift:25–31,60–70` 维护同一个有界队列的两种读取视图。
- `AirTTYClientPTY.swift:128–148` 读取数据帧、处理控制帧，目前只把 `.output(Data)` 和 `.shellReplaced` 转发到有序队列。
- `Core/Connection/AirTTYPTYActivity.swift:180–200` 在上游处理 overflow、代次和 inputDropped，其他 managed 控制消息被直接忽略。
- `Core/Connection/AirTTYTerminalAttachment.swift:246–259` 只能转发已经处理后的结果。
- `Core/Connection/PTYControlWireTypes.swift:52–68` 已有角色、拒绝原因、回放偏移和恢复字节相关字段。

attachment 无法还原已经被下层消费掉的控制帧。它也不应重新解析一份线上协议。

**建议替换文件范围及第 36 行**

> 允许修改 `AirTTYClientPTY.swift`、`AirTTYPTYActivity.swift`、`AirTTYTerminalAttachment.swift`、`AirTTYStreamFrame.swift`、`ConnectionWireTypes.swift`、`PTYControlWireTypes.swift` 和必要的协议、测试替身及对应测试。
>
> PTY 帧读取处生成带真实范围和代次的有序输出及控制事件。由 AirTTYPTYActivity 维护唯一线上的偏移修正与 Q40 输入语义。Attachment 负责按需转发和已有续接状态机，不重新累计同一份线上偏移，不另开 PTY 输出读取者。
>
> controlChanged 依据 presence_update、control_denied 等现有控制帧产生。inputDropped 与现有 discarded 通知统一映射，每次宿主丢弃只产生一次面向用户的提示。

最后一点尤其重要。`AirTTYPTYActivity.swift:188–192` 目前已经把 inputDropped 转成 `.discarded`。直接再发一次新事件会造成重复提示。

## 阻断 4 — 现有 coalescer 会丢失偏移与回放属性

**卡片原文**　`P2-02b1-codex.md:24,29,36–37`

**代码证据**

- `Core/Terminal/TerminalOutputCoalescer.swift:22–23` 只有 `[UInt8]` 批处理器和字节数组。
- 同文件 `77–99` 将 Data 拆段入队。
- 同文件 `153–164,233–251` 任意合并字节，按批次取出，不保留来源元数据。
- `P2-03.result.md:50–53` 要求按 `feed` 实际返回的消费长度推进。
- `P2-02.result.md:87` 要求批次解析完成才释放背压。

如果传输事件带着 offset 和 replay 到达 Core，随后调用现有 `enqueueWithBackpressure(output.bytes)`，元数据立即丢失。

还有一个容易忽略的问题，`enqueueWithBackpressure` 返回表示字节已接纳，并不表示解析已完成。随后立即处理 `streamGap` 仍会越过待解析数据。

**建议替换第 24、29 行**

> 扩展现有唯一 TerminalOutputCoalescer，使异步路径保留每段输出的实际偏移、真实/合成属性、回放属性及必要的会话代次。只能合并属性相同且真实偏移连续的段，或保留可精确复原的分段元数据。
>
> gap、回放结束、shell 替换、结束及最终存档采用同序解析屏障，确保前序数据已完成解析后才生效。每片按 `feed` 返回的实际消费量推进 parsedOffset。批次全部解析结束前不得释放其在途字节预算。
>
> 继续复用现有合并器。旧同步 API 仅供尚未迁移的 App 使用，按 P2-05/P2-06 删除，不新增旁路合并器或无界任务队列。

## 阻断 5 — 冷恢复与运行中断线续接的语义冲突

**卡片原文**　`P2-02b1-codex.md:29,43–48,67`

**代码证据**

- `Core/Connection/AirTTYTerminalAttachment.swift:60,84,168–170` 构造时固定 `initialResume`。
- 同文件 `208–210` 使用 `interrupted.detach()` 返回的偏移续接。
- 同文件 `272–279` 收到 `sessionNotFound` 后自动新开。
- `Core/Connection/AirTTYClientPTY.swift:179–182,204–206` detach 返回已接纳输出的累计偏移。
- `Tests/AirTTYTerminalAttachmentTests.swift:26–41` 明确要求冷启动缺失会话时自动新开。
- 同文件 `112–132` 要求运行中 daemon 重启后缺失会话时新开。
- `P1-00-interface.md:207,209` 明确已有 Q44/Q46 恢复规则。
- `P2-00-interface.md:366–375` 要求存档对应会话不存在时保留画面并进入 `.ended`。

同一个调用现在需要两种不同结果。

另外，Core 初始化时已经收到构造完成的 `transport`，没有协议入口在存档校验后再向它传入正确的初始偏移。

**建议替换第 47–48 行**

> 由 Claude 明确区分存档冷恢复与运行中 daemon 断线续接，并定义向既有 attachment 提供恢复意图、初始 resume 与已解析偏移确认的接口。
>
> 冷恢复时先校验和恢复存档，再启动传输。对应托管会话不存在或不具备持久恢复能力时保留画面，进入 ended，不自动新开。存档损坏但宿主会话仍在时按无存档流程从可用缓冲起点附着，不擅自创建第二个 shell。
>
> 运行中断线继续复用 Q44/Q46。重新打开前等待前一附着的解析确认，确保已接收但未解析的字节不会被跳过。sessionNotFound 的运行中替换行为按冻结裁定执行。Core 不自行调用第二个恢复循环。
>
> 分别迁移冷恢复与运行恢复测试，断言 openPTY 次数、resume 参数、进程身份、最终画面和旧输入结果。

## 阻断 6 — 存档归属与保留规则缺少实际输入接口

**卡片原文**　`P2-02b1-codex.md:22,43–47,55`

**代码证据**

- `P2-00-interface.md:111–119` Core 初始化参数中没有当前账号、宿主节点、访客身份、敏感标记或标签页状态。
- `P2-00-interface.md:342–363` 要求认证归属校验、敏感会话不存档、显示中的会话不淘汰。
- `Core/Terminal/TerminalCheckpoint.swift:4–29,42–52` 当前存档不含新增身份字段。
- `Core/Terminal/TerminalCheckpointStore.swift:12–24,49–52,59–86` 仅按 UUID 保存、读取、删除。
- `P2-00-interface.md:496–500` 主人可以看见访客会话但不得附着。简单判断 `opener.kind == share` 不足以推断当前客户端身份。

现有 API 无法可靠回答以下问题：

- 当前账号和宿主是谁？
- 当前客户端是否为访客？
- 会话是否被平台标记为敏感？
- 哪些存档对应正在显示的标签？
- 已结束的标签什么时候真正关闭？
- 退出账号后，先前启动的后台写盘是否仍可以提交？

**建议新增接口前置条款**

> 由 Claude 冻结存档上下文与生命周期接口，包含可信的当前账号、宿主节点、客户端会话身份、托管会话身份、访客/敏感策略及显示保护状态。身份与授权来源由连接层及平台提供，Core 不自行裁定共享权限。
>
> 未验证身份、访客和敏感会话不写盘。恢复前校验账号、宿主及会话关联，不得先展示再校验。退出账号、忘记会话或删除时使此前排队及正在执行的保存任务失效，不允许迟到写入复活存档。
>
> Store 支持登记和解除正在显示的会话。容量不足且剩余文件均受显示保护时，按冻结策略拒绝新写入或保留上一次有效存档，不得擅自淘汰正在显示的会话。
>
> `close()` 与自然退出保留现有标签最后画面；补充结束后关闭标签的明确事件。平台级账号切换、标签页及恢复列表接线交 P2-05/P2-06，本卡通过注入上下文和生命周期事件完成验证。

此外，`P2-00-interface.md:322` 仍写 `formatVersion = 1`，卡片第 43 行要求递增。

建议一并明确：

> 本次仅将 SSHMonCore 外层 TerminalCheckpoint 格式升至 2，旧外层文件直接丢弃。SwiftTerm 不透明状态编码版本独立管理，不因外层身份元数据变化而修改。

## 阻断 7 — App 和测试白名单不足以通过编译

**卡片原文**　`P2-02b1-codex.md:11–13,34–36`

> App 中两处 for await 若因 output 负载类型变化需改，只做取 `.bytes` 的机械修改。

两处 `for await` 确实存在，但新增枚举 case 会影响后面的穷尽 `switch`。

**代码证据**

| 文件 | 需要迁移的位置 |
|---|---|
| `App/macOS/Terminal/Session/TerminalConnectionDriver.swift` | `63–65,105–134`，事件分发与穷尽 switch |
| `App/iOS/MobileTerminalSessionController.swift` | `208–217,260–312`，字节入队与穷尽 switch |
| `Tests/AirTTYTerminalAttachmentTests.swift` | `53,80,270,332–353`，旧 output 构造及固定 AsyncStream.Iterator 类型 |
| `Tests/ConnectionPTYSessionsTests.swift` | `86–120`，当前明确断言旧事件序列 |
| `Tests/ConnectionPTYInputTests.swift` | `211–218`，直接消费 terminalOutput |
| `Tests/Terminal/TerminalOutputBackpressureTests.swift` | `12–13`，使用旧 output(Data) |
| `Tests/Terminal/FakeTerminalPTYTransportTests.swift` | `14–35,85`，旧事件脚本 |

**建议替换文件白名单**

> 允许修改上述两份 App 文件中与事件负载、新增枚举分支、原有输入提示和既有附着行为直接相关的机械适配，逐处列出；不迁移平台架构，不新增 UI，不使用笼统 default 吞掉新事件。
>
> 允许迁移 SSHMonCoreTests 下 AirTTYTerminalAttachmentTests、ConnectionPTYSessionsTests、ConnectionPTYInputTests、ConnectionSocketScript 和相关契约测试，而非仅限 Terminal 子目录。保留所有既有成功、失败、顺序、输入排队和恢复语义断言。

## 应改 8 — “端到端背压”验收预算不完整

**卡片原文**　`P2-02b1-codex.md:34–37`

> 在途字节（channel + coalescer）不超过 2 MiB + 16 个块。

**代码证据**

- `Core/Connection/ConnectionWireTypes.swift:27` PTY 输出缓存为 256 块。
- `Core/Connection/AirTTYClientPTY.swift:60,128–133` 存在独立的上游有界队列。
- `Core/Connection/AirTTYStreamFrame.swift:4–15,33–89` 单帧允许最大 1 MiB，队列按事件数控制。
- `mesh/ptyhost/budget.go:19` 正常输出每块最多 32 KiB。
- `Core/Terminal/TerminalOutputCoalescer.swift:14,57–63` 自身已有 2 MiB 预算。
- `Core/Testing/FakeTerminalPTYTransport.swift:19–23,70–91` 现有假传输是按需拉取，无预取队列。

正常 32 KiB 块下，上游 256 块就可能单独占用 8 MiB。卡片目前的测试无法证明全链路的内存边界。

**建议替换第 37 行**

> 分别冻结并验证 socket → PTYHandle 有界队列、attachment channel、coalescer、正在解析批次及生产者暂存块的容量。区分 coalescer 的 2 MiB 高水位与整个客户端链路的总预算，统一修订 P2-00 §1 规则 3 的表述。
>
> 使用 ConnectionSocketScript 或真实 socket 驱动生产 AirTTYClientPTY 与 Attachment。暂停解析后，依次证明各层停止取数，记录最大块数和字节数；恢复后逐字节比对完整输出。
>
> 覆盖满通道时 close、detach、取消、上游错误、控制事件交错及消费者提前退出，证明无死锁、无丢失、无重复，所有挂起方均被唤醒。

建议优先评估能否复用现有 `AirTTYStreamBuffer` 的有界交付机制，避免两个独立队列都维护类似的取消与唤醒代码。

## 应改 9 — P2-03 的实际能力与卡片要求存在差异

**卡片原文**　`P2-02b1-codex.md:10,23–26,30,40,46`

有三处需要落实。

### 9.1 存档已经压缩

**代码证据**

- `ST/Checkpoint/TerminalCheckpoint.swift:86–99,131–139,220–228` 的 `serializeState()` 在返回前已完成 LZFSE 编码和压缩。
- `P2-03.result.md:84` 已明确传给后台存储的是序列化结果。

**建议替换第 46 行**

> 在解析队列片间调用一次 `TerminalStateGuard.serializeState()`，同时捕获已解析偏移与对应元数据。沿用 SwiftTerm 已有压缩和裁剪，不二次压缩，不将活的 Terminal 传给后台。后台执行存档封装与原子写盘。编码失败保留上一次有效存档及偏移。

### 9.2 选区读取接口不完整

**代码证据**

- `ST/Concurrency/TerminalViewport.swift:64–67` 的当前选区是内部属性。
- 同文件 `133–181` 公开了滚动和设置选区，未公开对应的选区读取方法。
- `ST/Concurrency/TerminalStateGuard.swift:89–115` 限制解析锁及 `readContent` 对视口状态的访问。
- `P2-03.result.md:78–84` 禁止长读取时直接访问选择和视口标量。

仅允许增加 `resetParserState()`，将迫使执行方重复维护选区状态，或违反短锁规则。

**建议替换第 10、30 行**

> SwiftTerm 除 resetParserState 外，允许按冻结契约补齐选区快照、词/行选择所需的最小 guard 视口接口。视口状态由引擎唯一持有，主线程只通过短锁修改；复制文本时先取稳定选区，再在解析队列片间读取内容。测试覆盖满缓冲裁行、备用屏切换与选区失效。

### 9.3 `resetParserState()` 不能只调用现有 `parser.reset()`

**代码证据**

- `ST/EscapeSequenceParser.swift:594–603` 的 reset 未显式清除 `_parsTxt`。
- `ST/Checkpoint/CheckpointMetadata.swift:98–127` 保存并恢复了 `_parsTxt`、DCS 状态和 UTF-8 putback 缓冲。

**建议替换第 40 行**

> 依据 CheckpointMetadata.ParserContinuation 所覆盖的全部未完成解析状态实现 resetParserState，检查 parser 参数文本、收集缓冲、OSC/APC、活动 DCS handler 及 Terminal 的 UTF-8 暂存。不得重置已提交画面和终端模式。分别测试半截状态直接遇缺口，以及保存、恢复半截状态后再遇缺口。

## 应改 10 — 重连状态、控制权和阶段 API 的交界尚未定义

**卡片原文**　`P2-02b1-codex.md:22,28,36,52,76`

**代码证据**

- `Core/Connection/AirTTYTerminalAttachment.swift:19–27` 当前事件没有 `.reconnecting(attempt:retryIn:)`。
- `Core/Connection/ConnectionWireTypes.swift:303–308` 对应状态来自 SSE。
- `App/macOS/Terminal/Session/TerminalConnectionDriver.swift:137–145`、`App/iOS/MobileTerminalSessionController.swift:315–322` 目前由平台直接订阅会话状态。
- `Core/Terminal/TerminalSessionPlugin.swift:14–22` 现有 state 只有五个插件字段。
- `P2-02b2-codex.md:5–6,20–23` 2b-2 禁止修改 Connection，却依赖控制事件和角色信息已经完整传递。

卡片同时要求“公共 API 全部按契约”，又推迟 `.key`、控制权和输入提示，验收边界不清楚。

**建议替换**

> 2b-1 负责从既有 ConnectionEventStore 派生当前附着的重连状态和路由变化，通过冻结的传输事件或只读状态接口交给 Core。按 sessionID 与附着身份过滤旧状态，不建立第二条 SSE 和重连循环。
>
> 2b-1 交付 bytes/text/paste、完整有序控制事件及输入丢弃来源；2b-2 负责 `.key`、OSC 9;4、controlRole、inputNotice 和旁观输入限制。明确两卡各自阶段性公开 API 和测试，不留空壳实现，不要求 2b-2 回头修改 Connection。
>
> 2b-1 尚未完成旁观输入限制时，不得被平台作为已完成的生产会话核心接入。

## 应改 11 — release 性能验收与假传输构建条件不一致

**卡片原文**　`P2-02b1-codex.md:51,54,56–60`

**代码证据**

- `Core/Testing/FakeTerminalPTYTransport.swift:1,102` 受 `#if DEBUG` 限制。
- `Core/Testing/FakeConnectionService.swift:1` 同样受 DEBUG 限制。
- `Tests/Terminal/TerminalOutputBackpressureTests.swift:6` 已对部分假传输测试加条件。
- `P2-03.result.md:124` 的 release 基准使用独立环境变量和过滤器。

当前卡要求 release 下通过假传输灌入 50 MiB，却没有说明如何构建可用的 release 测试输入。

另外，只测灌入结束时间，很容易测成“入队吞吐”，无法证明解析吞吐。

**建议替换性能及恢复验收**

> 提供 release 可编译的测试专用输入源，放在测试或基准目标内，不为生产构建开放 DEBUG 替身。明确 release 构建命令、测试过滤器、固定语料及其 SHA-256。
>
> 吞吐从第一字节进入传输链路计至最后一段完成解析、发布最终偏移及终态为止；同时断言累计解析字节数、最终偏移和已知画面内容。主线程心跳独立计时，记录样本数、最大间隔和总耗时，保存原始输出。
>
> 回放副作用测试使用真实 SwiftTerm 控制序列和记录型平台回调，断言回放期间应答、剪贴板、通知、响铃、审批和配额提示均为零，切回实时后各自恰好触发一次。覆盖回放结束后的延迟 probeTick，防止旧画面延迟触发提示。
>
> 连续恢复及 overflow 后强退验收至少包含一条真实 netd 与生产 attachment 的集成链路，记录每次请求偏移、实际回放区间、解析偏移、存档偏移、代次和最终画面。

### 推荐重新拆卡

| 子卡 | 目标 | 主要文件 |
|---|---|---|
| 2b-0（Claude） | 回放边界、合成字节、恢复意图、存档上下文 | P2-00、WIRE、接口和 golden |
| 2b-1a | PTY 有序事件、背压、偏移确认 | Connection、传输协议、连接测试及必要 Go 接线 |
| 2b-1b | Core 解析执行器、插件、视口、状态 | Terminal、Package.swift、SwiftTerm 最小补充 |
| 2b-1c | 存档与恢复生命周期 | TerminalCheckpoint、Store、Core 恢复接线 |
| 2b-1d | 综合故障与性能验收 | 测试、基准、证据 |
| 2b-2 | 保留原按键、进度、控制权目标 | 原 2b-2 范围 |

其中 2b-1a 必须先建立可依赖的真实事件语义。否则 2b-1b 可能在 Fake 上全绿，却无法接入生产 transport。

---

# 六、四张卡之间的文件冲突与推荐派发顺序

## 6.1 文件冲突矩阵

| 组合 | 实际冲突 | 判断 |
|---|---|---|
| P2-10 × P2-11 | 主要是共同门禁执行和测试夹具使用 | 源码可以并行，正式验收应隔离 |
| P2-10 × P2-09 | P2-09 需要额外 sshcore race 和专项证据 | 源码可以并行，避免双方改验收脚本 |
| P2-10 × 2b-1 | `.build`、全量测试、release 证据 | 源码可以并行，正式验收应隔离 |
| P2-11 × P2-09 | 连接协议、错误、客户端、能力、golden | **必须串行** |
| P2-11 × 2b-1 | PTY 控制帧、握手元数据、能力及事件生成 | **原卡不可并行** |
| P2-09 × 2b-1 | Attachment、ConnectionService、Fake、App 构造方和连接测试 | **原卡不可直接并行** |

### P2-11 与 2b-1 的具体重叠

| 文件 | P2-11 所需 | 2b-1 所需 |
|---|---|---|
| `Core/Connection/AirTTYClientPTY.swift:49–70,128–148` | 能力验证、删除字段猜测 | 输出范围、回放属性、控制事件 |
| `Core/Connection/AirTTYPTYActivity.swift:170–199` | 代次和能力缺失处理 | overflow 修正与 inputDropped 映射 |
| `Core/Connection/AirTTYTerminalAttachment.swift:234–255` | 消除旧握手默认值回退 | 改造有界事件通道 |
| `Core/Connection/ConnectionWireTypes.swift:210–231` | PTY 能力对应字段 | 回放终点 |
| `mesh/connsvc/stream_pty_peer.go:88–149` | 对端能力及重新协商 | 回放边界与流内续接 |
| `mesh/conn/WIRE.md:153–159` | 旧端兼容语义 | 偏移和恢复字节语义 |
| `Tests/ConnectionPTYSessionsTests.swift:86–120` | 新握手夹具 | 新事件顺序 |
| `Tests/ConnectionSocketScript.swift:109–157` | hello 请求 | 端到端背压及控制帧测试 |

所以 P2-11 卡第 27 行“本卡不碰 Attachment 与 Terminal”不足以证明文件互斥。即便不改 Attachment，两边仍会同时修改 `AirTTYClientPTY` 等文件。

### P2-09 与 2b-1 的具体重叠

至少包括：

- `Core/Connection/AirTTYTerminalAttachment.swift` — target 持有方式、构造与重新打开。
- `Core/Connection/ConnectionService.swift` — openPTY 请求及 transport 边界。
- `Core/Testing/FakeConnectionService.swift` — 新认证参数与 PTY 元数据。
- `Tests/AirTTYTerminalAttachmentTests.swift`、`ConnectionPTYSessionsTests.swift`。
- `App/iOS/MobileTerminalSessionController.swift`。
- `App/macOS/Terminal/Session/TerminalConnectionDriver.swift`。

`P2-09.md:3` 中“文件集不重叠”的判断需要删除。

## 6.2 推荐派发顺序

```text
P2-01 已提交
    │
    ├── P2-10 修订后立即派发
    │
    └── Claude 接口增量审查
          ├── P2-11a 版本、能力、错误及协商状态机
          ├── 2b-0 回放边界、偏移、恢复及存档状态机
          └── P2-09a 凭据生命周期及身份模型
                    │
                    ▼
          P2-11b 本机握手及全部客户端
                    │
          P2-11c 对端握手、PTY 能力与元数据
                    │
                    ▼
          2b-1a 有序传输、偏移与背压
                    │
           ┌────────┴────────┐
           ▼                 ▼
    2b-1b Core 解析      P2-09b/c Go 凭据拆分
           │                 │
    2b-1c 存档恢复       P2-09d Swift 凭据迁移
           │                 │
           └────────┬────────┘
                    ▼
            联合集成与故障验收
                    │
          2b-2 按键、进度、控制权
                    │
              P2-05 / P2-06
```

上图并行部分有一个前提：2b-1a 合入后冻结 Connection 接口，后续 Core 和存档实现只消费该接口；P2-09d 独占 Connection、App 认证调用方及相关连接测试。若存档接线仍需要修改 Attachment，则先串行完成这部分。

另外，当前 `cards/ACTIVE.md:3–6` 占用表为空。派发前建议由 Claude 登记实际文件清单，并指定任务总表的单一维护者。多个执行方同时更新 `TASKS.md` 也会破坏文件互斥。

---

## 七、派发前最终检查

建议 Claude 先确认以下五项，再启动后三张实现卡。

| 待裁定项 | 推荐方向 |
|---|---|
| 如何判断回放结束 | 从附着时的原子 `CurrentOffset` 传递回放终点 |
| 合成恢复字节如何记偏移 | 同一路径、独立标记、真实偏移零推进 |
| 冷恢复遇到不存在的会话 | 保留存档画面并结束，运行中断线继续遵守 Q44/Q46 |
| 谁负责重新取得 Keychain 凭据 | 平台授权客户端提供，netd 复用既有 PromptBroker 与 Lifecycle |
| 能力不兼容是否属于权限不足 | 独立升级错误，保留原授权拒绝语义 |

**最终建议：先派修订后的 P2-10，同时完成 P2-11、P2-09 和 2b-1 的契约增量。** 当前最值得避免的风险，是在回放终点、凭据生命周期和冷恢复语义尚未确定时投入大量实现。按照 PLAN 每卡最多返工一轮的限制，这三项都应该在接口审查阶段解决。