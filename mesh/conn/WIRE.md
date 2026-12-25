# AirTTY 连接层 Wire 协议规格（`/v1/conn/*`）

## 1. 概述与冻结依据

本文件定义 AirTTY 连接层控制面与数据流的 wire 协议，冻结依据为 [`docs/refactor/cards/P1-00-interface.md`](../../docs/refactor/cards/P1-00-interface.md) 第 7 节（**裁定 1–15**，2026-12-08 冻结）。类型定义以 [`mesh/proto/route.go`](../proto/route.go)、[`mesh/conn/target.go`](./target.go)、[`mesh/conn/interfaces.go`](./interfaces.go)、[`mesh/conn/wire.go`](./wire.go) 及 [`mesh/proto/models.go`](../proto/models.go) 为唯一事实来源。

- **统一前缀**：macOS 直装通过 `netd` 本地 Unix domain socket 暴露 `/v1/conn/*`；iOS / MAS 通过 `cbridge`（`mesh/mobile`）导出语义等价函数。
- **旧路由已删除**：原 `/v1/ssh/*` 全部路由（含 `/v1/ssh/rtt`、`/v1/ssh/ticket`、`/v1/ssh/bridge/*`、`/v1/ssh/prompts/*`、`/v1/ssh/disconnect`、`/v1/ssh/forwards/*`、`/v1/ssh/{test,keygen,deploy-key,cwd,agents}`）均已删除，**不得双份存在**。
- **JSON 编码**：UTF-8，字段名一律 `lowerCamelCase`，时间戳采用 RFC3339（如 `2026-12-08T00:00:00Z`），严格校验枚举（拒绝非 JSON 字符串与未知值）并拒绝未知请求字段。
- **网络约束**：TUN 绕过仅允许单 socket 绑定，严禁修改系统路由表、DNS、系统代理或防火墙。

### 1.1 控制面握手（P2-11）

[冻结契约 A](../../docs/refactor/cards/P2-11-interface.md) 适用于 netd 令牌校验后的全部控制路由和 cbridge 的 connsvc。OpenSSH 内部 askpass、dial 只用专属 helper 令牌。进程内 meshControl 不访问 conn 路由，免握手。

- 首次业务请求前先发 `GET /v1/conn/hello`，并发调用共享一次协商。每个请求（包括 hello、JSON、SSE、101）都带 `AirTTY-Protocol: 2.0`。hello 通过 `AirTTY-Client: <kind>/<build>` 声明客户端类型，与请求端 `AirTTY-Instance` 在当前 epoch 内绑定。`app`（含 `macos`、`ios`）同账号共享复用域，`cli` 逐实例隔离。hello 必须声明客户端类型，缺失返回 `invalidRequest`。provider 登记不改变复用域。
- 每个响应带 `AirTTY-Instance`，与 SSE 的 `AirTTY-Event-Epoch` 和 hello 的 `instanceId` 一致。任一实例变化立即撤销原能力，重新协商。socket 不可用由已有 SSE 恢复机制处理。
- hello 的 `protocol` 是 ProtocolHandshake。控制面当前和最低版本均为 2.0，独立于 Agent 事件版本。双方各自满足对方最低版本且主版本相同才能继续，次版本不同为 degraded，仍须满足所有必需能力。缺头要求升级 app，格式不符合 major.minor[.patch] 返回 400 invalidRequest（reason 为 malformedProtocolHeader）。服务端用自身最低版本和请求头组成远端握手，不兼容时来访版本较低要求升级 app，否则升级 localNetd。客户端遇到 hello 404 或握手不兼容要求升级 localNetd。
- 下表为 2.0 必需能力，缺任一项返回 upgradeRequired。已声明却缺必填字段、未声明却带相关字段均为协议错误，禁止根据字段推断版本或回退偏移。新增能力须先登记，当前无可选能力。

| 能力 | 要求 |
| --- | --- |
| `pty.hosted` | netd 托管所有 PTY |
| `pty.sessions` | PTY 列表、改名、结束 |
| `pty.shellGeneration` | session 与 shellReplaced 带代次 |
| `pty.inputDropped` | 宿主写入失败发送 inputDropped |
| `pty.replayFrom` | session 带回放起点，包括显式的 0 |
| `events.ptySession` | SSE 提供 ptySession 事件 |
| `pty.replayUntil` | session 带回放终点 `replayUntil` 与初始控制状态 `control`，流内重附着发 `replayBoundary`（含显式 0 `currentOffset`、`shellGeneration`、`control`） |
| `pty.outputGeneration` | 输出游标带内发 `outputGeneration`（含显式 0 `atOffset`），客户端换代确认发 `ackShellGeneration` |
| `pty.outputSize` | 输出游标带内发 `outputSize`（含显式 0 `atOffset`、`cols >= 2`、`rows >= 1`），每次附着、流内重附着、overflow 恢复与尺寸提交后标定远端权威网格尺寸 |
| `pty.resumeIntent` | `pty.resume` 必带 `attachIntent`（`observe`\|`auto`）与可选 `controlLease`，控制方获签发不透明 `controlLease`；`auto` 且租约有效才恢复 controller |
| `pty.closeRequest` | `PTYFrameClose` 携带 `{"requestID":"<1..64B>"}`，拒绝走专用控制帧 `closeDenied`，宿主同意关闭时先发 `PTYFrameExit` 再关闭附着流 |
| `conn.credentialSplit` | 业务请求只携带目标和认证声明，禁止提交材料 |
| `conn.credentialProvider` | 必需。按 §12 经指定实例的事件流拉取材料并确认成功候选 |

### 1.2 对端握手

在同一条已认证的 QUIC 连接上先发送 `PEER_HELLO`。按 PTY 控制权限校验身份和授权后，先返回 `{"ok":true}`，再发送一行与本机 hello 同结构的 JSON（第二行见 `p2-11/peer.hello.response.json`）。握手本身没有会话副作用。旧对端明确回复 unsupported stream kind 时，客户端要求升级 peerNetd。显式授权拒绝保持 policyDenied。

- `PEER_HELLO`、`PEER_PTY` 和 `PEER_PTY_CTRL` 的 StreamOpenRequest 必带 `controlProtocol` 字符串，原生对端版本仍为 1.0，不依赖本机供材能力。缺失或版本不兼容在创建、附着、接管或控制会话之前拒绝，StreamOpenResponse 包含 `errorCode=upgradeRequired` 和 `upgrade`。target 按请求方视角选择 localNetd 或 peerNetd。
- 按 nodeID 与 instanceId 保存能力，仅在原连接有效。每次打开（含流内重附着）验证连接归属。PTY 要求 `pty.hosted`、`pty.shellGeneration`、`pty.inputDropped`、`pty.replayFrom`、`pty.replayUntil`、`pty.outputGeneration`、`pty.outputSize`、`pty.resumeIntent`、`pty.closeRequest` 九项能力，控制要求 `pty.sessions`。缺失即停止，错误传给调用方，stage 为 peer。
- `p2-11/` 共 10 份 golden，涵盖本机、对端、错误以及 Go 和 Swift 共用的版本矩阵。矩阵的 `major` 行覆盖本机 2.0 拒绝旧客户端 1.0。版本不兼容或 hello 缺少必需能力（见 `p2-09/hello.response.providerMissing.json`）时，先返回 `upgradeRequired`，不取材、不发提示、不执行业务操作。

---

## 2. 完整 HTTP 路由表与状态码

P1 基线共 **16 组**（19 个方法 + 路径）`/v1/conn/*` 路由，对应 `mesh/conn/testdata/contract/` 下全部 **53 份** golden 文件（通用与路由样例见第 6 节）。

