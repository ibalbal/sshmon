你是 Codex，执行 AirTTY 重构任务 P1-05 的 **5a：契约尾项与 Swift 连接客户端内核**。

**执行方说明**：P1-05 原本归 agy。agy 额度未恢复，用户于 2026-12-10 改派给你。本步**获准修改 `Packages/SSHMonKit/**`**；不得修改 `App/**`、`mesh/**`、`Packages/SwiftTerm/**`。

产品尚无正式用户：不做旧版本兼容，不保留数据迁移。

## 先读
1. `AGENTS.md`
2. `docs/refactor/cards/P1-05.md`：全卡，重点 §0 设计要点、§1 的 5a、决策 D1–D5
3. `docs/refactor/cards/P1-00-interface.md` §8–§10，重点 Q21、Q22、Q25、Q33、Q36、Q38、Q39、Q40
4. `mesh/conn/WIRE.md`：全文，这是 wire 协议的唯一依据
5. `docs/refactor/cards/P1-03.result.md` 中「P1-05 Swift 迁移清单」与「拆分与实现判断」
6. 现有代码：`Packages/SSHMonKit/Sources/SSHMonCore/Connection/*`、`Testing/FakeConnectionService.swift`，以及 `Tests/SSHMonCoreTests/Connection*`

## 范围（只做 5a）

### A. 契约尾项
- **Q21**：解码 `session` 控制消息，由客户端累计 `resumeOffset`。按 WIRE §3.4 处理 `overflow_reset`，跨帧扣除恢复字节。
- **Q22**：`sessionNotFound.isRetryableByDefault = false`。
- **Q25**：`ConnectionMaintenanceService.cwd(sessionID:) -> String`。
- **Q36**：`APIError` 增加 `reason` 和 `detail`。新增 `AirTTYDenyReason`，未知值回退为 `notPermitted`。
- **Q38**：新增 `snapshot` 和 `snapshotEnd` 事件，携带 epoch 和水位；事件游标改为字符串 `<epoch>:<seq>`。
- **3g**：PTY 控制帧统一按 `type` 解码；`clientInstanceId` 由客户端在每次附着时生成，必填。
- **Q39**：按契约修改 `ConnectionService`。删除 `prompts`、`promptClosed`、`routeUpdates(sessionID:)`、`stateUpdates(sessionID:)`，新增 `events: ConnectionEventStore`；同步修改 `FakeConnectionService`。
- 同步 `ConnectionContractTests`、`ConnectionInvariantTests`、`ConnectionGoldenRoundTripTests`，注册 `mesh/conn/testdata/contract/{p1-03g,q38}` 下的 golden，以及 Q36 的 golden。保留原有 fixture 的计数和严格校验，**不得放宽断言**。

### B. 传输层（D1）
- `protocol ConnectionTransport: Sendable { func connect() async throws -> <已连接的双向 fd 流> }`，返回类型的名字和形状由你设计。
- `UnixSocketTransport`（仅 macOS）：连接 netd 控制 socket（路径用 `DaemonSocketPathResolver`），携带控制 token，具体方式按 WIRE 与 netd 现行实现。
- `CBridgeTransport`：构造时注入 `@Sendable () throws -> Int32` 的 fd 提供者，**本包不链接 C 符号**；5d 时由 App 传入 `{ SMConn_Connect() }`。返回负值时，映射为统一的连接错误。
- 每个 fd 都设置 `SO_NOSIGPIPE`；关闭语义要保证挂起中的读能被立即唤醒。

### C. `ConnectionClient`（D1，放在 `SSHMonCore`，iOS 和 macOS 共用）
- 一个 `ConnectionClient: ConnectionService`，只依赖 `ConnectionTransport`。
- 共享 HTTP/1.1 层：请求与响应（Content-Length 与 chunked）、SSE、101 升级。这一层要能让 `MeshIPCClient` 直接复用（见 E）。
- 句柄：
  - PTY：按 WIRE §3.4 实现。包括 `resumed`、`ptySessionID`、`detach` 返回偏移、`waitExit`，以及 **Q40 输入队列**：`connecting`/`reconnecting` 期间本地排队，上限 64 KiB；续上同一会话就按序发出，否则丢弃，并通过句柄上的事件告诉 UI「已丢弃 N 字节」；排队内容只写入 PTY。
  - exec、monitor：按 WIRE §3.3、§3.5。
  - SFTP：裸字节流（§3.6），`close()` 立即唤醒挂起中的 `read`，**用真实 socketpair 测试覆盖**。
