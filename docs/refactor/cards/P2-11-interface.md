# P2-11-interface · 连接层契约增量：协议版本握手与凭据拆分（Claude）

> **2026-12-16：P2-09 授权协议部分（B.12、B.13 授权借用、B.18–B.21 的 Offer/Handle/AuthGrant/authOutcome/409/授权退役）已被 [`P2-09-pull-contract.md`](P2-09-pull-contract.md) 取代。冲突时以其为准。**


> 状态：**已冻结（用户 2026-12-12 确认）**。来源：Codex 卡片审阅（`dispatch/cards-review-p2-next-codex.last.md` 第三、四、六节）与用户 2026-12-12 裁定（版本不兼容用独立的「需要升级」错误，不与权限不足混用；Keychain 凭据由平台提供，后台重连走现有认证提示，netd 不缓存原始材料）。
> 本文是 P2-11、P2-09 两张执行卡的唯一接口依据；执行方不得自行新增 wire 格式、兼容分支或第二套比较器。冻结后对 `mesh/conn/WIRE.md`、P1-00 的修改由执行卡按本文落实。
> 前提：**没有已发行用户**（PLAN 已锁定）。因此旧版本一律明确报「需要升级」，不保留按字段猜版本的兼容分支。

---

## A · 控制面协议版本与能力握手（P2-11 实现）

### A.1 一套握手，复用现有算法
- 类型与算法只有一份：`mesh/proto/agent_protocol.go` 的 `ProtocolHandshake`、`Validate`、`EvaluateCompat`、`EvaluateHandshake`、`CompatResult`。**禁止**新增第二个版本比较器。Swift 端照同一规则实现一份（Swift 不能调 Go），由同一批 golden 验证两边结果相同。
- 版本常量分开：新增 `proto.ControlProtocolVersion = "1.0"`、`proto.ControlMinProtocolVersion = "1.0"`，表示 **netd 控制面**协议。`AgentProtocolVersion` / `ClientMinProtocolVersion` 继续只表示 Agent 事件格式，二者不得混用。`DefaultProtocolHandshake` 保留原语义（Agent）；控制面另有 `ControlProtocolHandshake(clientKind, clientVersion string, capabilities ...string)`。
- `ClientKind` 取值：`macos`、`ios`、`cli`、`netd`（对端）；`ClientVersion` 为构建版本，只用于诊断与升级提示，不参与兼容判定。

### A.2 什么是「控制面」，谁必须握手
| 入口 | 处理 |
| --- | --- |
| netd 控制 socket 上 `controlTokenMiddleware` 之后的**全部**路由（`/v1/conn/*`、`/v1/agent/*`、`/v1/status` 等 mesh 路由、工作区与编排路由） | 服务端一个中间件统一校验版本头（与控制令牌中间件相邻，不在各 handler 里各查一份） |
| cbridge `SMConn_Connect` 承载的 connsvc handler（`mesh/mobile/runtime.go`） | 同一个 connsvc 中间件自动覆盖。同一二进制内不会版本错位，但仍走同一路径，保证测试的是同一份代码 |
| OpenSSH 内部 `internal/askpass`、`internal/dial` | **不在范围**：保持现有 helper 令牌认证边界，不要求版本头，不下发普通控制令牌 |
| cbridge 进程内 `meshControl`（`mesh/mobile/mesh_client.go`） | **不在范围**：进程内函数调用，同一二进制；且它本就禁止访问 `/v1/conn/*` |
| 客户端：`AirTTYConnectionHTTP`（`ConnectionClient`）、`SSHMonSSHMac/MeshIPC/MeshIPCClient`（含 `+AgentBroker` 等全部扩展）、CLI `mesh/cmd/airtty` 的控制请求构造 | 都必须握手并在每个请求带版本头。CLI 现有两处请求构造（`main.go` term list 一处、`doControlJSONRequest` 一处）合并为一个，删除另一个 |
| Windows 客户端（PW-01 暂停） | 不改。它将收到 `upgradeRequired(target: app)`，记入 PW-01 |

### A.3 线上格式
- **握手路由**：`GET /v1/conn/hello`。由 connsvc 提供（netd 与 cbridge 都有）；描述**整个控制面**，netd 通过 hook 把 Agent 侧能力并入同一张能力表。没有第二个 hello。
- **请求头**：每个控制面请求（JSON、SSE、101 升级，包括 hello 本身）带 `AirTTY-Protocol: <major.minor>`；可选 `AirTTY-Client: <clientKind>/<clientVersion>`（只进诊断）。
- **响应头**：控制面每个响应带 `AirTTY-Instance: <id>`。`id` **就是**现有 SSE epoch（`AirTTY-Event-Epoch` 的值，P1 Q45），不另造实例号。
- **hello 响应**（200）：
  ```json
  {"protocol": {"protocolVersion":"1.0","minProtocolVersion":"1.0","clientKind":"netd","clientVersion":"<build>","capabilities":["pty.hosted", "..."]},
   "instanceId": "<epoch>"}
  ```
- **服务端判定**（中间件）：
  - 缺少 `AirTTY-Protocol` → `upgradeRequired`，`target: app`（旧 App 或未迁移客户端）。
  - 值不能解析为 `major.minor[.patch]` → `invalidRequest`，`reason: malformedProtocolHeader`（是缺陷，不是旧版本）。
  - 以 `{protocolVersion: 头中版本, minProtocolVersion: 服务端最低版本}` 作为远端握手调用 `EvaluateHandshake(服务端, 远端)`。`Compatible` / `Degraded` 放行；`UpgradeRequired` 时，客户端版本低于服务端当前版本 → `target: app`，否则 → `target: localNetd`。「高于 / 低于」用 proto 中现有的 `compareProtoVersion`（导出为 `CompareProtocolVersions`），不另写比较。
- **客户端判定**：拿到 hello 后 `EvaluateHandshake(本地, 远端)`；远端版本低于本地最低版本或主版本不同 → `upgradeRequired(target: localNetd)`。hello 返回 404（旧 netd 没有此路由）→ 同样 `upgradeRequired(target: localNetd)`。

### A.4 新冻结错误码 `upgradeRequired`
- wire 拼写 `upgradeRequired`；HTTP **412 Precondition Failed**；`retryable = false`；`stage` 取 `channel`（本机）或 `peer`（对端）。
- `APIError` 新增可选字段 `upgrade`：
  ```json
  {"code":"upgradeRequired","message":"…","retryable":false,"stage":"channel",
   "upgrade":{"target":"app|localNetd|peerNetd","requiredVersion":"1.0","missingCapabilities":["pty.replayUntil"]}}
  ```
  `upgrade` 只在 `upgradeRequired` 时出现，其他错误码出现即协议错误。
- `policyDenied` **只**表示授权拒绝；能力缺失、版本不符一律 `upgradeRequired`，不得映射成 `policyDenied`。
- 同步修改：Go `conn.ErrorCode` 冻结集合、`Valid`、`Retryable`、`errorStatus`；Swift `AirTTYConnectionErrorCode` 与解码；`ConnectionInvariantTests` 的错误码数量与重试分类断言；`WIRE.md` 错误表。
- 对端流：`proto.StreamOpenErrorCode` 增加 `upgradeRequired`（含同样的 `upgrade` 负载），由 connsvc 转成上面的 `APIError`，`target: peerNetd` 或 `localNetd`（取决于哪一边过旧）。

### A.5 能力表
能力名字符串冻结，登记在 `WIRE.md` 一张表里；每张改协议的卡都要在此登记新能力。

| 能力 | 管什么 | 必需 / 可选 | 缺失时 |
| --- | --- | --- | --- |
| `pty.hosted` | netd 托管全部 PTY（P2-01） | 必需（控制面 1.0 基线） | upgradeRequired |
| `pty.sessions` | `/v1/conn/pty-sessions` 列表、改名、结束 | 必需（1.0 基线） | upgradeRequired |
| `pty.shellGeneration` | `session` 与 `shellReplaced` 帧必带代次 | 必需（1.0 基线） | upgradeRequired |
| `pty.inputDropped` | 宿主写入失败的 `inputDropped` 控制帧 | 必需（1.0 基线） | upgradeRequired |
| `pty.replayFrom` | `session` 帧必带 `replayFrom` | 必需（1.0 基线） | upgradeRequired |
| `events.ptySession` | SSE `ptySession` 事件 | 必需（1.0 基线） | upgradeRequired |
| `pty.replayUntil` | 回放终点（定义见 P2-00 终端契约增量，由 P2-02b-1a 实现） | 必需；**2b-1a 合入时登记** | upgradeRequired |
| `conn.credentialSplit` | 凭据拆分（本文 B 部分，由 P2-09 实现） | 必需；**P2-09 合入时登记** | upgradeRequired，且客户端**不发送任何原始凭据** |

- 规则：影响**输入安全**（会不会把输入写进错误的 shell）或**偏移正确性**的能力只能是必需，**永不静默降级**。
- 当前没有可选能力。将来新增可选能力时，必须在本表写明降级行为并配 golden；未写明降级的能力一律按必需处理。
- 握手协商成功后，客户端**按能力**决定行为：例如已协商 `pty.shellGeneration` 时，`session` 帧缺 `shellGeneration` 是**协议错误**，不再 `?? 0`；`WIRE.md:157` 一句「Swift 兼容旧版 P1 的 session 帧」删除。
- 声明了某能力却缺对应必填字段 → 协议错误；未声明某能力却出现对应字段 → 不得因字段出现而启用该行为（按协议错误处理）。

### A.6 客户端握手状态机（Swift 一份，`SSHMonCore`，`ConnectionClient` 与 `MeshIPCClient` 各持一个实例；CLI 是一次性进程，每次运行握手一次）
```
unnegotiated ──ensure()──▶ negotiating ──hello ok──▶ compatible | degraded
                                   │                      │
                                   ├─ 404 / 版本不符 ─────▶ upgradeRequired（发布状态，不重试）
                                   └─ socket 不可用 ──────▶ unreachable（复用现有 SSE 恢复）
compatible/degraded ──响应头 AirTTY-Instance 变化 或 SSE epoch 变化──▶ unnegotiated
```
- 所有请求（含 `ConnectionEventStore` 初始化即启动的首个 SSE、并发业务请求、101 升级）在发出前 `await ensure()`；**并发调用共享同一次协商**（单个进行中的任务），hello 请求本身不调用 `ensure()`（不递归）。
- `unreachable`：不新增重连循环。`ensure()` 抛 `daemonUnavailable`，由现有 Q44/Q46（SSE 恢复、attachment 等 `.up`）处理；下一次 `ensure()` 重新协商。
- `upgradeRequired`：作为可观察状态发布（`ConnectionClient.protocolState`），所有请求立即以同一错误失败，**不得**转成 `daemonUnavailable`，不进入任何重试。只出状态与文案键（`connection.upgrade.app` / `.localNetd` / `.peerNetd`），界面在 P2-07/P5 落。
- **退出 `upgradeRequired`**（P2-11 审查后补，2026-12-13）：`target: localNetd` 时，后台服务升级后必须能不重启 App 就恢复。`ConnectionClient` 与 `MeshIPCClient` 提供 `renegotiate()`：把状态从 `upgradeRequired(localNetd)` 置回 `unnegotiated` 并发起**一次** hello；只由平台显式调用（用户点「重试」、App 回到前台），**不自动循环、不定时**。`target: app` 时 `renegotiate()` 直接返回原错误、不发请求（只能升级 App）。对端的 `peerNetd` 错误只影响该次操作，不进入此状态。平台接线在 P2-07。
- 实例变化：任一响应的 `AirTTY-Instance` 与协商时不同，或 SSE 连上后 epoch 不同 → 旧能力集立即作废，回到 `unnegotiated`，重新协商成功前不得使用旧能力。
- 旧 App（未迁移、不带版本头）对新 netd：得到 `upgradeRequired`，**不要求**旧 App 能显示新文案（它会按未知错误码处理）；验收只验证服务端行为。

### A.7 对端（netd ↔ netd）
- 新增流类型 `PEER_HELLO`：在现有对端身份与授权校验（`inbound_streams.go` 的分派前）之后处理，**无任何业务副作用**；响应为 `StreamOpenResponse{OK:true}` 后跟一行 JSON：对端的 `ProtocolHandshake` 与 `instanceId`。
- 旧对端不认识 `PEER_HELLO`，按现有 `default` 分支回 `OK:false, "unsupported stream kind"` 且无副作用 → 本端判定 `upgradeRequired(target: peerNetd)`。
- **副作用之前确认能力**：本端在打开 `PEER_PTY`（创建、附着、接管）与 `PEER_PTY_CTRL`（列表、改名、结束、控制权）之前，必须持有该对端**当前连接**上已验证的能力集；`PEER_PTY` 需要 `pty.hosted`、`pty.shellGeneration`、`pty.inputDropped`、`pty.replayFrom`（2b-1a 后加 `pty.replayUntil`），`PEER_PTY_CTRL` 需要 `pty.sessions`。
- 能力缓存按「对端 nodeID + 对端 instanceId」保存；对端连接替换、重新建立、`stream_pty_peer.go` 中流内重新附着（`resumePeerPTY`）前都要确认缓存仍对应当前连接，否则先重新 `PEER_HELLO`。**不得**把本机 netd 的能力当作对端能力。
- 入站方向：`PEER_PTY`、`PEER_PTY_CTRL`、`PEER_HELLO` 的 `StreamOpenRequest` 新增 `controlProtocol` 字段（调用方版本）。入站 netd 在 `validateInboundPTYOpen` 阶段（`openInboundPTY` 之前）校验；缺失或过旧 → `StreamOpenErrorCode: upgradeRequired`，**不创建、不修改任何会话**。
- 测试要证明：旧对端会忽略未知 JSON 字段（`frame/jsonline.go` 普通解码），所以新调用方必须先 `PEER_HELLO`，不能只靠在 `StreamOpenRequest` 里附带握手字段。

### A.8 golden 与登记
新增目录 `mesh/conn/testdata/contract/p2-11/`：
- `hello.response.json`；`hello.response.degraded.json`（次版本不同）；
- `error.upgradeRequired.app.json`、`.localNetd.json`、`.peerNetd.json`（含 `missingCapabilities`）；
- `error.invalidRequest.malformedProtocolHeader.json`；
- `peer.hello.request.json`、`peer.hello.response.json`、`peer.open.upgradeRequired.json`；
- `compat-matrix.json`：版本对 → `CompatResult` 的表（同版本、次版本不同、主版本不同、双方最低版本冲突、非法版本串），Go 与 Swift 都逐行断言。

必须同步的登记与计数（不得靠删数量断言或放宽未知字段检查过测试）：`mesh/conn/contract_test.go` 根目录计数与新目录完整性校验；`ConnectionGoldenRoundTripTests` 总数与分类计数；`ConnectionContractTestHelpers` 类型注册表；`ConnectionSocketScript` 支持可配置 hello 响应（默认返回当前版本），并保留显式的「旧 netd：hello 404」脚本。

---

## B · 凭据拆分与生命周期（P2-09 实现）

### B.1 三类数据
| 类型 | 内容 | 能否返回 / 记录 / 长期持有 |
| --- | --- | --- |
| `ConnectionTarget`（Go `conn.ConnectionTarget`，Swift `AirTTYConnectionTarget`） | `serverId`、`local`、`host`、`port`、`username`、`sshConfigAlias`、`engine`、`authMethod`、`privateKeyPath`、`identityFiles`、`certificatePath`、`identityAgent`、`externalKeys[]{keyRef, publicKey}`、`inlineIdentity`（见 B.5）、`timeoutSeconds`、`bypassOverride`、`peerNodeId`、`peerService`、`jumpChain[]ConnectionHop`、`preferredLocale`、`persistentSession*` | 可以。每一跳 `ConnectionHop` 只含同类无敏感字段，**必须有非空 `id`**；不得复用含凭据字段的 `sshcore.JumpConfig` |
| `DialCredentials`（Go `conn.DialCredentials`，Swift `AirTTYDialCredentials`） | 按「目标」与「跳 id」分组：`password`、`privateKeyPEM`、`passphrase`、`certificatePEM`、`externalKeyCertificates{keyRef: cert}` | **只能**出现在需要认证的请求体里；Go 侧类型的 `MarshalJSON` 返回错误（防止误序列化）；不进入任何响应、事件、诊断、日志、长期对象 |
| `RoutePlan` | `target: ConnectionTarget`、候选、原因、引擎理由 | 可以 |