| # | 方法与路径 | Path / Query 参数 | 请求体 → 响应体 | 成功码 | 典型错误码 | Golden 文件 |
| --- | --- | --- | --- | --- | --- | --- |
| 1 | `POST /v1/conn/plan` | — | `ConnectionTarget` → `RoutePlan` | `200` | `400` / `405` | `plan.request.json`, `plan.response.json` |
| 2 | `POST /v1/conn/ticket` | — | `TicketRequest`（`kind`: `pty\|exec\|monitor\|sftp`）→ `TicketResponse` | `200` | `400` / `403` / `405` | `ticket.{pty,exec,monitor,sftp}.request.json`, `ticket.response.json` |
| 3 | `GET /v1/conn/stream/{kind}` | path: `kind`；query: `ticket` | 无请求体 → 升级双向流 | `101` | `400` / `405` / `502` | `stream.request.json`, `stream.{exec,pty,monitor}.route.json` |
| 4 | `GET /v1/conn/events` | `provider=1` 需 `AirTTY-Instance`；header: `Last-Event-ID`（可选） | 无请求体 → SSE 事件流 | `200` | `400` / `403` / `405` | `events.request.json`, `events.{prompt,route,state}.json`、`q38/events.{snapshot,snapshotEnd}.json`、`q51/daemon-status-event.json` |
| 5 | `POST /v1/conn/prompts/{id}` | `AirTTY-Instance`；path: `id`（权威） | `PromptRespondRequest` → 空响应体 | `204` | `400` / `403` / `404` / `405` / `409` | `prompts.request.json`, `prompts.response.json` |
| 6a | `GET /v1/conn/trust` | — | 无请求体 → `[]TrustEntry` | `200` | `405` | `trust.get.request.json`, `trust.get.response.json` |
| 6b | `POST /v1/conn/trust` | — | `TrustAcceptRequest` → 空响应体 | `204` | `400` / `405` / `409` | `trust.post.request.json`, `trust.post.response.json` |
| 6c | `DELETE /v1/conn/trust` | — | `TrustResetRequest {target}` → 空响应体 | `204` | `400` / `405` / `409` | `trust.delete.request.json`, `trust.delete.response.json` |
| 7 | `POST /v1/conn/environment` | — | `EnvironmentRequest` → 空响应体 | `204` | `400` / `405` | `environment.request.json`, `environment.response.json` |
| 8a | `GET /v1/conn/preferences` | — | 无请求体 → `Preferences` | `200` | `405` | `preferences.get.request.json`, `preferences.get.response.json` |
| 8b | `PUT /v1/conn/preferences` | — | `Preferences` → `Preferences`（归一化后） | `200` | `400` / `405` | `preferences.put.request.json`, `preferences.put.response.json` |
| 9 | `GET /v1/conn/forwards/status` | query: `serverId`（可选） | 无请求体 → `ForwardsStatusResponse` | `200` | `400` / `405` | `forwards.status.request.json`, `forwards.status.response.json` |
| 10 | `POST /v1/conn/forwards/sync` | — | `ForwardsSyncRequest` → `ForwardsSyncResponse` | `200` | `400` / `403` / `405` / `502` | `forwards.sync.request.json`, `forwards.sync.response.json` |
| 11 | `POST /v1/conn/sessions/{sessionId}/close` | path: `sessionId` | 无请求体 → `SessionCloseResponse` | `200` | `400` / `405` | `sessions.close.request.json`, `sessions.close.response.json` |
| 12 | `POST /v1/conn/test` | — | `TestRequest` → `TestResponse` | `200` | `400` / `403` / `405` | `test.request.json`, `test.response.json` |
| 13 | `POST /v1/conn/keygen` | — | `KeygenRequest` → `sshcore.GeneratedKeyPair` | `200` | `400` / `405` | `keygen.request.json`, `keygen.response.json` |
| 14 | `POST /v1/conn/deploy-key` | — | `DeployKeyRequest` → `DeployKeyResponse` | `200` | `400` / `403` / `405` | `deploy-key.request.json`, `deploy-key.response.json` |
| 15 | `POST /v1/conn/cwd` | — | `CWDRequest` → `CWDResponse` | `200` | `400` / `405` | `cwd.request.json`, `cwd.response.json` |
| 16 | `GET /v1/conn/agents` | — | 无请求体 → `AgentsResponse` | `200` | `405` | `agents.request.json`, `agents.response.json` |
| 17a | `GET /v1/conn/pty-sessions` | query: `peerNodeId?` | → `{sessions:[PTYSessionInfo]}` | 200 | 403 / 502 | `p2/pty-sessions.list{,.peer}.response.json` |
| 17b | `PATCH /v1/conn/pty-sessions/{ptySessionId}` | query: `peerNodeId?` | `{name}` → `PTYSessionInfo` | 200 | 400 / 403 / 404 | `p2/pty-sessions.patch.{request,response}.json` |
| 17c | `DELETE /v1/conn/pty-sessions/{ptySessionId}` | query: `peerNodeId?` | 无 → 空 | 204 | 403 / 404 | `p2/pty-sessions.delete.error.json` |
| 18 | `GET /v1/conn/hello` | — | 无 → `{protocol,instanceId}` | 200 | 400 / 412 | `p2-11/hello.response{,.degraded}.json` |

P2 的 PTY 目录有十八份 golden。指定对端时经 PEER_PTY_CTRL 在对端鉴权，拒绝为 policyDenied，reason 携带 denyReason。名称去首尾空白后最多 64 字符，空串恢复默认名。仅本机事件进入 SSE 游标和快照，`ptySession` 携带完整 PTYSessionInfo，`ptySessionRemoved` 携带 {ptySessionId}（`p2/events.*.json`）。

访客只能查看、附着、改名和结束同一授权、同一账号创建的会话。同一共享码下的不同访客共用 8 个会话的额度，彼此隔离。主人可查看、改名和结束全部会话，不能附着访客会话。共享会话在票据与目录期限中较早的时间结束，撤销立即生效。两者均未知时，最后一个附着方离开就结束会话。

### 2.1 错误响应体与状态码语义

所有非 `2xx` / `101` HTTP 响应统一返回 `APIError` JSON（通用示例见 `error.response.json`，Q36 示例见 `q36/error.response.json`）：

```json
{"code":"policyDenied","message":"peer stream denied: expired","retryable":false,"stage":"route","reason":"expired","detail":{"expiresAt":"2026-12-09T14:30:00Z"}}
```

Q36 对端授权拒绝的可选字段为 `reason`（`notPermitted | revoked | expired | deviceRemoved | unidentified`）与 `detail`。已知的到期或撤销时间分别以 `detail.expiresAt` 或 `detail.revokedAt` 提供，格式为 RFC 3339。客户端使用 `reason` 选择文案，未知值按 `notPermitted` 显示。

- `400 Bad Request`：JSON 语法错误、未知字段、非法 `bypassOverride`（非字符串或非 `""`/`"inherit"`/`"on"`/`"off"`）、非法枚举（如旧 `route kind="hostSSH"`、`ticket.kind="forward"`、非法 `event`、非法 `prompt reason`）、缺失/过期/已消费/kind 不匹配的 `ticket`，以及 `POST /v1/conn/prompts/{id}` 中请求体 `promptId` 非空且与路径 `{id}` 不一致（`ErrPromptIDMismatch`）。
- `403 Forbidden`：以 HTTP JSON 返回的请求遇到对端授权拒绝（`policyDenied`）。已返回 `101` 的流在 SSE `state: failed` 的 `error` 中携带同一结构。
- 本机认证缺少材料、当前修订变化、传输不可用分别返回 `authRequired` 和 `credentialsRequired`、`configChanged`、`transportUnavailable` 原因。作用域已作废返回 `policyDenied`，用户取消返回 `cancelled`。维护操作认证失败或取消返回结构化非 2xx。
- `405 Method Not Allowed`：HTTP 方法不匹配。
- `409 Conflict`：重复回答同一 `prompt`（`ErrPromptAlreadyAnswered`，与 §7 #9 一致）；`POST /v1/conn/trust` 在密钥为 `changed` 且 `replace=false` 时拒绝覆盖（`ErrTrustHostChanged`）；`DELETE /v1/conn/trust` 尝试删除只读 `source="user"`（`~/.ssh/known_hosts`）或 `hashed` 信任记录（`trustReadOnly`，§8 Q14）。
- `412 Precondition Failed` 仅用于 `upgradeRequired`，retryable 固定为 false，stage 为 channel 或 peer。仅此错误携带 `upgrade`，包含 target（app、localNetd、peerNetd）、requiredVersion 和可选 missingCapabilities。客户端发布升级状态，不自动重试。CLI 返回退出码 5。
- `428 Precondition Required` 仅用于 `helloRequired`：非 hello 请求只带一个 `AirTTY-Instance` 且当前 netd 实例不认识它（例如 netd 被替换后）。stage 为 channel，retryable 为 true。中间件在任何业务处理之前返回，保证请求未执行；客户端协商器作废 hello、重新握手后原样重放该请求一次，仍为 `helloRequired` 则报错，不循环。同时带多个 `AirTTY-Instance` 仍为 `400 invalidRequest`。
- `502 Bad Gateway`：流升级前建连或启动远端会话 / 子系统失败。

