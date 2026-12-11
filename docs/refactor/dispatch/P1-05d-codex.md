你是 Codex，执行 AirTTY 重构任务 **P1-05 5d：iOS 与 MAS 改用同一个 `ConnectionClient`**。

**执行方说明**
- 本步获准修改 `App/iOS/**`、`App/macOS/**`（只限 MAS 装配和 `MacInProcessCoreBridge.swift`）、`App/Shared/**`、`App/Tests/**`、`Packages/SSHMonKit/**`、`SSHMon.xcodeproj/project.pbxproj`、`scripts/build-ios.sh`、`scripts/build-xcode.sh`、`scripts/unwired-allowlist.txt`。
- 不得修改 `mesh/**`、`Packages/SwiftTerm/**`、P1-00。
  - 如果发现 Go 侧缺能力（例如 cbridge 需要新的导出函数，或者 `/v1/conn/*` 缺路由），停下来，写进「质询」，不要自行补。
  - cbridge 只导出 4 个函数：`SMMobile_Init`、`SMMobile_MeshCall`、`SMMobile_FreeString`、`SMConn_Connect`。这是 P1-03 定下的，不得增加。
- HEAD 为 5c-t 系列提交之后，工作区干净。不要 commit。
- 产品还没有正式用户：不兼容旧版本，旧写法直接删除。

**并行执行**
- 按下面的 S、I、M 三组拆给子 agent。S 组（S1）是 I、M 两组的共享基础，由主 agent 先完成并合并，之后 I、M 两组只读 S 的代码。
- I 组内部还可以继续按目录拆：终端、SFTP、Fleet 监控、端口转发、设置与维护。各子 agent 不得同时编辑同一个文件。

## 先读
1. `AGENTS.md`
2. `docs/refactor/cards/P1-05.md` 的 5d 节和 DoD。
3. `docs/refactor/cards/P1-00-interface.md` §10，重点是：Q40（重连期间输入排队）、Q43（监控出错即抛出）、Q44（netd 断开后自动续上）、Q46（`AirTTYTerminalAttachment`）、Q47（每台主机一条连接）、Q48（引擎自动选择、原因码）、Q49（维护操作按路由分派、按 target 重置信任）。
4. `docs/refactor/cards/P1-05.progress.md` 中：
   - 5b-r2 一节里「5d 需要在 iOS 注入……」那一段；
   - 5c-2 一节里「删除量与 5d／5f 交接」。
5. 参考 macOS 的现成实现：`TerminalConnectionDriver.swift`（只渲染 `AirTTYTerminalAttachment` 的事件）、5c-1 的 SFTP 面板和 Fleet 监控、5c-2 的维护和转发。iOS 的写法要和 macOS 一致：凡是与平台无关的逻辑，都放进 `SSHMonCore` 或 `App/Shared`，两端共用，不得复制一份到 iOS。

## 认证提示：本卡不做，等 5e（用户裁定 2026-12-11）
- iOS 现在靠轮询驱动 `HostKeyModal` 和 `TwoFactorPromptModal`（终端、Fleet、连接测试、密钥库 4 处）。这套轮询依赖已删除的 C 函数，本卡把它整套删除：
  - `pollSSHPrompts`、`respondSSHPrompt`、`makeSSHPromptPollingTask`、`respondToPrompt`、`MobileSSHPromptItem`；
  - 各页面的 `promptPollTask` 和弹窗挂载；
  - 删除后不再有调用方的 `HostKeyModal.swift`、`TwoFactorPromptModal.swift`。
- 5e 会先出原型，再做两端统一的提示界面，届时直接订阅 `ConnectionEventStore` 的 `prompts`。本卡不建提示队列，也不做任何过渡界面。
- 从本卡到 5e 之间，iOS 和 macOS 的行为一致：使用已配置的凭据和已信任的主机指纹连接。遇到需要交互的情况（未知或已变化的指纹、需要密码或键盘交互），连接以对应的错误码失败，并在终端、SFTP、Fleet、连接测试页上显示可读的错误（文案复用 `AirTTYConnError` 已有的本地化）。不得静默失败，也不得自动重试。

## S · 共享基础（主 agent 先做）

### S1 进程内运行时，两端只有一份
- iOS 和 MAS 都需要：用 `SMMobile_Init(stateDir)` 初始化一次 Go 运行时，之后用 `CBridgeTransport { SMConn_Connect() }` 构造 `ConnectionClient`。
- 把这件事做成一个共享的启动组件，例如 `AirTTYInProcessRuntime`，放在两个 App 目标都会编译的地方（`App/Shared/`，或者一个两端都链接的小模块）。它负责：
  - 只初始化一次；初始化失败时抛出带原因的错误，不得返回空值或「不可用」；
  - 提供 `ConnectionClient`，同一个进程内只有一个实例，所有页面共用它和它那一条 SSE；
  - 提供 `meshCall(_:)`，包装 `SMMobile_MeshCall` 和 `SMMobile_FreeString`。iOS 的 `MobileBridgeClient` 和 macOS 的 `MacInProcessCoreBridge` 里各有一份这样的代码，合并成这一份。
