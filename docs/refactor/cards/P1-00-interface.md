# P1-00 · 连接层接口契约（作者：Claude；状态：**已冻结（2026-12-08）**，以第 7 节裁定为准，与前文冲突处以第 7 节为准）

本卡是阶段 1 的**唯一契约**。P1-01（Codex，Go）与 P1-02（agy，Swift）都只依赖本卡。任何字段、路由、语义的变更必须由 Claude 修改本卡。

## 1. 路由模型（Go `mesh/proto/route.go`，Swift `SSHMonCore/Connection/AirTTYRoute.swift`）

```go
type RouteKind string
const (
    RouteLocal      RouteKind = "local"      // 本机，无网络
    RouteDirect     RouteKind = "direct"     // 直连 TCP（公网或可路由地址）
    RouteLAN        RouteKind = "lan"        // 同局域网（magicsock lan 端点或私网直连，仅 Go 判定）
    RouteMeshDirect RouteKind = "meshDirect" // Mesh P2P 打洞
    RouteMeshRelay  RouteKind = "meshRelay"  // Mesh 中继
    RouteJump       RouteKind = "jump"       // 经 1..n 个跳板
    RouteHostSSH    RouteKind = "hostSSH"    // Mesh 节点自身的 sshd（HOST_SSH）
)
type Engine string
const ( EngineSSHCore Engine = "sshcore"; EngineOpenSSH Engine = "openssh" )

type RouteInfo struct {
    Kind       RouteKind `json:"kind"`
    Engine     Engine    `json:"engine"`
    Via        []string  `json:"via,omitempty"`   // 跳板/中继标识，外→内
    RTTms      int       `json:"rttMs"`           // -1 = 未知
    BypassTUN  bool      `json:"bypassTUN"`       // 本次实际是否绑定物理网卡
    Interface  string    `json:"interface,omitempty"` // 绑定的网卡名，如 en0
    ObservedAt time.Time `json:"observedAt"`
}
type RoutePlan struct {
    Target     Target      `json:"target"`
    Candidates []RouteStep `json:"candidates"` // 有序，Dialer 依次尝试
    Reason     string      `json:"reason"`     // 人类可读，用于 UI 与日志
}
type RouteStep struct { Kind RouteKind; Engine Engine; Via []string; BypassTUN bool }
```

`Target`：在现有 `sshcore.ConnectionRequest` 基础上去掉传输细节——保留身份（ServerID、Host、Port、Username、认证字段、JumpChain、PeerNodeID、PersistentSession*、PreferredLocale），**删除** `BypassTUN`、`PeerRoute`、`PoolLane`、`MeshControlSocket`、`KnownHostsPath`（改由 Planner/Dialer/TrustStore 决定）。`BypassTUN` 改为三态覆盖 `BypassOverride: "inherit"|"on"|"off"`。

Swift 端 `AirTTYRoute` 与上面一一对应（`Codable`、`Sendable`），提供 `displayName`、`symbolName`（SF Symbol）、`accessibilityLabel`，供第 5.2 节「路由徽标」使用。

## 2. Go 内核接口（`mesh/conn`）

```go
type Planner interface { Plan(ctx context.Context, t Target) (RoutePlan, error) }
type Dialer  interface { Dial(ctx context.Context, p RoutePlan, lane Lane) (net.Conn, RouteInfo, error) }
type TrustStore interface {
    Check(host string, port int, key ssh.PublicKey) TrustResult // known | unknown | changed
    Accept(host string, port int, key ssh.PublicKey) error
    Reset(host string, port int) error
    List() ([]TrustEntry, error)
    Path() string // 供 OpenSSH 回退的 UserKnownHostsFile
}
type PromptBroker interface {
    Ask(ctx context.Context, p Prompt) (PromptAnswer, error) // 阻塞直到回答/取消/超时
    Subscribe() (<-chan Prompt, func())
    Respond(id string, a PromptAnswer) error
}
type Lifecycle interface {
    Policy() ReconnectPolicy // 1,2,4,8,16s；稳定 30s 重置；认证/主机身份错误不重试
    NotifyEnvironment(ev EnvEvent) // wake | networkChanged | sleep
    Routes(sessionID string) (<-chan RouteInfo, func())
}
```

`Prompt.Kind` 沿用 `sshcore.Prompt*` 常量（hostKeyUnknown/hostKeyChanged/password/passphrase/oneTimeCode/externalSign）。

## 3. netd 控制 socket 路由（新增 / 替换）

| 方法 路由 | 请求 | 响应 | 取代 |
| --- | --- | --- | --- |
| `POST /v1/conn/plan` | `Target` | `RoutePlan` | Swift 三处引擎梯子 |
| `POST /v1/conn/ticket` | `{target, kind: pty\|exec\|sftp\|monitor\|forward, pty?:{cols,rows,term}}` | `{ticket, expiresAt, plan}` | `/v1/ssh/ticket`（字段扩展，旧名删除） |
| `GET  /v1/conn/stream/{kind}?ticket=` | 升级为双向流 | 帧格式沿用 `native_ssh_bridge.go`（stdout/stderr/exit）；首帧新增 `route` 帧 = `RouteInfo` JSON | `/v1/ssh/bridge/*` |
| `GET  /v1/conn/events` | — | SSE：`snapshot`、`prompt`、`promptClosed`、`route`、`state`、`snapshotEnd`（§10 Q38） | `/v1/ssh/prompts/poll` 轮询 |
| `POST /v1/conn/prompts/{id}` | `PromptAnswer` | 204 | `/v1/ssh/prompts/respond` |
| `GET/POST/DELETE /v1/conn/trust` | list / accept / reset | — | Swift `SSHKnownHostsStore` 写入、`resetHostTrust` |
| `POST /v1/conn/environment` | `{event: wake\|sleep\|networkChanged}` | 204 | Swift 各处唤醒探测 |
| `GET/PUT /v1/conn/preferences` | `{bypassTUN: bool, perHost: {serverId: override}}` | — | Swift 三个 bypass 设置来源 |

保留不改：`/v1/ssh/test`、`keygen`、`deploy-key`、`rtt`、`cwd`、`forwards/*`、`agents`（阶段内迁到 `/v1/conn/` 前缀可选，但不得双份存在）。

cbridge（iOS/MAS）导出等价函数，语义完全一致；`mesh/mobile` 内部改为调用 `mesh/conn`。

## 4. Swift 协议（`SSHMonCore/Connection/ConnectionService.swift`）

```swift
public protocol ConnectionService: Sendable {
    func plan(_ target: AirTTYTarget) async throws -> AirTTYRoutePlan
    func openPTY(_ target: AirTTYTarget, size: TerminalSize, term: String) async throws -> PTYHandle
    func openExec(_ target: AirTTYTarget, command: String) async throws -> ExecHandle
    func openSFTP(_ target: AirTTYTarget) async throws -> SFTPHandle
    func openMonitor(_ target: AirTTYTarget) async throws -> MonitorHandle
    func startForward(_ spec: ForwardSpec) async throws
    func stopForward(id: String) async throws
    var trust: TrustService { get }
    var prompts: AsyncStream<AirTTYPrompt> { get }
    func respond(promptID: String, _ answer: AirTTYPromptAnswer) async throws
    func routeUpdates(sessionID: String) -> AsyncStream<AirTTYRoute>
    func notifyEnvironment(_ event: AirTTYEnvironmentEvent) async
    var preferences: ConnectionPreferencesService { get }
}
public protocol PTYHandle: Sendable {
    var sessionID: String { get }
    var output: AsyncStream<Data> { get }
    var route: AirTTYRoute { get }
    func write(_ data: Data) async throws
    func resize(_ size: TerminalSize) async throws
    func close() async
}
```

实现：`DaemonConnectionService`（macOS 直装，走第 3 节路由）、`InProcessConnectionService`（iOS/MAS，走 cbridge）。测试替身 `FakeConnectionService` 放 `SSHMonCore` 的测试支持目标。

## 5. 契约测试（双方都必须通过）

- Go：`mesh/conn/contract_test.go` 用 JSON golden 文件 `mesh/conn/testdata/contract/*.json` 校验每个路由的请求/响应样例。
- Swift：`SSHMonCoreTests/ConnectionContractTests.swift` 解码**同一批** golden 文件（通过相对路径读取 `mesh/conn/testdata/contract/`），保证编解码一致。
- golden 文件由 Codex 在 P1-01 第一个提交生成，Claude 审核后冻结。