### 2.2 关键字段与迁移约束（裁定 1–7、13）

- **统一请求字段，禁止旧字段回流**：`test`、`deploy-key`、`forwards/sync` 迁入 `/v1/conn/*` 后统一使用 `target`（`conn.ConnectionTarget`）、`sessionId` 与 `publicKey`（替代旧 `/v1/ssh/*` 的 `connection`、`promptSessionId`、`publicKeyLine`）。已删除的旧传输字段 `bypassTUN`、`peerRoute`、`poolLane`、`meshControlSocket`、`knownHostsPath`、单跳 `jump` 及敏感凭据字段（`password`、`privateKeyPEM`、`passphrase`、`certificatePEM`、`externalKeys[].certificate`）**不得**回流到 `ConnectionTarget` / `ConnectionHop`（跳板链统一使用外→内排序的 `jumpChain`，每跳必带非空唯一 `id`，上限 16 跳；`ConnectionTarget` 含可选 `sshConfigAlias` 与无敏感 `inlineIdentity`）。
- **6 种 `RouteKind` 与 `PeerService`**：已删除 `RouteKind = "hostSSH"`，`RouteKind` 仅描述传输路径：`local`、`direct`、`lan`、`meshDirect`、`meshRelay`、`jump`。Mesh 服务意图与结果由 `peerService`（`"hostSSH" | "subnet"`）单独承载，仅 Mesh 目标填写：`subnet` 时 `host` 为对端子网地址；`hostSSH` 时 `host` 可空，主机密钥信任别名沿用 `sshcore.HostSSHKnownHostAlias(peerNodeId)`（`mesh-host-ssh-<lower(peerNodeId)>`）。`direct` 不得设置 `peerService`。`RouteStep` 字段一律 `lowerCamelCase`：`kind`、`engine`（`omitempty`）、`via`（`omitempty`，外→内）、`bypassTUN`、`peerService`（`omitempty`）。`RouteInfo.rttMs` 为 `-1` 表示未知，禁止 `< -1`。
- **`RouteLocal` 的 `engine` 省略**：`RouteLocal` 的 `engine` 为空字符串 `""`，序列化 JSON 时以 `omitempty` 省略（Go 解码同时兼容省略与 `""`，Swift 侧对应 `AirTTYEngine?` 为 `nil`）；且 `local` 不得设置 `bypassTUN=true`、`interface`、`via` 或 `peerService`。合法 `(kind, engine)` 组合：`local` 仅配 `""`；`sshcore` 与 `openssh` 均可配 `direct | lan | meshDirect | meshRelay | jump`（`Dialer.Dial` 仅处理 `engine="sshcore"`，遇到 `local` 或 `openssh` 返回 `ErrNotDialable`）。
- **`BypassOverride` 优先级与归一化**：`ConnectionTarget.BypassOverride` → `preferences.perHost[serverId]` → `preferences.bypassTUN`（全局）。JSON 中空串 `""` 归一化为 `"inherit"`；非 JSON 字符串（`null` / 布尔 / 数字等）或非法枚举值一律返回 `400`。`Planner` 负责计算最终 `RouteStep.bypassTUN`，仅在拨号入口通过 `BuildConnectionRequest` / `BuildReconnectRequest` 组装临时 `sshcore.ConnectionRequest`。
- **`preferences` 响应**：`GET /v1/conn/preferences` 与 `PUT /v1/conn/preferences` 均返回 `200 OK` 及归一化后的 `Preferences` JSON（`{"bypassTUN":bool,"perHost":{serverId:override}}`）。
- **`sessions/{sessionId}/close`**：取代旧 `/v1/ssh/disconnect`，**无请求体**，`sessionId` 位于 URL 路径中，响应 `200 OK` 返回 `{"ok":bool,"closed":bool}`。
- **自动 HOST_SSH**。按实际业务类型一次规划，使用公开身份声明和有效配置判定引擎。纯对端卸载、入站 peer 和 guest 附着均不向本机取材或借用本机连接。本机通过 Mesh 完成 SSH 握手时仍按 §12 取材。
- **`ticket` 执行参数**：请求为 `{target, requestId?, quickConnectActionId?, interactive?, kind, pty?, exec?, monitor?}`：`pty` 含 `{cols, rows, term, name?, labels?, resume?{ptySessionId, resumeOffset, attachIntent, controlLease?}}`；`exec` 含 `{command, timeoutSeconds?}`；`monitor` 含 `{script?, basicScript?, slowScript?, detailInitiallyActive}`；`sftp` 无附加参数。响应为 `{ticket, sessionId, expiresAt, plan}`，其中 `sessionId` 由 `netd` 生成，用于关联 SSE 的 `prompt` / `route` / `state` 事件。端口转发不走 `ticket`，直接调用 `/v1/conn/forwards/{status,sync}`。

---

## 3. Stream 升级与帧格式（裁定 8、10）

### 3.1 HTTP/1.1 101 升级握手

客户端先通过 `POST /v1/conn/ticket` 获取**单次有效、TTL = 60 s**（`sshTicketTTL`）的 `ticket`（消费即删除，不可复用），随后发起升级请求（`kind` 仅限 `pty | exec | sftp | monitor`）：

```http
GET /v1/conn/stream/{kind}?ticket=<token> HTTP/1.1
Host: localhost
Connection: Upgrade
Upgrade: sshmon-bridge

HTTP/1.1 101 Switching Protocols
Upgrade: sshmon-bridge
Connection: Upgrade

```

握手完成（`\r\n\r\n`）后（参见 `mesh/connsvc/http_upgrade.go`），连接立即切换为对应 `kind` 的流协议。PTY、exec 和 monitor 在启动成功时发送 `route` 通知，链路切换时再发送。PTY 的首个 `route` 之前发送 `session`。启动失败可直接发送终态。

### 3.2 通用 5 字节二进制帧头（`pty` 与 `exec`）

参见 `mesh/netd/streams.go`：

```text
+------------+----------------------------+------------------+
| type (1 B) | length (4 B, big-endian)   | payload (len B)  |
+------------+----------------------------+------------------+
```

- `type`：1 字节无符号整数。
- `length`：4 字节大端无符号整数（`uint32`），表示后续 `payload` 字节数；`length == 0` 时无 payload。
- **单帧上限**：`maxPTYFrameBytes = 1048576`（1 MiB，`1024 * 1024`）。读写任一侧超过上限必须报错并关闭流。

### 3.3 `exec` 流（单向二进制帧，服务端 → 客户端）

| `type` | 常量 | Payload 格式 | 说明 |
| --- | --- | --- | --- |
| `1` | `ExecFrameStdout` | 原始字节 | 远端 stdout |
| `2` | `ExecFrameStderr` | 原始字节 | 远端 stderr |
| `3` | `ExecFrameExit` | UTF-8 JSON `{"exitCode"?:int,"error"?:<APIError>}` | 结束帧（超时默认 60 s，上限 600 s，超时 `exitCode=124`，§8 Q6–8） |
| `4` | `ExecFrameRoute`（**新增**） | UTF-8 JSON `RouteInfo` | 启动时发送，链路切换时再发 |

`ExecFrameExit` 是唯一终态帧，至少包含一个字段（Q41）。远端进程退出只带 `exitCode`。超时带 `exitCode=124` 和 `error.code=timedOut`。stdout 与 stderr 累计总输出超过 `maxSSHExecOutputBytes = 262144`（256 KiB）时，服务端关闭远端会话并发送 `exitCode=1` 和 `error.code=outputLimitExceeded`。AirTTY 自身失败只带结构化 `error`，可以在首个路由帧前结束。