- `trust`、`preferences`、`maintenance`、`syncForwards`、`forwardStatuses`、`reconnectNow`、`evictIdle`、`notifyEnvironment`、`respond` 全部接到对应路由。路由以 WIRE §2 为准。

### D. `ConnectionEventStore`（Q38 + Q39）
- 一个 actor，一个 `ConnectionClient` 只开一条 SSE 长连接。按 P1-05 §0.2 归约：
  1. 收到 `snapshot`：开始暂存，对外保持旧状态。
  2. 收到匹配的 `snapshotEnd`：一次性整体替换。
  3. 实时事件和补发事件按增量应用。
  4. 重连时带 `Last-Event-ID`；epoch 变化就丢弃旧游标。
  5. 快照中途断开：丢弃暂存并重新取。
- `updates()` 每次原子应用后发出完整状态。
- 用表驱动测试覆盖：首次连接、正常补发、游标过期、epoch 变化、快照中途断开、快照中缺失的提示被关闭、快照中缺失的会话被标为结束。

### E. `MeshIPCClient` 改用共享 HTTP 层（D3）
- `Packages/SSHMonKit/Sources/SSHMonSSHMac/MeshIPC/MeshIPCClient*.swift` 改为通过 `UnixSocketTransport` 和共享 HTTP 层收发，删除 `MeshIPCClient+HTTP.swift` 里的手写解析（`parseHTTPResponse`、`decodeChunked` 等）。
- Mesh 的路由、模型、公开方法签名都不变，现有 Mesh 测试必须照常通过。

### F. 行为测试
- 可脚本化的假服务端：测试持有 socketpair 的一端，回放 Go 的 golden（`mesh/conn/testdata/contract/**`），对客户端和 store 做端到端断言。
- macOS 集成测试：连接本机构建的真实 `sshmon-netd`（构建方式和本机 SSH 夹具参考 `scripts/e2e/lib/conn.sh`、`scripts/e2e/selftest.sh`），至少跑通 plan → PTY 打开 → 写入 → 读回 → 关闭，以及一次 exec。没有 Go 工具链或 netd 时跳过，并说明原因。

## 不在本步
- 不迁移 `App/**` 的任何调用方（5b–5d）。
- 不删除 `NativeSSH/`、`InProcessSSH/`、`SSH/` 下的旧实现（5f）。
- 不做 UI（5e）。
- 旧实现与新客户端暂时并存，是本卡分步执行的既定中间状态，5f 会删除；但**新代码不得调用任何旧实现**。

## 硬性要求
- Swift 文件 ≤500 行（`scripts/check-apple-standards.sh`）。
- 遵守 Swift 6 严格并发，不得用 `@unchecked Sendable` 绕过（确实需要时在结果中逐处说明理由）。
- 不新增第三方依赖；`Package.swift` 的依赖不变。
- 不修改系统网络配置；不 commit。
- 契约若有不清楚或与 Go 实现不一致的地方，以 Go 的 golden 为准，并写进结果的「质询」小节，**不要自行改契约文档**。

## 自查（写进结果）
1. 新客户端中，是否还有任何逻辑与 Go 侧重复？比如路由决策、重连策略、信任判断，这些都应只在 Go 中。
2. 共享 HTTP 层是否真的被 `MeshIPCClient` 和 `ConnectionClient` 共同使用，没有第二份解析？
3. 有没有更好的做法？

## 验收
```sh
swift build --disable-sandbox --package-path Packages/SSHMonKit --scratch-path .build/spm-sshmonkit
swift test --disable-sandbox --package-path Packages/SSHMonKit --scratch-path .build/spm-sshmonkit
./scripts/check-apple-standards.sh
./scripts/check-unwired-hooks.sh
```
另外确认 iOS 目标能编译 `SSHMonCore`，例如：`xcodebuild -scheme SSHMonCore -destination 'generic/platform=iOS' build`，或用 swift build 的等效 iOS 交叉编译方式；所用命令写进结果。

## 交付
- 新建 `docs/refactor/cards/P1-05.progress.md`，写「5a（Codex）」一节：做了什么、改了哪些文件、测试命令和输出摘要、质询、未完成项。
- 测试输出写到 `docs/refactor/phase-1-evidence/p1-05a-swift-test.log`。
- TASKS 中 P1-05 状态改为 🔍。