## 6. 冻结条件
P0-01、P0-02 审查通过；Codex 与 agy 各自对本卡提出疑问（写在各自 P1 卡的 result 里），Claude 回复后状态改为「已冻结」。

## 7. 冻结裁定（回复 P1-01 第 0 步的 15 条质询）

| # | 问题 | 裁定 |
| --- | --- | --- |
| 1 | 类型归属与循环依赖 | `proto` 只放纯 wire 枚举与观测类型：`RouteKind`、`Engine`、`BypassOverride`、`PeerService`、`RouteInfo`、`RouteStep`。`Target` 与 `RoutePlan` **定义在 `conn`**，不使用泛型。Swift 侧一一对应。 |
| 2 | RouteStep 的 JSON 字段 | 一律 lowerCamelCase：`kind`、`engine`、`via`（omitempty）、`bypassTUN`、`peerService`（omitempty）。 |
| 3 | Target 字段 | 保留全部认证字段（含 IdentityFiles、CertificatePath/PEM、IdentityAgent、ExternalKeys）、TimeoutSeconds、PreferredLocale、PersistentSessionMode/Name。**删除单跳 `Jump`，只保留 `JumpChain`**，旧输入由调用方归一化：mobile 在 P1-02 做，Swift 在 P1-05 做。另新增 `SSHConfigAlias string`（用户输入的 ssh_config 主机别名，可为空）。 |
| 4 | Bypass 优先级 | `Target.BypassOverride` → `preferences.perHost[serverId]` → `preferences.bypassTUN`（全局）。空串等同 `inherit`，非法值返回 400。Planner 负责算出 `RouteStep.BypassTUN`，转换函数只复制结果。 |
| 5 | Mesh 目标身份 | **删除 `RouteKind hostSSH`**，RouteKind 只描述传输路径，剩 6 种：local、direct、lan、meshDirect、meshRelay、jump。新增 `PeerService: "hostSSH" \| "subnet"`，放在 Target（意图）、RouteStep 和 RouteInfo（结果）里，仅 Mesh 目标填写。<br>Mesh 目标 = `PeerNodeID` + `PeerService`：`subnet` 时 `Host` 为对端子网地址，`hostSSH` 时 `Host` 可空，信任别名沿用 `HostSSHKnownHostAlias(peerID)`。<br>Planner 按 magicsock 当前路径决定 lan、meshDirect 或 meshRelay，`Via` 填中继标识。<br>UI 徽标显示传输路径，PeerService 只在详情里显示。 |
| 6 | Dialer 的边界 | `Dial` 只处理 `Engine=sshcore` 的网络路由。`local` 的 Engine 为空，由 netd 本机 PTY 打开。`openssh` 由 netd 的 PTY 管理器启动，网络部分走 `netd direct-dial` 并在其内部调用 Dialer。Dialer 遇到这两类返回 `ErrNotDialable`。<br>合法组合：openssh 搭配 direct、jump、lan、meshDirect、meshRelay；sshcore 搭配除 local 外全部；local 仅自己。 |
| 7 | ticket 的执行参数 | `ticket` 请求为 `{target, kind, pty?, exec?, monitor?}`：<br>`pty{cols,rows,term,resume?{ptySessionId,resumeOffset}}`<br>`exec{command,timeoutSeconds}`<br>`monitor{script,basicScript,slowScript,detailInitiallyActive}`<br>sftp 无附加参数。<br>响应为 `{ticket, sessionId, expiresAt, plan}`，`sessionId` 由 netd 生成，提示、路由、状态事件都用它关联。<br>端口转发不走 ticket：`/v1/ssh/forwards/*` **迁到** `/v1/conn/forwards/{status,sync}`，语义不变。 |
| 8 | 续连与 detach | 续连靠 `pty.resume`（ptySessionId、resumeOffset）；`PersistentSession*` 留在 Target。PTY 流控制帧在现有 data、resize、ping、close 之外新增 `detach`：close 结束远端会话，detach 只断开附着，会话保留。 |
| 9 | Prompt 字段 | 沿用 `PromptItem`/`PromptResponse` 及 externalSign 的 base64 编码，Prompt 必带 `sessionId`。<br>路径中的 id 为准：body 里的 promptId 可省略，填了不一致返回 400；重复回答返回 409。<br>默认超时 120 s，超时得到 `ErrPromptTimedOut`；会话关闭时其待答提示全部取消。<br>`Subscribe` 广播给所有订阅者，每个订阅者缓冲 64 条；缓冲满的订阅者会被断开，需重新订阅。新订阅建立时先补发全部待答提示。 |
| 10 | 流帧格式 | 各 kind **保留现有协议**，只新增 route 通知：<br>exec 帧新增类型 `4 = route`，payload 为 RouteInfo JSON；<br>PTY 控制消息新增 `{"type":"route","route":RouteInfo}`；<br>monitor 消息新增 `route` 类型；<br>sftp 是裸流，不加帧，路由只经 ticket 响应与 SSE 获取。<br>每个流开始时先发一次 route，链路切换时再发。字节级格式写在 `mesh/conn/WIRE.md`，golden 只覆盖 JSON payload。 |
| 11 | SSE 格式 | 现行游标与快照由 §10 Q38 定义。`prompt`、`promptClosed`、`route`、`state` 的 `data` 为带 `sessionId` 的 JSON。<br>state 的 data 为 `{sessionId, state: connecting\|connected\|reconnecting\|failed\|closed, error?{code,message,retryable}}`。<br>支持 `Last-Event-ID` 补发最近 256 条。 |
| 12 | 信任语义 | `Check(host, port, key) (TrustResult, error)`，TrustResult 增加 `revoked`；保留 knownhosts_ops 现有的 CA、revoked 与哈希主机名行为。<br>`Accept(host, port, key, replace bool)`：遇到 changed 时 `replace=false` 返回错误，UI 必须经二次确认后才发 `replace=true`。<br>HTTP：<br>`GET /v1/conn/trust` 返回 `[TrustEntry{host,port,algorithm,fingerprintSHA256,publicKey(authorized_keys 文本),source:"app"\|"user",addedAt}]`；<br>`POST` body 为 `{host,port,publicKey,replace}`，返回 204；<br>`DELETE /v1/conn/trust?host=&port=` 返回 204。<br>`source="user"` 来自 `~/.ssh/known_hosts`，只读，不能 Reset。 |
| 13 | 生命周期与保留路由 | wire 上用 `ReconnectPolicy{backoffSeconds:[1,2,4,8,16], stableResetSeconds:30}`，Go 内部可以转成 Duration；auth 与 hostIdentity 两类错误不重试，由 Lifecycle 分类。<br>sleep 时暂停保活，wake 时立即探活。<br>RTT 并入 `RouteInfo.RTTms`，每 10 s 经 SSE 的 route 事件刷新，**删除 `/v1/ssh/rtt`**。<br>`/v1/ssh/disconnect` 迁为 `POST /v1/conn/sessions/{sessionId}/close`。<br>`test`、`keygen`、`deploy-key`、`cwd`、`agents` 迁到 `/v1/conn/` 前缀，语义不变，旧路径删除。 |
| 14 | ssh_config 与平台能力 | 给 Planner 注入 `SSHConfigResolver`（macOS 实现调用 `ssh -G`，iOS/MAS 为 nil）和 `PlatformCaps{OpenSSH bool}`。需要 OpenSSH 但平台不支持时返回错误，`Reason` 写明「此主机需要系统 OpenSSH（ProxyCommand/FIDO2…），当前平台不支持」。 |
| 15 | golden 文件 | 每条路由、每个方法各一份代表样例。另加 `error.response.json`（`{code,message,retryable}`）和 `route-info.<kind>.json` 6 份。无 body 或返回 204 的用 `null` 占位，在 `WIRE.md` 注明。**不再规定总数**，以覆盖全部路由和方法为准。 |

Swift 侧同步：`AirTTYRouteKind` 为 6 种，另加 `AirTTYPeerService`；P1-04 与 P1-06 中「7 种路由」一律改为 6 种。

## 8. 增补裁定（回复 P1-04 第 0 步 Q1–Q20，2026-12-08）