超时或流被取消后，服务端关闭远端 channel，并给剩余输出与 `ExecFrameExit` 共 2 s 的本地写入预算（3c 审查裁定）。客户端停止读取导致结束帧写不出时，流直接关闭。客户端将缺少结束帧的 EOF 视为连接错误。JSON 终态样例见 `q41/exec.{exit,timeout,output-limit,error}.json`。

**字节示例**（route 首帧 118 B + stdout 6 B + exit 14 B）：

```text
# 1) type=0x04 (route), length=0x00000076 (118)
04 00 00 00 76  {"kind":"direct","engine":"sshcore","rttMs":12,"bypassTUN":true,"interface":"en0","observedAt":"2026-12-08T00:00:00Z"}

# 2) type=0x01 (stdout), length=0x00000006 (6)
01 00 00 00 06  68 65 6c 6c 6f 0a   ("hello\n")

# 3) type=0x03 (exit), length=0x0000000e (14)
03 00 00 00 0e  {"exitCode":0}
```

### 3.4 `pty` 流（双向二进制帧）


沿用 `proto.PTYFrame*`（`mesh/proto/models.go`）：

| `type` | 常量 | 方向 | Payload 格式 | 说明 |
| --- | --- | --- | --- | --- |
| `1` | `PTYFrameData` | 双向 | 原始终端字节 | 写入按 32 KiB 分片 |
| `2` | `PTYFrameResize` | C → S | JSON `{"cols":uint16,"rows":uint16,"force"?:bool}` | 窗口尺寸变更 |
| `3` | `PTYFrameExit` | S → C | JSON `{"exitCode":int}` | 远端 PTY 退出 |
| `4` | `PTYFrameClose` | C → S | JSON `{"requestID":"<1..64B>"}` | **请求结束远端 PTY 会话**（controller only；`p2/pty.frame.close.request.json`） |
| `5` | `PTYFramePing` | 双向 | 空（`length=0`） | 应用层保活探测 |
| `6` | `PTYFramePong` | 双向 | 空（`length=0`） | 应用层保活应答 |
| `7` | 保留帧号 | — | — | 路由变化经 `type=route` 通知 |
| `8` | `PTYFrameControl` | 双向 | UTF-8 JSON | 所有控制消息由 JSON 字段 `type` 区分 |
| `9` | `PTYFrameDetach` | C → S | 空（`length=0`） | **断开当前附着，共享会话寿命见 §2** |

- **`close`（`4`）与 `detach`（`9`）语义区别**：`PTYFrameClose` 携带非空且 ≤ 64 UTF-8 字节的唯一 `requestID`（缺载荷或非法 `requestID` 按协议错误处理）。每个逻辑附着最多一个未决关闭，宿主对每个 `requestID` 至多裁定一次：同意关闭时终止进程并**先发送 `PTYFrameExit` 再关闭附着流**；拒绝关闭时发送专用控制帧 `{"type":"closeDenied","requestID":"…","reason":"…"}`（与写入 `control_denied` 及 `presence_update` 分离，不被洪峰挤掉），裁定按 `(已鉴权调用方, 托管会话, 逻辑附着身份)` 跨 leg 保留并重投，重复 `requestID` 返回原裁定而不重新执行关闭。宿主生成的所有拒绝原因文本按完整 UTF-8 字符边界限制为 1 KiB。`PTYFrameDetach` 仅卸载当前客户端附着并回收该逻辑附着的关闭裁定，除共享期限未知且最后一个附着方离开外，远端会话继续存活并可后续续连。
- **控制消息**：经 `PTYFrameControl`（帧号 `8`）发送 UTF-8 JSON。使用必填的 JSON 字段 `"type"` 分派 `session`、`route`、`error`、`replayBoundary`、`outputGeneration`、`outputSize`、`ackShellGeneration`、`closeDenied`、`shellReplaced`、`inputDropped`、`claim_control`、`release_control`、`presence_update`、`control_denied`、`set_write_mode`、`overflow_reset`：
  - `{"type":"session","ptySessionId"?:string,"resumed":bool,"replayFrom":uint64,"replayUntil":uint64,"shellGeneration":uint64,"control":{"role":"controller|observer","writeMode":"exclusive|shared","controllerDeviceName"?:string,"controlLease"?:string},"accessScope"?:"owner|guest"}`（`PTYSessionControlMessage`，§9 Q21 / P2-00 §2、§8.1）：在**首个 `route` 帧之前**发送一次，非托管持久化会话省略 `ptySessionId`。`replayFrom` 与 `replayUntil` 均含显式 0 且满足 `replayFrom <= replayUntil`，回放区间为 `[replayFrom, replayUntil)`。`control` 必填，取自宿主开流响应；本附着为 `controller` 时宿主签发不透明非空 `controlLease`，`observer` 省略（禁止出现在 `observer` 上）。见 `pty-session-control.json` 与 `p2/pty.control.session.lease.json`。`accessScope` 由宿主按已鉴权 `Caller` 给出（`owner` 表示本机或同账号节点，`guest` 表示经共享附着到他人节点），仅宿主无法确定时省略。
  - `{"type":"route","route":<RouteInfo>}`（`PTYRouteControlMessage`）：紧随 `session` 发送一次，链路切换时再发。
  - `{"type":"replayBoundary","currentOffset":uint64,"shellGeneration":uint64,"control":{"role":"controller|observer","writeMode":"exclusive|shared","controllerDeviceName"?:string,"controlLease"?:string}}`（`PTYReplayBoundaryControlMessage`，P2-00 §2、§8.1）：对端流内重新附着时，在转发新回放前发送（帧序：`overflow_reset? → replayBoundary → route → 数据`）。`currentOffset` 必填含显式 0（局部显式编码），`shellGeneration >= 1`，`control` 必填。每次重新附着（初次、流内 `replayBoundary`、续接）同步清除旧链路尚未消费的合成字节计数（`skip` / `recoveryBytes`），普通 `route` 不清除。见 `p2/pty.control.replayBoundary.json`。
  - `{"type":"outputGeneration","shellGeneration":uint64,"atOffset":uint64}`（`PTYOutputGenerationControlMessage`，P2-00 §2）：输出游标（实时与回放统一）在交付某生产代次的首字节前发送，且每次附着与流内重新附着在游标起点先发一次；`atOffset` 必填含显式 0（局部显式编码），`shellGeneration >= 1`。客户端仅据此标记输出段生产代次；同流内 `atOffset` 小于当前真实接收偏移或同会话代次倒退为非重试协议错误。见 `p2/pty.control.outputGeneration.json`。
  - `{"type":"outputSize","cols":uint16,"rows":uint16,"atOffset":uint64}`（`PTYOutputSizeControlMessage`，`TERM-size`）：输出游标带内发出的远端权威网格尺寸；`cols` 必填且 `2 <= cols <= 65535`，`rows` 必填且 `1 <= rows <= 65535`，`atOffset` 必填含显式 0（局部显式编码）。每次附着、流内 `replayBoundary`、`overflow_reset` 后以及宿主提交新尺寸后，在对应偏移字节交付前（及无输出空流上）发送；收到任何合成恢复字节或真实输出字节前未收到当前 leg / 当前 overflow 之后的 `outputSize`，或同 leg 内 `atOffset` 倒退，均为非重试协议错误。`presence_update` 中的尺寸字段仅作信息展示，不构成权威网格尺寸。见 `p2/pty.control.outputSize.json`。
  - `{"type":"ackShellGeneration","shellGeneration":uint64}`（`PTYAckShellGenerationControlMessage`，C → S，P2-00 §2）：客户端收到 `shellReplaced` 并完成 Q40 处置后发往宿主确认可写代次（`shellGeneration >= 1`）。宿主在换代后、收到该附着确认前丢弃其输入并发送 `inputDropped`。见 `p2/pty.control.ackShellGeneration.json`。
  - `{"type":"closeDenied","requestID":"<1..64B>","reason":"…"}`（`PTYCloseDeniedControlMessage`，S → C，P2-00 §2 条款 6）：宿主拒绝 `PTYFrameClose` 请求时下发的专用控制帧（要求已协商 `pty.closeRequest`），与写入 `control_denied` 及 `presence_update` 分离；客户端按 `requestID` 匹配并去重。见 `p2/pty.control.closeDenied.json`。
  - `{"type":"error","error":<APIError>}`（`PTYErrorControlMessage`，Q41）：除远端进程退出使用 `PTYFrameExit` 外，所有结束路径均发送此终态帧，包括首个 `session` 之前的失败。授权拒绝或撤权的原因和时间放在 `error.reason` / `error.detail`。对端 netd 的 QUIC 拒绝控制帧由 connsvc 转换为此错误帧。JSON 样例见 `q41/pty.error.json`。终态写入超过预算时直接关闭。缺少终态帧的 EOF 为连接错误。
  - 解码器先读 `"type"`，`session`、`route`、`replayBoundary`、`outputGeneration`、`outputSize`、`ackShellGeneration`、`closeDenied` 与 `error` 各有专用 payload，其余托管 PTY 控制消息按 `PTYControlPayload` 解码（仅 `presence_update` 在 `yourRole=="controller"` 时可带非空 `controlLease`）。
  - `resumeOffset` 由客户端自行累计（从 `replayFrom` 起算，偏移落在缓冲起点之前时取实际起点，每收到 1 字节真实 PTY 输出加 `1`）；`detach()` 发送 type 9 后返回累计值，服务端不回确认帧（§9 Q21）。
  - **`overflow_reset` 对累计值的影响**（3c 审查补充）：收到 `{"type":"overflow_reset","baseOffset":B,"recoveryBytes":R}` 时，累计值取 `max(累计值, B)`；随后 data 帧开头的 `R` 字节是合成的终端恢复序列，可能跨多帧，**不计入**累计值。Go 侧唯一实现为 `frame.OutputCursor`，Swift 客户端须按同一规则实现。Golden 见 `p1-03g/pty-overflow-reset.json`。