- 证书内容（`certificatePEM` 与外部密钥的 `certificate`）属于 `DialCredentials`：平台可能从书签读出 netd 读不到的证书，必须随认证传递，但不得回显。路径类字段（`certificatePath`）留在目标里。
- `sshcore.ConnectionRequest` 仍是 sshcore 的**认证输入**（含材料），但只在拨号入口由 `ConnectionTarget + DialCredentials + 规划结果` 临时组装、用完即弃，**不得**被任何长期对象持有。

### B.2 合法的敏感交付（白名单，只有两项）
1. `POST /v1/conn/keygen`：向**发起请求者**返回新生成的私钥（`sshcore.GeneratedKeyPair`）。
2. `internal/askpass`：向通过 helper 令牌认证的 OpenSSH 子进程返回当次应答。

两者都不得进入诊断、SSE 事件、日志或任何缓存。泄漏扫描对这两项按「只出现在该响应体」验证，不是零命中。

### B.3 哪些请求带凭据
- **不带**原始凭据：`plan`、`engine-options`、信任查询 / 接受 / 重置、`pty-sessions` 管理、纯托管续接（`resume` 有 `ptySessionId` 的 ticket）、`forwards/status`、`events`。这些请求体若出现 `credentials` 字段 → `invalidRequest`（现有严格解码已拒绝未知字段）。
- **可以带** `credentials`（可选）：会建立新 SSH 认证的 `ticket`（新开 PTY、SFTP、exec、monitor）与维护操作 `test`、`deploy-key`、`forwards/sync`。（`cwd` 移到「不带」：见 B.9-1。）
- 客户端只有在 hello 声明了 `conn.credentialSplit` 时才发送 `credentials`；否则 `upgradeRequired(localNetd)`，不发送。对端流（`PEER_*`）从不携带 SSH 凭据（对端自己托管 shell；`HOST_SSH` 经隧道由本机 netd 认证），本规则对对端不产生新字段。

### B.4 ticket 与一次性容器
- `ticket` 请求里的 `credentials` 放入 connsvc 内部的 `oneTimeCredentials`（只在服务端内存，与 ticket id + 流类型绑定，不进 `RoutePlan`、`session`、任何可序列化结构）。
- 开流时**取走一次**（取后容器置空），交给 sshcore 认证或 OpenSSH helper 授权。
- 释放点（每个都要有测试）：ticket 过期（现有 60 s 定时器）、取消 / 会话关闭、服务关闭、**连接池命中**（不需要认证，立即释放）、认证成功、认证失败、中途中断。
- 清理口径：对自有可变缓冲（`[]byte`）清零并去掉引用；**不承诺** Go / Swift 运行时字符串的物理清零。验收标准是「认证结束后任何长期对象都不能再取得原始材料」。

### B.5 身份语义不变（Q47、FIDO2、引擎选择）
- 目标身份、跳板顺序、显式密钥优先级、FIDO2 判定、OpenSSH 回退、Q47 连接复用**全部不变**。
- 规划需要的无敏感元数据来自 `ConnectionTarget.inlineIdentity`（每一跳同样有）：`{"kind":"none|privateKey","keyType":"ssh-ed25519|sk-ssh-ed25519@openssh.com|…","hasCertificate":bool}`。由平台凭据来源按已存密钥的元数据填写（不解析私钥）；Go 在认证入口校验材料与声明一致，不一致 → `invalidRequest`。`planner_target.go` 的「显式指定身份」与 `sshconfig.go` 的 FIDO2 / OpenSSH 回退判断改读这些字段，仍只在 Go 做，Swift 不重复实现引擎选择。
- 连接身份摘要（`pool_fingerprint.go`）只在**带着材料的那一个认证 / 规划入口**计算，SSHCore 与 OpenSSH 继续共用 `ConnectionFingerprint`；摘要只保存在内部对象（`json:"-"`），用于复用查找，不进入任何可返回计划。
- 无材料的复用（托管重连、转发恢复）按已存摘要查连接池；池中没有时只能用 netd 可直接访问、无需交互的来源（身份文件、agent、外部密钥），否则见 B.7。

### B.6 长期持有者迁移表（改后）
| 持有者（现状证据） | 改后持有 | 材料从哪来 / 何时释放 |
| --- | --- | --- |
| 票据 `connsvc/tickets.go` `ticket.request` | `ConnectionTarget` + 选项 + `oneTimeCredentials` | 见 B.4 |
| 会话 `connsvc/sessions.go` `session.target` | `ConnectionTarget` | 不持有材料 |
| 托管 SSHCore `stream_pty_reconnect.go` `sshCorePTY.plan` | `RoutePlan` + 连接身份摘要 | 重连见 B.5 / B.7 |
| 转发恢复 `sshcore/portforward.go` `storedReq`、`portforward_reconnect.go` | 无材料的请求 + 摘要 | 恢复拨号只用池或无交互来源；需要材料时状态为 `authRequired`，停止该规则的重试，等下一次 `forwards/sync` 带材料 |
| 转发状态 `connsvc/maintenance_forwards.go` `forwardStatusTarget` | `ConnectionTarget` | 现有逐字段清理函数**删除**（类型上已无字段） |
| OpenSSH 授权 `connsvc/helper_grant.go` `target`/`plan`/`secrets` | `ConnectionTarget` + `RoutePlan` + 一次性材料容器 | askpass 取用；认证成功 / 失败后释放 |
| OpenSSH 诊断 `openssh/process.go` `secrets` | 脱敏列表与材料容器**同寿命** | 认证结束随容器释放；之后的 stderr 不再按原文脱敏（ssh 不回显口令）。**不得**为脱敏长期保留原文 |
| OpenSSH 临时身份文件 `openssh/identity.go` | 临时文件 | master 认证成功或失败后**立即删除**，不等进程退出 |
| 错误脱敏 `connsvc/http_util.go` `targetSecrets` | 删除；改为认证入口持有材料期间脱敏 | 同上 |
| Swift `AirTTYTerminalAttachment` 的 `target` | `AirTTYConnectionTarget` + 凭据来源（`AirTTYCredentialSource`，平台注入） | 只在需要新认证（新开、`sessionNotFound` 后新开）时向来源要一次 |
| Swift `AirTTYPromptRequest`（`AirTTYConnectionRequestContext.swift`） | `AirTTYConnectionTarget` | 现有手工清空字段的代码**删除** |

### B.7 Keychain 与后台重连
- 平台（Swift `SSHMonSSHMac/Credentials/AirTTYConnectionCredentials`、iOS `FleetStore+Targets`）在**获准认证时**解析 Keychain、书签、已存秘密，生成 `DialCredentials`；拆分现有「解析后复制进 target」的做法。
- netd 只在无需交互、自己能访问的来源（身份文件、agent、外部密钥）可用时自动恢复。
- 需要平台 Keychain、书签授权或用户输入时，复用现有 SSHCore Lifecycle 与 PromptBroker：有附着方时提示，没有附着方时进入现有「等待附着 / authRequired」状态；**不新增重连循环，不把原始材料当恢复缓存**。

### B.8 golden
- `plan.response.json` 等现有含凭据的 golden 改为无凭据版本；新增 `ticket.request.credentials.json`（两跳 + 外部密钥证书）、`error.invalidRequest.credentialsNotAllowed.json`、`target.inlineIdentity.json`。
- 结构测试：可返回的类型（Go 用反射、Swift 用 Mirror 或编码后键集合）递归不含禁止字段名；`DialCredentials` 与 `GeneratedKeyPair`、askpass 应答类型列为允许例外。

---

## 冻结时用户确认（2026-12-12，三项均接受）
1. 控制 socket 上**所有**路由都要求版本头（包括 `/v1/status` 等 mesh 路由），Windows 客户端因此会收到「需要升级」——符合 PW-01 暂停，是否接受？
2. 当前没有可选能力：P1 与 P2-01 已有的能力全部算 1.0 基线，缺一即「需要升级」。是否接受（没有已发行用户，不做降级分支）？
3. 转发恢复缺材料时停在 `authRequired`、等平台下一次同步，而不是弹提示——转发是后台功能，是否接受？

### B.9 P2-09 返工补定（Claude 2026-12-14，依据 `dispatch/P2-09-review-codex.last.md`）
1. **`cwd` 不带凭据**：`POST /v1/conn/cwd` 请求保持 `{"sessionId":"…"}`，只探测已有连接池；携带 `credentials` → `invalidRequest / credentialsNotAllowed`；会话不存在或连接不可用返回现有错误，禁止隐式拨号与认证。契约测试：合法请求、拒绝凭据、零新增拨号。
2. **`externalSign` 不再下发原始待签数据**（待签数据含证书二进制，属 B.1 原始凭据）：prompt 改为结构化签名请求，`promptText` 删除，新增 `signRequest: {"sessionIdentifier": base64, "user", "service", "algorithm", "keyRef", "fingerprint"}`。平台按 RFC 4252 §7 用本地保存的公钥 / 证书（由 `keyRef` + `fingerprint` 定位，不匹配即拒签）重建待签数据并签名，经 `POST /v1/conn/prompts/{id}` 返回 base64 签名；Go 在使用前用期望待签数据与该 key 的公钥验签，失败 → `authFailed`。已发布的事件不可变，删除事后原地清零共享事件缓冲的做法。`WIRE.md`、golden（`prompt.externalSign*.json`）与 Swift 解码同步修改。
3. **`inlineIdentity` 增加 `publicKey`**（OpenSSH 单行公钥，无敏感）：`kind == privateKey` 时平台必须按已存密钥元数据填写；Go 用它恢复改前的 agent 精确匹配、显式身份优先级与 FIDO2 / OpenSSH 回退判断（目标与每一跳），认证入口校验材料的公钥与声明一致，不一致 → `invalidRequest`。golden `target.inlineIdentity.json` 同步。
4. **客户端发送门禁**：编码前按请求类型、目标类型及是否确需 SSH 认证统一校验，local、`PEER_*`、无需认证的转发同步一律不编码 `credentials`；`HOST_SSH` 合法路径保留。hello 与请求之间控制实例被替换的竞态不在本卡处理（本机同用户进程、无已发布版本），记入 BACKLOG。


### B.10 附着态就地重新认证 `credentialRequired`（Claude 2026-12-14，依据 `dispatch/P2-09-r1review-codex.last.md` 第三节）
- **目的**：托管 SSHCore PTY 断线重拨时，所需材料只在平台（Keychain 内联私钥 / 证书、外部密钥证书），池与 agent 均未命中：有附着方时就地恢复原会话，用户无感（「每主机只认证一次」）；无附着方仍 `authRequired`，不后台索取。
- **能力** `conn.credentialPrompt`（必需能力表登记）；旧端不支持 → 保持 `authRequired`，客户端零凭据发送。
- **提示** `PromptKind = credentialRequired`，SSE 载荷不含任何秘密：`promptId`、`sessionId`、`attemptId`、`endpoint`（`target` 或跳板 `hopId`）、`host`、`port`、`username`、`needed`（`password | privateKey | passphrase | certificate` 之一）、`publicKeyFingerprint`、`keyRef`（若有）、`configVersion`。**每次只请求一个端点实际缺少的一项**。
- **应答** `POST /v1/conn/prompts/{id}`，body 增加可选 `credentials`（单端点 `DialCredentials` 子集，只允许 `needed` 对应字段，多余字段 → `invalidRequest`）。netd 以 `promptId + attemptId + endpoint` 绑定一次性容器（B.4 全部释放点适用，另加：迟到 / 重复 / 错误种类 / 跨会话应答一律拒绝并立即清零）。
- **谁能应答**：只有该 PTY 当前获授权的附着方（`accessScope == .owner` 且为发起会话的客户端实例）；平台只在本地凭据来源与 `endpoint`、主机、用户名、peer、跳板顺序、`configVersion` 全部一致时**静默**应答；静默路径禁止弹出 Keychain / Touch ID / 书签授权界面——确需用户授权时改走现有 `password` / `passphrase` 提示或取消。不可导出私钥继续走 `externalSign`；只缺证书时只补证书；缺指定证书时禁止静默换用裸密钥或密码。
- **取消 / 失败**：取消、超时、拒签、验签失败终止整个认证尝试（不得切换备用认证方式成功），零新增 shell。
- `resume` 请求仍禁止携带 `credentials`；后台转发仍等待下一次有效同步。
- 测试见审查第三节「必须测试」表，全部纳入实施卡。

<!-- B.10 补丁 A–C 由 Codex 起草（dispatch/P2-09-b10-card-codex.last.md 1.2），Claude 2026-12-14 审定冻结 -->
以下为建议交给 Claude 审定的完整增量。新增请求头、版本来源与授权证明方案均为本次建议，尚未冻结。

### 补丁 A · 在 A.5 能力表追加

| 能力 | 管什么 | 必需 / 可选 | 缺失时 |
| --- | --- | --- | --- |
| `conn.credentialPrompt` | 托管 SSHCore PTY 附着态就地重新认证、单端点凭据请求、附着授权与补发安全（B.10） | 必需，随 P2-09 合入登记，依赖 `conn.credentialSplit` | 新客户端 `upgradeRequired(localNetd)`，零凭据发送。宿主没有支持本能力的获授权附着方时保持 `authRequired` |

追加以下规则：

- Go 在 `mesh/proto/control_protocol.go` 增加 `CapabilityCredentialPrompt = "conn.credentialPrompt"`，加入 `ControlCapabilities()`。
- Swift 在 `AirTTYProtocolHandshake` 增加 `credentialPromptCapability`，加入 `baseline`。
- 同步更新 `mesh/conn/WIRE.md` §1.1、§2、§4、§12、双方能力断言与 hello golden。
- 沿用 A.3–A.6 现有版本和协商算法。两个能力任一未协商时，禁止读取、编码或发送 B.10 平台材料。
- 本能力属于本机控制面。`PEER_HELLO` 继续反映统一能力集合，但不增加 `PEER_PTY`、`PEER_PTY_CTRL` 的能力前置条件，不向对端传递 SSH 凭据或附着授权证明。
- `AirTTY-Client` 仍只用于诊断，不能作为授权凭证。

### 补丁 B · 在 B.3 追加一项合法请求

- `POST /v1/conn/prompts/{id}` 仅在服务端存在尚未解决的 `credentialRequired`，且 B.10 的全部授权、身份及生命周期检查通过时，可携带单端点、单字段 `credentials`。
- 普通提示回答、`resume`、`cwd`、`plan`、`events`、后台转发恢复及其他不允许携带凭据的请求继续执行原有禁止规则。
- `credentials` 属于认证请求输入，不构成 B.2 的新增敏感响应例外。

### 补丁 C · 在 B.10 追加以下小节

#### B.10.1 适用范围和状态机

仅适用于已创建的托管 SSHCore PTY，在底层 SSH 连接丢失后，现有 `SessionLifecycle` 发起的重新拨号。

恢复优先级如下：

1. 按原目标及各跳身份摘要精确查池。
2. 使用 netd 可直接访问、无需用户交互且身份完全匹配的来源，包括精确匹配的 agent、身份文件及已具备的签名能力。
3. 仍缺少平台独有材料时，通过现有 PromptBroker 向唯一获授权附着方请求实际缺少的一项。
4. 无获授权附着方时，保持 `reconnecting`，携带 `error.code = authRequired`，省略 `retryInSeconds`，等待授权附着变化。

```text
已连接
  └─ SSH 链路丢失
       └─ 原 Lifecycle 重拨
            ├─ 精确池命中 ───────────────→ 恢复
            ├─ 无交互身份可用 ───────────→ 认证 → 恢复
            └─ 缺平台材料
                 ├─ 无授权附着 → authRequired → 等待附着
                 └─ 有授权附着 → credentialRequired
                                  ├─ 静默取得 → 继续同一次认证
                                  ├─ 需输入口令 → 现有口令提示
                                  ├─ 附着失效 → 撤销尝试 → 等待授权附着
                                  └─ 取消/超时/拒签/验签失败 → 终止尝试
```