§1–§7 仍有效，本节只增补和修订。Go 契约与 golden 由 Claude 在 P1-02 内更新（`conn/testdata/contract`）；Swift 类型同步为新卡 **P1-04b**（agy）。在两者完成前不开 P1-05。

| Q | 裁定 |
| --- | --- |
| 1 零 SSHD 对端 / 本机 | **`PeerService` 增加第三值 `peer`**：对端 netd 原生服务（PEER_PTY / PEER_METRICS / PEER_EXEC），无 sshd。**`Engine` 增加 `netd`**，仅能与 `PeerService=peer` 和 lan / meshDirect / meshRelay 组合；Dialer 返回 `ErrNotDialable`，由 netd 的对端流管理器打开。<br>监控分流：`kind=monitor` 且目标为 `hostSSH`，并且对端声明支持 PEER_METRICS 时，ticket 处理器改用 `PeerService=peer, Engine=netd` 重新规划（规则写在 Planner 的 `PlanFor(target, kind)`，`Plan(target)` 等同 `kind=pty`）。<br>**`Target` 增加 `local bool`**：显式本机 PTY。`host` 为空、`local=false` 且不是 Mesh 目标时返回 400。`peerNodeId == 本机节点` 时 Planner 产出 `local`。 |
| 2 Prompt 与 sessionId | `sessionId` 在 ticket 响应里先返回，握手发生在用 ticket 打开流之后，所以不存在竞态。阻塞 RPC（`test` / `deploy-key` / `forwards/sync`）允许调用方自带 `sessionId`（UUID），netd 原样使用。<br>ticket 与阻塞 RPC 增加 **`interactive bool`**（默认 true）：为 false 时不发 prompt，需要交互的地方直接以 `authRequired` / `hostKeyUnknown` 失败。<br>一次性密码直接放在 `Target.password`，只用于目标主机，不用于跳板。 |
| 3 Prompt 字段 | `PromptItem` 增加：`serverId`；`jumpHop *int`（为空表示目标主机，n 为 `jumpChain` 下标）；`publicKey`（authorized_keys 文本）；`previousAlgorithm` 与 `previousFingerprint`（仅 `hostKeyChanged`）；`questions[{text,echo}]`（新 kind `challenge`，即多问题的 keyboard-interactive）。<br>`PromptResponse` 增加 `answers[]`（challenge）和 `reason`（`""` \| `cancelled`）。`hostKeyChanged` 的 `accepted=true` 即表示替换，UI 必须先做二次确认再发送。<br>SSE 新增 `event: promptClosed`，data 为 `{promptId, sessionId, reason: answered\|timedOut\|cancelled}`。<br>`revoked` 不发 prompt，直接以 `hostKeyRevoked` 失败。 |
| 4 端口转发 | 连接层只管 **SSH 转发**。Swift 删除 `startForward` / `stopForward`，改为 `syncForwards(serverID:target:rules:) -> [AirTTYForwardStatus]` 与 `forwardStatuses(serverID:)`，对应 `/v1/conn/forwards/{sync,status}`；`target=nil, rules=[]` 表示清空。<br>零 SSHD 的 Mesh 本地转发（`/v1/forwards/*`）属 Mesh 层，不进 `ConnectionService`；但其响应中的 `linkType` 换成 `route: RouteInfo`（Go 在 P1-02 完成），保证全 App 只有一种链路枚举。<br>§3 表格中残留的 `kind: forward` 作废。 |
| 5 PTY | 签名改为 `openPTY(_ target:, size:, term:, resume: AirTTYPTYResume?)`。`PTYHandle` 增加：`ptySessionID`；`resumed: Bool`；`detach() async -> UInt64`（返回最终 `resumeOffset`）；`waitExit() async throws -> Int32?`（detach 或被杀时为 nil）。<br>SSE `state: closed` 增加可选 `exitCode`。`exitCode == 0` 不重连。 |
| 6–8 Handle | 冻结 P1-04 给出的 `ExecHandle` / `SFTPHandle` / `MonitorHandle` 成员。<br>签名：`openExec(_:command:timeoutSeconds:)`，默认 60，上限 600；`openMonitor(_:options: AirTTYMonitorOptions)`，字段同 §7 #7 的 monitor。<br>脚本超过 256 KiB 返回 `scriptTooLarge`；输出超限返回 `outputLimitExceeded`，由 Go 判定。<br>`SFTPHandle` 是裸双向流；`close()` 必须立即唤醒挂起的 `read`。HTTP 101 之后的残余字节、`SO_NOSIGPIPE` 属于 `DaemonConnectionService` 的实现义务，不进协议。 |
| 9 状态流 | 新增 `stateUpdates(sessionID:) -> AsyncStream<AirTTYSessionState>`，订阅时先重放当前状态。`reconnecting` 增加 `attempt` 与 `retryInSeconds`。<br>重连由 Go Lifecycle 负责：退避 1/2/4/8/16 s，之后**每 16 s 持续重试**，不加抖动；sleep 期间暂停，wake / networkChanged 时立即尝试。<br>新增 `reconnectNow(sessionID:)`，对应 `POST /v1/conn/sessions/{id}/reconnect`。不提供「暂停」，取消即 close。 |
| 10 错误码 | 冻结 `error.code`：`authRequired` `authFailed` `hostKeyUnknown` `hostKeyChanged` `hostKeyRevoked` `cancelled` `timedOut` `unreachable` `routeUnavailable`（Mesh 对端离线 / 无路径） `policyDenied` `maxSessions` `opensshRequired` `opensshUnsupported` `outputLimitExceeded` `scriptTooLarge` `sessionNotFound` `trustReadOnly` `invalidRequest` `internal`。<br>增加可选 `stage`：`route\|tcp\|handshake\|hostIdentity\|auth\|channel`。<br>`retryable=false` 的有：auth\*、hostKey\*、`invalidRequest`、`openssh*`、`scriptTooLarge`、`outputLimitExceeded`、`cancelled`、`trustReadOnly`、`policyDenied`。<br>SFTP 升级（101）之后的错误经 SSE `state: failed` 上报。 |
| 11 OpenSSH 回退矩阵 | 支持：pty、exec、monitor、sftp（`ssh -s sftp`）、test、deploy-key。不支持：forwards，返回 `opensshUnsupported`。<br>netd 为每个 `serverId` 使用 App 容器内的 `ControlPath`（`ControlMaster=auto`、`ControlPersist=600`），exec / sftp / monitor 复用终端已完成的认证。<br>`SSH_ASKPASS=SSHMonAskpass` 加 `SSH_ASKPASS_REQUIRE=force`，askpass 经控制 socket 接入同一个 PromptBroker。<br>`UserKnownHostsFile` 指向 App 的 known_hosts。 |
| 12 运维方法 | Swift 增加子协议属性 `maintenance: any ConnectionMaintenanceService`，方法为 `test(target, sessionID?)`、`generateKey`、`deployKey`、`cwd(sessionID:)`、`agents(target)`。<br>`cwd` 改为**按 sessionId**，删除按 serverId。 |
| 13 驱逐连接池 | 新增 `POST /v1/conn/servers/{serverId}/evict`：关闭该主机的空闲池化连接，不影响活动会话。Swift 方法为 `evictIdle(serverID:)`，在删除主机、修改凭据或跳板时调用。 |
| 14 信任作用域 | 信任名由 Go 的 `conn.TrustName(target)` 唯一计算：<br>• 公网地址或 DNS 名、直连或经跳板：OpenSSH 格式的 `host` / `[host]:port`（与 `~/.ssh/known_hosts` 互通）；<br>• 私网 / 链路本地地址经**跳板或 subnet** 到达：`airtty-scope-<sha256(跳板链或 peerId) 前 12 位>-<host>:<port>`，避免不同网段同 IP 冲突；<br>• hostSSH：沿用 `HostSSHKnownHostAlias(peerID)`。<br>`TrustEntry` 增加 `scope`（显示用）与 `hashed bool`。<br>查找顺序 **app 优先于 user**：app 文件里有该名字时忽略 `~/.ssh` 中同名条目。<br>reset 只读 user 条目返回 409 `trustReadOnly`；hashed 条目只列出、不可删。<br>iOS 旧 `HostKeyTrustStore` 与 `sshmon-<sha>` 别名由 Go 在启动时一次性迁移（P1-02）。 |
| 15 cbridge | cbridge 镜像 HTTP，不另起语义：<br>• `SMConn_Call(method, path, body) -> json`；<br>• `SMConn_Subscribe(cb)` 推送与 SSE 相同 JSON（含 `id`）；<br>• `SMConn_OpenStream(ticket) -> fd`，字节流与 HTTP 升级后完全一致；<br>• 返回的字符串由 `SMConn_Free` 释放。<br>Mesh 账户 / 节点 / 分享 RPC 留在现有 mobile 控制面 API，不进 `ConnectionService`。实现归 P1-03（Go）。 |
| 16 探活 | 全部由 Go Lifecycle 负责：<br>• wake 后静置 2 s 再探活，networkChanged 立即探活；<br>• 探活为 `keepalive@openssh.com`，5 s 超时，连续 2 次失败才进入 reconnecting；<br>• 近 5 s 有输出视为存活，跳过探活。<br>首个 route 帧带握手测得的 RTT。openssh 引擎 `RTTms=-1`（未知）。 |
| 17 PTY 时序 | `openPTY` 在流已打开且收到首个 route 帧后返回。`routeUpdates` / `stateUpdates` 订阅时先重放最新值。<br>`output` 有界（256 块）：消费方不取时停止读 socket，靠 TCP 背压，**不丢数据**。<br>`write` 在 handle 内按 FIFO 串行，可在任意 actor 调用。<br>netd 发起 PTY 时附带 env 请求 `COLORTERM=truecolor`（sshd 拒绝则忽略）。 |
| 18 iOS 休眠 | `hibernateMesh` / `wakeMeshOnDemand` 属 Mesh 层电源管理，不进 `ConnectionService`。`notifyEnvironment(.sleep)` 只表示系统休眠。 |
| 19 ssh_config | `sshConfigAlias == ""` 时**完全不调用** `ssh -G`，`Host *` 也不读。<br>非空时由 `ssh -G alias` 解析，Target 中非零的显式字段覆盖解析结果。<br>`port == 0` 表示 ssh_config 中的值或 22。只有设置了别名时 `username` 才可为空，否则 400。<br>旧的小写 `privateKeyPem` 由 Swift 在 P1-05 归一化，Go 只接受 golden 的大写形式。 |
| 20 杂项 | • 凭据在 `state=connected` 后由 Swift 写入 Keychain；错误消息脱敏由 Go 负责，任何 message 不含密钥或口令。<br>• Lane 由 netd ticket 处理器决定：pty → interactive，其他 → bulk。<br>• 每个 serverId 最多并发 2 个握手，其余排队（Go）。<br>• `PUT /v1/conn/preferences` 为整体替换，Swift 读改写。<br>• `PlatformCaps` 增加 `BypassTUN bool`；为 false 时强制不绕过，preferences 响应带 `bypassTUNSupported`，UI 隐藏开关（iOS）。 |