- 本机、OpenSSH、SSHCore 的会话均由 ptyhost 托管，断开或 detach 后按 §2 的寿命规则保留会话。新建可传 `pty.name` 与 `pty.labels`（最多 32 对，键 64 字节、值 256 字节，超限 invalidRequest）。续接回放后控制方触发一次重绘。见 `p2/ticket.pty.labels.request.json` 和 `p2/pty.control.session.replay.json`。
- `session` 和 `PTYSessionInfo` 的 `shellGeneration` 从 1 开始。每次 SSHCore 更换 shell 都加 1，即使当时没有附着方。在线附着方优先收到 `{"type":"shellReplaced","shellGeneration":2}`（仅表示当前可写代次变化，用于输入安全；输出段生产代次由带内 `outputGeneration` 标定）和新的 `route` 帧，保留画面和累计偏移，完成 Q40 处置后回发 `ackShellGeneration`。见 `p2/pty.control.shellReplaced.json`。
- SSE 状态为 `reconnecting` 或 `connecting` 时，客户端在本地排队并记录代次。仅当续接成功、会话 ID 和已知代次都匹配时才补发。换壳或代次未知时丢弃并提示（P1-00 Q40）。重连期间仍记录 resize，新 channel 使用最新尺寸。
- 宿主写入失败时只向输入方发送 `{"type":"inputDropped","bytes":7}`，告知未送达字节数，客户端报告 `.discarded(bytes:)`。短写只计未写入的尾部，连续失败的字节数可以合并。宿主不会重放这些输入。见 `p2/pty.control.inputDropped.json`。

```text
# type=0x08 (control), length=0x0000008f (143)
08 00 00 00 8f  {"type":"route","route":{"kind":"direct","engine":"sshcore","rttMs":12,"bypassTUN":true,"interface":"en0","observedAt":"2026-12-08T00:00:00Z"}}
```

- **续连语义（`pty.resume`）**：在 `POST /v1/conn/ticket` 的 `pty.resume` 中传入 `{"ptySessionId":"<id>","resumeOffset":<uint64>,"attachIntent":"observe"|"auto","controlLease"?:"<opaque>"}`，附着既有托管持久化 PTY 并从指定字节偏移增量补发缓冲输出。`attachIntent` 必填（缺字段或非法值报协议错误），`controlLease` 仅允许在 `attachIntent=="auto"` 时出现且非空。宿主仅在 `attachIntent=="auto"` 且 `controlLease` 与当前有效控制方租约（及已鉴权调用方）匹配时恢复 `controller`，控制权移交、主动释放、撤销或会话结束立即令旧租约失效；无法确认时一律以 `observer` 附着，绝不因 controller 空缺自动升权。`observe` 始终以 `observer` 附着。见 `ticket.pty.request.json` 与 `p2/ticket.pty.resume.observe.request.json`。远端会话包装策略（`persistentSessionMode`: `none|tmux|zellij|auto` 与 `persistentSessionName`）保留在 `ConnectionTarget` 中。

- **原生对端附着**（netd 之间的 PEER_PTY，不经 HTTP ticket 客户端）：`sessionId`、`clientInstanceId`、`attachMode` 必填；缺字段或无效字段得到 `ok=false, errorCode=invalidRequest`。仅 `create` 创建会话，`attach`、`observe`、`takeover` 只查找既有会话；查无会话得到 `errorCode=sessionNotFound`。即使偏移为 0，也要重挂并沿用 `clientInstanceId`；`controlLease` 仅允许随 `attachMode=="attach"` 携带（`create`/`observe`/`takeover` 携带为 `invalidRequest`）。已知当前角色为旁观者、角色未知或无有效 `controlLease` 时，流内重新附着与新 bridge 续接均必须显式携带 `attachMode="observe"`；宿主仅在 `attachMode=="attach"` 且 `controlLease` 有效匹配时恢复 `controller`，绝不因 controller 空缺自动升权。流内重新附着另携带可选字段 `ackedShellGeneration`（`uint64`，首次开流省略），表示该逻辑附着最近一次已由客户端确认的可写代次；仅允许在续接附着（`resumed`）且 `<= 宿主当前 shellGeneration` 时出现（否则宿主以 `errorCode=invalidRequest` / `ErrInvalidAckedShellGeneration` 拒绝），宿主据此初始化新附着的 `ackedShellGen` 而非默认取当前代次。授权拒绝另走 Q36 的 `denyReason`。协议样例见 `mesh/proto/testdata/peer-pty.attach.request.json` 与 `peer-pty.missing.response.json`。

### 3.5 `monitor` 流（双向行分隔文本协议）

参见 `mesh/connsvc/stream_monitor_lines.go`：

- **服务端 → 客户端**：每条消息为单行紧凑文本，以 LF（`\n`，`0x0A`）结尾，单行上限 **2 MiB**（`2097152` 字节；读取端剥离尾部 `\r\n`）。前缀固定为 4 字节 **`SM2\t`**（`0x53 0x4D 0x32 0x09`）。
- **客户端 → 服务端控制行**（单行上限 64 KiB，忽略首尾空白与大小写）：
  - `detail\n`：启动慢采集脚本 `slowScript`（仅转发 `SM2\t` 前缀行）。
  - `basic\n`：停止慢采集脚本 `slowScript`。
- 成功流从 route 开始。只有本机可生成 route、error 控制行，远端采集器及 peer 指标不得注入保留类型。
- **`route` 消息**：单行紧凑 JSON（禁止内嵌换行），流启动时先发一次，链路切换时再发：

```text
SM2\t{"kind":"route","route":{"kind":"lan","engine":"sshcore","rttMs":2,"bypassTUN":false,"observedAt":"2026-12-08T00:00:00Z"}}\n
```

- **终态 `error` 消息（Q41）**：异常结束前发送 `SM2\t{"kind":"error","error":<APIError>}\n`，也可以出现在首个 `route` 之前。正常 `close` 不发。JSON 样例见 `q41/monitor.error.json`。客户端未主动关闭且未收到终态时，将 EOF 视为连接错误。

> **解码顺序要求**：解码器去掉 `SM2\t` 前缀后，先按 `kind` 分流 `auth`、`route` 和 `error`，再校验指标帧的 `uptime`、`sequence`、`bootID` 等字段。

### 3.6 `sftp` 流（裸字节流）

升级 `101` 后直接双向透传 SSH `sftp` 子系统原始字节流，**不加任何 5 字节帧头、文本前缀或首帧 `route`**。路由信息仅通过 `POST /v1/conn/ticket` 响应中的 `plan` 以及 `GET /v1/conn/events` SSE 的 `route` 事件获取。