- `SMConn_Connect` 返回负数时，按 `CBridgeTransport` 现有的错误约定转成连接错误，不得吞掉。

## I · iOS

### I1 终端
- `MobileTerminalSessionController`（及其 `+BridgeAndPreview`）改为直接使用 Q46 的 `AirTTYTerminalAttachment`：
  - 只渲染它的事件：输出、状态、输入反馈、错误；
  - 键盘输入、窗口尺寸、立即重连、退出，分别接到共享的 API；
  - 不另写续接、重试或输入排队逻辑。
- 删除 `SMMobile_OpenTerminal`、`ReadTerminal`、`WriteTerminal`、`ResizeTerminal`、`CloseTerminal`、`FreeBytes` 的全部调用，以及 `detachTerminal(handle:)`。
- `MobileAcknowledgedInputDispatcher`、`PersistentPTYSessionStore`：先查清职责。
  - 和 Q40 的输入排队、Q44 的自动续上重复的部分，删除。
  - 仍有独立用途的（例如 App 被系统杀掉后，重新启动时找回会话列表），改为基于服务端的会话 ID，并在结果里逐条说明理由。
- `NewSessionSheet.onConnected`：唯一的构造点传的是 `nil`，是死钩子。要么接到真实动作，要么删除。完成后，全仓的未接线门禁应该通过。
- 前后台：进入后台、回到前台、换网时，通过 `ConnectionClient.notifyEnvironment` 通知一次。删除 iOS 自己的 `/v1/network-changed` 调用和 `probeSSHLiveness`。连接是否还活着，以连接服务的事件和链路状态为准。
  - `MobileLifecycleCoordinator` 中只和 Mesh 相关的休眠、唤醒（`hibernateMesh`、`wakeMeshOnDemand`）继续走 Mesh 调用。和 SSH 相关的部分改走连接服务。

### I2 SFTP
- `MobileSFTPFDClient`（及其 `+PacketIO`、`+Transfers`）以及 `MobileSFTPWireBuffer`，是在 Swift 里自己实现的 SFTP 协议。改为使用 5c-1 的 `SFTPHandle`，与 macOS 共用同一个客户端。删除这几个文件和 `openSFTPSocketFD`、`SMMobile_OpenSFTPFD`。
- 浏览、预览、语法高亮、传输队列、传输横幅这些界面保留。传输进度和让路窗口（Q47 的 LEDBAT）沿用共享客户端提供的结果，iOS 不另行计算。

### I3 Fleet 监控
- `FleetHostDetailView` 的 `streamLiveMetrics`（`SMMobile_StartCollector`、`PollCollector`、`StopCollector`）改为使用 `MonitorHandle`。出错就抛出（Q43），界面显示错误，不得静默重试。和 macOS Fleet 共用解析和模型。

### I4 端口转发
- `MobilePortForwardSheet` 的 `syncSSHPortForwards`、`listSSHPortForwards`、`startMeshLocalForward`、`stopMeshLocalForward`、`listMeshLocalForwards`，改为 Q49 的 `maintenance` 转发接口，由 Go 按路由分派。iOS 不再区分「SSH 转发」和「Mesh 转发」两条代码路径。
- 删除 `try?` 吞错误的写法（例如 `MobilePortForwardSheet+Operations.swift:76`），失败要显示出来。

### I5 设置与维护
- `ServerConnectionTestSection` 的连接测试改用 `maintenance.test`，显示新的探测结果和 Q48 的引擎原因。删除旧探测模型 `SSHConnectionProbeReport` 在 iOS 中的使用（第 9、93、134、166、216 行附近）。
- `testSSHConnection`、`generateEd25519Key`、`deploySSHPublicKey` 改用 `maintenance`。
- 信任：`listTrustedHostKeys`、`resetTrustedHostKey(scopeKey:)` 改用 `trust`，按 target 重置（Q49）。iOS 不再自己计算信任名称。
- `ServerEditorView.swift:355–356` 删除旧服务器字段。
- 引擎选择（Q48）：iOS 服务器编辑页和 macOS 一样，显示 auto / sshcore / openssh。不可用的选项保留、置灰，并显示原因（iOS 上 OpenSSH 的原因是 `platformUnsupported`）。
- TUN 绕过：iOS 平台能力为 false 时，开关保留、置灰，并显示常驻说明。数据只来自 Go 的 `preferences`。
- 界面改动按 apple-design-skill 自查，Critical、High 为 0。改动的页面导出截图，放到 `docs/refactor/phase-1-evidence/p1-05d-*`。