## 9. 增补裁定（回复 P1-04b 质询，2026-12-08）

§1–§8 仍然有效。本节只增补和修订，来源见 `cards/P1-04b.review.md`。

| Q | 裁定 |
| --- | --- |
| 21 PTY 会话元数据 | netd 在 PTY 流上、**首个 `route` 帧之前**，经 `PTYFrameControl`（type 8）发送一次 `{"type":"session","ptySessionId":"<id>","resumed":<bool>}`（Go 类型 `PTYSessionControlMessage`，与 `PTYRouteControlMessage` 同处 `conn/wire.go`）。非托管持久化会话省略 `ptySessionId`，Swift 侧为 `nil`。`openPTY` 收到 `session` 和首个 `route` 两帧后才返回（修订 §8 Q17）。<br>**`resumeOffset` 由客户端累计**：起点是续连成功时的 `resume.resumeOffset`，否则为 0；每收到一字节 PTY 输出加 1。`detach()` 发送 type 9 后返回这个累计值，服务端不回确认帧。<br>Go 类型和 golden `pty-session-control.json` 由 P1-02 完成，netd 发送由 P1-03 完成，Swift 解码由 P1-05 完成。 |
| 22 `sessionNotFound` | 改为 **`retryable=false`**：会话已经不存在，重发同一请求不会成功，调用方应重新 `openPTY` 或请求新 ticket。Go `ErrorCode.Retryable()` 在 P1-02 修改；Swift `isRetryableByDefault` 和 `ConnectionInvariantTests` 在 P1-05 第 0 步修改。 |
| 23 `agents` | 修订 §8 Q12：签名是 `agents() async throws -> [AirTTYAgentSocketCandidate]`，不带 target，对应无请求体的 `GET /v1/conn/agents`。 |
| 24 `promptClosed` | 确认 Swift 成员是 `var promptClosed: AsyncStream<AirTTYPromptClosedEvent> { get }`，与 `prompts` 对称。 |
| 25 方法签名 | 确认：`interactive: Bool` 写进协议的完整签名，由协议扩展提供默认值 `true` 的便捷重载；`@discardableResult evictIdle(serverID:) -> Int`。<br>**`cwd(sessionID:)` 改为返回 `String`**：错误一律以 `AirTTYConnError` 抛出，协议层不再暴露 `ok` / `error` 字段。`AirTTYCWDResponse` 只作为 wire DTO 保留。P1-05 第 0 步修改。 |
| 26 golden 变更规则 | 新增或删除 `mesh/conn/testdata/contract/*.json` 时，必须在**同一提交**里更新 Swift harness 的注册表和 `expectedGoldenCount`（`Packages/SSHMonKit/Tests/SSHMonCoreTests/ConnectionContractTestHelpers.swift`），让 Go 和 Swift 两侧测试同时保持全绿。 |

## 10. 增补裁定（P1-03 架构设计，用户于 2026-12-08 确认）

§1–§9 仍然有效。来源：[`P1-03-arch.md`](P1-03-arch.md) 第 7、8 节。