消费 ticket 前按 epoch 与 sessionId 登记等待。收到 SSE `connected` 才交付句柄。终态先到、完整快照缺席、epoch 变化、取消或超时均不激活。升级、事件补发与快照恢复均不重放 SFTP 操作。

SFTP 结束时先向 SSE 事件中心发布终态（`failed` 或 `closed`），再关闭 App fd（Q41）。客户端 EOF 后等待该会话的终态，无固定时限。SSE 重连后按游标补发或应用完整快照。快照中缺席该会话时报告连接错误。客户端主动 `close()` 立即唤醒本地读取。

---

## 4. SSE 事件流格式（裁定 9、11、13，§10 Q38、Q51）

- **端点**：`GET /v1/conn/events`
- **响应头**：`Content-Type: text/event-stream; charset=utf-8`、`Cache-Control: no-cache`
- **文本帧格式**（UTF-8，每条事件以空行 `\n\n` 结束，`data` 为单行紧凑 JSON）：

```text
id: <epoch>:<seq>
event: snapshot|route|state|snapshotEnd|daemonStatus|ptySession|ptySessionRemoved
data: <单行 UTF-8 JSON>

```

定向事件 `prompt`、`promptClosed`、`authResult` 省略 id 行，不改变公共游标。公共事件 `route`、`state` 必带 `sessionId`。

1. **`prompt`**（交互提示字段加 `flightId`、`attemptId`、`requestIds`，静默提示见 §12）：
   - `kind` ∈ `hostKeyUnknown | hostKeyChanged | password | passphrase | oneTimeCode | challenge | externalSign | credential`（`revoked` 不发 prompt，直接以 `hostKeyRevoked` 失败）。
   - `externalSign` 省略 `promptText`（解码时若出现 `promptText` 必须报错），改为携带结构化 `signRequest`（`{sessionIdentifier, user, service, algorithm, keyRef, fingerprint}`，6 字段均非空，`sessionIdentifier` 为 base64 编码的 SSH 会话标识），不含任何原始证书二进制字节；客户端在本地用自身持有的公钥或用户证书按 RFC 4252 §7 重建待签字节并完成硬件签名，通过 `POST /v1/conn/prompts/{id}` 提交 **base64 编码**的 `secret` 签名；Go 侧使用底层公钥对期望待签载荷做签名验签后再提交给 SSH。所有已发布 SSE 事件不可变。其他交互 `kind` 始终输出 `promptText` 且禁止携带 `signRequest`。
   - 交互默认等待超时 **120 s**（`DefaultPromptTimeout` → `ErrPromptTimedOut`）；会话关闭时其全部待答提示立即取消。
   - 私有提示仅投递给所选实例。每订阅者缓冲 **256** 条，缓冲满即断开慢订阅者。
   - `POST /v1/conn/prompts/{id}` 的 `reason` 仅允许 `""` 或 `"cancelled"`；重复回答返回 `409 Conflict`（`ErrPromptAlreadyAnswered`）。
2. **`promptClosed`**（`PromptClosedEvent`）：`{"promptId":"...","sessionId":"...","reason":"answered|timedOut|cancelled"}`（§8 Q3）。
3. **`route`**（`RouteEvent`）：`{"sessionId":"...","route":<RouteInfo>}`。链路切换时立即推送，并每 **10 s**（`RouteRTTRefreshInterval`）刷新推送一次 `rttMs`（取代已删除的 `/v1/ssh/rtt`）。
4. **`state`**（`StateEvent`）：`{"sessionId":"...","state":"connecting|connected|reconnecting|failed|closed","error"?:<APIError>,"attempt"?:int,"retryInSeconds"?:int,"exitCode"?:int}`。

5. **`daemonStatus`**（`DaemonStatusEvent`，Q51）：`{"revision":42}`。同一个 epoch 内，`revision` 是单调递增的 uint64。事件带有普通事件 ID，支持按游标补发。客户端收到事件或连接进入 `.up` 后读取一次守护进程状态。事件数据只含版本号。
   - **netd 自重启（P2-11 补丁 F.2、F.3）**：`GET /v1/status` 增加可选字段 `pendingRestart: {"reason":"binaryReplaced","liveSessions":N,"sessions":["<ptySessionId>",…]}`，其中 `sessions` 已排序，`liveSessions` 等于它的个数。
     - **出现时机**：
       - 进程开始时（等锁之前）记下自己可执行文件的 (dev, inode, size, mtime)，路径为 `os.Executable()` 解析符号链接之后的结果。之后每 5 秒检查一次。
       - 同一个新取值在连续两次检查中相同，并且文件是可执行的普通文件，才视为程序被替换。文件消失后又出现一个新文件、只改 mtime 的 touch，都算替换。
       - 替换后，如果 `ptyhost` 里还有 PTY 会话（含保留中的退出记录），字段出现。旧客户端忽略此字段。
     - **重启过程**：
       - 会话数变化会推送 `daemonStatus`，客户端据此重读状态。启动失败或授权失效释放预约时，也算会话数变化。
       - 最后一个会话或启动结束时（由事件触发，不轮询），`SealIfSessionsAre(nil)` 原子地封住新建入口，netd 执行 Close（最后释放锁）并以退出码 **76** 退出。没有会话时，检测到替换后立即这样退出。
       - launchd，或随 App 模式下的 App，随即拉起新程序。
     - **`POST /v1/restart`**（仅本机控制监听器）：即「立即重启」，请求体为 `{"confirmedSessions":[…]}`。
       - netd 一步完成判断：没有启动中的会话，且当前会话集合正好等于确认集合，才封住新建入口。
       - 相等：返回 200 `{"ok":true}`，随后执行 Close 并以 76 退出。
       - 不相等：返回 **409** `{"error":"…","code":"sessionsChanged"}`，不可重试，不做任何动作。
       - 方法不对返回 405，请求体不合法返回 400。
     - **其他退出码**：
       - 等锁超时以 **75** 退出。等锁时长由 `--lock-wait` 指定，默认 10 秒；`forever` 不超时。
       - 带 `--exit-with-parent` 启动时，stdin 读到 EOF 就正常退出（0）。这是唯一的父进程生命周期机制，`--watch-ppid` 已删除。

6. **`ptySession`** 发送完整的 `PTYSessionInfo`，以持久的 `ptySessionId` 标识本机托管会话。创建、改名、附着变化和退出时更新。已退出记录带 `exitCode`，保留 5 分钟。
7. **`ptySessionRemoved`** 发送 `{"ptySessionId":"…"}`。显式结束、共享过期或撤销、退出记录回收后从列表和快照删除。

恢复须核验原身份。缺少供材实例时释放半成品，返回 `authRequired(credentialsRequired)`，不得循环拨号。

PTY、exec 和 monitor 只用流内终态解释结束原因。SSE `state` 继续供会话观察者使用。SFTP 按 §3.6 从 SSE 获取终态。

**补发与快照**
- 每次 netd 启动生成随机且不透明的 `epoch`。cbridge 以进程级连接服务的生命周期为准。公共实时事件的 `seq` 从 1 开始单调递增。
- 请求的 `Last-Event-ID` 同时命中本次 `epoch` 和最近 **256** 条事件的环形缓冲时，从游标之后逐条补发，再转入实时流。首次连接、过期、无效或其他 epoch 的游标都触发快照。
- 快照依次发送 `snapshot`、快照条目、`snapshotEnd`。条目包括当前会话最近的 `route`、`state` 和仍在列表中的本机 `ptySession`。所有条目按事件原顺序发送。边界的 payload 均为 `{"epoch":"…"}`。`snapshot` 与快照内的条目使用 `<epoch>:0`，中途断开后用该游标重连会重取整份快照。`snapshotEnd` 的 `seq` 为快照捕获时的最新序号，无事件时为 0。完成快照后的实时事件从更高序号开始。
- 客户端在 `snapshot` 后暂存条目，收到 `snapshotEnd` 时整体替换公共会话状态，清除快照中缺席的条目，并采用新游标。epoch 变化时丢弃旧游标。快照未结束就断开时，丢弃这次暂存的数据；客户端可以用 `<epoch>:0` 请求完整快照。

