# P2-11-interface · 连接层契约增量：协议版本握手与凭据拆分（Claude）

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