### I6 删除 `MobileBridgeClient` 中的 SSH 部分
- 迁移完成后，`MobileBridgeClient` 只保留 Mesh 账户与组网相关的调用（登录、注册、会话、令牌、状态、对端、分享、节点审批等），并且改用 S1 的 `meshCall`。
- 删除 `MobileBridgeClient+NativeSSH.swift` 整个文件，以及 `+LifecycleAndForwards.swift` 中所有 SSH 和转发相关的方法。如果删除后文件只剩 Mesh 生命周期方法，就按职责重新命名。

## M · MAS

- `ApplicationDelegate.makeAppModel` 的 `#if SSHMON_MAS` 分支：用 S1 初始化运行时，并取得 `ConnectionClient`，传给 `AppModel`。删除「5d supplies CBridgeTransport here」这条注释。
- `MacInProcessCoreBridge.swift`：
  - 删除 5b 留下的桩：`respondPrompt`、`startCollector`、`pollCollector`、`setCollectorDetail`、`stopCollector`、`execScript`、`openSFTPFD` 和 `unavailableSSHResponse`。它们目前没有调用方，直接删除，不得改成别的兜底。
  - 初始化和 Mesh 调用改用 S1。如果删除后这个类已经没有自己的职责，就删除整个文件，调用方直接使用 S1。
- MAS 下的 `MeshDaemonController`：这里没有独立的 netd 进程，没有东西可以重启。检查 `usesInProcessEngine` 路径和 SSE 链路观察，确认它们在进程内不会触发「启动守护进程」的逻辑。在结果里写明 MAS 下链路断开时会发生什么。
- MAS 的本机终端：确认它和直装版一样，通过 `ConnectionClient` 打开本机 PTY。如果 MAS 沙盒不允许，写进「质询」，不要另写一条路径。

## 硬性要求
- Swift 文件不超过 500 行，Swift 6 严格并发，iOS 最低版本 17，不新增第三方依赖，不修改系统网络配置，不 commit，不修改 P1-00。
- 不打补丁：不得出现轮询、`Task.sleep` 用来等待某件事、计数重试、一次性标志、返回默认值的扩展、返回「不可用」的桩，也不得用 `try?` 吞掉决定结局的错误。定时器语义（去抖、自动消隐）可以用 `Task.sleep`，但要在结果中列出。
- 不得通过换个写法、改名或包一层来绕过下面的扫描。
- 下面的扫描在 `App/` 和 `Packages/` 下必须零命中：
  ```
  rg -n 'SMMobile_(OpenTerminal|ReadTerminal|WriteTerminal|ResizeTerminal|CloseTerminal|FreeBytes|OpenSFTPFD|StartCollector|PollCollector|StopCollector|RespondPrompt)' App Packages
  rg -n 'pollSSHPrompts|makeSSHPromptPollingTask|respondSSHPrompt|MobileSSHPromptItem|promptPollTask|probeSSHLiveness|openSFTPSocketFD|streamLiveMetrics|syncSSHPortForwards|startMeshLocalForward|unavailableSSHResponse|MobileSFTPFDClient|MobileSFTPWireBuffer' App Packages
  rg -n 'SSHConnectionProbeReport' App/iOS
  ```

## 验收（全部写进 `docs/refactor/cards/P1-05.progress.md` 的「5d（Codex）」一节，不要另写结果文件）
1. 改动和删除的文件与符号，以及删除的行数。
2. 改造前后的调用路径（文字即可）：iOS 终端、SFTP、监控、转发、维护；MAS 装配。另写明：在 5e 之前，iOS 遇到需要交互认证时，各页面显示的是哪个错误。
3. 命令与结果：
   - Swift 包全量通过。
   - `SSHMON_TRACK=direct SSHMON_MAS_BUILD=NO ./scripts/build-ios.sh`：通过（之前一直退出 65）。
   - `SSHMON_MAS_BUILD=YES ./scripts/build-xcode.sh --track mas`：通过。
   - macOS 直装 App 全量测试通过。
   - iOS 的测试目标（如果有）全部通过。如果没有可以运行的 iOS 测试目标，说明现状，并把与平台无关的逻辑测试放进 Swift 包。
   - `./scripts/test-all.sh`：全部通过。这是 P1-05 第一次要求全绿，未接线门禁不能再有 iOS `onConnected`。
   - `./scripts/check-apple-standards.sh && ./scripts/check-go-file-size.sh` 通过。
   - 上面三条 `rg` 扫描的输出。
4. 真机或模拟器冒烟：
   - iOS 模拟器：连接一台回环或测试 SSH 主机，打开终端、执行命令；打开 SFTP 列目录并上传一个文件；Fleet 看到监控数据；切到后台再回到前台，会话恢复。
   - MAS：连接同一台主机，打开一个本机终端。
   - 截图或录屏放到 `docs/refactor/phase-1-evidence/p1-05d-*`。没有证据的项视为未完成。
5. 「质询」：Go 侧缺的能力、MAS 沙盒限制、需要用户决定的地方。