**完整 SSE 文本帧示例**（边界见 `q38/events.{snapshot,snapshotEnd}.json`，Q36 的 `failed` 见 `q36/events.state.failed.json`）

```text
id: airtty-example-epoch:0
event: snapshot
data: {"epoch":"airtty-example-epoch"}

id: airtty-example-epoch:0
event: route
data: {"sessionId":"session-example","route":{"kind":"meshDirect","engine":"sshcore","rttMs":18,"bypassTUN":true,"interface":"en0","peerService":"hostSSH","observedAt":"2026-12-08T00:00:00Z"}}

id: airtty-example-epoch:0
event: state
data: {"sessionId":"session-example","state":"connected"}

id: airtty-example-epoch:42
event: snapshotEnd
data: {"epoch":"airtty-example-epoch"}

id: airtty-example-epoch:43
event: state
data: {"sessionId":"session-example","state":"failed","error":{"code":"policyDenied","message":"peer stream denied: revoked","retryable":false,"stage":"route","reason":"revoked","detail":{"revokedAt":"2026-12-09T14:30:00Z"}}}

```

---

## 5. 信任与生命周期 Wire 补充（裁定 12、13、14）

- **主机信任（`TrustStore` / `/v1/conn/trust`）**：
  - `Check(host, port, key) (TrustResult, error)` 返回 `known | unknown | changed | revoked`，完整保留 OpenSSH 的 CA（`@cert-authority`）、`@revoked` 与哈希主机名语义。
  - `TrustEntry` 字段：`host`、`port`、`algorithm`、`fingerprintSHA256`、`publicKey`（OpenSSH `authorized_keys` 文本编码）、`source`（`"app" | "user"`）、`addedAt`（RFC3339）。
  - 信任记录使用现行 OpenSSH known_hosts 格式。已有开发设备的旧 `known_hosts.json` 指纹及临时别名不会导入；需要时重新确认指纹。
  - `source = "user"` 来自 `~/.ssh/known_hosts`，**只读**，不得经 `DELETE /v1/conn/trust` 或 `Reset` 删除（返回 `ErrTrustReadOnly`）。
  - `POST /v1/conn/trust` 请求体为 `{host, port, publicKey, replace}`：若当前记录为 `changed` 且 `replace = false`，必须返回错误（`ErrTrustHostChanged`）；UI 仅在用户二次确认后才发送 `replace = true`。
- **重连策略与环境事件（`Lifecycle`）**：
  - Wire JSON（`reconnect-policy.json`）：`{"backoffSeconds":[1,2,4,8,16],"stableResetSeconds":30}`（整数秒；Go 侧通过 `BackoffDurations()` / `StableResetDuration()` 转换为 `time.Duration`）。
  - 错误分类（`ErrorClass`）：`transient` 按退避重试；**`auth` 与 `hostIdentity` 绝不自动重试**。
  - 环境事件（`POST /v1/conn/environment`）：`sleep` 暂停保活、`wake` 立即探活、`networkChanged` 通知网络切换并重评估链路。
- **OpenSSH 平台能力（裁定 14）**：
  - `Planner` 注入 `SSHConfigResolver`（macOS 调用 `ssh -G`，iOS / MAS 为 `nil`）与 `PlatformCaps{openSSH: bool}`。
  - Q28 将 `ProxyCommand` 交给支持该能力的平台上的 sshcore 原生运行。系统 OpenSSH 回退触发条件为未进入 agent 的 FIDO2/`sk-*` 密钥、GSSAPI、PKCS#11 或非托管 ProxyJump。平台禁用 OpenSSH 时，遇到回退条件或 `ProxyCommand` 返回 `opensshUnsupported`。

---

## 6. Golden 契约文件约定与清单（裁定 15）

基础 golden 存放于 `mesh/conn/testdata/contract/*.json`，由 Go 与 Swift 契约测试共同校验。Q36、Q38、Q41 和 3g PTY 控制帧的新增 fixture 存放在对应子目录，Swift 消费端在 P1-05 接入。

### 6.1 特殊占位与快照约定

1. **`null` 占位（共 9 份）**：真实 HTTP 传输**绝不发送**字面量 `null`！
   - **无请求体**（5 份）：`events.request.json`、`trust.get.request.json`、`preferences.get.request.json`、`sessions.close.request.json`、`agents.request.json`。
   - **`HTTP 204 No Content` 空响应体**（4 份）：`prompts.response.json`、`trust.post.response.json`、`trust.delete.response.json`、`environment.response.json`。
2. **URL 路径 / Query 参数快照（共 2 份）**：真实 HTTP **无请求体**，JSON 仅作契约测试的参数名与类型快照。
   - `stream.request.json`：`kind` 在路径（`/v1/conn/stream/{kind}`），`ticket` 在 query（`?ticket=`）。
   - `forwards.status.request.json`：`serverId` 在 query（`?serverId=`）。
3. **SSE 与流帧 payload（共 6 份）**：`stream.exec.route.json`、`stream.pty.route.json`、`stream.monitor.route.json`、`events.prompt.json`、`events.route.json`、`events.state.json` **仅覆盖 JSON payload**，不包含 SSE `id:` / `event:` / `data:` 前缀、5 字节二进制帧头或 `SM2\t` 前缀与尾部 `\n`。

### 6.2 全部 53 份 Golden 文件名

| 分类 | 数量 | 文件名 |
| --- | --- | --- |
| 规划与票据 | 7 | `plan.request.json`, `plan.response.json`, `ticket.pty.request.json`, `ticket.exec.request.json`, `ticket.monitor.request.json`, `ticket.sftp.request.json`, `ticket.response.json` |
| 流升级与流内路由 | 4 | `stream.request.json`, `stream.exec.route.json`, `stream.pty.route.json`, `stream.monitor.route.json` |
| SSE 事件与提示 | 6 | `events.request.json`, `events.prompt.json`, `events.route.json`, `events.state.json`, `prompts.request.json`, `prompts.response.json` |
| 信任管理 | 6 | `trust.get.request.json`, `trust.get.response.json`, `trust.post.request.json`, `trust.post.response.json`, `trust.delete.request.json`, `trust.delete.response.json` |
| 环境与偏好 | 6 | `environment.request.json`, `environment.response.json`, `preferences.get.request.json`, `preferences.get.response.json`, `preferences.put.request.json`, `preferences.put.response.json` |
| 端口转发与会话 | 6 | `forwards.status.request.json`, `forwards.status.response.json`, `forwards.sync.request.json`, `forwards.sync.response.json`, `sessions.close.request.json`, `sessions.close.response.json` |
| 迁移辅助路由 | 10 | `test.request.json`, `test.response.json`, `keygen.request.json`, `keygen.response.json`, `deploy-key.request.json`, `deploy-key.response.json`, `cwd.request.json`, `cwd.response.json`, `agents.request.json`, `agents.response.json` |
| 通用错误与策略 | 2 | `error.response.json`, `reconnect-policy.json` |
| 路由观测样例 | 6 | `route-info.local.json`, `route-info.direct.json`, `route-info.lan.json`, `route-info.meshDirect.json`, `route-info.meshRelay.json`, `route-info.jump.json` |

Q49 更新了 `trust.delete.request.json` 的 JSON 请求体。维护响应增补 `test.openssh.response.json`、`test.mesh.response.json`、`deploy-key.mesh.response.json`、`forwards.sync.openssh.response.json` 和 `forwards.sync.mesh.response.json`。探测报告的可选 `route` 记录观测到的路由。转发状态查询仍按 `serverId` 使用最近一次同步的目标。

## §8 增补（2026-12-08）

| 方法 | 路径 | 请求 | 响应 |
| --- | --- | --- | --- |
| POST | `/v1/conn/sessions/{sessionId}/reconnect` | 无（`null`） | 204（`null`） |
| POST | `/v1/conn/servers/{serverId}/evict` | 无（`null`） | `EvictResponse` |
| POST | `/v1/conn/servers/{serverId}/retire` | `RetireRequest`（当前 `ConnectionTarget` 的所有字段和同层必填正整数 `publishSeq`，无材料，记录 ID 与路径一致，含目标和跳板的 `credentialRevision`） | 204（`null`） |
| POST | `/v1/conn/cwd` | `{sessionId}`（非凭据路由；出现 `credentials` 返 `400 credentialsNotAllowed`；仅复用已活会话传输，零隐式拨号/认证） | `{ok, sessionId, cwd, error}` |