| Q | 裁定 |
| --- | --- |
| 27 cbridge 形态（修订 §8 Q15） | cbridge 只导出 **`SMConn_Connect() -> int32 fd`**：返回 socketpair 的一端，Go 在另一端用与 netd 控制 socket **同一个** `connsvc` 的 `http.Handler` 提供服务；协议、SSE、101 升级的数据流与 macOS 完全相同。释放即 `close(fd)`，每个请求或流各开一个连接。`SMConn_Call` / `SMConn_Subscribe` / `SMConn_OpenStream` / `SMConn_Free` **作废**。`InProcessConnectionService` 与 `DaemonConnectionService` 只差取 socket 的方式，其余实现共用（P1-05）。 |
| 28 ProxyCommand（修订 §7 #14 的回退触发条件） | `PlatformCaps.OpenSSH=true` 时，ssh_config 中的 `ProxyCommand` 由 sshcore **原生**执行：启动子进程，以其 stdin/stdout 作为传输，`%h %p %r %n %%` 按 OpenSSH 规则展开，路由为 `direct`，`Via` 为空，`RTTms` 由握手测得。`ProxyCommand` 不再触发 OpenSSH 回退。回退触发只剩：未进 agent 的 `sk-` 密钥（FIDO2）、`GSSAPIAuthentication yes`、`PKCS11Provider`、非托管 `ProxyJump`。`PlatformCaps.OpenSSH=false`（iOS / MAS）时，带 `ProxyCommand` 的主机仍返回 `opensshUnsupported`。 |
| 29 askpass | OpenSSH 回退的 askpass 由 netd 自身充当：`SSH_ASKPASS=<netd 路径>`、`SSH_ASKPASS_REQUIRE=force`、`LC_ALL=C`，环境变量 `AIRTTY_ASKPASS_TOKEN` 标识会话。netd 经内部路由 `POST /v1/conn/internal/askpass` 把提示转成 `PromptBroker.Ask`。这条路由只接受持有效 token 的调用，不对 Swift 开放，不进 golden。无法分类的提示按 `challenge` 原文透传。 |
| 30 对端 PTY 续连 | `Engine=netd` 的对端 PTY 断开后按 `ResumeOffset` 重挂属于 **PTY 流内续连**，不经 Lifecycle 退避，也不发 `reconnecting` 状态；超出 2 分钟窗口仍未恢复时，发 `state: failed`。 |
| 31 OpenSSH 辅助进程的回连（细化 Q29 与架构 T5，Claude 于 3d 派工时裁定） | ssh 拉起的两类辅助进程（askpass、ProxyCommand）都是 netd 可执行文件本身，统一用一个**会话级辅助令牌**回连控制 socket：环境变量改名为 **`AIRTTY_HELPER_TOKEN`**（取代 Q29 的 `AIRTTY_ASKPASS_TOKEN`），另有 `AIRTTY_CONTROL_SOCKET`。令牌 256 位随机数，会话关闭即作废，只授权内部路由 `POST /v1/conn/internal/askpass` 与 `GET /v1/conn/internal/dial`（101 升级后为裸字节），**不**携带、也不接受控制令牌。`ProxyCommand=<netd> direct-dial %h %p` 不自己拨号，而是经 `internal/dial` 让 netd 用**与 sshcore 同一个 `conn.Dialer`** 按该会话的路由计划拨出（含 Mesh、TUN 绕过、Q28 原生 ProxyCommand），netd 因而知道实际路由并照常发布 route 事件。内部路由不对 Swift 开放，不进 golden。 |
| 32 ControlMaster 的退出时机（细化架构 T4） | 同一 `ControlPath` 可能被多个会话复用，因此 `sessions/{id}/close` **不**执行 `ssh -O exit`，空闲由 `ControlPersist=600` 回收；`servers/{id}/evict`、`Service.Close`（netd 退出）对相应 master 执行 `ssh -O exit`。 |
| 33 iOS/MAS 进程内运行时（细化 Q27） | 进程内只有**一个** `connsvc.Service`，由 `mesh/mobile` 的进程级 Runtime 持有，不随进程内 netd 的登录重启而重建；进程内 netd 通过 `netd.Config` 注入同一个 Service。mobile 旧的 SSH 运行时与 `SMMobile_*` SSH 导出全部删除，cbridge 只保留 `SMMobile_Init`、`SMMobile_MeshCall`（仅 Mesh 控制面）、`SMMobile_FreeString`、`SMConn_Connect`。本机 PTY：MAS 由进程内 `ptyhost.Host` 托管（与 macOS netd 同一实现），iOS 无本机 PTY，`local` 返回 `policyDenied`。平台能力：iOS `OpenSSH=false, BypassTUN=false`；MAS `OpenSSH=false, BypassTUN=true`。 |
| 34 连接偏好的存储（修订 §8 偏好相关条目） | `bypassTUN` 与 `perHost` 由 `connsvc.Service` 持有并落盘到 `<StateDir>/conn_preferences.json`（0600，原子写；无 StateDir 时只在内存）。`GET/PUT /v1/conn/preferences` 是唯一读写入口，`bypassTUNSupported` 由平台能力决定。netd 的 Mesh 传输只读并订阅它。`proto.NetPreferences` 删除 `bypassTun`，`/v1/net` 偏好不再读写该项。按 2026-12-09 用户裁定，启动时只读取现行文件，不迁移旧 `net_prefs.json` 或 `conn_prefs.json`。iOS/MAS 改偏好不再需要启动 Mesh。 |
| 35 对端原生流的种类与撤权（修订 §8 Q1） | `PeerService=peer, Engine=netd` 支持 `pty`（PEER_PTY）、`monitor`（PEER_METRICS）、`sftp`（PEER_SFTP）。Q1 中的 PEER_EXEC 作废（wire 中不存在）。`sftp` 只在对端声明 PEER_SFTP 能力时规划为 netd 引擎，否则照旧走 hostSSH。**拒绝不重试**：对端以「未授权」拒绝开流，或在流中途撤权（QUIC `0x1401` 及同类拒绝），netd 的 hook 边界统一映射为 `conn.APIError{Code: policyDenied, Retryable:false}`。连接层不再进入 reconnecting，会话直接转为 `failed(policyDenied)` 并关闭流。只有「暂时不可达」才映射为可重试的 `routeUnavailable`。 |
| 36 拒绝原因（细化 Q35，用户裁定 2026-12-09） | 授权拒绝必须带结构化原因，客户端据此显示具体文案。原因枚举 `DenyReason`：`notPermitted`（授权范围或对端策略不允许此种流，如仅监控授权开终端、对端关闭了 AllowHostPTY）、`revoked`（共享被撤销）、`expired`（授权到期）、`deviceRemoved`（本设备被移出账户或被吊销）、`unidentified`（无法识别调用方）。**开流时**：`StreamOpenResponse` 增加 `denyReason` 字段（授权拒绝时必填），可附 `expiresAt`/`revokedAt`（RFC 3339）。**流中途**：对端在关闭流或连接前，通过各流种类已有的控制通道发送同一结构（PTY 用控制帧，其余用 QUIC **流级**错误码 `CancelRead/CancelWrite(StreamErrorCode)` `0x1401`–`0x1405` 一一对应上述原因，只终止被撤权的那条流；仅 `deviceRemoved`/`unidentified` 允许以同码关闭整条 QUIC 连接）；接收方不得依赖错误字符串。连接层统一映射为 `conn.APIError{Code: policyDenied, Retryable:false, Reason: <DenyReason>, Detail: {expiresAt|revokedAt}}`，`APIError` 增加可选 `reason`、`detail` 字段（JSON 与 SSE 的 `failed` 事件同样携带）。Swift 按 `reason` 本地化，未知值按 `notPermitted` 显示。 |
| 37 SFTP 与终端共用权限（用户裁定 2026-12-10） | 原生 PEER_SFTP 与 PEER_PTY 共用 `AllowHostPTY`，**不拆**。理由：能开终端就能读写账户下所有文件；而不受目录限制的 SFTP 可以改写 `~/.ssh/authorized_keys`、shell 启动脚本、LaunchAgents，等同于能执行代码。单独开放 SFTP 不构成真正的安全边界。如果需要「只共享文件」，应另做**限定目录**（可选只读）的文件共享功能，作为独立需求（见 BACKLOG），不在本阶段做。 |
| 38 SSE 快照边界（修订 §7 #11，用户裁定 2026-12-10） | netd 每次启动生成随机 `epoch`（不透明字符串）。每个 SSE 事件的 `id` 形如 `<epoch>:<seq>`。客户端带 `Last-Event-ID` 重连时：epoch 相同且 seq 仍在环形缓冲内，就逐条补发，不发快照；否则（游标过期或 epoch 不同）发送快照：先发 `event: snapshot`（`data: {"epoch":"…"}`），再发当前全部 prompt、route、state 事件，最后发 `event: snapshotEnd`（同样携带 epoch），之后才是实时事件。快照开头和条目的 seq 为 0，只有结尾携带捕获时的环形缓冲水位，防止从半份快照续接。cbridge 每次重建进程级 Service 时生成新 epoch，Mesh 登录重启不更换。首次连接（无 `Last-Event-ID`）同样以快照开始。**客户端规则**：收到 `snapshot` 后暂存，收到 `snapshotEnd` 时用快照**整体替换**本地的提示与会话状态（快照中没有的提示视为已关闭，没有的会话视为已结束）；epoch 变化时丢弃旧游标。 |
| 39 Swift 事件 API 改为单一状态源（修订 §4 与 §8 Q3、Q9、Q17，用户裁定 2026-12-10） | `ConnectionService` 删除 `prompts`、`promptClosed`、`routeUpdates(sessionID:)`、`stateUpdates(sessionID:)`，改为 `var events: ConnectionEventStore { get }`。`ConnectionEventStore` 是 actor，持有 `ConnectionEventState { prompts: [String: AirTTYPrompt]; sessions: [String: AirTTYSessionSnapshot] }`，其中 `AirTTYSessionSnapshot { route: AirTTYRoute?; state: AirTTYSessionState }`。它提供：`var current: ConnectionEventState`；`func updates() -> AsyncStream<ConnectionEventState>`，订阅时先给当前状态，此后每次**原子应用**（一个增量事件，或一整个 `snapshot…snapshotEnd`）之后发出一份完整状态；以及便捷派生 `session(_ id:) -> AsyncStream<AirTTYSessionSnapshot?>`。UI 只能从这里读提示和会话状态；`respond(promptID:_:)` 不变。整个 App 进程内每个 `ConnectionClient` 只有一个 store、一条 SSE 连接。 |
| 40 重连期间的终端输入（修订 WIRE §3.4 的「客户端禁用输入」，用户裁定 2026-12-10） | 服务端不变：SSHCore 流内重连期间收到的 data 帧照旧丢弃。客户端在 `connecting`/`reconnecting` 期间**不禁用输入**，而是在本地排队（上限 64 KiB），不发往服务端。恢复后：续上同一会话（托管 PTY 续连返回 `resumed == true` 且 `ptySessionID` 不变）就按原顺序写出；其余情况（SSHCore 流内重连得到的新 shell、续连失败后新开的会话）一律丢弃队列并提示用户，不提供补发。排队内容只能写入 PTY，不得用于回答认证提示。 |
| 41 流的结束原因随流本身送达（修订 WIRE §3.3–§3.6 与 §4 的终态约定、Q36 的 PTY 拒绝控制帧，用户裁定 2026-12-10） | **规则**：App 与 netd 之间的每条 101 流，都由服务端在关流前发送**唯一一个终态消息**，客户端只凭它判断结局，**不得为了解释流为何结束而等待或查询 SSE**。SSE 的 `state` 仍照常发布，只供列表、状态栏等观察者使用。<br>• **PTY**：远端退出仍用 `PTYFrameExit {"exitCode"}`。其他一切结束（认证失败、SSHCore 重连耗尽、撤权或拒绝、服务关闭等）一律发控制帧 `{"type":"error","error":<APIError>}`，Q36 的拒绝原因放在 `error.reason` 和 `error.detail` 中。面向 App 的 PTY 流删除 `type:"denied"`；对端 netd 之间的 QUIC 内部协议不受影响。<br>• **exec**：`ExecFrameExit` 改为 `{"exitCode"?:int,"error"?:<APIError>}`，至少带一个字段。远端进程正常退出只带 `exitCode`；超时（仍是 124）和输出超限（仍是 1）同时带 `exitCode` 和结构化 `error`；AirTTY 自身的失败只带 `error`。删除原来的字符串 `error`。<br>• **monitor**：结束前发 `SM2\t{"kind":"error","error":<APIError>}`；正常 `close` 不发。<br>• **sftp**（裸字节流，无法夹带原因）：服务端必须**先**在 SSE 发布该会话的终态（`failed` 或 `closed`），**再**关闭 fd。客户端在 EOF 后等待事件库出现这个会话的终态，不设固定时限；SSE 断开时要等它重连并拿到快照，快照中没有该会话就按 Q38 视为已结束，报连接错误。<br>• 没有收到终态消息就 EOF（PTY、exec、monitor）：按传输中断处理，给出连接错误。<br>• 原有的写入预算不变：客户端不读导致终态写不出时，直接关流。 |
| 42 SSHCore 断线重连不设上限（细化 Q41，用户裁定 2026-12-10） | 只要错误可重试，Lifecycle 就一直重连：退避封顶 16 s，不设次数和总时长上限，跟 mosh 一样，合盖或断网后回来能自动续上。不可重试的错误（认证失败、主机指纹变化、拒绝等）立即结束，并按 Q41 发终态。用户的退出方式是关闭会话或调用 `reconnectNow`。因此 Q41 中的「重连耗尽」不会出现，不得再为它加次数上限。UI 要显示「正在重新连接…」、已等待时长和「立即重连」（P1-05 §0.3）。 |
| 43 监控流改为出错即抛出（修订 §4 `MonitorHandle`，用户裁定 2026-12-10） | `MonitorHandle.lines` 由 `AsyncStream<String>` 改为 `AsyncThrowingStream<String, Error>`。Q41 的 `SM2\t{"kind":"error"}` 行由客户端内部转成 `AirTTYConnError` 抛出，不交给调用方；`route` 行仍按 WIRE §3.5 分流。正常 `close` 时流正常结束；没有终态就 EOF，按连接错误抛出。删除公开的 `AirTTYMonitorErrorMessage` 行解码类型。在 P1-05 的 5c 中实现。 |
| 44 App 与 netd 之间的通道断开后自动续接（细化 Q40、Q41，用户裁定 2026-12-10） | **场景**：netd 崩溃、被升级重启或被 kill 后由 launchd 拉起，App 与 netd 之间的通道（Unix socket，或 cbridge fd）断开。这是 App 侧唯一自动重连的场景；SSH 断线仍只由 netd 内的 SSHCore 处理（Q42）。<br>• **通道状态**：`ConnectionEventState` 增加 `public var link: AirTTYDaemonLink`，`public enum AirTTYDaemonLink: Sendable, Equatable { case down; case up(epoch: String) }`，初值 `.down`。SSE 断开即发出一份 `link == .down` 的状态；收到 `snapshotEnd` 时随整体替换发出 `.up(epoch)`。store 现有的 SSE 退避（250 ms 起，封顶 5 s，不限次数）是 App 侧唯一的重试节奏，调用方不得自设定时器、轮询或次数上限。`ConnectionClient` 在 `init` 时就启动 store，删除「只在交互式请求时启动」的分支。<br>• **错误**：本地通道失败（socket 连不上；流中途 EOF 或 socket 错误，且没有收到 Q41 的终态消息）统一报 `AirTTYConnError(code: .daemonUnavailable, retryable: true, stage: .channel)`。`daemonUnavailable` 只在客户端产生：Go 不发送，不进 golden，从 wire 解码到它按协议错误处理。`unreachable` 只用于 SSH 侧。删除 `PTYHandle.wasTransportInterrupted` 及其默认返回 `false` 的协议扩展。<br>• **PTY 续接**：终端在 `openPTY` 或 `waitExit` 得到 `daemonUnavailable` 时，不结束会话，状态显示「连接服务重启中…」。它等 `events.updates()` 出现 `link == .up`，然后走与「立即重连」同一条打开路径：有 `ptySessionID` 就 `detach()` 取最终 offset 并带 `AirTTYPTYResume` 续接；没有 `ptySessionID`，或续接返回 `sessionNotFound`，就不带 resume 新开，终端不清屏，插入一行本地提示「原会话已随连接服务重启结束，已打开新会话」。新开后的流若又得到 `daemonUnavailable`，回到等待 `.up`。其他错误照 Q41 结束会话并显示。<br>• **输入**：通道断开到续接完成之间，输入照 Q40 在客户端排队（同一 64 KiB 上限）。可续接的句柄（有 `ptySessionID`）以 `daemonUnavailable` 结束后，`write` 继续入队而不抛错，直到下一次 `openPTY(resume:)` 接手或 `close()`；`resumed == true` 且 `ptySessionID` 不变就按序写出，否则丢弃并提示。不可续接的句柄结束时丢弃并提示。<br>• **队列反馈只走事件**：`AirTTYPTYInputEvent` 改为 `queued(totalBytes: Int)`（每次入队后的队列总量）、`flushed(bytes: Int)`、`discarded(bytes: Int)`、`queueFull(rejectedBytes: Int)`。删除 `PTYHandle.queuedInputBytes`，调用方只从 `inputEvents` 得到队列大小，不得轮询。<br>• **netd 保活只有一处**：`MeshDaemonController` 订阅 `events.updates()`，`link` 每次进入 `.down` 时调用已有的、会合并并发请求的 `ensureDaemonRunningIfNeeded(silent: true)`。删除 `UnixSocketTransport` 的 `prepare` 钩子和 `AirTTYDaemonSocketReadiness`。<br>• **用户动作**：「立即重连」（`reconnectNow`）失败要显示给用户，不得 `try?` 吞掉。关闭终端是唯一的退出方式。<br>• **范围**：exec、monitor、sftp 不自动续接，按 Q41 以 `daemonUnavailable` 结束，由调用方显示。iOS/MAS（cbridge）规则相同：进程内服务不会单独崩溃，`link` 通常保持 `.up`，同一套代码不需要平台分支。 |
| 45 SSE 响应头携带 epoch；本地通道被拒单独成码（细化 Q38、Q44，用户裁定 2026-12-10） | **epoch 响应头**：Go 的 `GET /v1/conn/events` 在 `200` 响应头中加 `AirTTY-Event-Epoch: <epoch>`（与事件 id 中的 epoch 相同；Unix socket 与 cbridge fd 一致）。缺这个头按协议错误处理。客户端收到 `200` 时：若本地游标存在且 epoch 与响应头相同（随后是补发或快照，netd 未重启），立即发布 `link = .up(epoch)`；否则（首次连接或 epoch 不同）照 Q44 等 `snapshotEnd` 再发布 `.up(epoch)`。SSE 注释行（`: keepalive`）只是保活，没有协议语义，客户端不得据此改变任何状态。<br>• **`daemonRejected`**：`AirTTYConnectionErrorCode` 增加客户端专用的 `daemonRejected`（不可重试，`stage: .channel`），用于本地通道**不是因为 netd 停止**而无法使用的情况：socket 权限被拒（`permissionDenied`）、socket 对端 UID 与当前用户不符（`peerUIDMismatch`）、socket 路径非法（`invalidSocketPath`）。它与 `daemonUnavailable` 一样只在客户端产生，从 wire 解码到它按协议错误处理。终端得到 `daemonRejected` 时照 Q41 结束会话并显示原因，不进入「连接服务重启中」。`daemonUnavailable` 只剩「socket 连不上 / 中途 EOF / socket 读写错误」。超时仍是 `timedOut`。 |
| 46 终端附着循环下沉到 SSHMonCore（实现 Q44，用户裁定 2026-12-10） | Q44 的续接规则只实现一次，放在 `SSHMonCore`：`public actor AirTTYTerminalAttachment`，以 `service`、`target`、初始 `size`、`term` 构造，`start()` 后由一个结构化任务按顺序循环：打开 → 转发输出直到结局 → 结局是 `daemonUnavailable` 时等下一次 `link == .up` → 以旧句柄为前任再走同一条打开路径（有 `ptySessionID` 就 detach 取 offset 续接，否则或 `sessionNotFound` 就新开）。等待 `.up` 必须在发起打开**之前**订阅 `events.updates()`，以迭代器缓冲得到「失败之后的下一次 `.up`」，不得用版本计数器、轮询或定时器。<br>• 对外：`events: AsyncStream<AirTTYTerminalEvent>`，`case attached(AirTTYTerminalAttachedInfo)`（`sessionID`、`ptySessionID`、`route`、`resumed`、`replacedSession: Bool`——续接失败而新开时为真）、`output(Data)`、`input(AirTTYPTYInputEvent)`、`daemonRestarting`、`reconnectFailed(AirTTYConnError)`、`ended(exitCode: Int32?, error: AirTTYConnError?)`（流随之结束）。<br>• 方法：`write(_:)`、`write(_:forSessionID:)`（只在该会话仍是当前附着时写入，供连接后自动提交的命令使用，避免写进替换后的新 shell；5c-r 增补，Claude 认可）、`resize(_:)`（记住最新尺寸，续接与新开都用它）、`reconnectNow()`（等待 `.up` 期间立即尝试一次打开；否则调用 `service.reconnectNow`；失败发 `reconnectFailed`，会话不结束）、`detach()`（App 退出时保留托管 PTY）、`close()`。写入与调整尺寸的错误照 Q41 由读端给出结局。<br>• 5d 增补（Claude 认可）：构造参数加 `resume: AirTTYPTYResume?`，用于 App 冷启动后，按保存的托管 `ptySessionID` 重新附着；续接失败而新开时，`replacedSession` 为真。另加 `writeImmediately(_:forSessionID:) -> Bool`：只有在该会话仍是当前附着时，才立即写入；否则返回 `false`，不进 Q40 队列。供需要确认「已写入当前终端」的调用方（如 Diff 审查发送）保留草稿。构造参数 `interactive` 已在 5e 删除。<br>• 5e 增补（Claude 认可）：构造参数加 `requestContext: AirTTYConnectionRequestContext`（必须显式传入，没有默认值），用来标明请求来源是前台还是后台，以及发起它的页面。首次打开时使用调用方传入的上下文；断线后自动续接时按后台处理；用户点「立即重连」时按前台处理。`ConnectionClient` 中所有会发起认证的入口同样必须显式传入这个上下文。<br>• macOS 与 iOS 终端驱动只把这些事件渲染到各自的会话模型，不持有句柄生命周期、链路状态或重试逻辑。 |
| 47 每台主机一条 SSH 连接；文件传输让路（删除车道，用户裁定 2026-12-10） | **背景**：终端在文件传输时变卡，排队发生在两处：本机的 SSH 多路复用写队列和 TCP 缓冲区，以及网络瓶颈处的路由器队列（后者通常占主导）。按流的类型分 TCP 连接（车道）对瓶颈队列无效，反而让同一台主机要认证多次，因此删除车道。<br>• **一台主机一条传输连接**：同一主机身份（目标端点、跳板链、凭据摘要、对端节点）下，PTY、exec、监控、SFTP、端口转发、agent 和 bot 的所有通道，都复用同一条已认证的 SSH 连接。sshcore 连接池与 OpenSSH ControlMaster 采用同一个身份定义。用户对一台主机最多认证一次（重连后的再认证除外），不缓存口令，不区分认证方式。删除 `Lane`、`PoolLane`、`TransportHint.Lane` 及连接身份中的 lane 字段，也删除 `ActiveClient` 中「优先 interactive」的选择。<br>• **连接的 socket 选项统一**：所有 SSH 传输 TCP 连接都设 `TCP_NODELAY` 和 `TCP_NOTSENT_LOWAT`（16 KiB，让内核只保留少量未发送数据）。服务类型取 Darwin `NET_SERVICE_TYPE_RD`（responsive data），DSCP 保持默认。连接上同时有批量数据，不得占用视频或语音队列（删除对 SSH TCP 连接设置 `NET_SERVICE_TYPE_VI` 与低延迟 TOS 的做法；UDP magicsock 不受本条影响）。只作用于单个 socket，不修改系统网络配置。<br>• **文件传输让路**：SFTP 引擎（`SFTPStreamClient`，全项目唯一）用基于时延的拥塞控制（LEDBAT 类，RFC 6817）决定在途请求的字节数。以请求往返时间的最小值作为基准时延，排队时延 = 当前往返时间 − 基准；目标排队时延 50 ms，超过就成比例缩小窗口，低于就增大；窗口下限一个块，上限 2 MiB（SSH 通道默认窗口）。删除「2.5 倍带宽时延积、把缓冲区填满」的窗口算法。<br>• **大数据只走 SFTP**：agent、bot 等的文件处理一律使用同一个 SFTP 引擎，不得用 exec 或 PTY 传输文件内容（exec 保持 256 KiB 输出上限）。今后若有 Go 侧的文件传输需求，必须复用同一套让路算法的唯一实现，不得另写一份；届时由接口卡决定这份实现的位置。 |
| 48 SSH 引擎：默认自动，可按主机覆盖，并给出原因（用户裁定 2026-12-10） | **背景**：内置引擎（sshcore）支持流内重连、会话续接、Mesh 路由、TUN 绕过和 RTT；系统 OpenSSH 支持 FIDO2/sk 密钥、GSSAPI、PKCS11 和未托管的 ProxyJump。纯手动选择容易选错；纯自动选择在自动判断覆盖不到的配置上没有退路。<br>• **`Target.engine`**：`"auto"`（空串等同）、`"sshcore"`、`"openssh"`，其他值返回 `invalidRequest`。`auto` 保持现有 planner 行为。强制 `sshcore` 时，如果主机配置需要 OpenSSH，返回 `opensshRequired`，`detail` 列出原因码；强制 `openssh` 时，如果平台没有 OpenSSH（iOS/MAS），返回 `opensshUnsupported`。Mesh 原生对端（`peerService == peer`）不使用 SSH 引擎，只接受 `auto`。不得在强制选择失败时改用另一个引擎。<br>• **原因码**（替代 plan reason 中的自由文本）：`proxyJump`、`fido2`、`gssapi`、`pkcs11`（需要 OpenSSH），`proxyCommand`（配置需要执行 ProxyCommand，而当前平台不能启动本地进程；两个引擎都不可用），`platformUnsupported`（平台没有 OpenSSH），`meshPeer`（Mesh 原生对端）。一个原因码只有一种含义，不得借用其他原因码表达。（`proxyCommand` 为 3i 审查增补。）App 负责本地化。<br>• **查询，不连接**：新增 `POST /v1/conn/engine-options`，请求为 `{target}`，响应为 `{auto: {engine, reasons[]}, sshcore: {available, reasons[]}, openssh: {available, reasons[]}}`。只解析本地配置（ssh_config、平台能力），不发起网络连接。Swift 协议在 `ConnectionMaintenanceService` 中增加 `engineOptions(target:) async throws -> AirTTYEngineOptions`。<br>• **运行中可见**：`RouteInfo.engine` 已有；`/v1/conn/test` 的报告增加 `engine` 和 `engineReasons`。<br>• **UI 规则**：每台服务器的选项为「自动（推荐）/ 内置 / 系统 OpenSSH」，默认自动；下方显示自动的结果和原因。不可用的选项置灰，并用 footnote 写明原因码对应的文案。手动选择 OpenSSH 时，提示会失去自动重连、Mesh 路由和延迟显示。选择存放在 App 的服务器配置中，作为 `Target.engine` 传给服务。 |
| 49 维护操作覆盖所有路由；信任按目标操作（5c-2 审查发现，用户裁定 2026-12-10） | **背景**：`connsvc` 的测试连接、部署公钥、端口转发只支持 sshcore 引擎。OpenSSH 引擎的主机（Q48 自动或手动选中）一律报错；Mesh 原生对端的端口转发在迁移后变为报错（功能回退）。信任重置需要 App 自行计算 Go 的规范信任名。<br>• **一个入口，按路由分派**：`test`、`deploy-key`、`forwards/sync`、`forwards`（状态）都先经 planner 得到路由，再按引擎分派，不得在 App 侧分流：<br>　– sshcore：沿用现有实现。<br>　– OpenSSH：复用 Q47 的同一个 ControlMaster（同一身份只认证一次）。`test` 建立或复用 master 后执行一次无副作用命令，报告各阶段；`deploy-key` 通过 master 执行与 sshcore 相同的追加脚本；端口转发用 `ssh -O forward -L` / `-O cancel` 在 master 上增删，状态以 master 的实际监听为准。<br>　– Mesh 原生对端（`peerService == peer`）：端口转发接入 netd 现有的原生 Mesh 转发（`StartLocalForward` 等），由 `connsvc` 统一管理规则与状态，返回同一个 `AirTTYForwardStatus`；`test` 报告对端可达性与路由；`deploy-key` 不适用，返回 `invalidRequest`，原因码 `meshPeer`（UI 依据 `engine-options` 预先置灰）。<br>• **信任按目标操作**：`DELETE /v1/conn/trust` 改为请求体 `{target}`，由 Go 用 `conn.TrustName` 计算规范名后重置；删除按 host/port 重置的形式。`GET /v1/conn/trust` 照旧返回规范名，只用于展示；App 不得自行计算信任名。Swift `TrustService.reset(host:port:)` 改为 `reset(target:)`。<br>• 同一主机的这些操作与终端、SFTP 共用 Q47 的单一连接，不得为维护操作另建连接。 |
| 50 信任条目按 ID 删除（BACKLOG 遗留，5f 实现，Claude 定接口 2026-12-11） | **ID**：`conn.TrustEntry` 和 Swift `AirTTYTrustEntry` 都有 `id`，取 `hex(sha256(source + "\x00" + trustName + "\x00" + algorithm + "\x00" + publicKey))` 的前 16 位。文件内容不变时 ID 稳定，不用行号或时间。<br>• **路由**：`DELETE /v1/conn/trust/{id}` 删除 app known_hosts 文件中的该条目，返回 204。条目来自 user 文件（`~/.ssh/known_hosts`）或为 hashed 条目时返回 409 `trustReadOnly`。ID 不存在时不新增错误码，返回 400 `invalidRequest`，message 写明「条目不存在」。golden 契约见 `conn/testdata/contract`。<br>• **Swift**：`TrustService.remove(id:)`。信任列表页按 ID 删除，能看到并删除已删服务器留下的孤儿条目；只读条目的删除按钮置灰并附说明。<br>• 与 Q49 `reset(target:)` 并存，用途不同：`reset(target:)` 用于删除主机、修改目标时按目标清理；`remove(id:)` 用于在列表中删除单条记录。 |
| 51 守护进程状态变化事件（5f 阶段一审查发现，用户裁定 2026-12-12） | **背景**：设置页原来每 3 秒轮询一次 `status`，5f 阶段一已删除，但 netd 没有「状态已变化」的事件。<br>• **事件**：`GET /v1/conn/events` 新增 `event: daemonStatus`，data 为 `{"revision": n}`。`n` 是 uint64，在同一个 epoch 内单调递增；它与其他事件一样带事件 id，可以补发。事件只表示「变了」，不携带状态内容。<br>• **发布点只有一处**：netd 中凡是会改变 `GET /v1/status` 结果的变化（账号、对端、转发、网络等），都经过同一个发布函数进入 connsvc 的事件中心，不得在各处各发一份。<br>• **客户端**：`ConnectionEventStore` 对外暴露这个事件。`MeshDaemonController` 收到后重新读取一次状态（直装版用 `GET /v1/status`，MAS 用进程内的同一个状态调用）。每次 `link` 进入 `.up`（Q44）时也读取一次，以补上断开期间的变化。不得轮询，不得按页面可见性启停定时器。<br>• 同步更新 golden 契约，Go 和 Swift 两侧的契约测试都要通过。 |
| 52 对端状态只出 RouteInfo（PLAN §1.1，P1-06，用户裁定 2026-12-12） | **背景**：`GET /v1/status` 的对端状态和本机端口转发状态仍然对外暴露 `proto.LinkType`（direct/relay/disconnected），App 只能自己按主机名或私网地址猜是否局域网。<br>• **对端状态**：`PeerRuntimeStatus` 删除 `linkType`、`rttMillis`、`rttUpdatedAt`，新增 `route: RouteInfo | null`。`route.kind` 只能是 `lan`、`meshDirect`、`meshRelay`；RTT 放在 `rttMs`，测量时间放在 `observedAt`。没有可用链路时为 `null`。`remoteAddr`、`lastError`、`keyConflict` 作为诊断字段保留，不进入 `RouteInfo`。<br>• **局域网只由 Go 判定**：命中 magicsock 的 `lan` 端点，或直连地址是私网地址时为 `lan`，其余直连为 `meshDirect`，中继为 `meshRelay`。判定只写在一个函数里。<br>• **本机端口转发状态**：`linkType` 同样改为 `route`。<br>• **节点间开流协议**：`StreamOpen` 中的 `linkType` 改为 `RouteKind` 或删除，由 P1-06 查清用途后在进度文件中说明。没有已发布用户，不做兼容。<br>• `proto.LinkType` 只允许作为 netd 内部的私有路径分级存在。Swift 删除 `MeshLinkType`，改为解码 `AirTTYRoute?`。<br>• **徽标数据来源**：有活动会话时用会话路由（`events.session(id).route`）；Mesh 节点没有会话时用本条的对端路由；普通 SSH 主机没有会话时不显示徽标，不做「预计」路由。App 不得自行推断路由。 |