- 等待附着期间不新增重试循环、不消耗提示超时、不重复提交旧材料。
- 获授权附着方到达后，先按其 `sessionId` 重放等待状态，再启动一次有效认证尝试。
- 用户明确取消、提示超时、拒签或强制验签失败，执行现有认证终态语义，不自动切换其他认证方式，不启动新 shell。
- 附着失效与用户明确取消分开处理。前者保留托管 PTY，等待下一次合法附着。
- 成功后保留原 `ptySessionId`。底层 SSH shell 确实重建时，按现有 `ReplaceShell`、`shellReplaced` 和 `shellGeneration` 契约处理，旧代次输入不得进入新 shell。
- 不改变 OpenSSH、local PTY、`PEER_PTY`、后台转发及普通维护操作的认证恢复边界。

#### B.10.2 身份与版本

以下标识分别承担不同职责：

| 标识 | 来源与语义 |
|---|---|
| `epoch` | 当前控制实例，复用 `AirTTY-Instance` / `AirTTY-Event-Epoch` |
| `ptySessionId` | 宿主持久 PTY 身份，重新附着时保持 |
| `sessionId` | 当前获选附着流所属的 ticket session，重新附着后变化 |
| `attemptId` | Go 为一次完整的 SSHCore 重新认证尝试生成的不可预测 ID |
| `promptId` | PromptBroker 为一次单项请求生成的 ID |
| `configVersion` | 平台为本次原始认证身份快照生成的不透明版本字符串 |

`attemptId`：

- 在开始实际重新认证时由 Go 使用安全随机数生成，至少 128 bit。
- 同一次认证的目标、各跳、补证书、解密口令及关联签名沿用同一 `attemptId`，每个单项请求具有独立的 `promptId`。
- 取消、超时、授权附着变化、认证完成或失败后立即作废。
- 禁止使用 Lifecycle 的整数 `attempt`、时间戳、`sessionId`、`ptySessionId` 或 `promptId` 代替。

`configVersion`：

- 由平台在初次打开 PTY 时，为不可变认证身份快照生成随机 UUID 字符串。
- `PTYTicketOptions` 增加可选非敏感字段 `configVersion`，仅新建 PTY 时登记。宿主保存它，重新认证时原样返回。
- 纯 `resume` 不更新原 `configVersion`，不允许借重新附着替换原认证身份。
- 平台绑定至少覆盖账号及其代次、server ID、实际主机与端口、用户名、peerNodeId、peerService、sshConfigAlias、有序跳板 ID 和地址、credentialRef、认证方式、公钥身份、keyRef、证书身份及对应配置与凭据修订。
- 复用 `AirTTYCredentialIdentityBinding` 与实时 registry。相同 UUID 的改址、改用户、同 ID 换钥、证书替换、跳板变更及账号切换都必须使旧绑定失效。
- 读取材料前、读取完成后、发送前复核当前绑定。版本失效后不得重新生成一个版本冒充原版本。
- 不得以口令、PEM、私钥口令或其可供离线猜测的摘要生成 `configVersion`。

#### B.10.3 获授权附着方

发起客户端实例与当前附着的证明，不能使用事件中可见的标识符。

冻结以下本机控制面请求头：

| 请求头 | 语义 |
|---|---|
| `AirTTY-Reauth-Owner` | 发起客户端进程为该 PTY 生成的 32 字节随机证明，base64url 无填充 |
| `AirTTY-Reauth-Attachment` | 每次新建或重新附着时独立生成的 32 字节随机证明，base64url 无填充 |

- 支持本能力的客户端在新建交互式 PTY 的 `POST /v1/conn/ticket` 上提交两项证明。只有实际托管 SSHCore PTY 建立时启用该绑定。
- 同一发起实例重新附着原 PTY 时，沿用原 owner 证明，生成新的 attachment 证明。两者均不进入 JSON body。
- 本次认证的回答和取消提交对应证明。服务端仅保存内部摘要并进行恒定时间比较。
- 证明仅驻留进程内存，不写 Keychain、配置、存档、日志、事件、诊断或响应，不转发至对端。PTY 结束、账号切换或实例销毁时释放。
- 新进程不继承原进程的自动交付授权。无法证明发起实例时，保留原 PTY 的安全等待状态。本卡不引入持久化授权令牌。
- 已认证的控制 socket 或 cbridge 是前置边界。上述证明不替代现有控制令牌与 Caller 授权。

服务端获选附着必须同时满足：

1. 属于当前 epoch 和原 PTY。
2. `Session.AttachStream` 已成功建立，服务端根据真实 Caller 得到 `accessScope == owner`。
3. 当前 session 存活、允许交互、未分离、未撤销，不是显式 `observe` 附着。
4. 发起实例证明匹配，当前 attachment 证明有效。
5. 目标身份与原始身份一致，持有本次认证尝试的有效授权。

多个合格附着同时存在时，优先保留当前有效应答方；需重新选择时，使用宿主 attachment generation 确定性选择最新合格附着。控制权与凭据应答权分别判定，禁止仅凭 `controller`、`controlLease`、`clientInstanceId`、设备名或 `interactive` 授权。

获选附着失效时，在允许下一位应答方参与之前撤销旧 attempt、旧 pending prompt 和旧一次性材料。原应答方迟到的回答不得影响新尝试。

#### B.10.4 `credentialRequired` 提示

Go `sshcore` 增加：

```go
PromptCredentialRequired = "credentialRequired"
```

Swift `AirTTYPromptKind` 增加：

```swift
case credentialRequired
```

复用 SSE `event: prompt`，不增加新的 SSE event type。

`credentialRequired` 是独立严格载荷变体。示例：

```json
{
  "kind": "credentialRequired",
  "promptId": "pr-example-1",
  "sessionId": "attachment-session-1",
  "attemptId": "a8c85ec9-7293-4d31-bc1b-63aac11030de",
  "endpoint": {
    "kind": "hop",
    "hopId": "bastion-inner"
  },
  "host": "192.0.2.20",
  "port": 22,
  "username": "ops",
  "needed": "privateKey",
  "publicKeyFingerprint": "SHA256:example-public-key-fingerprint",
  "configVersion": "8995b92a-8495-4400-b8aa-74063f602c17"
}
```

字段规则：

- `endpoint` 只有 `{"kind":"target"}` 或 `{"kind":"hop","hopId":"非空 ID"}` 两种结构。目标端点禁止 `hopId`，跳板端点必须能在原有序链中唯一定位。
- `needed` 只允许 `password`、`privateKey`、`passphrase`、`certificate`。
- `host`、`port`、`username` 是该端点实际认证身份，必须与原始绑定一致。
- `publicKeyFingerprint` 使用 SSH 公钥 blob 的 SHA256 指纹。私钥、绑定密钥的解密口令和证书请求必须携带；纯密码请求省略。
- `keyRef` 仅在需要定位已绑定外部密钥时出现。外部密钥证书必须携带。
- 指定证书的身份由原始认证绑定中的非敏感证书指纹及配置修订共同核对。不得将证书正文放入 SSE。
- 不携带 `promptText`、`signRequest`、`secret`、`credentials`、`questions`、原始私钥、证书正文、认证证明及旧提示的装饰字段。
- 每次只请求一个端点的一项。一个 `attemptId` 内同一端点、同一种材料不得无界重复索取。
- 其他 PromptKind 不允许携带 `credentialRequired` 专属载荷。B.9 的 `externalSign` 仍保持原结构与验签规则。

Go 和 Swift 必须同步调整当前通用 Prompt 编解码中对 `promptText`、`algorithm`、`fingerprint`、`title`、`instruction`、`echo` 的无条件要求。

#### B.10.5 凭据回答格式

沿用：

```http
POST /v1/conn/prompts/{id}
```

成功回答示例：

```json
{
  "promptId": "pr-example-1",
  "accepted": true,
  "sessionId": "attachment-session-1",
  "attemptId": "a8c85ec9-7293-4d31-bc1b-63aac11030de",
  "endpoint": {
    "kind": "hop",
    "hopId": "bastion-inner"
  },
  "configVersion": "8995b92a-8495-4400-b8aa-74063f602c17",
  "credentials": {
    "privateKeyPEM": "EXAMPLE_NON_SECRET_FIXTURE"
  }
}
```

`credentials` 直接使用 `conn.EndpointCredentials` / `AirTTYEndpointCredentials` 对应的单端点结构，禁止再套 `target` 或 `hops`。

| 请求 | 唯一允许字段 |
|---|---|
| `password` | `{"password":"…"}` |
| `privateKey` | `{"privateKeyPEM":"…"}` |
| `passphrase` | `{"passphrase":"…"}` |
| `certificate`，普通身份 | `{"certificatePEM":"…"}` |
| `certificate`，外部密钥 | `{"externalKeyCertificates":{"原 keyRef":"…"}}`，恰好一项 |

取消示例：

```json
{
  "accepted": false,
  "reason": "cancelled",
  "sessionId": "attachment-session-1",
  "attemptId": "a8c85ec9-7293-4d31-bc1b-63aac11030de",
  "endpoint": {
    "kind": "hop",
    "hopId": "bastion-inner"
  },
  "configVersion": "8995b92a-8495-4400-b8aa-74063f602c17"
}
```

- 路径 `{id}` 为权威 prompt ID。body 的 `promptId` 可省略，出现时必须相等。
- 本类型回答必须携带 `sessionId`、`attemptId`、`endpoint`、`configVersion`。
- `accepted:true` 必须携带恰好一项符合 pending prompt 的非空材料，不得携带 `reason`、`secret`、`answers`、`remember`。
- `accepted:false` 必须携带 `reason:"cancelled"`，禁止任何材料字段。
- 拒绝未知字段、重复键、大小写变体、错误类型、`null`、空材料、多项材料、错误 keyRef、错误端点及混合回答。
- 普通 PromptKind 的既有回答格式保持；禁止给普通提示附加 B.10 凭据字段。
- 授权以服务端 pending 记录为准，客户端提供的字段只用于比对，不能用于重新指定凭据接收端点。

响应规则：

| 场景 | HTTP | APIError |
|---|---:|---|
| 合法回答或取消 | 204 | 空响应 |
| 结构错误、材料种类错误、路径 ID 不一致 | 400 | `invalidRequest` |
| 不具备应答权、跨会话或绑定不一致 | 403 | `policyDenied` |
| 未知 prompt | 404 | `invalidRequest`，沿用现有 `ErrPromptNotFound` |
| 已回答、已取消、已超时或已撤销的历史 prompt | 409 | `invalidRequest`，沿用现有 `ErrPromptAlreadyAnswered` |

历史 ID 超出既有有界关闭记录后允许返回 404。错误响应不回显提交材料。非法回答不得消耗仍有效的合法 pending prompt。

#### B.10.6 一次性容器和认证生命周期

- 使用现有 PromptBroker 的注册、超时、取消、关闭及 `promptClosed` 通道。
- 新增材料交付必须采用受保护的一次性容器。绑定至少包含 epoch、PTY、获选附着及其代次、prompt ID、attempt ID、endpoint、needed、configVersion。
- 只有完成授权校验后才能原子提交一次回答。校验与提交之间不得留出分离、撤销或双重消费窗口。
- 不得将材料复制进可记录的通用回答、事件、历史 prompt、重连计划、长期闭包或连接池对象。
- Go 使用既有 `EndpointCredentials` 的禁止序列化能力，含材料的外层回答同样不能通过 `json.Marshal` 导出。
- 必须覆盖回答已提交但等待者尚未取走、取消与回答同时发生、取走后分离、认证完成但入池前取消等窗口。
- B.4 全部释放点继续适用，另加错误回答、重复、迟到、撤权、分离及 EOF。可变缓冲清零并解除引用，不宣称运行时字符串能够物理清零。
- 认证结果被接受前、入池前、启动 shell 前，复核当前认证尝试仍有效。
- 取消、超时、拒签或强制验签失败终止整个认证尝试，不得借备用密码、其他 agent key、裸密钥、无问题 keyboard-interactive 等分支成功。合法、独立的 OTP 仍可在有效认证尝试中继续。

#### B.10.7 平台静默读取与交互

在现有 `AirTTYCredentialSource` 旁增加单端点、单项读取能力，冻结其语义如下：

```swift
public protocol AirTTYReauthenticationCredentialSource: Sendable {
    func readSilently(
        _ request: AirTTYCredentialChallenge
    ) async throws -> AirTTYCredentialReadResult
}
```

`AirTTYCredentialChallenge` 只含 B.10 的非敏感请求信息与本地绑定引用。

`AirTTYCredentialReadResult` 至少区分以下结果：

```swift
case available(AirTTYEndpointCredentials)
case interactionRequired
case unavailable
case invalidated
```

- `available` 必须只含请求项。
- `interactionRequired` 只允许在请求 `password` 或 `passphrase` 且绑定仍有效时，复用已有口令输入界面。用户输入仍回答原 `credentialRequired`，不得创建第二个并发 prompt。
- `unavailable` 不允许替换原身份。缺少指定证书、无法读取私钥、存储来源不支持时，取消本项认证或保持安全等待，按 B.10.1 的原因分类处理。
- `invalidated` 立即撤销本地授权与待发送材料，不读取新配置的秘密，不自动转为普通密码认证。
- 已耗尽的快速连接一次性输入不能重新取得，不得因材料缺失修改原身份声明或改成 automatic。
- 不可导出私钥继续走 B.9 `externalSign`。仅缺证书时只请求证书。允许静默签名时必须遵守既有密钥授权策略；需要明确用户授权时沿用已有签名提示，拒签终止尝试。

**macOS Keychain**

- 所有自动读取通过明确禁止交互的查询执行，优先复用 `CredentialsStore(allowInteraction: false)`。
- 每次查询使用新的 `LAContext`，设置 `interactionNotAllowed = true`，通过 `kSecUseAuthenticationContext` 传给 `SecItemCopyMatching`。
- 仅在适用且能保证禁止交互的兼容路径中使用 `kSecUseAuthenticationUIFail`。不同时设置冲突的认证参数。
- 禁止修改进程级 Keychain UI 开关，禁止复用已完成交互认证的上下文，禁止主动调用 `evaluatePolicy`。
- 沿用条目原有 Keychain 后端与访问组。不得通过切换 Keychain 后端、扩大查询条件或改变 ACL 绕过限制。无法保证无交互的读取一律失败关闭。
- `errSecInteractionNotAllowed`、锁定、权限不足、条目缺失均不得触发一次允许 UI 的重试。

**macOS 书签**

- 解析使用适用的 `.withSecurityScope`、`.withoutUI`、`.withoutMounting`。
- 拒绝 stale、解析失败及安全范围授权失败。
- 获取成功后成对调用 `startAccessingSecurityScopedResource()` 与 `stopAccessingSecurityScopedResource()`。
- 自动路径禁止退回普通 `options: []` 解析、弹出文件选择器、重新申请授权或遍历其他身份的候选文件。

**iOS Keychain**

- `MobileKeychainStore` 提供逐项禁止交互的读取入口，使用新的 `LAContext` 和 `kSecUseAuthenticationContext`。
- 不调用现有整套秘密读取后再裁剪字段。
- 设备锁定、受保护数据不可用、条目要求用户在场或读取失败时，禁止触发 Face ID、Touch ID、系统口令界面或后台反复查询。
- 不改变 Keychain accessibility、access group 或同步属性，不新增存储位置。

