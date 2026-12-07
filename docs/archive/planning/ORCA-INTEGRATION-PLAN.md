> **DEPRECATED / ARCHIVED**: Per locked decision D5, AirTTY is built as an independent product with no Orca integration.
> Superseded by [docs/AIRTTY-MASTER-PLAN.md](../../AIRTTY-MASTER-PLAN.md).

# SSHMon × Orca 整体融合方案

## 目标

让使用自有 Mac mini、Linux 开发机或 VPS 的开发者，在 SSHMon 里完成一次远程 AI 开发任务的全流程。从选择机器和仓库开始，启动 Codex 或 Claude Code，途中用 iPhone 接手，最后回到 Mac 查看改动和测试结果。已经在用 Orca 的开发者也能在 SSHMon 看见其工作区和主机关联，并打开 Orca 中的原会话。

**产品选择**　SSHMon 原生掌握主机、任务入口和移动端体验。Orca 作为可选的工作区与会话来源。首轮以个人开发者和自建主机为目标，建议先用一台常在线的 Linux 开发机、一台 Mac 和一部 iPhone 验证。

方案基于本仓库源码及 Orca 公开文档。时间和验收阈值是规划建议。Orca 实机兼容性、跨设备接续和真实设备推送尚待验证。

## 一、产品形态

SSHMon 的监控入口回答「哪台机器可用、资源有没有异常」，新工作台回答「哪个任务在运行、需要我做什么、改了哪些文件」。两者通过实际执行主机关联。比如在任务旁显示目标机器的磁盘异常，用户点击可以进入已有监控或终端；只有掌握进程和任务的确切映射才显示任务资源用量。

一次完整使用流程如下。

1. **选择在哪跑。** 在 Mac 的开发工作台选主机、仓库、起始分支和 Agent。任务同时显示执行主机与代码位置，便于判断机器是否在线、磁盘是否足够。
2. **启动并持续运行。** 在远端打开独立工作目录和终端。合上作为客户端的 Mac 后，常在线的远端主机继续运行任务。任务跑在 Mac 本机时，按实际休眠和进程状态展示。
3. **从手机接手。** iPhone 的「待处理」列出需要输入、轮次完成和执行失败的任务。点开后定位到具体任务，再进入同一远程终端查看上下文、回复或确认。
4. **回到 Mac 验收。** 任务页显示分支、改动文件、diff 和已记录的测试结果。确认后提交或推送。归档后可回看任务出处、时间和结果。

| 入口 | 用户看到什么 | 主要动作 |
| --- | --- | --- |
| macOS 监控坞 / 菜单栏 | 主机状态及待处理任务数 | 跳到主机或待处理列表 |
| macOS 开发工作台 | 项目、任务、运行主机、工作目录、终端、改动 | 启动、接续、查看 diff、归档 |
| iPhone | 待处理、运行中、最近完成 | 打开指定任务、接入终端、短回复、查看改动摘要 |
| iPad | 任务列表与终端或 diff 并排 | 接续和窄屏之外的代码审查 |
| Widget / Live Activity | 脱敏状态、任务数与更新时间 | 点开任务，详情在 App 内读取 |
| Apple Watch | 后续可评估只读摘要和提醒 | 进入独立立项。当前 Xcode 工程的分发范围是 iPhone / iPad 加 Widget |