### 3g · 对端 PTY 与开发数据（2026-12-09 用户裁定）

- 原生 `PEER_PTY` 的开流头必须带非空的 `sessionId`、`clientInstanceId` 与显式的 `attachMode`（`create | attach | observe | takeover`）。`create` 创建新会话，其余模式只查找已有会话；重挂时 `resumeOffset=0` 同样要求找到原会话。每条替换 leg 复用该客户端实例标识。外部 HTTP 票据仍使用 §8 Q5 的 PTY options，由宿主分配实例标识。
- 开流协议错误用 `ok=false` 与 `errorCode=invalidRequest|sessionNotFound` 表示非法字段或原会话不存在。授权拒绝仍使用 Q36 的 `denyReason`。远端共享 PTY 以调用账号及适用的共享授权匹配会话，已验证的本机调用可以使用仅本机的会话。
- `PTYFrameControl` 的 JSON 统一用必填的 `type` 分派，包括 `overflow_reset`、仲裁和在线状态。字段名、恢复字节计数规则与 golden 见 [WIRE §3.4](../../../mesh/conn/WIRE.md#34-pty-流双向二进制帧)。
- 信任使用现行 known_hosts 文件。删除旧 JSON 指纹、指纹 pin 侧车和旧别名导入。连接偏好按 Q34 只读现行存储。