**平台依据**：Apple 已将 `kSecUseAuthenticationUIFail` 标记为 deprecated，建议使用 `kSecUseAuthenticationContext` 与 `LAContext.interactionNotAllowed`。macOS 文件型与数据保护型 Keychain 需分别验证实际行为。[Apple Keychain 认证参数](https://developer.apple.com/documentation/security/ksecuseauthenticationuifail?changes=__4&language=objc) · [TN3137](https://developer.apple.com/documentation/technotes/tn3137-on-mac-keychains?changes=_3_8) · [BookmarkResolutionOptions](https://developer.apple.com/documentation/foundation/nsurl/bookmarkresolutionoptions/withsecurityscope)

#### B.10.8 SSE 补发与去重

- 复用 `prompt`、`promptClosed`、现有 256 条 replay ring、snapshot / snapshotEnd 和默认 120 秒提示超时。
- 已发布事件保持不可变。`promptClosed` 只从待答快照删除对应提示，历史环按现有规则保留。
- 支持本能力的客户端订阅 `GET /v1/conn/events` 时发送 `AirTTY-Credential-Prompt: 1`。
- 服务端在订阅与初始事件截取的同一临界区内记录最新序号，响应头增加：

```http
AirTTY-Event-Through: <epoch>:<seq>
```

- 新客户端必须等补发应用至该序号，或完整收到对应 `snapshotEnd`，才能根据最终仍 pending 的提示启动自动读取。空补发在已提交游标等于该序号时立即完成。
- 不支持本能力的订阅者不接收 `credentialRequired` 载荷。沿用原事件序号，过滤条目不重编号，不改变其他事件顺序。
- SSE 的 `.up`、原始消息到达、半份 snapshot、旧缓存中的提示都不能单独触发读取。
- 客户端以 `(epoch, sessionId, attemptId, promptId)` 对处理任务去重。同一有效提示只允许一个读取或交互任务、一次有效提交。
- 恢复 SSE 连接不生成新的认证尝试。重放期间已关闭的提示不触发读取、用户界面或回答。
- 提示早于 PTY `session` 帧或本地 handle 安装到达时，可暂存非敏感请求。只有当前 handle 已安装、确认授权并完成身份核对后才能处理。
- 收到 `promptClosed`、分离、实例变化、身份失效或服务停止时取消相关任务并释放材料。旧任务迟到返回的结果不得提交。
- 若 POST 已发送而响应丢失，不重发原材料。根据权威 pending 状态和既有超时/撤销机制收敛，不建立新的凭据轮询。

---


#### B.10.9 Claude 裁定（2026-12-14）
1. **发起实例证明**：采用进程内随机证明（App 每次启动新生成，不持久化）。App 冷启动后不继承静默交付权；原 PTY 安全等待，需要时走现有口令提示或「需要认证」。
2. **SSE 补发完成边界**：增加补发完成边界；补发未完成前客户端不得读取任何凭据来源、不得提交回答（T4 零读取 / 零重复提交断言）。
3. **iOS 能力边界**：iOS 保持现有能力（单级跳板、现有证书来源），只验证现有能力与安全拒绝；两跳与完整外部证书链的正向验证由 Go、共享 Core 与 macOS 覆盖。扩大 iOS 认证能力另行立卡。

<!-- B.11–B.17 与 A.5/B.3/B.5/B.6/B.10 修订：Codex 起草（dispatch/P2-09-design-codex.last.md 第二节），Claude 与用户 2026-12-14 审定冻结 -->

## P2-09 统一认证身份修订（2026-12-14 冻结）
### 补丁原文

以下是建议直接交给 Claude 审定的 Markdown。它包含新增契约及对 B.5、B.6、B.10 的明确替换。

其中 Q47/Q49 的身份边界、OpenSSH 能力例外和 B.10 实例证明调整均属于**待裁定变更**。

## 补丁 A · 在 A.5 追加

```markdown
| `conn.authGrant` | 统一认证身份、连接复用授权、实例证明、授权撤销及严格重拨（B.11–B.15） | 必需，随 P2-09 合入登记，依赖 `conn.credentialSplit` | `upgradeRequired(localNetd)`，客户端不读取、不编码、不发送原始凭据及认证证明 |

- Go 增加 `CapabilityAuthGrant = "conn.authGrant"`，登记至
  `ControlCapabilities()`。
- Swift 增加 `authGrantCapability`，登记至 `baseline`。
- 与 `conn.credentialPrompt` 一并更新 hello、双方能力断言、
  WIRE.md 及 golden。
- 以上能力仅属于本机控制面，不向 `PEER_*` 传递任何认证证明。
- 缺少所需能力时禁止退回按 ServerID、sessionId、目标字段或
  空凭据摘要复用的旧路径。
- 不改变 A.7 对端 PTY 的既有能力前置条件。
```

## 补丁 B · 替换 B.5 的连接摘要及无材料复用条款

```markdown
### B.5 身份语义与连接复用

目标及每一跳的显式密钥优先级、FIDO2 判定、认证声明一致性、
证书要求和引擎选取继续由 Go 唯一裁定。

Q47 与 Q49 中的同一主机身份，统一定义为 B.11 的
AuthIdentity。不同业务通道不得改变身份，认证主体、授权来源、
主机记录或任一跳不同则不得复用。

所有借用均须先验证 B.12 的有效授权，再按完整 AuthIdentity
取得对应传输。禁止以 ServerID、sessionId、ptySessionId、
目标配置相似性、存活会话唯一性或空材料摘要作为复用授权。

需要认证的全新请求必须按 B.13 明确创建认证尝试。
无材料借用请求不得在池未命中时隐式拨号或索取凭据。
已获授权的内部恢复按 B.7、B.10、B.13 执行。

`inlineIdentity` 保留 B.9 已冻结字段，增加可选
`certificateFingerprint`。声明要求证书时必须具有可验证的
完整 SSH 用户证书 SHA256 指纹。

`externalKeys[]` 增加可选 `certificateFingerprint`。
声明绑定外部密钥证书时必填。

证书指纹取完整 SSH 证书 blob，公钥指纹取底层公钥 blob。
二者必须分别验证，不得相互替代。
```

## 补丁 C · 在 B.3 追加

```markdown
对本机需要 SSH 的新建 ticket、test、deploy-key 和启用规则的
forwards/sync，新增以下互斥请求模式。

1. 新认证。携带 AirTTY-Auth-Instance、AirTTY-Auth-Offer
   和 configVersion。允许携带本请求所需 credentials。
   无 inline 材料时可在既有授权范围内使用本机身份来源。
2. 已授权借用。携带 AirTTY-Auth-Instance、AirTTY-Auth-Handle
   和 configVersion。禁止携带 credentials 及 AirTTY-Auth-Offer。

configVersion 为非空随机 UUID，位于请求体顶层。
同一个不可变平台认证快照在各业务入口使用相同版本。
PTY 初建时宿主登记该版本，纯 resume 不得替换。

缺少必要字段、两种模式混用、重复证明头、错误格式、
借用请求携带 credentials，返回 400 invalidRequest。

认证证明只允许出现在规定的本机控制请求头，禁止进入响应、
事件、URL、日志、诊断、存档或对端请求。

local、PEER_*、无需 SSH 的转发同步、plan、engine-options、
trust、events 和纯 resume 禁止携带 Auth-Offer、Auth-Handle
和原始凭据。B.10 专用证明及提示回答按其专门规则处理。

cwd 保持 {sessionId} 请求体。仅允许在验证请求主体对原会话
的访问权限后使用原有传输，不授予其他业务的复用权，
不创建新认证尝试。
```

## 补丁 D · 新增 B.11

```markdown
### B.11 唯一认证身份 AuthIdentity

AuthIdentity 是 Go 内部不可变、不可序列化的连接身份。
所有传输池、并发拨号、托管恢复、维护操作和可复用的
OpenSSH master 共用唯一构造逻辑。

身份包含：

1. 账号授权域及其代次、实际 SSH 引擎。
2. 目标稳定 ServerID。快速连接使用独立的临时记录 ID。
3. 实际认证端点、端口、用户名、配置别名、有效认证策略、
   期望公钥、完整证书指纹、证书要求、外部密钥引用、
   凭据来源修订及实际认证因子。
4. 每个跳板的稳定 ID 及上述同等端点身份，按外到内排序。
5. peerNodeId、peerService、TrustName、TrustPort、
   TrustScope、信任修订以及影响认证安全的有效代理配置。

HOST_SSH、子网、跳板的信任作用域使用 conn.TrustName
及 TrustNameForHop 的唯一规范化结果。

密码身份使用 netd 当前 epoch 的随机密钥计算域分离的
HMAC-SHA256 标记。不得存储原文、普通口令摘要或可导出的
口令验证信息。一次性 OTP 不作为连接身份字段。

身份不得包含业务通道、会话 ID、尝试 ID、授权证明、
动态路由状态、窗口尺寸、终端名称、命令、RTT、超时及原始材料。

身份未确定时不得按未确定字段或者空材料摘要查池、
合并并发拨号、发布连接。

身份摘要只可用作内部索引。仅有完全相同的身份可取得同一传输。
任何身份字段不一致均须拒绝借用。

跳板连接使用截至该跳的完整身份前缀；
跳板转运授权不得自动授予交互式 shell 权限。
```

## 补丁 E · 新增 B.12

```markdown
### B.12 连接复用授权 AuthGrant

冻结以下本机控制面请求头。

| 请求头 | 值 |
|---|---|
| AirTTY-Auth-Instance | 当前客户端实例的 32 字节随机证明 |
| AirTTY-Auth-Offer | 新认证的 32 字节随机候选证明 |
| AirTTY-Auth-Handle | 已激活的 32 字节复用证明 |

全部使用 base64url 无填充编码，必须严格检查长度、编码与唯一性。

客户端为每次全新授权生成独立 Auth-Offer。
候选证明在 SSH 实际认证完成之前不具备任何权限。

netd 必须在实际认证成功、身份一致性验证通过、尝试仍有效后，
原子登记 Auth-Offer 对应的授权，随后才允许发布连接成功。
认证成功后客户端以同一个值作为 Auth-Handle 使用。
不新增包含认证证明的响应或 SSE 字段。

AuthGrant 在服务端至少绑定当前 epoch、实际 Caller、
账号及代次、实例证明摘要、AuthIdentity、configVersion、
授权范围和传输代次。服务端只保存证明的受保护摘要。

借用时必须同时验证实例证明、授权、请求约束、账号、
身份版本、权限和传输存活性。授权检查与取得传输租约必须原子完成。
ticket 签发与消费均须重新校验适用的授权。

证明错误、跨实例、跨授权域、目标不一致或权限不足返回
403 policyDenied。合法授权对应传输不可用时返回 authRequired，
不得隐式拨号。已升级流沿用既有结构化终态错误。

新增 POST /v1/conn/auth/revoke。
请求携带 AirTTY-Auth-Instance、AirTTY-Auth-Handle，
body 为 {}。对本实例所属授权执行幂等撤销，成功返回 204。
跨实例撤销返回 403 policyDenied。
撤销不影响其他主体独立持有的合法授权。

禁止把授权证明写入 Keychain、配置、存档、Fake 调用记录、
日志、SSE、诊断、崩溃附加数据或对端请求。

账号切换、配置身份失效、信任重置、授权撤销及 epoch 变化
必须立即阻止后续借用和迟到操作提交。
```

## 补丁 F · 新增 B.13

```markdown
### B.13 并发拨号、恢复与身份变更

每个正在进行的拨号具有唯一且不可改变的完整 AuthIdentity。

并发拨号只能由具有相同身份及合法授权的请求合并。
等待者完成等待后必须重新校验自身授权和原身份。

一次拨号只有以下两种结果：

- 成功，返回身份与拨号身份完全一致的已认证传输。
- 失败，不返回任何可借用传输。

禁止拨号完成后改变等待者的身份。
禁止依据空 sessionId、相同 sessionId、ServerID、
无显式材料或共享拨号事实授权等待者跟随其他身份。

恢复只允许重新建立原 AuthIdentity。
原身份 A 的重拨取得属于 B 的材料时，必须终止 A 的尝试。
B 只能通过明确的新认证授权创建独立尝试及独立 grant。
原 A 等待者、转发、monitor、其他会话及既有 handle
不得自动继承 B。

原托管 PTY 不支持隐式更换认证主体。
身份一致时允许按 B.10 就地恢复，遵守 shellGeneration 契约。
改变主体需要明确建立新的连接。

Borrow 操作不能拨号、不能提示。
Recover 操作仅供持有对应内部恢复授权的长期对象使用，
凭据来源与交互权限按具体业务策略决定。

后台转发遇到缺失、不可访问、损坏、过期或不一致的密钥、
证书及其他不可恢复的认证错误时，锁定 authRequired，
停止该规则的定时及新入站触发重拨，
等待下一次有效的 forwards/sync。
```

## 补丁 G · 新增 B.14–B.17

```markdown
### B.14 认证尝试终止

每次实际 SSH 认证由唯一 AuthAttempt 管理。
目标、各跳、全部 signer、认证回调、agent 连接和提示
必须受同一不可逆终止状态约束。

用户取消、超时、拒签、签名错误、空签名、验签失败、
身份声明核验失败和授权失效必须终止对应尝试。

终止后禁止发送备用认证请求、调用备用 signer、
接受认证成功、发布连接、创建 grant 或启动 shell。

正常服务端候选拒绝及合法独立 MFA 在未终止且满足原认证
策略时可继续。缺少指定证书不得降级。

认证方法调度、握手结果接受、入池及启动业务 channel 前
均须验证当前尝试及授权有效。

取消必须主动中断本次握手、agent I/O 和 pending prompt。
认证工作线程收敛后释放所有材料及认证回调引用。
不得关闭其他授权仍在使用的共享跳板传输。


### B.15 OpenSSH

可复用 ControlMaster 必须由 netd 独占管理，
具有待认证、已验证、失效和关闭状态。

只有可验证完整认证身份的 master 可以注册 AuthGrant。
业务借用只允许使用原 master，不得在控制 socket 消失时
重新发起网络连接或取得认证材料。

无法证明实际认证身份的兼容模式允许独立认证，
禁止按目标配置、控制路径或候选身份推断可跨业务复用。

OpenSSH 不成为 B.10 的平台静默补充材料入口。
临时身份文件、helper 授权、认证诊断必须遵守 B.4 和 B.17。


### B.16 平台配置与 Keychain 修订

每个持久化认证记录必须引用不可变的凭据修订。
材料按账号、记录类别、记录 ID、凭据修订及字段定位。
不得覆盖仍被当前配置引用的材料。

新修订必须先完整写入 Keychain，再原子发布引用它的配置。
服务器和跳板的引用必须具有同一可见提交点。
提交失败时继续使用完整旧版本。未引用项延迟回收。

读取必须验证认证来源、实际目标、用户名、peer、
有序跳板、认证方式、期望公钥、证书和全部适用修订。
缺少对应项不得寻找旧版本、其他记录或其他来源补齐。

UI 绘制、列表、目标构造及规划不得读取 PEM 或其他原始材料。
旧记录的密钥元数据只能在获授权认证或明确编辑保存时迁移。
暂时不可读不得写入永久不可提取标记。


### B.17 OpenSSH 诊断与原始输出

认证诊断与远端业务 stderr 必须具有明确的来源边界。

认证诊断按原始字节流执行完整多模式匹配。
必须覆盖任意分块、重叠、跨缓冲区及跨截断位置的秘密。
只允许在完成脱敏后限制诊断保留长度。

若不能保证诊断已经安全处理，则禁止公开原始诊断，
只返回结构化白名单错误。

认证结束后不得为后续诊断保存原始凭据或可恢复其内容的匹配状态。
服务关闭、取消、超时、提前退出和正常成功使用同一释放次序。

业务 stderr 保持远端原始字节，禁止静默驱逐。
exec 的 stdout 与 stderr 共用 262144 字节总限额。
恰好达到上限合法，超过上限关闭远端 channel，
返回唯一终态 exitCode=1、error.code=outputLimitExceeded。
超时与取消沿用 WIRE.md §3.3 的两秒本地写入预算。
```

## 补丁 H · 修订 B.6、B.10

```markdown
B.6 长期持有者表中的连接身份摘要、目标及各跳摘要、
PoolOnly 状态统一替换为不可变身份引用及受限内部授权。

普通会话、托管 SSHCore PTY、monitor、转发恢复、
维护操作和 OpenSSH master 不得持有完整认证输入。

B.10.2 的 configVersion 改为平台不可变认证快照版本，
相同认证快照的不同业务使用同一版本。
纯 resume 不改变原版本。

B.10.3 的 owner、attachment 与 B.12 的实例证明采用
统一的进程内证明管理机制，使用不同用途和独立随机值。
复用授权、恢复授权、当前附着授权不得互相替代。

B.10.1 的精确池命中必须通过 B.12 的授权校验。
B.10.6 的认证生命周期同时遵守 B.13、B.14。

B.10.4–B.10.5 的单端点单字段交付、B.10.7 的禁止交互读取、
B.10.8 的 SSE 补发完成边界、B.10.9 的冷启动与 iOS 能力
裁定继续有效。
```

---


### 裁定（用户 + Claude，2026-12-14）
1. **采用统一重做**：`AuthIdentity`（唯一认证身份，只能由 Go 构造）+ `AuthGrant`（netd 登记的复用授权，客户端随机候选 `authHandle` 认证成功后激活）+ `AuthAttempt`（不可逆终止态）。连接池、ControlMaster、PTY、SFTP、monitor、转发、维护操作全部经同一授权入口；删除会话身份采用、`PoolOnly`、`recoverySessionID` 跟随、`resolvedFP` 换键等启发式。保留凭据拆分与真实测试夹具。
2. **`ServerID` 属于认证隔离边界**（用户）：不同已保存主机记录即使地址 / 用户名 / 密钥相同也分别认证、互不共享。
3. **A → B**：身份变更必须产生新的认证尝试与新授权；所有 A 等待者、原 PTY 普通恢复、后台转发、monitor、持 A handle 的业务一律不得跟随 B。原托管 PTY 只能以原身份恢复；换身份 = 明确新建连接。
4. **OpenSSH**（用户）：netd 受管、可核实实际认证身份的 master 支持同一授权域内无材料复用；无法证明实际认证主体的系统认证（复杂 ssh_config、未限定 agent 多钥、GSSAPI、外部 PKCS#11/FIDO2、非受控跳板）不发布 grant、不参与合并拨号，各业务独立认证——作为 Q47/Q49「每主机只认证一次」的明确例外。
5. **用户可见口径**：同一账号、同一客户端授权实例、同一主机认证身份，在有效 SSH 传输存活期间，终端 / 文件 / 监控 / 转发共享认证（第五节表格为验收依据）。
6. **携带 `authHandle` 的请求禁止同时携带 `credentials`**。
7. B.10 的实例证明与本节证明由同一进程内随机根密钥按用途派生，证明之间不得互相替代。

#### B.18 P2-09-R1 质询裁定（Claude 2026-12-15，依据 worktree `p2-09-r1-redo-questions.md`）
1. **跳板前缀复用（Q1）**：新认证允许借用**同一客户端实例**、身份**完全相等**的已认证跳板前缀（逐跳 AuthIdentity 全等），仅作转运，不授予该跳 shell / 业务权限；目标端点仍须新认证。目的：带 OTP 的跳板不重复询问（用户「每主机只认证一次」）。
2. **monitor 被卸载到对端 netd（Q2）**：客户端无法预知；携带 Offer 的请求若规划为 peer 路由，netd 不报 400，而是将该 Offer 立即作废（Void，不激活任何授权）并继续按 peer 语义执行。
3. **账号代次（Q3）**：本阶段以 connsvc 观察到的 `Caller.UserID` 变化 + netd 进程 epoch 推进；同账号重新登录不推进记入 BACKLOG（账号层落地后接入真实代次）。
4. **configVersion 变化（Q4）**：客户端在配置快照变化后必须对旧 Handle 显式 `POST /v1/conn/auth/revoke`；netd 对 configVersion 不匹配的借用一律 `authRequired`（不借用、不拨号）。

#### B.19 P2-09-R2 质询裁定（Claude 2026-12-15，依据 worktree `p2-09-r2-redo-questions.md`）
1. **授权激活由服务端显式告知（R2-Q1、Q2）**：不再由客户端按首帧 `engine` 推断。流首帧 / 相关响应增加 `authGrant` 字段：`"active"`（Offer 已激活为可借用授权）、`"void"`（已作废：peer 路由、OpenSSH 不可证明身份等）、缺省 = 未携带 Offer。客户端只在 `"active"` 时保存 Handle。字段、golden 与两端实现归 **R3**（与 OpenSSH 受管 master 一并）；R3 合入前客户端维持当前保守行为（判错只会多认证一次，不越权）。
2. **macOS 凭据修订（R2-Q3）**：macOS 配置与钥匙串同样采用不可变修订记录与提交流程（同 B.16），归 **R4**（跨平台总验收前完成）。
3. **accountScope（R2-Q4）**：与 B.18-3 同列 BACKLOG，账号层落地后接入。
4. **非认证字段（R2-Q5）**：仅修改显示名等不进入 AuthIdentity 的字段，不触发 revoke——确认。
5. **卡外文件（R2-Q6）**：为迁移全部调用方所改的 JumpChannelsView、NetdKill/Bench/Scenario 夹具、P209Closure1AppTests、ConnectionController 注入点——接受。

#### B.20 P2-09-R1+R2 首次审查裁定（Claude 2026-12-15，依据 `dispatch/P2-09-R12-review-codex.last.md`）
> B.20-1、B.20-2、B.20-3 已由 B.21（K1–K10）取代；B.20-4 由 B.21 K9-6 细化。
1. **公钥因子来源（R1 设计偏差 §7.1，审查 P1-1）**：维持——公钥因子只记 keyFP / certFP / keyRef，不记 inline / agent / 文件来源（主体是密钥本身）。但 netd 的「请求约束」必须由唯一的规范化身份声明构造器生成（含代理命令、跳板别名等全部声明字段），禁止再对 Target JSON 做摘要；跳板转运借用无法证明本次材料与已记录因子一致时一律新认证（不再把「无 inline 材料」视为一致）。
2. **授权证明落到 peer 路由（补充 B.18-2，审查 P1-6）**：是否需要 SSH 授权只由 Go 的统一规划结果决定。规划为 peer 时：携带 Handle → 校验证明（实例、caller、账号、目标）后按 peer 语义继续，Handle 不消耗、不 400；携带 Offer（无论是否附材料）→ 作废 Offer、立即清除材料（不记录、不转发）后继续。客户端不为此先做规划往返；自动引擎 HOST_SSH 卸载到 peer 时可能多读一次本机材料，记 BACKLOG 评估。
3. **传输代次与撤权贯穿（重申 B.12，审查 P0-1、P0-2、P0-5）**：AuthGrant 绑定认证提交时产生的不可伪造传输代次引用（目标及各跳）；借用只能取得该授权自己的传输，原传输消失返回 `authRequired`，禁止换用另一条等身份传输。撤权 / 信任变化 / 配置退役 / 账号切换须取消在途尝试与提示，在签票、消费、认证提交、等待唤醒、业务 channel 创建、客户端业务交付前逐点校验；迟到成功关闭资源并返回失效错误。内部恢复须持有独立恢复授权，不得仅凭旧身份进入。
4. **身份档案材料变化（审查 P1-8，细化 B.19-2）**：内存层面——同路径换钥、证书轮换、仅改密码 / 口令等可观察的认证材料变化，在 R2 推进内存认证修订并退役依赖快照、显式 revoke；持久化不可变修订事务仍归 R4。

#### B.21 P2-09 返工 1 接口增量 K1–K10（Claude 2026-12-15 冻结；Codex 检查点 0b 接口审查 `dispatch/P2-09-R12-rework1-interface-codex.last.md` 的定向修订已并入）
依据：B.20 讨论两轮（`dispatch/P2-09-R12-rework1-design-codex.last.md`、`…-codex-r2.last.md`）；用户裁定 K7 采用 Go 1.25 + `golang.org/x/crypto` v0.55.0（`ClientAuthCallback`）。本节取代 B.20-1、B.20-2、B.20-3 的原文；B.20-4 由 K9 第 6 条细化。与 B.11–B.19 冲突处以本节为准。

**总则（冻结句）**

| 编号 | 冻结文字 |
|---|---|
| K1 身份声明 | Go 由唯一规范化声明构造器生成请求约束和 AuthIdentity，目标及每跳包含稳定记录 ID、有效授权来源的 `credentialRevision`、完整认证与信任策略及实际解析后的代理配置，`configVersion` 单独表示平台完整不可变快照。 |
| K2 路由判定 | 可自动卸载的 HOST_SSH 请求首先无证明无材料申请 ticket，Go 按业务类型规划，peer 直接签票，需要本机 SSH 时返回无副作用的 HTTP 409 `needsSSHAuthorization`，由客户端统一授权协调器完成后续请求。 |
| K3 请求模式 | 新认证使用 Instance、Offer、configVersion 及按需材料，借用使用 Instance、Handle、configVersion 且禁止材料，自动 HOST_SSH 最终卸载 peer 时合法 Handle 保留、Offer 作废并在签票前释放材料，其他禁止证明的路径维持原限制。 |
| K4 授权结果 | 本次 Offer 的处置结果仅为 `active` 或 `void`，通过 PTY `session` 控制帧、exec 认证帧、monitor 认证行、SFTP 会话的 SSE 状态及快照、维护操作 JSON 响应明确交付，无 Offer 时缺省，缺少确认时禁止激活。 |
| K5 撤权 | Pending、Active、Suspended 及其派生操作均受可取消授权生命周期约束，撤权与登记、借用、恢复、业务提交具有确定原子顺序，提前撤权登记受主体约束的防重放摘要，容量不足时拒绝新授权且不得丢失撤权保证。 |
| K6 错误与重试 | `needsSSHAuthorization` 仅用于内部路由转换，`policyDenied` 禁止自动重认证，`authRequired` 以 `reason` 区分恢复中、传输失效、配置变化及材料缺失，只有原因允许、交互策略允许且确认无业务副作用时才可进行一次明确重认证。 |
| K7 材料确认 | netd 只确认本次操作中可证明参与成功认证的具体密码候选，通过 `passwordAccepted` 和 `hopPasswordAccepted` 表达目标及跳板结果，借用、卸载、未经采用或无法证明的材料均不得记住，保存前必须复核原始不可变绑定。 |
| K8 传输与恢复 | AuthGrant 原子绑定实际目标及有序跳板传输代次，普通 Borrow 只能取得对应代次，独立 RecoveryAuthority 仅能恢复原身份，并在原授权、原代次及恢复版本仍有效时原子更新该授权，等待者须按自身权限重新验证。 |
| K9 Swift 授权协调 | `ConnectionClient` 通过统一无材料 AuthorizationLease 管理不可变快照、Pending Offer、Handle、取消和业务完成，串行协调同源并发授权，贯穿读取、编码、实际写入和最终交付，退役后取消在途操作、拒绝迟到成功并释放对应资源。 |
| K10 跨端契约验收 | 所有新增字段、能力、错误码、状态转换及授权结果使用统一版本化契约和共享 golden，由 Go 单一写入、Swift 同步验证，覆盖真实业务、故障注入、撤权竞态、材料释放、一次认证及旧实现删除。 |

##### K1 身份声明与 `credentialRevision`
1. `ConnectionTarget` 与每个 `ConnectionHop` 新增 `credentialRevision`：非敏感、不透明的规范 UUID v4（小写比较），表示该端点**有效授权来源及其材料**的修订。新认证与借用请求中目标及每跳必填，缺失或非法 → `400 invalidRequest`（`reason: "authGrantInvalid"`）。不得由原始材料或其普通摘要生成，不得用空串或固定默认值建立可复用身份。其他请求（plan、纯 resume、local、peer）可出现但不参与任何判断，也不得为填充它读取材料。必填规则适用于客户端声明的目标与跳板；由 Go 从 ssh_config 等本机配置解析生成的跳板（现 `proxyjump.go` 的 `proxyjump-N`），其稳定来源标识与有效来源修订由 Go 在唯一声明构造器内确定，覆盖实际别名、有效配置及可验证的身份来源变化，不得以跳板序号或每次规划生成的随机数代替；无法验证完整来源身份时不发布可复用授权，按相应引擎能力边界执行。QuickConnect 的临时记录 ID 在同一次授权动作内稳定，Go 不得在借用重建声明时生成新的临时 ID。
2. 由平台注册表维护：已保存记录（服务器、跳板）各自一个，跨 `connectionTarget()` 调用稳定；独立临时授权动作（QuickConnect 一次用户动作、OneTimeOverride）各自生成。变化规则：

| 操作 | 更换 |
|---|---|
| 修改显示名、备注、终端尺寸、locale | 否 |
| 同路径换钥、证书轮换、密码或口令更新或清除 | 是 |
| 身份档案 A → B、认证来源或策略变化 | 是 |
| 新的 OneTimeOverride / 新的 QuickConnect 动作 | 是 |
| 同一 QuickConnect 动作跨业务使用 | 否 |
| 共享跳板被不同目标引用 | 同一跳板记录同一修订 |

3. Go 侧唯一声明构造器（`AuthDeclaration`，外跳 → 内跳 → 目标）同时产出请求约束与 AuthIdentity 的声明部分，覆盖：稳定记录 ID、`credentialRevision`、host、port、username、`sshConfigAlias`、实际解析后的代理命令与跳板别名、认证策略、期望公钥、完整证书指纹与证书要求、外部 keyRef、agent 选择策略、TrustName/TrustPort/TrustScope 与信任修订、peerNodeId、peerService、账号授权域及代次、引擎。删除对 Target JSON 的摘要（`connsvc/auth_grant.go` `targetConstraint`）。
4. 公钥因子记录实际被接受的公钥指纹、完整证书指纹及适用 keyRef，不区分 inline、agent、文件等获取渠道；授权来源、来源修订、选择策略、证书要求属于声明。要求证书时，候选过滤、认证调度、握手接受三处均须满足证书策略，禁止裸钥或其他因子绕过（独立 MFA 除外）。
5. AuthIdentity 的实际因子只包含可确认参与成功认证的因子（K7）；已发送但被拒绝的因子不进入身份。存在无法可靠归属且影响身份等价判断的成功认证步骤时，必须保留「身份不可完整证明」状态，禁止将其简化为已知因子的子集用于恢复、合并拨号或跳板借用；已认证原传输的使用权限仍由对应 Grant 与实际传输代次约束。
6. 跳板转运借用（B.18-1）的条件：同一账号、实例、Caller；完整前缀声明逐跳相等（含 `credentialRevision`）；对应转运授权及其实际传输代次有效（K8）；本次未提出冲突材料或新的显式身份要求；本次若提供材料，其内容须与已接受因子一致（口令标记相等、私钥/证书指纹相等）。缺少 inline 材料本身不构成一致性证明；只剩未限定 agent 且无法证明原来源仍有效时新认证。

##### K2 路由判定（新错误码 `needsSSHAuthorization`）
1. 适用请求：`POST /v1/conn/ticket`，`kind ∈ {monitor, sftp}`，`target.peerService == "hostSSH"`，`target.engine` 为空或 `auto`，且**不带** Instance、Offer、Handle、`configVersion`、`credentials`。其他需要 SSH 却缺证明的请求仍为 `400 authGrantInvalid`。
2. Go 按实际 `kind` 规划（`PlanFor`，不得使用默认 PTY 规划）：peer → 正常签票（`TicketResponse` 不变）；需要本机 SSH → `409`：

```json
{"code":"needsSSHAuthorization","stage":"auth","retryable":false,"message":"SSH authorization is required for this route"}
```

3. 返回 409 时不得创建 ticket、session、Pending Grant、凭据容器、提示，不得拨号或读取任何材料。
   - **Planner 零原始材料**：路由判定、自动 HOST_SSH 卸载判定、规划及有效授权借用使用统一 Planner 的无原始材料规划入口，不得读取私钥正文、私钥口令、证书正文或触发认证交互。现 `RoutePlanner.PlanFor → resolveEngines → detectOpenSSHFallback → requiresOpenSSHFIDO2 → inspectSecurityKey → readSmallKeyFile` 的私钥文件读取须改为使用已声明的非敏感元数据、公开密钥（含 `.pub`）及已取得的有效配置判断；无法仅凭非敏感信息确定引擎时进入明确的授权需求状态，不得为规划隐式读取私钥。不得为避免读私钥而随意提前选择 peer，维持已冻结的显式引擎及 FIDO2 优先级。
   - 有明确跳板链、确定不会自动卸载的 HOST_SSH 请求可直接进入授权协调器，不做探测。
4. 客户端只在授权协调器内消费该结果，每次业务操作至多转换一次，不进入通用重试、错误提示或生命周期重连。后台无交互权限时：有有效 Handle 先借用；没有则进入明确的「等待授权」状态，不弹窗。
5. 第二次（带证明）请求仍由 Go 重新规划；若此时已卸载到 peer，按 K3 处理。QuickConnect 一次性材料因此被作废时，客户端按「未实际认证」结束该次材料事务，不视为已使用成功，也不为未来借用缓存材料。这是允许的竞态容错，验收单独覆盖，不要求该情形下此前已发生的材料读取为零。

##### K3 请求模式矩阵

| 最终规划 | 请求 | 服务端行为 | `authOutcome.grant` |
|---|---|---|---|
| 本机 SSHCore 或可验证的受管 OpenSSH（R3） | 合法 Offer（± 材料） | 实际认证，原子提交授权（K8） | `active`；认证前终止则请求失败、无结果 |
| 无法验证完整身份的 OpenSSH | 合法 Offer（± 材料） | 独立认证，不发布复用授权 | `void` |
| 本机 SSH | 合法 Handle | 仅借用对应引擎及该授权自己的传输代次（K8） | 缺省 |
| 自动 HOST_SSH 卸载 peer | Offer（± 材料） | Void 该 Offer；材料在构造 ticket 前清除，不进入 session、一次性容器、诊断或对端；按 peer 继续 | `void` |
| 自动 HOST_SSH 卸载 peer | 合法 Handle | 校验 epoch、实例、Caller、账号及代次、`configVersion`、授权状态、权限及原 HOST_SSH 规范化声明；不要求 SSH 传输存活；不消耗、不改变授权；按 peer 继续 | 缺省 |
| 自动 HOST_SSH 卸载 peer | 无证明 | 直接 peer | 缺省 |
| 显式 PEER、local、纯 resume、plan、engine-options、trust、events、cwd、无启用规则的 forwards/sync | 任意证明或原始材料 | 维持原 400 | — |
| 任意 | Handle 与材料或 Offer 混用 | `400 authGrantInvalid` | — |

例外只适用于 Go 将自动 HOST_SSH 请求卸载到 peer；不得以 `engine == netd` 作为允许证明和凭据的条件。peer 业务本身仍按其访问权限校验。不支持或不会发布复用授权的引擎不得将 Handle 隐式转换为新认证请求。

##### K4 授权结果 `authOutcome`
1. 共享非敏感结构（Go `conn.AuthOutcome`，Swift `AirTTYAuthenticationOutcome`）：

```json
{"grant":"active","passwordAccepted":true,"hopPasswordAccepted":["jump-id-1"]}
```

`grant ∈ {active, void}` 必填；`passwordAccepted`、`hopPasswordAccepted` 仅 `grant == active` 时可出现（K7）。只描述本请求所带 Offer 的处置，不含证明、因子、摘要或指纹。
2. 承载位置（只在首次成功边界发布一次，后续 route 更新不得重发或重新触发激活）：

| 业务 | 位置 |
|---|---|
| PTY 新建 | `session` 控制消息新增 `authOutcome` |
| exec | 新帧 `type = 5`（`ExecFrameAuth`，UTF-8 JSON `AuthOutcome`），在首个 route 帧之前、至多一次 |
| monitor | 新行 `SM2\t{"kind":"auth","authOutcome":{…}}\n`，在首个 route 行之前、至多一次。`auth`、`route`、`error` 为本机控制消息保留类型：远端采集器输出与 peer 原始指标不得注入（保留现有重复 JSON key 防护）；客户端只接受首个 route 之前、对应本次本机 Offer 的唯一 auth 消息，重复、迟到、不应出现或结构非法均为协议错误 |
| SFTP | 处置确定前 `state`（如签票时的 `connecting`）不携带；处置确定后，仅对携带 Offer 的请求，在首次 `connected` 及其后状态、终态与可恢复快照中携带同一个不可变 `authOutcome`；裸字节流不变 |
| test、deploy-key、forwards/sync | 2xx 响应 JSON 顶层 `authOutcome` |
| Handle 请求、纯 resume、无 Offer 请求 | 缺省 |
| OpenSSH 不可验证身份（R3 前） | 携带 Offer 时 `void` |

3. 服务端收敛：本次 Offer 激活后、结果**发布点**之前失败时，netd 原子撤销仅由本次 Offer 新建的授权。发布点为：完整初始授权控制消息（PTY `session`、exec 帧 5、monitor auth 行）成功写出；维护操作完整 2xx 响应成功写出；SFTP 可重放的就绪状态与结果原子发布到事件中心。发布失败必须撤销本次新建授权；维护操作非 2xx 不携带结果。客户端未能取得或接受有效结果时按 K5 主动撤销本次 Offer。正常业务结束不得自动撤销已可靠发布的共享授权；借用业务失败不得撤销其他业务仍有效持有的 Grant。exec、monitor 收到认证帧/行后首个 route 之前失败：客户端暂存结果，只在业务启动边界确认后完成激活，否则撤销。认证成功与业务成功分别表达：`authOutcome` 只表示授权处置，业务结果由原响应表达；客户端不得从 `ok`、`statuses`、`.connected` 推断授权。
4. 客户端：带 Offer 的请求在收到 `grant == active` 前不得把 Offer 保存为 Handle；收到 `void` 释放本次 Pending 并结束这一轮等待协调；缺少必要结果（含 SFTP 终态先到、快照确认会话消失、epoch 变化、取消、超时）一律不激活，并对该 Offer 发 revoke（K5）；不重放可能已有副作用的操作。
5. SFTP：Swift 在消费 ticket 前登记该 epoch + sessionId 的等待；`openSFTP` 在 101 后等待业务就绪或失败——Offer 请求必须同时取得合法 `authOutcome`，Handle 或无 Offer 请求只要求业务就绪（`connected`）。任何终态先到、完整快照确认会话已消失或等待失效时，均不得交付可用句柄；终态携带的历史 `active` 不得使此前未完成的客户端激活。R2 现有「收到首个服务端字节即激活」删除。

##### K5 授权生命周期与撤权
1. 状态：`Pending ──认证成功并原子提交──→ Active`；`Pending ──取消/失效/peer 卸载──→ Void`；`Active ──原传输消失──→ Suspended ──合法 Recover 提交──→ Active`；`Active/Suspended ──撤权──→ Revoked`。Void、Revoked 为终态。Suspended 不具备普通借用权限（K6 `transportRecovering`/`transportUnavailable`）。
2. 撤权触发：客户端 revoke、配置退役、账号切换、信任修订推进（见 4）、epoch 变化。撤权在授权临界区内标记终态，随后在锁外取消关联工作：在途 AuthAttempt、提示、等待者、Recover、未消费 ticket。已经建立的业务仅可维持原有已授权范围：撤权后不得新开 SSH channel、启动新的转发入站连接、增加 monitor 采集 channel、发起恢复或扩大访问范围；账号退出、宿主权限撤销及信任安全策略要求终止既有业务时遵守更严格的原有规则。迟到成功关闭资源并以失效错误结束。不得为撤销一条授权断开其他合法主体仍在使用的共享跳板。
3. `POST /v1/conn/auth/revoke`（头 Instance + Handle，body `{}`）：
   - 证明已在本实例登记：Pending → Void（取消尝试与提示），Active/Suspended → Revoked（取消在途恢复）；204；重复撤销幂等 204。
   - 证明从未登记：在 `(epoch, Caller, 账号授权域, 实例证明摘要)` 作用域内原子登记**预撤销摘要**，204；此后同值 Offer 登记一律 `403 authGrantDenied` 且不认证。Offer 登记与预撤销检查在同一临界区。
   - 证明属于其他实例：403，不改变对方授权。
   - 认证请求进入控制面时固定其真实 Caller、账号授权域及代次；后续规划、登记、消费和提交不得因账号切换重新赋予新的授权归属。
4. 信任修订：统一在实际信任提交点（`conn/trust.go` 写入入口）推进，覆盖 HTTP accept/replace/remove/reset 与握手提示内接受变更后的主机密钥（`conn/trust_name.go`）；键为规范化 TrustName、端口及作用域。首次接受未知主机不推进；替换、删除、重置推进并撤销依赖旧修订的授权、取消旧修订上的在途尝试。Pending 提交时比较每跳信任修订。删除 HTTP 处理器中的分散推进。用户在握手中明确确认替换主机密钥时：信任提交使依赖旧修订的**其他**授权与尝试失效；发起确认的新认证若尚未在该端点提交任何用户认证因子，可在核验本次实际主机密钥、确认归属及新信任修订后进入新修订下的认证阶段（不得通过跳过自身信任修订校验实现）；已固定旧 AuthIdentity 的 Recover 不得借此改变原身份；无法安全继续时终止并按明确的新授权流程处理。
5. 容量：授权记录、终止记录与预撤销摘要设分主体配额与全局上限（实现常量，测试可注入）。达到上限时拒绝该主体的新 Offer 登记：HTTP 503，`code: "authCapacityExceeded"`，`stage: "auth"`，`retryable: false`；已有授权的借用与撤销照常。无法再登记预撤销摘要时，原子封闭该主体的新 Offer 入口（等同拒绝）并仍返回 204，不得返回虚假成功、不得通过 LRU、短 TTL 或重新 hello 删除仍可能生效的防重放记录。分主体封闭状态本身纳入容量预算；无法安全建立分主体封闭时使用有界的全局新授权封闭，已有授权仍可撤销。204 仅在已登记预撤销摘要或已确定永久拒绝该作用域后续新 Offer 时返回。容量耗尽不得自动重启 netd、断开既有合法业务或循环执行 hello。恢复容量须 netd 重启（新 epoch）；长期运行下的授权域轮换记 BACKLOG（N3）。
6. 锁序：授权注册表锁 → 池锁，单向；禁止持池锁回调授权函数（现 `pool_transit.go` 路径须改）。临界区内不做网络 I/O、提示、agent 签名或等待 flight。

##### K6 错误与重试

| 结果 | HTTP | 客户端行为 |
|---|---|---|
| `invalidRequest` / `authGrantInvalid` | 400 | 程序错误，不重试、不读材料 |
| `policyDenied` / `authGrantDenied` | 403 | 不自动重认证、不读材料、不弹窗；若为本实例 Handle 则退役该 Handle |
| `needsSSHAuthorization` | 409 | 仅 K2 内部转换 |
| `authCapacityExceeded` | 503 | 显示错误，不重试 |
| `authRequired` `reason: transportRecovering` | 沿用 authRequired 现状态码 | 不 revoke、不重认证；按「恢复中」呈现，可由用户重试 |
| `authRequired` `reason: transportUnavailable` | 同上 | 授权 Suspended 且无进行中的恢复或恢复失败；满足下方三条件时一次明确新认证 |
| `authRequired` `reason: configVersionChanged` | 同上 | 退役原授权及原快照，当前操作返回失效，不自动换取新版本；只有基于当前有效目标重新发起的明确操作才能建立新授权 |
| `authRequired` `reason: credentialsRequired` | 同上 | 新认证或恢复缺材料；按交互策略提示或等待授权。不得重复提交已被拒绝的密码，不得让 OneTimeOverride 自动回退到已保存来源 |

- 借用遇 Suspended 且已有合法 Recover 在进行时，netd 等待恢复结果：等待时间取请求剩余期限与服务端固定恢复等待预算的较小值（无请求期限时用预算）；等待不持授权锁、池锁或可能阻塞提示处理的控制资源；等待期间响应撤权、取消与 epoch 变化。恢复提交 → 借用继续；恢复失败 → `transportUnavailable`；超时 → `transportRecovering`，不取消其他主体或业务仍在使用的 Recover。客户端 HTTP 超时必须大于该预算。普通 Borrow 不得启动 Recover。
- 原授权进入 Suspended 后，恢复资格判定、恢复 flight 建立及「允许新认证替代」的决定在同一授权状态机内协调：存在仍可执行的原身份恢复时，不得仅因 flight 尚未登记就返回 `transportUnavailable` 允许并发替代认证；明确转入新认证后，旧恢复不得迟到提交。
- 自动重认证三条件同时满足才允许，且每次用户操作至多一次：原因允许（仅 `transportUnavailable`、`credentialsRequired`）；交互策略允许（前台，或后台已有平台静默材料）；确认无业务副作用（exec 命令未发送、SFTP 未执行操作、deploy-key 未写入、forwards 未生效）。
- 删除 `ConnectionClient+Authorization.swift` 中 `.authRequired` 与 `.policyDenied` 一律淘汰并重认证的分支；观察到 `transportRecovering` 时不得撤销 Handle。
- WIRE.md §12.1 「`configVersion` 不符 → 403」改为 B.18-4 的 `authRequired`（`reason: configVersionChanged`）。

##### K7 材料使用确认
1. Go 使用 `ssh.ClientConfig.AuthCallback`（x/crypto v0.55.0）实现唯一认证调度器：每次认证尝试只返回**一个**候选（一个 signer 的 publickey、一个密码、一轮 keyboard-interactive），依据下一次回调中 `TriedMethods`（失败）与 `PartialSuccessMethods`（部分成功）的增量及握手最终成功，把结果归属到具体候选。删除以 `sentFactors()` 作为实际身份的做法。
2. 因子分类：已提供、已发送、部分成功、最终成功、无法证明。只有部分成功或最终成功的因子进入 AuthIdentity（K1-5）。唯一认证调度器控制全部可用候选及终止状态：不得保留在 `AuthCallback` 返回空候选后仍会由 `ClientConfig.Auth` 默认逻辑继续执行的独立备用认证列表；初始 none 成功、零问题挑战、回调错误及认证终止均不得归属到尚未实际提交的候选。
3. `passwordAccepted` 仅确认本次唯一关联的密码候选获得可验证的认证接受结果，且整个认证最终成功。标准 SSH `password` 方法按该次尝试的实际成功或部分成功判定。keyboard-interactive 按**完整方法交换**判定，不能按单次 challenge 回调判定；仅凭提示文字或关闭回显不得认定密码已被独立接受。无法可靠证明、存在多个回答或多个候选时不确认保存（`false`）。已识别的密码仍执行一次性门控，并在成功的方法内按身份策略保留受保护标记；OTP 不进入身份。此限制只影响自动保存与身份证明，不影响常规 keyboard-interactive 登录。
4. 下列情况必须为 `false` 或缺省：借用旧传输；借用已认证跳板前缀；peer 卸载；未验证的 OpenSSH；agent 或密钥成功而人工密码未被采用；被拒绝的密码；无法区分哪个候选成功。每端点每次认证至多一个待记住的密码候选；多个候选时 `false`。
5. 显式密码覆盖（OneTimeOverride）：在有效认证声明中表达「必须使用密码」——由目标 / 跳板的 `authMethod: "password"` 表达，netd 据此禁止 agent、密钥等独立因子替代（附加 MFA 允许）；密码错误即认证失败。不得根据是否附带 password、修订值变化或客户端 UI 状态猜测。原策略要求证书时不得被隐式取消，无法同时满足的组合在认证前明确拒绝。「用户选择记住」与「显式强制密码认证」是两件事：认证过程中收到的密码提示可能是 MFA 第二因子，不得因用户勾选记住而修改已开始的认证策略。
6. 客户端保存密码前须同时满足：`passwordAccepted`（或对应 `hopPasswordAccepted` 含该 hopId）、原始不可变绑定与 `credentialRevision` 未变、用户明确选择记住。prompt 路径的 `passwordConfirmation` 改以同一依据判断。

##### K8 传输代次、恢复授权
1. Go 内部（不可序列化、不进 wire）：每次成功建立独立物理 SSH 传输产生新的不可复用代次；`TransportChain{hops, target}` 为实际使用的各级代次引用（借用跳板时保留被借代次）。引用不得强持完整 entry、SSH 客户端或 dialer 闭包，由池维护「代次 → 存活 entry」索引；传输移除后该代次永久失效。
2. 提交顺序：建立未发布的目标 entry → 汇集实际跳板与目标代次 → 校验 Pending、身份、信任修订、账号、取消状态 → **原子**登记 Active 授权（含 TransportChain）并发布连接 → 返回业务租约。任一步失败不得留下可借用连接或 Active 授权。现 `pool_ops.go` 先 `OnCommit` 后建 entry 的顺序删除。
3. 借用：`Pool.Borrow(ctx, authority, sessionMeta)`，`authority` 只能由授权注册表的可信入口产生；授权校验与租约引用增加在同一临界区；借用期间如做探活，探活后再次验证授权与同一代次；创建业务 channel 须经授权入口。原代次失效 → 授权转 Suspended，不得取得任何其他等身份传输。删除以裸 `AuthIdentity` 借用的业务入口（`Pool.Borrow(ctx, identity)`、`liveEntryLocked(identity)` 的业务用途）。
4. 会话参数：传输只持认证与连接属性；持久会话名、locale 等取自每个业务租约本次请求。
5. `RecoveryAuthority{originGrant, originTransports, recoveryVersion, identity, owner, permissions, lifetime}`：仅由已获授权的长期业务派生；不携带原始材料；不能转为 Handle；不能仅凭 sessionId、PTY ID 或 Identity 创建；配置退役、账号变化、信任失效、相关撤权或业务结束时失效。恢复提交原子检查：同一原授权、仍 Suspended、原代次与 `recoveryVersion` 未被替换、账号/实例/配置/信任修订仍符合、恢复身份全等、本业务恢复权仍有效；成功则把该授权更新到新 TransportChain 并 `recoveryVersion + 1`（Suspended → Active）。并发恢复只允许一次有效提交，其余等待者重新校验自身权限后取得已提交的传输引用；禁止唤醒后按 identity 搜索。不重绑其他等身份授权。**连续恢复**：长期恢复权与单轮恢复尝试分开表达——每轮 Recover 固定原授权当前代次和 `recoveryVersion` 作为本轮不可变输入；成功时在原子提交新代次的同时，为仍有效的长期业务更新可用于下一轮的内部引用；旧轮次不得再次提交。至少验证连续两次断线恢复。
6. 恢复 flight 按「账号及代次 + Caller + 实例 + 完整 AuthIdentity + 原授权归属 + 兼容恢复权限」分组；flight 生命周期不得直接绑定首个发起业务的请求 context；单个等待者取消不影响其他有效等待者，全部有效参与者退出后才终止共享尝试；依赖已失效交互授权或材料来源的尝试必须终止，禁止借其他等待者存活继续使用已撤销的来源。复用同一传输的多个业务共同观察代次失效，由同一 flight 协调恢复，避免各自启动未协调的恢复。
7. 业务恢复权：

| 业务 | 内部恢复 |
|---|---|
| 托管 SSHCore PTY | 原身份恢复，平台补材按 B.10、R4 |
| monitor | 原身份非交互恢复 |
| 转发 | 原身份非交互恢复，缺材料锁定 `authRequired` |
| SFTP | 原流结束；新开重新验证 |
| exec、deploy-key | 不自动重放 |
| 纯 resume | 只获附着权限 |
| 跳板 | 仅对应前缀转运 |

##### K9 Swift 授权协调
1. `AirTTYAuthorizationLease`（不含原始材料）：`operationID`、不可变 `snapshot`（绑定、`configVersion`、各端点 `credentialRevision`）、协调器 `generation`、`reference ∈ {pending(offer), borrowed(handle)}`、线程安全的 `lifetime`（取消、失效）。`AuthProof` 只驻内存，禁止日志、序列化、Fake 调用记录。删除现 Lease 持有带材料 `mode`、`AirTTYAuthActivation` 与 SFTP 句柄长期持有材料的结构。
2. 用于认证交付的 DialCredentials 及编码缓冲只存在于 leader 的「读取 → 编码 → 发送」短作用域，发送后立即释放。**唯一例外**：用户明确选择记住的单个密码候选，可由独立的一次性保存事务短暂持有，仅绑定原操作、端点、候选和不可变快照；收到可信确认（K7-6）后原子保存，取消、失败、退役、超时、未采用或归属不明时立即销毁；保存事务不得进入 Lease、业务句柄、长期任务、注册表或恢复路径。
3. 协调器在读材料**之前**登记 Pending Offer，以便退役时能撤销它。
4. 统一流程：**业务发起时**固定原始目标及不可变非敏感绑定（无需读材料）→ 能力校验 → K2 路由判定（仅适用请求）→ 再次验证原绑定 → 在同一原始绑定下 acquire 或排队 → leader 按需读材料 → 再校验 → 编码 → **socket 实际写入前**校验（贯穿 `AirTTYHTTPClient` 异步 `transport.connect()` 之后的写入点）→ 释放材料 → 等待业务结果 → 原子校验并交付。
5. 迟到成功统一：拒绝交付 → 关闭本次业务资源 → 关闭未消费 ticket → 撤销本次无效授权 → 返回授权失效错误。修正 `P209R2AuthorizationTests.swift:284–312` 的错误预期。
6. 退役与材料变化：注册表在任何认证材料实际写入成功后（保存/清除密码与口令、生成/导入/替换密钥、证书轮换、手动跳板材料写入，含后续配置保存失败的部分写入）立即更换受影响端点的 `credentialRevision`、递归退役依赖服务器与跳板的快照、取消 Pending、revoke Active；非认证字段变化不撤权（B.19-4）。外部文件原地变化覆盖平台已观察到的变化与下一次实际解析时发现的变化，不要求轮询。持久化不可变修订仍归 R4。
7. 来源分组：已保存未覆盖 → 共享 Bound 快照（含 macOS 测试连接、部署公钥，不再 `registry: nil`）；显式覆盖 → 独立一次性动作并保留原记录失效关联，即使存在有效 Handle 也须用覆盖材料实际认证（K7-5）；临时连接在同一用户动作内共享临时记录。leader 被用户取消 → 同轮等待者一并结束，不再次询问。
8. 提示确认关联发起请求时的不可变绑定，不从当前注册表重建。
9. 不得按 UUID 重新取得更新后的记录替代原请求；旧记录的授权迁移走受控的快照替换流程，仅允许迁移本身产生的已验证修订变化。HOST_SSH 规范化：仅对无跳板、确实连接 peer 自身 SSH 服务且使用动态端口的 HOST_SSH 允许规范化占位地址与端口；存在跳板时最终实际端点必须参与验证；缺失、循环或无法解析的跳板链不得签发有效绑定；编辑器及存量业务必须持有原始快照。所有决定凭据读取、继承、覆盖、保存、删除与授权分组的调用方（含 `hasSameAuthenticationTarget` 的现有使用点）迁移到规范化声明与不可变绑定校验；仅用于展示比较的旧辅助留 BACKLOG（N5）。注册表观察者的解绑与旧 Task 写新客户端状态的防护本轮完成（N2 授权部分）。
10. Fake / 协议替身与真实实现同一行为矩阵（K2–K6），由共享 golden 驱动。

##### K10 能力、golden 与归属
1. 新能力 `conn.authOutcome`：本机控制面必需能力，依赖 `conn.credentialSplit` 与 `conn.authGrant`，不进入 PEER 能力要求。netd 在本节相关请求、授权、结果及失效语义完整实现后声明。Swift 在读取、编码和发送材料或证明**之前**验证能力，缺失时进入 `upgradeRequired`（`target: "localNetd"`），零取材，不得根据字段存在与否猜测支持情况。同步更新 A.5 能力表、控制面 baseline、降级 hello golden 及能力数量断言。无已发布用户，不保留旧端分支。
2. 新增 golden（`mesh/conn/testdata/contract/p2-09/`，R1-W 唯一写入，R2-W 只读并在 Swift 注册表登记，主代理核对磁盘、Go 注册与 Swift 注册数量一致）：`target.credentialRevision.json`、`ticket.monitor.routeProbe.request.json`、`error.needsSSHAuthorization.json`、`error.authRequired.{transportRecovering,transportUnavailable,configVersionChanged,credentialsRequired}.json`、`error.authCapacityExceeded.json`、`pty.control.session.authOutcome.json`、`exec.frame.auth.json`、`monitor.auth.json`、`events.state.sftp.authOutcome.json`、`{test,deploy-key,forwards.sync}.response.authOutcome.json`、`hello.response.authOutcome.json`。反向 golden：Offer → `void`；Handle / 无 Offer 无 `authOutcome`；`void` 非法携带密码确认；未知、重复或不属于本次声明的 `hopPasswordAccepted` ID；能力缺失；非法 `credentialRevision`；自动 HOST_SSH 无材料探测的 monitor 与 SFTP 两种请求。现有 stream golden 只覆盖 JSON payload（WIRE.md §6），另需跨端 wire 序列集成测试证明 exec 帧类型 5、monitor `SM2\t` 前缀与首行顺序、缺失 / 重复 / 乱序结果的处理。
3. `mesh/conn/WIRE.md` 由 R1-W 同步本节（§2 路由表与错误码、§3.3 帧 5、§3.5 auth 行、§3.6 SFTP 结果、§4 state 字段、§12.1）。
4. 职责迁移：

| 职责 | 归属 |
|---|---|
| K1–K8 Go 实现、golden、WIRE.md、e2e 脚本迁移 | 返工 1 · R1-W |
| K1–K9 中全部 Swift 侧实现（端点修订 wire、授权声明、来源分组、协调器、结果消费、协议替身与 golden 登记；SSHCore 与 peer 路径的 `authOutcome` 接入、SFTP 结果等待）、iOS P0-4、MAS 测试迁移 | 返工 1 · R2-W |
| OpenSSH 受管 master 的可验证激活与其 `authOutcome`；R3 卡 §5.1 未被返工 1 覆盖的全业务授权闭合、§5.2 后台转发、§5.4 旧 PEM/helper/临时身份文件、§5.5 认证诊断与业务 stderr、§5.6 exec 输出；允许修改实现上述职责所需的 Swift 授权结果接入与 golden | R3（原「禁止修改 App/Packages」对此放开；已由返工 1 完整实现并验收的通用授权结果协议不再重做） |
| B.10 附着态恢复、macOS 不可变凭据修订与持久化事务、跨平台总验收 | R4 |

### 补丁 D · A.4 之后新增冻结错误码 `helloRequired`（Claude 2026-12-23，起因：NETD-single-instance 质询 3）
- **问题**：netd 被替换（升级、重启或单实例接管）之后，新实例不认识这个客户端的 `AirTTY-Instance`，中间件就以 `invalidRequest` 拒绝请求。客户端分不清这是「请求没有执行」还是「请求出错」，按「不重放」的规则只能失败。于是升级后第一次 ensure 必然显示「启动失败」，用户在实机上看到「本地组网……登不上去」。
- **服务端**：非 hello 的控制面请求，如果只带一个 `AirTTY-Instance` 且本实例不认识它，返回 `helloRequired`：HTTP **428 Precondition Required**，`retryable = true`，`stage: channel`。同时带多个 `AirTTY-Instance` 头仍返回 `invalidRequest`（这是客户端缺陷）。
- **语义保证（冻结）**：`helloRequired` 由中间件在调用任何业务处理之前返回，表示**请求没有执行**。这是客户端可以重放的唯一依据。
- **客户端（`AirTTYControlNegotiator.open`，唯一所有者）**：收到 `helloRequired` 时作废当前 hello，回到 `unnegotiated`，执行一次 `ensure()` 重新握手，然后**原样重放该请求一次**。重放后如果仍然是 `helloRequired`，就作为错误抛出，不循环。其他任何错误码都不重放（A.6 的「不重放可能有副作用的请求」规则不变；`helloRequired` 不属于那一类，因为请求根本没有执行）。
- **同步修改**：Go `conn.ErrorCode` 冻结集合、`Valid`、`Retryable`、`errorStatus`；Swift `AirTTYConnectionErrorCode` 与解码；`ConnectionInvariantTests` 的错误码数量与重试分类；`WIRE.md` 错误表。

### 补丁 E · netd 单实例（Claude 2026-12-23）
- `<state-dir>/netd.lock`：netd 在读身份、绑定控制 socket、连服务端之前，先对这个文件加 `flock(LOCK_EX|LOCK_NB)`，进程结束时由内核释放。文件内容是持有者的 pid，只用于诊断，是否持有以锁本身为准。
- 拿不到锁时 `sshmon-netd daemon` 以退出码 **75** 退出，什么都不改动。App 遇到 75 时回到复用步骤，最多再拉起一次。
- 控制 socket 路径只由发布它的 listener 删除，并且只在路径仍指向自己那个 socket（dev+inode 相同）时才删。

### 补丁 E.1 · 以持锁者作为 netd 身份（Claude 2026-12-23，起因：NETD-single-instance 只读审查第 1、4 条）
- `<state-dir>/netd.lock` 的内容从「仅供诊断」升级为契约：持锁者在拿到锁之后、绑定 socket 之前，写入自己的 pid（十进制，以换行结尾）。
- App 的 ensure 只有一个判定入口：**先确定持锁者，再给它分类**。
  - **持锁者是谁**：用 `flock(LOCK_EX|LOCK_NB)` 尝试一下这把锁（拿到就立即释放）。拿得到，说明没有持锁者。拿不到，就读文件里的 pid，并核实这个 pid 的可执行文件是 sshmon-netd；核实不了就视为没有可信的持锁者，等到截止时间。
  - **复用**：持锁者在截止时间内能应答 status，协议兼容，并且是当前构建。
  - **替换**：持锁者在 hello 或 status 阶段返回 `upgradeRequired(localNetd)`，或者是旧构建，或者到截止时间仍没有应答。替换的做法是先停掉持锁者，等它退出，再拉起一次。
  - **拉起**：没有持锁者。
  - 拉起之后如果收到退出码 75，就回到「确定持锁者」重新判定。整个 ensure 最多拉起两次，不会循环。
- 握手阶段返回的 `upgradeRequired(localNetd)` 表示「有一个可达但不兼容的持锁者」，不能当作「不可达」处理。

### 补丁 F · netd 生命周期：只通过 socket 对话（Claude 2026-12-23，用户已批准；**撤销补丁 E.1**；设计见 `cards/NETD-single-instance.redesign.md` v2）
- **E.1 作废**：锁文件中的 pid 只用于诊断。App 不试锁、不读 pid，也不按 pid 给它没有拉起的进程发信号。
- **等锁**：netd 在 `<state-dir>/netd.lock` 上阻塞等待，最长 `--lock-wait`（默认 10 秒；测试可以传更小的值）。拿到锁之后才读取 identity、绑定 socket。等满仍拿不到，就以 75 退出（`ExitCodeStateDirLocked` 不变）。
- **hello 构建身份**：`ControlHello` 新增 `build`，内容是 `{"executableSHA256":"<hex>"}`。netd 启动时对 `os.Executable()` 解析符号链接后的文件计算一次，计算失败则启动失败。App 用打包进来的 sshmon-netd 文件的 SHA256 与它比较（同一个 App 进程内按 dev+inode+mtime 缓存）。删除 `NetdImageIdentity`。
- **版本豁免**：控制中间件只对 `GET /v1/conn/hello` 和 `POST /v1/shutdown` 这两个精确的方法+路径跳过协议版本检查，其余请求的语义不变（helloRequired 等）。从本补丁起，这两个端点的请求和响应结构跨版本冻结：以后只能新增可选字段。
- **`POST /v1/shutdown`**：路由不变，只在本机控制监听器上提供。请求体为 `{"expectedInstance":"<hello 返回的服务端 epoch>","ifIdle":true|false}`。
  - `expectedInstance` 与本实例不同：返回 409 `instanceMismatch`，不退出。App 重新探测，不自动重放。
  - `ifIdle=true` 且存在活跃 PTY 会话：由 netd 原子判断，返回 409 `busy`，不退出。判断之后、退出之前不得再接受新会话。
  - 成功：返回 200 `{"ok":true}`，随后执行 Close（锁最后释放）。
  - 新的错误码 `instanceMismatch` 和 `busy` 都是 409，不可重试，stage 为 `channel`，需要写入 WIRE.md。
- **升级方向**：`upgradeRequired.upgrade.target` 的取值 `app` 和 `localNetd` 在 Swift 侧必须分别映射（Go 已经在区分）。`app` 表示 App 太旧：显示「请更新 AirTTY」，不替换 netd。`localNetd` 表示 netd 太旧：走替换流程。
- **App ensure**（唯一入口）：
  1. 每次探测都做一次新的 hello，不使用协商缓存。
  2. 兼容且构建相同：复用。
  3. `localNetd` 或构建不同：先确认还剩拉起额度，再发 `shutdown{expectedInstance, ifIdle:true}`。`busy` 时进入现有的延迟升级，返回复用。成功后拉起。
  4. 没有应答：拉起；如果以 75 退出，显示横幅「后台服务无响应」，并提供用户确认后执行的「重启后台服务」（LaunchAgent 模式下执行 `launchctl kickstart -k`，否则提示用户到活动监视器处理）。
  5. 每次 ensure 最多拉起 2 次。`autoLaunch=false` 或 MAS 只 attach。关闭期间不拉起。
  6. 只能给本 App 拉起、尚未回收的子进程发信号，而且只在这个子进程对 socket 完全无应答时。
- **崩溃恢复**：链路断开期间，`MeshDaemonController` 按 1、2、5、10、30 秒做有界退避 ensure，之后每 30 秒一次。链路恢复、App 关闭或用户主动停止时取消。只有一个退避任务（由 controller 持有）。

### 补丁 F.1 · App 侧：launchd 是 netd 生命周期的唯一所有者（Claude 2026-12-23，用户已批准「改用 launchd 管 netd」；替换补丁 F 中「App ensure」「崩溃恢复」两条，Go 侧条款不变）
**原则**：App 不按 pid 给任何进程发信号。App 只做三件事：注册、对话、请求退出。

**运行模式**：每次 ensure 只判定一次，三选一。
1. **托管**（Direct 正式路径：默认路径，且打包了 plist）。
   - 启动时执行 `SMAppService.agent(com.airtty.netd.plist).register()`。
   - 状态为 `.enabled` 时，执行 `launchctl kickstart gui/<uid>/com.airtty.netd`（不带 `-k`），然后 hello。
   - 状态为 `.requiresApproval` 时，显示横幅「允许 AirTTY 在后台运行，关闭窗口后会话才能保留」，提供动作「打开登录项设置」（`SMAppService.openSystemSettingsLoginItems()`）。在用户批准之前，本次改用「随 App」模式。
   - plist 的 ProgramArguments 增加 `--lock-wait=forever`：被 launchd 拉起的实例遇到锁冲突时一直等锁，**不会以 75 退出**，所以不会每 10 秒被反复拉起，旧持锁者退出后自动接管。对应的 BACKLOG 条目「LaunchAgent 在 75 时每 10 秒空转」随之关闭。
2. **随 App**（未批准；非默认路径，即测试和开发）。
   - 先 hello。只要有实例应答就用它，不再拉起。
   - 无应答时拉起子进程 `sshmon-netd daemon --exit-with-parent`：netd 监视 stdin 管道，读到 EOF 就执行 Close。App 退出或崩溃时管道自动关闭，**不需要发信号**。
   - 子进程退出（拿到的是自己子进程的退出事件，确定无误）后，按 1、2、5、10、30 秒的退避重新拉起。用户主动停止或 App 关闭时取消。
   - 子进程以 75 退出（等锁 10 秒后仍被占用）时，显示横幅「另一个 AirTTY 后台进程无响应」，提示去活动监视器结束 sshmon-netd。
3. **只连接**（MAS，或 `autoLaunch=false`）：只做 hello，不注册、不拉起、不停止。

**共同规则**
- **升级**：每次 ensure 都做一次新的 hello，不读协商缓存。
  - 构建相同且兼容：直接使用。
  - `target=localNetd` 或构建不同：发送 `shutdown{expectedInstance, ifIdle:true}`。返回 `busy` 时走现有的延迟升级；成功后，托管模式执行 kickstart（不带 `-k`），随 App 模式等子进程退出后再拉起。
  - `target=app`：显示横幅「请更新 AirTTY」，不替换 netd。
- **重连**：链路断开期间，controller 只持有一个退避任务，按 1、2、5、10、30 秒做 hello 重连，之后每 30 秒一次。在托管模式下只负责重连，崩溃后由 launchd 拉起 netd。
- **无应答**：托管模式下，到截止时间仍无应答，就显示横幅「后台服务无响应」和动作「重启后台服务」。用户确认后执行 `launchctl kickstart -k gui/<uid>/com.airtty.netd`。由 launchd 发信号，App 不发。
- **App 退出**：托管模式下 netd 继续运行，会话保留；随 App 模式下管道关闭，netd 退出。
- **删除**：
  - detached 拉起路径，以及 `launchAgentUnavailable` 时回退到 detached 的逻辑；
  - 所有按 pid 发信号的路径，包括自有子进程的 SIGTERM/SIGKILL、`stopLockHolder`、`daemonStopTarget`；
  - `NetdLockHolder`、`NetdImageIdentity`、`maximumLaunchesPerEnsure`，以及 NETD-kill-recovery 新增的等待退出分支；
  - `renegotiateControl`：如果没有其他调用方，同时从 `MeshIPCClientProtocol` 中撤掉。

### 补丁 F.2 · 升级由 netd 自己负责（Claude 2026-12-23，用户批准「按你推荐的来」；**撤销补丁 F 里 shutdown 扩展、版本豁免、hello 构建身份三条，以及 F.1 的「升级」一条**；其余 F、F.1 条款继续有效）
**原则**：「能不能安全重启」和「我的程序文件换了没有」这两件事只有 netd 知道，所以由 netd 一方决定。App 不比较构建，也不请求 netd 退出。强制重启只能由用户确认后通过 launchd 执行（随 App 模式下，由 App 关闭自己的子进程管道）。

- **撤销**：
  - `POST /v1/shutdown` 恢复原有语义：无请求体，没有 `expectedInstance`、`ifIdle`，也没有 409 `instanceMismatch` / `busy`；
  - 中间件不再豁免版本检查；
  - `ControlHello` 不带 `build`；
  - App 不计算 SHA。
- **保留**：补丁 F 的等锁（`--lock-wait=<时长>|forever`）、F.1 的 `--exit-with-parent`、三种运行模式、重连退避、「无应答」横幅、零信号、删除清单。
- **netd 自重启**：
  - **检测**：启动时记下 `os.Executable()` 解析后路径的 (dev, inode, size, mtime)，之后每 5 秒 stat 一次。值变了，或者文件消失后又出现，就视为程序被替换。
  - **判断安全**：由唯一所有者 `ptyhost` 提供 `SealIfIdle() bool`。没有存活的本机 PTY 会话时，它原子地封住新建入口并返回 true；否则返回 false。
  - **安全时**：执行 Close（锁最后释放），以新退出码 **76 `ExitCodeBinaryReplaced`** 退出。托管模式下 launchd 因非 0 退出立即拉起新程序；随 App 模式下 App 收到自有子进程的 76 退出后立即重新拉起（不退避）。
  - **不安全时**：设置 `pendingRestart`。不再轮询，而是由 ptyhost 在「最后一个会话结束」时触发一次重新判断。
  - **将来**：P3-00a 会话持有进程拆分落地后，`SealIfIdle` 的语义改为「恒可重启」，不再等待会话结束。
- **状态**：`GET /v1/status` 新增可选字段 `pendingRestart: {"reason":"binaryReplaced","liveSessions":N}`，只在等待时出现；同步更新 WIRE.md。旧客户端会忽略这个字段。
- **App 呈现**：
  - `pendingRestart` 出现时，显示横幅「AirTTY 后台服务已更新，将在 N 个本机会话结束后自动重启」，带操作「立即重启…」。确认对话框写明「将结束 N 个本机会话」。确认后：托管模式执行 `kickstart -k`；随 App 模式关闭子进程管道，等它退出后重新拉起；只连接模式不提供按钮，只显示文字。
  - hello 返回 `upgradeRequired target=localNetd`（App 已更新，netd 还在等待重启）：显示同一条横幅，并加一句「重启前部分功能不可用」。
  - `target=app`：显示「请更新 AirTTY」。
- **删除**：
  - App 侧延迟升级的判断与调度（升级是否推迟，改为由 netd 的 `pendingRestart` 表达）；
  - `NetdImageIdentity`；
  - App 侧任何构建比对；
  - 补丁 F 写了一半的 shutdown 扩展、`CloseIfIdle`（改名并收敛为 `SealIfIdle`）、版本豁免、hello build，以及它们的测试和错误码。

### 补丁 F.3 · 确认后由 netd 原子重启，托管模式只用默认根目录（Claude 2026-12-23，Codex 终审 REJECT 后的裁定；在 F、F.1、F.2 基础上追加，未提到的条款继续有效）
- **`POST /v1/restart`**（新增，仅本机控制监听器）：即「立即重启」。
  - 请求体：`{"confirmedSessions":[ptySessionId…]}`，内容是确认框打开时绑定的会话集合，取自 `pendingRestart.sessions`。
  - netd 由 `ptyhost.SealIfSessionsAre(confirmed)` 一步完成判断：没有启动中的会话、当前会话集合正好等于确认集合（与顺序无关，不能重复），才封住新建入口。
    - 相等：返回 200 `{"ok":true}`，执行 Close，以 **76** 退出。托管模式由 launchd 拉起；随 App 模式由 App 立即重新拉起。
    - 不相等：返回 **409** `{"error":"本机会话已变化","code":"sessionsChanged"}`，不做任何动作。App 显示「会话已变化，未执行」。不可重试，App 不自动重放。
    - 其他错误：方法不对返回 405，请求体不合法返回 400。
  - netd 不应答时（包括 `upgradeRequired target=localNetd` 的旧 netd）走兜底：托管模式执行 `kickstart -k`，随 App 模式关闭子进程管道。确认框必须写明「将结束全部本机会话（数量未知）」。
- **`pendingRestart`**：新增 `sessions`，内容是会话 ID，已排序。`liveSessions` 等于 `sessions` 的个数。`SealIfIdle` 并入 `SealIfSessionsAre(nil)`。
- **替换检测**：
  - 程序文件的指纹在进程开始时、**等锁之前**记录（`ExecutableImage`）。
  - 同一个新文件要在连续两次检查（间隔 5 秒）中指纹相同，并且是可执行的普通文件，才判定为替换。文件缺失、仍在变化或不可执行，都视为安装中途。
- **会话数变化**：除了注册会话数变化，任何启动结束都要触发，包括启动失败释放预约、授权失效。由 ptyhost 这一个所有者发出，所以 `pendingRestart` 能在最后一个启动放弃后推进。
- **运行模式**：只有「默认根目录（`AirTTYDataPaths` 没有被 `AIRTTY_DATA_ROOT` 覆盖，且 controller 没有使用自定义路径）**并且**打包了 plist」时才可能进入托管模式，这条判定只写在模式判定一处。删除 `serves()` / `canManage`。
- **批准时已有随 App 会话**：随 App 的子进程还有会话时，继续用随 App 模式。子进程空闲后，用 `POST /v1/restart {"confirmedSessions":[]}` 原子地让它退出，再交给 launchd。不新增交接协议。在随 App 模式下有会话时退出 App，使用标准的退出确认「退出将结束 N 个本机会话」。
- **注册失败**：`SMAppService.register()` 抛错时，显示横幅「无法启用后台运行：<原因>」，带「重试」，重试会再次执行注册。不再静默降级。
- **横幅**：只有一个所有者（`netdNotices`），按优先级排列：重启和升级提示在前，待批准等在后，同时存在时都显示。
- **删除**：`--watch-ppid` 和父进程 PID 看门狗。父进程的生命周期只剩 stdin EOF 一种机制。`go test` 下没有给出 `--state-dir` 和 `--control-socket` 时，daemon 命令拒绝运行，测试因此碰不到用户的默认路径。

### 补丁 G · ACC M0 协议主版本与能力协商修订（2026-12-26 冻结，以 [`ACC-00-interface.md`](ACC-00-interface.md) 为准）
依据：`design/mesh-membership.md` v4（D12、PB-6），用户确认无外部存量用户，采用单一主版本闸、不保留按字段猜版本的兼容降级分支。

- **主版本分配、无副作用协商与提升时机**：
  - 本机控制面协议：`ControlProtocolVersion = "3.0"`、`ControlMinProtocolVersion = "3.0"`（替代当前 `2.0`）。
  - 对端流协议：`PeerControlProtocolVersion = "2.0"`（替代当前 `1.0`）。
  - 协调服务端：新增无副作用 `GET /api/v1/hello` 与请求头 `AirTTY-Coordinator-Protocol: 2.0`，旧服务端或旧客户端在任何认证/注册/共享副作用前明确返回 `upgradeRequired`。
  - **提升时机（避免主干空宣称）**：M0（`ACC-00-F/G`）仅新增 ACC 契约类型、错误码与 golden 文件，**不修改 `mesh/proto/control_protocol.go` 现行 `2.0` / `1.0` 常量**；主版本常量在 `ACC-01-I` 装配完成全部调用方迁移的同一批次中原子提升。
- **`PEER_HELLO` / `PING_DIAG` 与业务授权拆分**：
  - `PEER_HELLO`（传输协商）与 `PING_DIAG`（最小延迟诊断）仅需已验证对端身份、**无需 `AccessID`**，不再借用 `PEER_PTY_CTRL` 授权，不触发 60 秒确认弹窗，不占用访问配额，不泄露与当前查看方无关的主机元数据或他人会话信息。
  - 业务流（`PEER_PTY`、`PEER_PTY_CTRL`、`PEER_SFTP`、`HOST_SSH`、`SUBNET_TCP`、`STREAM_LOCAL_PORT`、`PEER_METRICS`）在开流前必须先经 `ACCESS_REQUEST`（`RequestAccess → Pending/Wait/Cancel → Allowed(accessID)`）取得宿主签发的 `accessID` 与有效子作用域。
- **新增必需能力按实际落地里程碑登记（不空宣称、不跨域盲目继承）**：
  - `M1-I` 随 3.0 / 2.0 登记：控制面 `acc.remoteAccess`、`acc.accessConfirmation`；对端流 `peer.accessRequest`、`peer.accessScopedPTY`、`peer.splitCapabilities`；
  - 后续按实现里程碑补登记：`M2` 补 `acc.membership`，`M2-R` 补 `peer.relayWake`，`M3` 补 `acc.connectionScope`；`ControlCapabilities()` 与 `PeerControlCapabilities()` 停止将仅对端/仅本机 ACC 能力跨域混装；
  - 沿用 A.5 规则：所有影响授权边界、输入安全或隔离语义的能力均为必需，缺失即 `upgradeRequired`，绝不降级回旧 `AllowHostPTY` 布尔模型。
- **单一主版本闸与六方向不兼容验收**：
  - 旧 App → 新 netd（`target: app`）；新 App → 旧 netd（`target: localNetd`，复用 `NetdNotice.restartPending(featuresLimited: true)`）；
  - 旧对端 → 新 Mac（`target: peerNetd`）；新对端 → 旧 Mac（`target: peerNetd`，在开任何业务流前提示升级对方 Mac）；
  - 新客户端 → 旧协调服务端（`target: server`，本机工作照常，远端在副作用前失败）；
  - 旧客户端 → 新协调服务端（`target: app`，服务端 412 拒绝，禁止借旧接口绕过审批、退役与租约）。
- **错误语义冻结**：ACC 冻结 **19 项错误码**（18 项新增含 `totpRequired` / `twoFactorRequired`，加已有 `upgradeRequired`；`confirmationPending` 归为 `ACCESS_REQUEST` 非终态 `status: "pending"`）与全通道映射及穷举可重试分类见 `ACC-00-interface.md §3.5`；删除 `MeshDaemonController+Authentication.swift` 的 `isTOTPChallengeError` 字符串兜底。