首次入口放在 macOS 已有工作区和 iOS 现有终端区，从主机详情也可直达。待办列表独立于监控告警，机器异常与任务待处理可以互相跳转。监控坞只承担摘要和跳转。 [macOS 工作区入口](App/macOS/App/AppModel+WorkspaceSessions.swift#L114) · [iOS 现有导航](App/iOS/SSHMonIOSApp.swift#L249) · [分发范围](README.md#分发模式与本地构建)

## 二、怎么和 Orca 融合

| 路线 | 能拿到什么 | 成本与边界 | 建议 |
| --- | --- | --- | --- |
| 只借鉴 Orca 的工作流 | 原生任务、远程接续、Git 审查能力 | 接续体验可控，已有 Orca 会话无法出现 | 作为 SSHMon 主线的基础 |
| 原生工作台加 Orca 适配器 | 在原生任务列表中看到 Orca 的项目、worktree、Agent 状态，并打开原会话 | 需要处理 Orca 版本、目标主机和状态时效。完整原生交互依赖进一步验证 | **推荐，纳入首轮路线** |
| 以 Orca Runtime 为核心 | 让 Orca 持有工作区、终端、Agent 和账户 | SSHMon 的开发功能依赖 Orca 是否运行及其协议覆盖。官方移动连接与第三方客户端兼容范围待证实 | 适合已有 Orca 部署的重度用户，作为独立验证方向 |
| Fork 或嵌入整个 Orca | 从 Orca 自带桌面、移动和运行时能力起步 | Electron/Node 与 SwiftUI/Go 并存，需要维护两套运行时、签名、升级与回归 | 仅在目标转为构建完整跨平台 IDE 时重新评估 |

Orca 的 MIT 许可允许代码复用和修改，分发所复制的代码或实质部分时需要随附版权与许可声明。原生适配器先通过文档化 CLI 组合产品。安装 Orca 的用户显式启用连接器，配置哪个 Orca 执行主机对应哪个 SSHMon 主机。Orca 的项目、工作区与进程始终由 Orca 管理。 [Orca 许可](https://github.com/stablyai/orca/blob/main/LICENSE) · [构建配置](https://github.com/stablyai/orca/blob/main/package.json) · [CLI 接口](https://orca.dev/docs/cli/reference)

| Orca 能力 | SSHMon 的对应设计 | 落点 |
| --- | --- | --- |
| Agent 列表和会话接续 | 原生远端会话，外加可跳回 Orca 的会话列表 | 内测 |
| 跨主机状态与手机提醒 | SSHMon 待处理列表、主机联动、后台通知 | 首个公开版本 |
| 平行 worktree 与 diff | 原生创建工作区，预览变更和测试状态 | 首个公开版本 |
| 结构化聊天、会话历史和细粒度权限提示 | 保留终端原貌，验证某个 Agent 有稳定结构化接口后再加原生聊天 | 后续验证 |
| 多 Agent 协作和 GitHub / Linear 工作流 | 用户选择任务和运行目标，审批发布动作。按需求逐个接入 | 后续验证 |
| 编辑器、浏览器、插件市场、云 VM 和完整机器人平台 | 可在实际需要时从任务打开 Orca 或现有工具 | 当前路线之外 |

## 三、技术架构

```mermaid
flowchart LR
    UI[macOS 工作台和 iOS 待处理] --> Tasks[SSHMon 任务目录]
    UI --> Fleet[SSHMon 主机监控和告警]
    Tasks --> Native[原生 SSH 执行]
    Native --> Remote[用户的远端主机<br/>tmux / Git / Codex / Claude Code]
    Tasks --> Orca[可选 Orca CLI 适配器]
    Orca --> Runtime[用户的 Orca runtime]
    Remote --> Events[可选远端事件采集]
    Events --> Inbox[Mesh 服务端任务事件与待办]
    Inbox --> Push[APNs 通知]
    Push --> UI
```

### 任务归属与状态

| 对象 | 最小字段与归属 |
| --- | --- |
| 主机 | 现有配置 ID、传输方式和身份。SSHMon 管理，设备上的 SSH 凭据留在各自凭据存储中 |
| 仓库与工作区 | 主机 ID、远端路径、起始提交、分支、工作区 ID。实际 Git checkout 由执行主机或 Orca 持有 |
| 任务 | SSHMon 跨端稳定 ID、标题、工作区 ID、所用 Agent、执行来源、创建时间和归档状态。任务结束由明确的结果或用户操作确认 |
| 执行会话 | 任务 ID、运行时及主机标识、原生 `tmux` 会话定位符或 Orca 会话 ID。临时终端句柄随运行时刷新 |
| 状态事件 | 稳定事件 ID、任务 ID、执行轮次、事件类别、来源、序号或游标、发生时间及接收时间。事件断档后先重新读取状态 |

把「任务生命周期」「当前轮次状态」「连接状态」独立建模。同一任务可有多轮工作。`等待输入`、`轮次完成`、`进程退出` 和 `任务已验收` 含义不同。主机不可达时保留最后状态和更新时间；过期事件、帧序乱序和客户端重试须经去重后再决定是否更新待办。终端识别结果用于界面提示，结构化事件或明确的进程结果支撑可靠通知。 [macOS 终端状态机](App/macOS/Terminal/Session/TerminalActivityStateMachine.swift#L3) · [iOS 终端识别](App/iOS/Lifecycle/MobileAICLIActivityDetector.swift#L40) · [Orca Agent 状态契约](https://github.com/stablyai/orca/blob/main/skill-guides/orca-cli.md#agents-by-id)

### 执行、接续与跨设备身份

- **普通 SSH。** 原生任务通过已有 SSH 认证与目标解析连接，用户显式启动 Codex 或 Claude Code。远端生成或枚举已登记的 `tmux` 定位符。Mac 和 iPhone 使用各自凭据登录同一远端用户，按任务 ID 解析并接入指定会话。查询和接入与创建分开，失效会话显示退出或未知。首轮可在 iPhone 上手动绑定同一主机和会话，跨机任务目录同步在阶段 3 交付。 [现有 tmux 命令模板](Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSnippetStore.swift#L364) · [iOS 目标解析](App/iOS/Stores/FleetStore+Targets.swift#L10)
- **Mesh。** 复用现有设备的断线恢复。当前持久 PTY 按设备公钥绑定，测试明确拒绝同账号的另一设备接管。跨 Peer 交接单独验证可撤销的会话授权；在此之前可以让两台设备通过各自授权的 SSH 路由进入同一远端 `tmux`。移动端从预览进入输入时要看到主机与任务，双端同时接入时明确谁可以写。普通 SSH 会话本身服从远端用户权限，普通 `tmux` 接入也无法管住该用户在 App 外的操作。 [PTY 归属检查](mesh/netd/pty_sessions.go#L119) · [跨 Peer 拒绝测试](mesh/netd/pty_sessions_test.go#L265) · [iOS PTY 恢复](App/iOS/MobileTerminalSessionController.swift#L293)
- **Orca。** 适配器以 `runtime + execution host + workspace + session` 识别项目和任务。使用公开 JSON CLI 获取列表和状态，按需从 Mac 打开 Orca 的原会话。历史状态注明更新时间，运行时重启后重新获取句柄。原生 iOS 直接控制 Orca 会话列入后续验证。其移动端源码中的版本化协议说明第一方客户端如何通信，外部兼容范围需要独立确认。 [CLI 终端契约](https://orca.dev/docs/cli/reference#terminals) · [Orca Mobile 协议说明](https://github.com/stablyai/orca/blob/main/mobile/README.md#protocol-version-compatibility)

界面区分「接回同一进程」「在新进程继续已有对话」和「带摘要开新任务」。每种动作按来源的实际能力显示。比如 Orca 的 Codex 终端默认使用各标签独立的服务，SSHMon 的 Codex CLI 是否能看到该对话需要按配置验证。 [Orca 的 Codex 会话说明](https://orca.dev/docs/agents/codex#each-codex-terminal-runs-on-its-own-server)

### 通知、存储与权限

- **基础模式。** 执行、接续和已连接时的状态读取走 SSH。主机已有 `tmux` 与 Agent CLI 即可验证。这些工具的安装和 Agent 登录由主机用户决定。
- **在线提醒模式。** 用户可在执行主机或与 Agent 同寿命的常在线主机启用事件采集。经主机和任务授权发送脱敏事件，通过现有 Mesh 设备注册和 APNs 传输投递。接收端以任务 ID 打开或补拉状态，覆盖冷启动、已退出登录、已归档和已有终端四种路径。未配置 APNs 时，用户打开 App 仍可补读待办。普通通知和 ActivityKit 远端更新分别验收。 [APNs 注册](App/iOS/Stores/AuthStore.swift#L289) · [现有 APNs 传输](mesh/server/apns.go#L213) · [iOS 现有 Live Activity](App/iOS/Lifecycle/MobileLifecycleCoordinator.swift#L358) · [Apple ActivityKit 远端推送](https://developer.apple.com/documentation/ActivityKit/starting-and-updating-live-activities-with-activitykit-push-notifications)
- **数据范围。** 默认保留任务元数据、状态和执行定位符。原始终端输出、提示词、源码和模型凭据由执行端持有，用户打开会话时按权限读取。锁屏默认显示通用文案。推送凭据和设备令牌走现有设施，任务事件以所属账户和授权设备限制访问。
- **操作范围。** 按查看、接入输入和管理任务授予权限。Agent 使用用户配置的沙盒与审批能力；批准时展示当前请求和目标会话，过期状态只用于导航。分支、提交、推送和清理让用户在目标工作区内确认。Worktree 隔离文件工作目录；运行权限由主机账号、容器及 Agent 沙盒等机制决定。 [Git worktree 文档](https://git-scm.com/docs/git-worktree) · [Orca Agent 启动默认值](https://orca.dev/docs/model/agents-sessions#launch-defaults)

### 部署与分发

| 部署方式 | 要准备什么 | 哪些设备需要在线 |
| --- | --- | --- |
| 原生 SSH 开发 | 用户的远端 SSH、`tmux`，以及已安装并登录的 Agent CLI | 执行主机在线即可持续运行，客户端仅在使用时连接 |
| 自托管提醒 | 常在线事件采集、已有 Mesh 服务、已配置 APNs 的 iOS 签名和设备注册 | 采集端、Mesh 服务和执行主机在线，交付由 APNs 和设备系统决定 |
| Orca 互通 | 用户安装 Orca，连接器选定具体运行时及执行主机 | Orca 适配器需要能访问选定运行时，实际任务由对应执行端负责 |

macOS 先在现有 Developer ID 直发轨道验证 CLI 进程调用及签名包。iOS 继续用现有 iPhone / iPad App，通过已授权连接读取任务和接入终端。可选的 macOS 沙盒构建单独验证连接器，能力按实测结果开放。监控用户可沿用只配置 SSH 的入口。 [现有分发轨道](Config/README.md) · [Orca Runtime 部署](https://orca.dev/docs/ways-to-run)

## 四、实施与验收

### 阶段 0 · 验证接口和真实运行环境

**对目标的作用**　先确定两端确实能接同一远端任务，并明确哪些 Orca 能力可稳定用于产品。

- 在一台测试主机记录 SSH、`tmux`、Git、Codex/Claude Code 版本。跑一次客户端休眠、手机切网和重接，记录执行是否延续及退出状态。对比已有 macOS 与 iOS 命令模板和 SSH 执行入口。 [macOS 命令模板](Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSnippetStore.swift#L364) · [iOS 命令模板](App/iOS/Terminal/MobileSnippetVault.swift#L197)
- 用用户安装的 Orca 验证 `orca status --json`、`orca host list --json`、`orca repo list --json`、`orca worktree ps --json`、`orca terminal list --json`、`orca agent list --json`。从 `host list` 获取确定的 `--host` 或 `--environment`，只采用实际安装版本返回且可验证的字段。为缺失字段、宿主离线、句柄过期和多宿主匹配保存脱敏样例。 [官方 CLI 参考](https://orca.dev/docs/cli/reference) · [Agent CLI 指南](https://github.com/stablyai/orca/blob/main/skill-guides/orca-cli.md#agents-by-id)
- 验收以真实主机上的接续记录、CLI JSON 能力表和支持版本为准。终端原始流、后台 Orca 事件、iOS 直接接入 Orca 分别记为独立能力。`terminal read --screen` 属于屏幕快照，默认的 `terminal read` 也会去掉终端转义。 [Orca 终端读取文档](https://orca.dev/docs/cli/reference#terminals)

### 阶段 1 · 原生任务与双端会话接续

**对目标的作用**　Mac 和 iPhone 可以接回同一个持续运行的任务。

- 在现有工作区新增任务入口。首版支持用户已有仓库目录，选择 Codex 或 Claude Code，记录任务 UUID、远端用户和会话定位符。Mac 与 iPhone 的终端入口增加按任务精确选中和接入的路径，保留各自的现有会话模型。普通终端打开和任务接入继续使用现有 SSH 宿主配置。 [macOS 工作区建连](App/macOS/App/AppModel+WorkspaceSessions.swift#L157) · [iOS 现有按主机复用逻辑](App/iOS/Stores/TerminalStore.swift#L84)
- 验收包括同机两个任务、加入已有会话、连接失败重试、Mac 休眠及 iPhone 冷启动手动接入。两个任务不能串线，网络重试不能重复启动，任务已退出时打开历史或显示结果。清楚区分「离开终端」「停止 Agent」「结束远端会话」。对只用监控或普通 SSH 的用户做回归。

### 阶段 2 · Orca 的实际互通

**对目标的作用**　已经在用 Orca 的用户也能从 SSHMon 找到远端任务和执行主机。

- 在 macOS 增加显式启用的 Orca 连接器。先交付只读导入/刷新、主机映射、查看状态和跳转原会话。桌面跳转按实际 CLI 版本验证 `orca terminal switch --terminal <handle> --json`，结构化聊天另走经验证的入口。只读失败或用户关闭连接器时，显示来源不可用。 [CLI 主机与终端](https://orca.dev/docs/cli/reference#choose-a-host) · [Orca CLI Agent 会话说明](https://github.com/stablyai/orca/blob/main/skill-guides/orca-cli.md#agents-by-id)
- 确认映射真实且无歧义后才考虑提供「在 Orca 启动」。若后续接入 `orca agent launch`，需区分 `outcome.kind` 的聊天和终端结果，同时核实该版本默认审批设置。结果丢失有 `operationId` 时走官方重试；没有可靠 ID 时先查询工作区。 [Agent 启动契约](https://orca.dev/docs/cli/reference#launch-an-agent-in-an-existing-workspace)
- 验收包括 Orca 未安装、未运行、版本不支持、同名主机、运行时重启、Agent 历史与运行状态不一致，以及 SSH 目标未被本次查询覆盖。未覆盖主机的列表缺项记为未知。后续可验证 Orca 插件里的 `agents.list` 与 `agent.status.changed`；插件事件来自 Orca 宿主，常在线覆盖需实测。 [Orca 插件接口](https://github.com/stablyai/orca/blob/main/docs/reference/plugin-host-api.md#events)

### 阶段 3 · 跨设备任务目录、待办与后台提醒

**对目标的作用**　离开桌面后，用户能知道哪个任务需要处理，并在冷启动时接到正确会话。

- 加入跨端稳定任务目录、事件同步和待处理列表。远端事件采集先支持一个有实机证据的 Agent 及版本。完善去重、顺序校验、状态过期、断线补读、账户切换、设备撤销。通用终端信号继续提供本地提示。APNs payload 增加任务路由所需 ID，客户端点开后重新认证和解析。 [当前 iOS 路由](App/iOS/MobileAppModel.swift#L99) · [现有 APNs 投递测试](mesh/server/snapshots_alerts_apns_test.go#L733)
- 验收用真机覆盖 Mac 离线、iPhone 前台/后台/冷启动、推送关闭、消息重复和异序、两任务同时待确认、切换账号以及无权设备。确认拒绝过期输入请求。服务器重启后显示执行失联或已退出；可读取存下的状态，恢复同一执行进程取决于主机实际存活情况。

### 阶段 4 · Worktree 并行开发、改动审查与发布动作

**对目标的作用**　多个任务能同时进行，结果可以在任务原位置检查后交付。

- 支持远端仓库与起始提交选择、按任务创建 branch/worktree、查看分支与变更。读列表使用 `git worktree list --porcelain -z`。Mac 上逐文件查看 diff 和测试结果，iPhone 先做文件摘要与有限大小的只读预览。原生 Git 和 Orca 分别管理各自创建的工作区；Orca 的 `file diff` 用于打开 Orca 标签。 [Git worktree 契约](https://git-scm.com/docs/git-worktree) · [Orca worktree 模型](https://orca.dev/docs/model/worktrees) · [Orca 文件命令](https://orca.dev/docs/cli/reference#files)
- 提交和推送采用明确的目标分支与用户确认，分开交付。归档和清理区分开，保留脏目录与未合并分支并提示处理。验收从同一仓库开展两个任务，覆盖文件名带空格、路径相同但主机不同、创建冲突、二进制/大 diff、失败退出和重复提交请求。测试结果显示执行者、时间及已知结果来源。

### 阶段 5 · 扩展与规模验证

**对目标的作用**　把已经好用的单人多机流程扩展到更多任务与工具。

- 依据内测数据选择下一项扩展。候选包括结构化聊天、GitHub / Linear 任务入口、Orca 状态插件、授权的跨设备 Mesh 交接、项目级多 Agent 协作。先验证一项依赖，再增加产品支持范围。Orca 插件适配按其 `host.has` 或版本能力检查，验证宿主掉线时的状态。 [Orca 插件开发文档](https://github.com/stablyai/orca/blob/main/docs/reference/plugin-authoring.md) · [Orca 远程运行方式](https://orca.dev/docs/remote-servers)
- 验收按扩展逐项设门。比如多 Agent 必须各自有任务身份、工作区、停止入口和可见的最终结果。跨设备 Mesh 接入必须验证授权绑定、撤销与旧 Peer 行为。任何新增入口触发发布动作时，仍按项目和目标确认。

### 最终验收 · 发布前端到端检查

**对目标的作用**　用一套真实的跨端开发流程验证功能、权限和现有 SSHMon 的基础体验。

- 真机主线为新建任务 → 远端启动 → Mac 休眠 → iPhone 接到提醒并打开正确任务 → 回到 Mac 查看 diff 和测试结果 → 用户确认提交 → 安全归档。并行验证 Orca 已安装与未安装两条路线，至少运行一次同名主机及同主机双任务场景。
- 运行现有 SwiftPM、macOS、iOS 模拟器和相关 Go 测试。补齐新增风险对应的回归用例，重点覆盖任务保持、通知路由、权限撤销、并发创建及 worktree 清理。用真机验证签名、APNs、后台与多网切换。确认无凭据或源码进入推送、分享或日志，并验证旧配置和纯监控路径。 [现有测试入口](scripts/test-all.sh#L52) · [现有 AI 状态测试](App/Tests/SSHMonAppTests/TerminalAIActivityStateTests.swift) · [Mesh PTY 测试](mesh/netd/pty_sessions_test.go#L51)

## 五、范围、投入与是否继续扩张

| 交付里程碑 | 能展示的结果 | 单人开发粗估 |
| --- | --- | --- |
| 可用性验证（阶段 0） | 真正接回同一远端会话，记录 Orca 可用接口和最低验证版本 | 3–5 个工作日 |
| 内测（阶段 1–2） | 双端原生会话接续，Mac 导入 Orca 工作区并跳回原会话 | 再约 2–4 周 |
| 首个公开版本（阶段 3–4 加最终验收） | 跨端待办和提醒、远端 worktree、diff 与任务归档 | 再约 4–8 周 |
| 扩展（阶段 5） | 根据使用反馈逐项验证聊天、外部任务入口、协作和更多部署方式 | 逐项评估 |

以上按一名熟悉仓库的开发者、复用现有签名与测试设施估算。真实 APNs 权限、远端持续事件源、iOS 分发和目标主机兼容是影响公开版本的主要变量。若 Orca 的兼容门未通过，可先发原生开发工作台，并将 Orca 入口标记为实验能力或维持在内测。

**内测判断标准**　用固定网络条件做 20 次双端任务接续，目标至少 19 次成功，并且每次命中正确任务。重复打开或重试同一任务时，远端只出现一份执行。实际使用继续跟踪从首次配置到首次接回所需时间、每周跨设备接续次数，以及多少用户在任务关闭前打开过 diff。只有这些流程被持续使用，才继续投入完整聊天、并行编排或更深的 Orca 协议互通。