- SSE 新事件 `promptClosed`：`{promptId, sessionId, reason: answered|timedOut|cancelled}`。
- `state` 事件可带 `attempt`、`retryInSeconds`（reconnecting）与 `exitCode`（closed）。
- `error.code` 取值见 `ErrorCode` 常量；可带 `stage`。
- ticket、test、deploy-key、forwards/sync 可带 `interactive:false`。
- `Engine=netd` + `PeerService=peer`：对端 netd 原生服务，Dialer 返回 `ErrNotDialable`。
- App 按记录持久化单调递增的发布序号 `publishSeq`（uint64），快照和对应的 retire 请求使用同一个序号。序号不参与认证身份或连接复用键计算。netd 按账号作用域、账号代次和记录 ID 在退役锁内比较并更新最大序号。小于或等于已见最大值的有效请求返回 204，不改变连接状态。缺少序号或值为 0 返回 `invalidRequest`。
- 配置发布后调用 retire。netd 按当前规划和声明，在本账号代次的所有复用域中退役该记录作为目标或跳板时的旧键。已有业务继续，旧传输不再接受新借用，最后一个引用释放时立即回收。请求不触发认证。
- golden 共 78 份，含 `servers.retire.request.json` 与 `servers.retire.response.json`。

## §9 增补（2026-12-08）

- **Q21**：PTY 控制帧（type 8）在首个 `route` 帧前发送一次 `PTYSessionControlMessage`（`{"type":"session","ptySessionId"?:string,"resumed":bool,"replayFrom":uint64,"replayUntil":uint64,"shellGeneration":uint64,"control":<PTYControlState>,"accessScope"?:"owner|guest"}`，golden：`pty-session-control.json`）；`resumeOffset` 由客户端按收到的真实 PTY 字节累计。
- **Q22**：托管 PTY 续接时，同一 netd 代次内已终止的会话返回 `sessionTerminated`，重启后丢失的会话返回 `sessionNotFound`。两者均为不可重试错误（`retryable: false`）。仅后者允许客户端自动新建 shell。目标或引擎不匹配返回 `invalidRequest`，不得自动新建。
- **Q23**：`GET /v1/conn/agents` 无请求体、无 `target` 参数。
- **Q26**：增删 `mesh/conn/testdata/contract/*.json` 须在同一提交中同步更新 Swift `ConnectionContractTestHelpers.swift` 注册表与计数。

## §10 连接复用

同账号、账号代次及复用域内按服务器记录或快速连接动作、引擎、有效路由策略和有序端点声明合并拨号。PTY、exec、监控、SFTP 和转发各自打开 SSH channel。ticket 绑定业务所有者。作用域作废时禁止再消费旧票、提交传输或发布新业务资源。恢复须证明原身份。

SSH TCP socket 启用 `TCP_NODELAY`。Darwin 和 Linux 设置 `TCP_NOTSENT_LOWAT` 为 16 KiB，Darwin 同时设置 `SO_NET_SERVICE_TYPE` 为 `NET_SERVICE_TYPE_RD`。DSCP 保持系统默认。选项只作用于当前 socket。

大数据一律走 SFTP。Agent 和 Bot 的文件读写也通过 SFTP。exec 的 stdout 与 stderr 合计上限为 256 KiB。

## §11 SSH 引擎选择（P1-00 §10 Q48）

`ConnectionTarget.engine` 接受 `auto`、`sshcore`、`openssh`。字段缺省或为 `""` 时按 `auto` 处理。未知值和非字符串得到 HTTP 400 `invalidRequest`。显式选择的引擎失败后直接返回错误。

- `auto` 根据本地配置选择。未托管的 ProxyJump、agent 中没有对应密钥的 FIDO2、GSSAPI、PKCS#11 依次记为 `proxyJump`、`fido2`、`gssapi`、`pkcs11`。每种原因最多出现一次。需要 OpenSSH 且平台不支持时返回 `opensshUnsupported`，原因追加 `platformUnsupported`。
- 强制 `sshcore` 遇到这些 OpenSSH 功能要求时返回 `opensshRequired`，附功能原因。强制 `openssh` 在平台支持时选择 OpenSSH，在平台不支持时返回 `opensshUnsupported`，原因是 `platformUnsupported`。
- 原生 Mesh 对端（`peerService=peer`）只接受 `auto`，结果使用 `netd`。显式选 SSH 引擎返回 `invalidRequest`，原因是 `meshPeer`。`hostSSH` 的监控及 SFTP 原生分流继续用于 `auto`。
- 引擎选择错误为 HTTP 400，`retryable=false`，`detail` 是原因码数组。Q36 授权错误的 `detail` 仍携带时间对象。Go 和 Swift 将未知的引擎原因码视为协议错误。

| 方法 | 路径 | 请求 | 响应 | Golden |
| --- | --- | --- | --- | --- |
| POST | `/v1/conn/engine-options` | `{target}` | `{auto: {engine, reasons}, sshcore: {available, reasons}, openssh: {available, reasons}}` | `q48/engine-options.{request,response}.json` |

三个 `reasons` 字段始终是数组。查询根据主机配置计算三个选项，显式的 `target.engine` 只参与输入校验。需要 OpenSSH 但平台不支持时，`auto.engine` 仍是 `openssh` 并附 `platformUnsupported`，`openssh.available` 为 false。本机 PTY 省略 `auto.engine`。

查询仅使用本地配置、平台能力和用于 FIDO2 的本地 Unix agent 公钥清单。它不调用路由发现、DNS 或 SSH 拨号。对显式别名，`ssh -G` 读取静态配置快照，关闭主机名规范化和 CNAME 解析。含 `Match exec` 或动态 `Include` 的配置无法离线求值，查询返回 `invalidRequest`。

`POST /v1/conn/test` 返回原探测字段加实际使用的 `engine` 和必填的 `engineReasons` 数组。规划阶段即发现路由不可用时仍返回诊断报告，且省略 `engine`。引擎选择错误使用上述 HTTP 错误契约。样例见 `test.response.json` 与 `q48/error.*.json`。

## §12 按需取材

- 本机 `ticket`、`test`、`deploy-key` 和 `forwards/sync` 只提交目标、业务参数及关联标识。请求头 `AirTTY-Instance` 标识调用实例，`requestId` 关联该实例仍在进行的请求，`quickConnectActionId` 限定快速连接动作。业务 JSON 禁止 `credentials`。SSH 目标与每跳提交 `credentialRevision`（规范 v4 UUID）；证书指纹为完整 SSH 证书 blob 的 SHA256、标准 base64 无填充，前缀 `SHA256:`。
- 使用 `GET /v1/conn/events?provider=1` 和实例头登记。断流即注销。优先选择发起者，供材前可重选同一拨号中仍在场的合格参与者。使用实例专属材料后不得换源。没有实例可接收新提示时立即失败；已投递且无替代者的提示只允许原实例在原期限内重连补收。所有提示均不进公共历史和快照。
- 静默提示示例见 `p2-09/events.prompt.credential.json`。实例核对活动请求、账号、记录、完整父链、端点、修订和材料种类。静默最多 5 秒，交互最多 120 秒，均受本轮余时限制，多跳不重置。
- 向 `POST /v1/conn/prompts/{id}` 提交 `result`，取值为 `available`、`missing`、`stale`、`cancelled`、`unavailable`。仅 `available` 附与 `need` 同名的材料字段 `password`、`privateKey`、`passphrase`、`certificatePEM` 或 `externalKeyCertificates`。外部签名仍用 `externalSign`。实例不匹配返回 403。密码示例见 `p2-09/prompts.credential.available.request.json`，其余四种见 `p2-09/prompts.credential.available.<need>.request.json`。`externalKeyCertificates` 为按密钥引用索引的证书字符串映射。
- 仅成功的新认证定向发送 `authResult`，按端点与实际使用的候选提示确认密码，见 `p2-09/events.authResult.json`。回答提示仅代表已提交。复用、恢复和不可证明的 OpenSSH 认证不产生确认。
