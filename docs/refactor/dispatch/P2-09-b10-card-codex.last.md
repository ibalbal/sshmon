# P2-09-B10 · 附着态就地重新认证实施卡（建议稿）

**核对结论：B.10 的产品目标和安全原则已经明确，但现有文本还不足以直接派发实施。** 建议 Claude 先审定下文第一部分的契约增补，再将第二部分作为 `docs/refactor/dispatch/P2-09-b10-agy.md` 派发。

本次已只读核对主工作区契约、收尾 1 派发文件、返工 1 复审，以及 `p2-09` worktree 当前未提交的 Go、Swift 和 App 代码。未修改任何文件，未运行会产生构建产物的测试。收尾 1 仍在执行，以下文件定位以当前快照为准。

---

# 一、契约充分性审查与建议补丁

## 1.1 尚需冻结的事项

| 项目 | 当前实现与缺口 | 建议裁定 |
|---|---|---|
| 能力登记 | `mesh/proto/control_protocol.go:17,86`、Swift `AirTTYControlProtocol.swift:10–16` 已登记 `conn.credentialSplit`，A.5 表内尚无新能力 | `conn.credentialPrompt` 加入双方必需能力集合，明确客户端升级错误与宿主等待认证的区别 |
| PromptKind | Go `sshcore/types.go:19–23` 使用字符串常量，`prompt_json.go` 自定义编解码。Swift `ConnectionDomainModels.swift:6–15` 当前七种 | 两端增加第八种，冻结独立字段白名单 |
| POST body | `conn/wire_prompt.go:66–106` 当前只有普通回答字段，`PromptAnswer` 又是 `sshcore.PromptResponse` 的别名 | 冻结单端点凭据结构、取消格式、错误码、互斥字段与一次性消费 |
| `attemptId` | 当前 Lifecycle 的 `attempt` 是重试次数，`ticket.sessionId` 每次重新附着都会变化 | 由 Go 为每次实际重新认证生成独立随机 ID |
| `configVersion` | Swift 已有 `AirTTYCredentialIdentityBinding` 与 revision，但尚无跨端版本标识，macOS 部分来源仅绑定静态配置 | 平台生成不透明版本，初次开流登记，后续核对实时身份与凭据修订 |
| 静默读取 | macOS 已有部分无交互查询，书签仍存在普通解析回退。iOS 普通读取没有明确禁用交互 | 冻结逐查询禁止交互、单字段读取、书签限制和不得回退的条件 |
| 多附着授权 | `stream_pty_ssh_open.go:121–137` 从 map 选 interactive 附着方，现有 Broker 主要按 prompt ID 接收回答 | 服务端验证发起实例与当前附着，确定性选择唯一应答者，并在提交时复核 |
| SSE replay | `events.go:157–252` 保留历史事件，Swift `ConnectionEventStore.swift:313–364` 同 epoch 重连可先恢复 `.up` | 增加补发完成边界，未完成补发不得触发凭据读取 |
| 无附着状态 | 已有 `reconnecting + authRequired`，但有附着方时 `authRequired` 可能结束整个托管运行 | 明确等待、重新附着、取消与真实认证失败的状态迁移 |
| 平台能力 | `FleetStore+Targets.swift:69` 明确 iOS 只支持单级跳板，现有 iOS 来源也不具备完整 macOS 证书能力 | 两跳与证书正向场景由 Go、共享 Core 和 macOS 验收，iOS 验证现有能力及安全拒绝 |

其中，**发起实例证明和 SSE 补发边界是最需要在编码前裁定的两项**。仅增加一个枚举值和一个 `credentials` 字段，无法满足复审第三节的测试要求。

还有一个执行层面的差异。当前 worktree 内的 `P2-11-interface.md` 尚未包含主工作区最新 B.9、B.10。派发时应明确以主工作区绝对路径为准。

## 1.2 建议契约补丁原文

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

# 二、可直接派发给 agy 的实施卡全文

以下正文可作为独立派发文件。前提是 Claude 已审定上面的契约增量。

---

# P2-09-B10 · 托管 SSHCore PTY 附着态就地重新认证

**执行方：agy，Go + Swift，最多两个子 agent。**

**优先级：P2-09 合入阻断项。**

**工作区：** `/Users/y/data/ios/sshmon-wt/p2-09`

**分支：** `refactor/p2-09`

在当前未提交改动上继续，必须等 P2-09 收尾 1 完成、释放文件后开始。不得重置、覆盖或重新实现前序工作。

本卡落实 `credentialRequired` 契约增量，闭合返工 1 复审第三节的附着态恢复缺口。属于 P2-09 合入前的独立实施切片。

## 0. 输入与开工条件

先读主工作区 `/Users/y/data/ios/sshmon` 下的最新文件：

1. `docs/refactor/PLAN.md`
2. `docs/refactor/TASKS.md`
3. `docs/refactor/cards/ACTIVE.md`
4. `docs/refactor/cards/P2-11-interface.md`，重点 A.5、A.6、B.1–B.10 及 Claude 已冻结的 B.10 补定
5. `docs/refactor/cards/P2-09.md`
6. `docs/refactor/dispatch/P2-09-c1-agy.md`
7. `docs/refactor/dispatch/P2-09-r1review-codex.last.md`，重点第三节八项必须测试

再读当前 worktree 的：

- `docs/refactor/cards/P2-09.progress.md`
- `docs/refactor/cards/P2-09.result.md`
- 收尾 1 的新增测试及 `phase-2-evidence/p2-09-c1-*`
- 实际未提交修改及新增文件

**开工必须满足：**

- 收尾 1 已停止修改本卡文件，交接内容可核对。
- Claude 已冻结 B.10 的能力、wire、身份来源、授权与 SSE 补发语义。
- `ACTIVE.md` 无其他卡占用本卡拟修改文件。
- 记录当前 HEAD、已有未提交文件清单与收尾 1 验收基线。

不自行修改冻结契约。发现契约与实际代码冲突，写进结果「质询」，停在相应项；继续其他不依赖该裁定的工作。

## 1. 目标与用户验收

### 1.1 有获授权附着方，材料可以静默取得

用户开着终端，SSH 链路断开。当前 PTY 需要的内联私钥、证书或已保存口令只能从平台取得。

必须做到：

- 原终端标签、分屏、托管 PTY 身份和已有输出保留。
- 自动取得正确端点所缺的单项材料，完成原会话恢复。
- 用户不需要重新打开终端或手动操作。
- 不出现 Keychain、Touch ID、Face ID、书签授权或新增认证弹窗。
- 池中仍有精确身份连接时不重新认证。
- 确需重拨时，每个需要认证的主机只完成一次有效认证。
- 底层 shell 被替换时沿用现有换代提示和输入保护。

### 1.2 确需用户输入

复用现有 `password` / `passphrase` 提示内容、交互队列及取消动作。

- `credentialRequired` 是技术提示类型，不直接展示给用户。
- 一次所需输入只出现一次。
- 不允许出现一个技术提示再叠加一个密码提示。
- 不新增 Sheet、Alert、窗口、通知类型或页面。
- 现有 `externalSign`、独立 OTP、主机信任提示继续遵守原规则。
- 取消后不自动改用其他认证方式，不启动新 shell。

### 1.3 无获授权附着方

- 进入现有「需要认证」状态，保留托管 PTY。
- 不后台索取凭据，不读平台秘密，不持续重试。
- 下一次获授权附着时恢复等待状态并只执行一次有效认证请求。
- 普通旁观者、guest、旧实例或身份失效的附着不得触发自动交付。

## 2. 范围与禁止事项

仅实现已有托管 SSHCore PTY 的附着态重新认证。

必须复用：

- `SessionLifecycle`
- `sshCorePTY`
- `PromptBroker`
- `POST /v1/conn/prompts/{id}`
- 既有控制握手与 SSE
- `ConnectionFingerprint` 和现有逐跳连接池复用
- B.9 的结构化 `externalSign`
- Swift `AirTTYCredentialSource`、绑定 registry 和已有认证提示

禁止：

1. 新增第二套重连循环、凭据轮询、并行 PromptBroker 或第二套身份摘要算法。
2. 将原始认证材料存入 PTY、session、RoutePlan、pool、长期任务、存档、诊断或持久化缓存。
3. 允许 `resume` 携带 SSH `credentials`。
4. 将后台转发改成自动弹窗或自动索取平台材料。
5. 缺少指定证书时换用裸密钥或密码。
6. 将 SSE 提供的 keyRef、host 或 serverId 直接当成 Keychain 查询授权。
7. 修改系统路由、DNS、代理、防火墙、系统 sshd 配置或用户真实 SSH 配置。
8. 改动终端渲染、存档、页面结构、分屏、SwiftTerm 或 P2-02b 其他实现。
9. 通过放宽测试、删除数量断言、跳过真实认证、增加泄漏扫描豁免过关。
10. commit、push、切换分支、重置其他人的未提交改动。

只用 Gemini 4 Neon（XHigh）。不要 monitor 子 agent。遇锁屏或系统授权弹窗只记录，不等待，不代替用户授权。

## 3. 文件归属

### 3.1 主 agent

负责拆分、跨端共享契约类型的首轮定义、执行顺序、整合、总验收与交付文档。

主 agent 先按冻结契约建立最小共享类型及编译骨架，明确交接后再由对应子 agent 接管。任何时刻同一文件只有一名写入者。

唯一允许修改的交付文件：

```text
docs/refactor/cards/P2-09.progress.md
docs/refactor/cards/P2-09.result.md
docs/refactor/phase-2-evidence/p2-09-b10-*
```

在现有进度和结果文件追加独立 `B.10` 小节，保留原始交付和收尾 1 内容。

### 3.2 子 agent A · Go

负责 Go、wire 文档、Go 测试、全部跨语言 golden、真实 sshd 夹具。

以下路径均相对于 worktree 根目录。

**能力和契约**

```text
mesh/proto/control_protocol.go
mesh/proto/control_protocol_test.go
mesh/conn/interfaces.go
mesh/conn/wire.go
mesh/conn/wire_stream.go
mesh/conn/wire_prompt.go
mesh/conn/credentials.go
mesh/conn/prompts.go
mesh/conn/prompts_test.go
mesh/conn/contract_test.go
mesh/conn/credential_structure_test.go
mesh/conn/pty_contract_test.go
mesh/conn/WIRE.md
mesh/conn/testdata/contract/p2-09/**
mesh/conn/testdata/contract/p2-11/hello.response.json
mesh/conn/testdata/contract/p2-11/hello.response.degraded.json
mesh/conn/testdata/contract/p2-11/peer.hello.response.json
```

**connsvc**

```text
mesh/connsvc/service.go
mesh/connsvc/control_protocol.go
mesh/connsvc/http_routes.go
mesh/connsvc/http_plan_ticket.go
mesh/connsvc/http_trust_prompts.go
mesh/connsvc/http_events.go
mesh/connsvc/http_util.go
mesh/connsvc/tickets.go
mesh/connsvc/sessions.go
mesh/connsvc/credentials.go
mesh/connsvc/events.go
mesh/connsvc/stream_lifecycle.go
mesh/connsvc/stream_pty.go
mesh/connsvc/stream_pty_hosted.go
mesh/connsvc/stream_pty_reconnect.go
mesh/connsvc/stream_pty_ssh_open.go
mesh/connsvc/stream_ssh_errors.go
mesh/connsvc/p2_09_*_test.go
```

允许按职责新增：

```text
mesh/conn/credential_prompt*.go
mesh/connsvc/credential_prompt*.go
mesh/connsvc/reauth_*.go
mesh/connsvc/p2_09_b10_*_test.go
```

**sshcore**

```text
mesh/sshcore/types.go
mesh/sshcore/prompt_json.go
mesh/sshcore/auth.go
mesh/sshcore/auth_keys.go
mesh/sshcore/auth_session.go
mesh/sshcore/external_signer.go
mesh/sshcore/pool.go
mesh/sshcore/pool_dial.go
mesh/sshcore/pool_handshake.go
mesh/sshcore/pool_lookup.go
mesh/sshcore/pool_fingerprint.go
mesh/sshcore/credential_prompt*.go
mesh/sshcore/p2_09_b10_*_test.go
```

**netd / cbridge**

```text
mesh/netd/control_routes.go
mesh/netd/control_protocol_test.go
mesh/netd/*credential_prompt*_test.go
mesh/mobile/runtime.go
mesh/mobile/*credential_prompt*_test.go
```

netd 的 `/v1/conn/` 已委派给 connsvc，现有 `POST /v1/conn/prompts/{id}` 已注册。优先只补集成测试；生产路由和 cbridge 仅在现有委派确实缺少冻结能力时机械接线。

允许修改上述模块中对应现有测试文件，以适配明确变更的契约。收尾 1 若已将相应实现按职责拆分到新文件，可修改同职责文件并在 progress 中登记映射。

不改 `mesh/connsvc/openssh/**` 的认证机制，不扩大到 OpenSSH 自动重新认证。

### 3.3 子 agent B · Swift

负责 Swift Core、平台凭据来源、App 接线、Swift 与 App 测试。

**共享 Core**

以下相对于 `Packages/SSHMonKit/Sources/SSHMonCore/Connection/`：

```text
AirTTYControlProtocol.swift
AirTTYControlNegotiator.swift
AirTTYConnectionHTTP.swift
AirTTYHTTPClient.swift
AirTTYConnectionRequestContext.swift
AirTTYDialCredentials.swift
AirTTYCredentialBinding.swift
AirTTYPromptPresenter.swift
AirTTYClientPTY.swift
AirTTYPTYHandshake.swift
AirTTYTerminalAttachment.swift
AirTTYTerminalAttachment+Termination.swift
AirTTYTerminalAttachmentObservers.swift
ConnectionClient.swift
ConnectionService.swift
ConnectionDomainModels.swift
ConnectionWireTypes.swift
ConnectionOperationsWireTypes.swift
ConnectionEventWireTypes.swift
ConnectionEventStore.swift
```

允许按职责新增：

```text
AirTTYCredentialChallenge.swift
AirTTYReauthentication*.swift
AirTTYCredentialPrompt*.swift
```

允许同步修改：

```text
Packages/SSHMonKit/Sources/SSHMonCore/Testing/FakeConnectionService.swift
Packages/SSHMonKit/Sources/SSHMonCore/Testing/FakeConnectionRequests.swift
Packages/SSHMonKit/Sources/SSHMonCore/Testing/FakeConnectionHandlesAndServices.swift
Packages/SSHMonKit/Sources/SSHMonCore/Testing/FakePTYSessionService.swift
```

**macOS**

以下相对于 `Packages/SSHMonKit/Sources/SSHMonSSHMac/Credentials/`：

```text
AirTTYConnectionCredentials.swift
AirTTYExternalSignMac.swift
CredentialsStore.swift
CredentialsStore+IdentityVault.swift
CredentialsStore+SSHKeyVault.swift
SSHConnectionConfiguration+Target.swift
SecureEnclaveKeyManager.swift
AirTTYReauthentication*.swift
```

App 仅允许身份失效、凭据来源及终端接线：

```text
App/macOS/App/AppModel.swift
App/macOS/App/AppModel+ServerManagement.swift
App/macOS/App/AppModel+Identities.swift
App/macOS/App/AppModel+SSHKeychain.swift
App/macOS/Mesh/MeshDaemonController+Authentication.swift
App/macOS/Terminal/Session/SSHTerminalSession+Connection.swift
App/macOS/Terminal/Session/SSHTerminalSession+ConnectionTarget.swift
App/macOS/Terminal/Session/TerminalConnectionDriver.swift
```

**iOS**

```text
App/iOS/MobileKeychainStore.swift
App/iOS/MobileAppModel.swift
App/iOS/MobileTerminalSessionController.swift
App/iOS/MobileTerminalSessionController+BridgeAndPreview.swift
App/iOS/Stores/FleetStore.swift
App/iOS/Stores/FleetStore+Targets.swift
App/iOS/Stores/AuthStore.swift
App/iOS/Stores/TerminalStore.swift
App/iOS/Stores/*Reauthentication*.swift
```

**共享 App 提示**

```text
App/Shared/InProcess/AirTTYConnectionPresentation.swift
App/Shared/InProcess/AirTTYCredentials.swift
App/Shared/ConnectionPrompts/AirTTYAuthenticationPromptView.swift
App/Shared/ConnectionPrompts/AirTTYAuthenticationPromptView+Content.swift
App/Shared/ConnectionPrompts/AirTTYConnectionPromptViews.swift
App/Shared/ConnectionPrompts/AirTTYConnectionStatusView.swift
```

视图文件只允许穷举适配、已有提示复用和真实状态接线，不改布局及界面结构。

**测试**

```text
Packages/SSHMonKit/Tests/SSHMonCoreTests/Connection*.swift
Packages/SSHMonKit/Tests/SSHMonCoreTests/P209*.swift
Packages/SSHMonKit/Tests/SSHMonCoreTests/AirTTYAttachmentSocketTestHelpers.swift
Packages/SSHMonKit/Tests/SSHMonSSHMacTests/*Credential*.swift
Packages/SSHMonKit/Tests/SSHMonSSHMacTests/*Identity*.swift
Packages/SSHMonKit/Tests/SSHMonSSHMacTests/MeshCoreTests+DaemonIPC.swift
Packages/SSHMonKit/Tests/SSHMonSSHMacTests/P209B10*.swift
App/Tests/SSHMonAppTests/*Authentication*.swift
App/Tests/SSHMonAppTests/*Credential*.swift
App/Tests/SSHMonAppTests/P209B10*.swift
App/Tests/Prototypes/*B10*.swift
App/Tests/Prototypes/run-ios-b10-reauth.sh
```

golden 由 Go 子 agent 唯一写入，Swift 子 agent 只读并登记。

### 3.4 绝对禁止修改

```text
docs/refactor/cards/P2-11-interface.md
docs/refactor/cards/P1-00-interface.md
docs/refactor/cards/P2-00-interface.md
Packages/SSHMonKit/Sources/SSHMonCore/Terminal/**
Packages/SSHMonKit/Sources/SSHMonCore/Testing/FakeTerminalPTYTransport.swift
Packages/SSHMonKit/Package.swift
Packages/SwiftTerm/**
```

其他卡占用文件、系统网络、用户 SSH 配置、产品页面布局、CI 验收判定标准均不改。

## 4. RED-first 执行规则

先补失败测试，再做对应实现。主 agent 先记录基线，两个子 agent 分别保存自己的 RED 和 GREEN 证据。

1. 每项测试必须具备可执行的行为断言。
2. 缺少新类型导致编译失败可记录为接口 RED，但必须再取得实际行为 RED。仅编译失败不能证明旧实现存在目标缺陷。
3. 已经由收尾 1 实现的安全不变量，允许记录 `BASELINE GREEN`，必须附原始测试结果并新增 B.10 路径的行为 RED。
4. 修复前后使用相同测试输入及断言。不得先实现后补写失败描述。
5. 原始日志记录测试名、失败断言、退出码、执行时间和基线版本。日志不得包含真实秘密。
6. 新增并发测试使用可控 barrier、时钟和取消点，避免依赖任意 sleep 获得偶然通过。
7. 所有结果明确区分真实 OpenSSH、Go SSH 测试服务器、socket 脚本、Fake、平台测试替身与真实平台来源。

## 5. 必须测试矩阵

下列八组逐条对应返工 1 复审第三节「必须测试」表。测试名按下列名称落地，允许用子测试覆盖参数组合。

### T1 · 内联 PEM、内联证书、外部密钥证书，目标及两跳

| 测试名 | 必须断言 |
|---|---|
| `TestP209B10ReconnectInlinePEMTargetAndTwoHops` | 目标、第一跳、第二跳分别缺 PEM 以及三者同时缺失。每个 prompt 只请求正确 hop ID 的一项。原 PTY 恢复，各主机身份正确 |
| `TestP209B10ReconnectInlineCertificateTargetAndTwoHops` | 仅缺证书时只索取 `certificatePEM`，不额外索取已有私钥；证书与原公钥匹配 |
| `TestP209B10ReconnectExternalCertificateTargetAndTwoHops` | 只索取指定 keyRef 的证书。不可导出私钥不进入回答，继续通过结构化 `externalSign` 完成真实验签 |
| `TestP209B10ReconnectEncryptedPEMRequestsPassphraseOnlyWhenNeeded` | 先取得所缺 PEM，确需解密时才请求 passphrase；同 attempt、不同 prompt；明文 PEM 不请求口令 |
| `TestP209B10ReconnectPreservesHostedPTYAndShellGeneration` | `ptySessionId` 不变，底层 shell 替换时 generation 只增加一次，按契约发换代帧，旧输入不进入新代次 |
| `testB10ResolvesOnlyRequestedEndpointAndField` | Swift 对目标、两跳分别验证读取键和读取计数，不先读整套凭据 |
| `testB10MacReauthResolvesBoundInlineAndExternalCertificates` | macOS 实际来源正确解析指定身份、书签和证书，无跨身份候选回退 |

所有正向场景用服务器端成功认证计数证明每个需要重拨的主机只成功认证一次。不能把 public-key probe 次数当成成功认证次数。

### T2 · 池命中与精确 agent 命中

| 测试名 | 必须断言 |
|---|---|
| `TestP209B10ExactPoolHitNeverRequestsCredentials` | 目标及各跳命中原摘要时，平台请求、额外 SSH 认证、额外平台读取均为 0 |
| `TestP209B10ExactAgentHitNeverRequestsPlatformMaterial` | 同一公钥的可用 agent 完成所需认证，零平台材料请求，无第二次有效认证 |
| `TestP209B10AgentMismatchCannotBypassDeclaredIdentity` | 错误 agent key 不可代替声明身份，缺声明材料时只能请求该材料 |
| `TestP209B10PoolIdentityChangedWhileWaiting` | 复用收尾 1 的显式 A 等待者与实际 B 认证竞态。B.10 不把 B 交给明确携带 A 的请求 |
| `testB10PoolAndAgentHitPerformZeroPlatformReads` | Swift 注入记录器，真正命中时 Keychain、书签及提示均为 0 |

区别池命中与 agent 命中。前者无需新 SSH 认证；后者可能完成一次实际重拨认证，但不得重复认证或额外索取平台材料。

### T3 · 无附着、分离、重新附着

| 测试名 | 必须断言 |
|---|---|
| `TestP209B10DetachedMissingMaterialWaitsForOwner` | 分离后断链，保持原 PTY，`reconnecting + authRequired`，无重试倒计时、无平台请求 |
| `TestP209B10DetachWhilePromptPendingRevokesAttempt` | 提示挂起时分离，旧 prompt 关闭一次，旧尝试撤销，原材料全部释放 |
| `TestP209B10DetachAfterAnswerBeforeConsume` | 已提交回答但认证方未消费时分离，容器清空，旧回答无法启动 shell |
| `TestP209B10AuthorizedReattachIssuesExactlyOnePrompt` | 重附着 ticket 不含 credentials，重放等待状态后仅一个有效请求，新 session 与 attempt 绑定正确 |
| `TestP209B10ResumeStillRejectsCredentials` | resume 携带材料返回 `invalidRequest / credentialsNotAllowed`，零隐式认证 |
| `TestP209B10ForwardRecoveryNeverPrompts` | 后台转发缺材料保持 `authRequired`，直到下一次合法 sync |
| `testB10ResumeDoesNotResolveDialCredentials` | resume 过程中 `dialCredentials` 调用 0 次；安装有效 handle 后才可处理新的单项挑战 |
| `testB10DetachedStateUsesAuthenticationRequiredPresentation` | 现有状态映射为「需要认证」，不出现新增弹窗 |

回归 `TestP209PasswordAReconnectScenario`。一次性密码 A 无人附着时不得被重新提交。

### T4 · 多附着方、并发回答、SSE replay、旧实例

| 测试名 | 必须断言 |
|---|---|
| `TestP209B10OnlyInitiatingOwnerCanAnswer` | owner、其他 owner、guest、显式 observe、非交互、未完成附着分别尝试，仅当前合格发起方成功 |
| `TestP209B10ConcurrentResponsesConsumeExactlyOnce` | 并发合法回答只有一个 204、一次消费、一次 `promptClosed`，其余无副作用 |
| `TestP209B10CrossSessionAttemptEndpointAndInstanceRejected` | 伪造 session、attempt、endpoint、configVersion、实例证明、附着证明分别失败，不误消耗合法 prompt |
| `TestP209B10OwnerReplacementRevokesLateAnswer` | 换附着代次后旧回答失败，新尝试仍可成功 |
| `TestP209B10ReplayAndSnapshotContainOnlySafePromptMetadata` | pending 时抓真实 SSE、snapshot 和 ring。无任何凭据及授权证明，关闭后快照不再含该 prompt |
| `testB10ReplayClosedPromptNeverReadsOrAnswers` | 同 epoch 重连先收到历史 prompt 后收到 closed，补发完成前不读秘密，最终读取和 POST 均为 0 |
| `testB10PendingReplayDeduplicatesReadAndSubmission` | pending 重放、重复事件、重复状态发布只处理一次 |
| `testB10InterruptedSnapshotAndEpochChangeCancelPendingWork` | 半份 snapshot 不执行读取。旧 epoch 延迟返回的材料不提交 |
| `testB10PromptBeforeHandleAdoptionWaitsForVerifiedOwner` | SSE 先于 PTY session 帧到达时不得读取；安装且授权确认后仅处理一次 |
| `testB10LostPOSTResponseDoesNotResendCredentialBytes` | 回答被服务端接受但响应丢失时无重复凭据提交 |

必须使用两个以上真实控制连接验证服务端授权，不能只调用 Swift Mock 的授权判断。

### T5 · 配置变更、换钥、账户切换

| 测试名 | 必须断言 |
|---|---|
| `TestP209B10HostedIdentityIncludesOrderedJumpChain` | 同 serverId 但跳板身份、地址、顺序或 peer 不同，不能附着后取得原交付权 |
| `TestP209B10WrongKeyAndCertificateRejectedBeforeUse` | 错误 PEM、公钥、证书、外部 keyRef、过期或损坏证书在使用前拒绝，无降级 |
| `testB10BindingInvalidatesOnAddressUserPeerOrJumpChange` | 改址、改用户名、换 peer、替换/删除/重排跳板后，旧来源不读取新记录 |
| `testB10SameIDKeyRotationInvalidatesExistingChallenge` | 同 UUID 替换私钥、证书或外部密钥，旧版本失效 |
| `testB10AccountSwitchRevokesPendingCredentialRead` | 切换账号后旧绑定、旧任务、旧授权证明失效 |
| `testB10ConfigurationChangesBetweenReadAndSend` | 使用 barrier 在读取后修改配置，POST 发送材料为 0 |
| `testB10IOSFleetMutationAndLateConfirmationCannotCrossIdentity` | 复核收尾 1 的 iOS 改址、迟到密码确认和落盘失败路径，旧认证不得覆盖新记录 |
| `testB10QuickConnectNeverReusesConsumedSecret` | 已耗尽的一次性输入不重新取得，不清除原内联身份声明以绕过认证 |

**验收标准为错误端点收到材料 0 次。** 同时记录各来源读取次数、实际 POST 数与服务器认证计数。

### T6 · 取消、超时、拒签、坏签名、备用认证与 OTP

| 测试名 | 必须断言 |
|---|---|
| `TestP209B10CancelStopsAllAuthenticationMethods` | 取消凭据请求后，即使密码、agent 或无问题 keyboard-interactive 可成功，仍零新增 shell |
| `TestP209B10TimeoutStopsAuthenticationAndReleasesMaterial` | 真实 pending 超时后，认证撤销，迟到回答失败，无自动重试 |
| `TestP209B10ExternalSignRefusalAndInvalidSignatureAreTerminal` | 拒签和坏签名分别终止整个尝试，验签失败产生规定认证错误，已有备用密码不能成功 |
| `TestP209B10RequiredCertificateCannotFallbackToBareKeyOrPassword` | 服务器同时接受裸密钥和密码，指定证书缺失、错误、过期时仍不得降级 |
| `TestP209B10CancelBeforePoolAndShellCommit` | 握手完成、入池前、开 shell 前分别注入取消，撤销结果不能被采用 |
| `TestP209B10IndependentOTPStillWorks` | 合法独立 OTP 仍可完成，重复 password 型 keyboard-interactive 不形成第二次口令提示 |
| `testB10CredentialPromptFallsBackToExistingPasswordOrPassphraseUI` | 只在绑定有效且需要相应输入时呈现现有口令界面，回答仍绑定原请求 |
| `testB10CancelledPromptNeverReopensOrSigns` | 用户取消后无第二个提示、后台签名或重发任务 |

所有禁止成功的路径必须检查服务器端新 shell 数量、有效认证数量及池中的可复用结果。

### T7 · 正常及异常释放、无泄漏

| 测试名 | 必须断言 |
|---|---|
| `TestP209B10CredentialEnvelopeReleaseMatrix` | 覆盖 B.4 全部释放点及 B.10 新增释放点，逐项检查容器与引用 |
| `TestP209B10RejectedAndLateBodiesReleaseImmediately` | 未授权、错 kind、跨端点、多字段、重复、超时、旧实例、畸形请求全部立即清理 |
| `TestP209B10PromptCredentialsCannotMarshalOrFormat` | Go 含材料回答无法序列化，普通格式化与调试格式不泄漏 |
| `TestP209B10CanaryPendingSnapshotReplayAndLiveHolders` | 真实认证入口、pending 快照、历史 ring、活连接、pool、PTY、日志、诊断、错误与结构白名单全部检查 |
| `TestP209B10CanaryScannerPositiveControls` | 主动注入原文、嵌套、Base64、证书二进制、私有字段、字节缓冲，扫描器全部检出 |
| `TestP209B10ServiceCloseAndBlockedAgentCancelBounded` | 服务关闭和 agent 阻塞时可有界撤销材料，不能等永久阻塞的 worker |
| `testB10SwiftCancelsAndReleasesCredentialReadTasks` | 完成、失败、取消、撤销与实例变化后，无长期任务或容器可再次取出原始材料 |
| `testB10SwiftDescriptionErrorsAndFakeRetainNoSecrets` | description、debugDescription、错误、事件状态、Fake 请求历史不持有原始材料 |

释放矩阵至少包含以下项：

```text
ticket expiry
ticket cancellation
session close
service close
pool hit
authentication success
authentication failure
handshake interruption
prompt timeout
prompt cancellation
detach
owner replacement
instance replacement
invalid answer
duplicate answer
late answer
answer queued but never consumed
```

沿用 P2-09 原七类可区分金丝雀，补充逐跳证书、外部证书、B.10 证明与绑定材料。

扫描必须在认证实际完成、连接仍存活时执行。必须显式到达 `sshCorePTY.leg`、`PooledClient`、认证状态及其他真实持有者，不能依靠跳过 `sync/atomic` 的反射扫描得出结论。

### T8 · 新旧能力混用

| 测试名 | 必须断言 |
|---|---|
| `TestP209B10ControlHelloAdvertisesCredentialPrompt` | netd 与 cbridge 均声明新能力，版本算法不变 |
| `TestP209B10LegacyAttachmentStaysAuthRequired` | 无新能力或无发起证明的附着方不能触发材料索取，原 PTY 保留安全等待 |
| `TestP209B10NetdPromptRouteUsesSharedAuthorization` | 真实 netd 控制路由经过现有认证与共用 handler，无法绕过 B.10 授权 |
| `TestP209B10PeerPTYDoesNotRequireOrForwardSSHCredentials` | 不增加对端业务能力限制，不向对端转发凭据或证明 |
| `testB10MissingCredentialPromptCapabilitySendsZeroCredentials` | hello 有 split、无 prompt，返回 `upgradeRequired(localNetd)`，平台读取、编码与凭据写入为 0 |
| `testB10MissingCredentialSplitCapabilitySendsZeroCredentials` | hello 有 prompt、无 split，同样失败关闭 |
| `testB10UnnegotiatedCredentialEventIsProtocolError` | 不因收到字段而启用未协商能力 |
| `testB10InstanceChangeInvalidatesCredentialPromptAuthorization` | 实例变化撤销旧能力、绑定及任务。旧材料不得进入新实例 |

B.9 已明确排除的 hello 与请求之间未被观察到的控制实例替换竞态维持原裁定。本卡必须覆盖已经检测到的 epoch 变化、旧 SSE 事件及迟到回答。

## 6. 实现步骤

### 步骤一 · 契约类型、能力和 golden

1. 登记 `conn.credentialPrompt`，同步 Go 与 Swift baseline。
2. 扩展 Go Prompt 常量及 Swift `AirTTYPromptKind`。
3. 实现严格的 `credentialRequired` 载荷与端点类型。
4. 扩展 `PromptRespondRequest` 及 Swift 发送模型，凭据回答使用单端点结构。
5. 普通 PromptKind 保持原 wire 格式，拒绝凭据字段混入。
6. 完成 golden 双端验证与数量登记。
7. 先展示 T8、错误 body、旧客户端能力和现有 prompt 回归测试结果，再进入认证接线。

### 步骤二 · Go 宿主授权与一次性回答

重点改造：

```text
http_plan_ticket.go
tickets.go
sessions.go
stream_pty_hosted.go
stream_pty_ssh_open.go
stream_pty_reconnect.go
prompts.go
http_trust_prompts.go
credentials.go
```

要求：

- 登记初始 PTY 认证绑定与发起证明摘要。
- 在 `AttachStream` 已取得真实 `AccessScope` 和 attachment generation 后完成授权登记。
- 将 `sshCorePTY.attached` 当前仅存 bool 的结构迁移为具备必要授权元数据的附着记录。
- 删除 `promptOwner()` 中依靠 map 遍历选择首个 interactive 附着方的行为。
- `sameHostedTarget` 当前不完整核对跳板链。为 SSHCore 恢复补足原始身份一致性，不影响 OpenSSH 既有行为。
- 发起认证尝试时创建 attempt，并为每一项请求登记精确 pending 绑定。
- 所有 B.10 回答及取消在服务端执行授权与一次性提交。现有仅按 prompt ID 的普通 `Respond` 路径不得绕过检查。
- 复用现有一次性材料容器的释放原则，避免原始材料经过通用事件与历史回答复制。
- 遵守 `Service.mu → Broker → eventHub` 现有锁序。禁止持有 Broker 锁反向获取 Service 锁，也不得在锁内执行 Keychain、SSH 网络或阻塞式 UI 操作。
- 分离、关闭、超时与并发回答具备明确的原子胜出关系。

### 步骤三 · sshcore 实际认证缺口接线

重点改造：

```text
connsvc/stream_lifecycle.go
connsvc/stream_pty_ssh_open.go
sshcore/auth.go
sshcore/auth_keys.go
sshcore/auth_session.go
sshcore/external_signer.go
sshcore/pool*.go
```

按真实认证执行顺序实现：

1. `BuildReconnectRequest` 保持无原始凭据。
2. 保留 `sshReconnectIdentity` 的目标、逐跳摘要和必要非敏感身份元数据。
3. 先做精确池查找，再做无需交互且符合原始身份的 agent / 文件判断。
4. 在实际缺项处才调用平台材料提供逻辑。禁止为尝试重连分批预取整条跳板链。
5. 每次仅为实际正在认证的目标或跳板申请对应字段。
6. 内联公钥、PEM 解密结果、公钥指纹及证书对应关系继续使用 B.5、B.9 和收尾 1 已落实的校验。
7. 外部密钥缺证书时只请求证书，签名仍走结构化 `externalSign` 并验证签名。
8. 使用收尾 1 的整体认证撤销机制。所有备用认证路径在终止条件下必须停止。
9. 认证成功后记录真实有效身份摘要，保证后续 PTY、SFTP、monitor 的精确复用。
10. 成功、失败、取消、分离及提前返回路径都释放材料。

不得新增一条先必然失败一次 SSH 认证、再带材料重新拨号的恢复路径。

### 步骤四 · Lifecycle 与 SSE

- 修订 `sshCorePTY.reconnect` 当前有 owner 时直接返回 `authRequired` 造成托管终止的分支。
- 缺材料且没有合格附着时，利用既有 `changed`、`EnvState`、context 和 session 生命周期等待。
- 不新增 ticker、轮询或另一个指数退避。
- 认证成功后的 `ReplaceShell` 顺序、`shellGeneration`、输入丢弃、route 更新与输出偏移规则保持原契约。
- 实现补发完成边界、能力订阅与技术提示过滤。
- 验证 pending snapshot、已关闭 replay、补发中断、ring overflow、慢订阅者断开与重订阅。
- SSE 保持不可变事件，不允许为了清除材料在发布后原地修改事件。

### 步骤五 · Swift Core 客户端

- 在 `AirTTYTerminalAttachment` 初次真正认证时建立身份版本与发起绑定，保留来源引用，不保留原始认证材料。
- 新建和 resume 的附着证明随现有本机控制请求发送。
- `resume` 保持零 `dialCredentials` 调用。
- 使用现有 `ConnectionClient`、`ConnectionEventStore` 和 PTY handle 生命周期，不建立第二条事件订阅恢复机制。
- 将技术提示处理放在 Core 内部的串行协调器中。
- 在 `AirTTYPromptPresenter` 形成普通展示队列前截获 `credentialRequired`。静默成功时界面完全不可见。
- 已完整协商能力、补发已完成、当前 handle 已安装、scope 和身份绑定已验证后，才启动单项读取。
- `ConnectionClient.respond` 当前需要特别检查编码顺序。B.10 必须在敏感 body 编码前完成能力及绑定检查，在实际写入前复核。
- 处理 `promptClosed`、分离、epoch 变化、账号变化、版本失效和任务取消。
- Fake 与测试记录器只保留必要的脱敏元数据、请求字段名称和计数。

### 步骤六 · macOS、iOS 与 App 接线

**macOS**

- 为保存的服务器身份、跳板身份、Identity Vault、Keychain PEM、私钥口令及书签证书提供单项静默读取。
- 复用 `CredentialsStore(allowInteraction: false)`，逐查询验证禁止 UI。
- 书签解析增加禁止 UI 与挂载的选项，自动路径不走旧的普通解析回退。
- `AirTTYExternalSignMac` 的自动路径只使用当前绑定的密钥和指定证书，禁止遍历其他身份后悄悄回退。
- `SecureEnclaveKeyManager` 静默路径明确传入 `allowUserInteraction: false`。
- 封闭服务器编辑、跳板修改、Identity 轮换及账号切换时的版本失效链路。

**iOS**

- `MobileKeychainStore` 增加单项无交互查询。
- `FleetStore+Targets` 将保存主机及现有单跳来源接入新的重新认证能力。
- `MobileTerminalSessionController` 和 `TerminalStore` 将当前来源与实际 attachment 绑定。
- 不得复用把 password、PEM、passphrase 一次全部读出的便捷方法来回答单项请求。
- 锁定、Keychain 禁止交互、配置落盘失败、切换账号、记录被删除时正确失效。
- 保持 iOS 原有单级跳板及认证能力范围。对当前平台不支持的两跳、外部证书或签名来源明确拒绝，不能伪造成功或换身份。

**共享 App**

- `AirTTYConnectionPresentation` 复用现有认证队列、焦点归属和取消动作。
- 技术提示不进入普通 waiting 列表、待办数字或后台请求弹窗。
- 需要用户输入时复用 `AirTTYAuthenticationPromptView` 现有密码/私钥口令表现。
- 不新增 Sheet 类型，不改变页面布局。
- 无授权附着时沿用 `AirTTYConnectionStatusView` 现有 `.authRequired` 与 `reconnect.authRequired` 文案。

## 7. 新增 golden 清单

全部置于：

```text
mesh/conn/testdata/contract/p2-09/
```

### 7.1 新增 14 份

| 文件 | 内容 |
|---|---|
| `ticket.pty.reauth.request.json` | 新建 PTY 的非敏感 configVersion |
| `prompt.credentialRequired.password.target.json` | 目标密码请求 |
| `prompt.credentialRequired.privateKey.hop.json` | 跳板私钥请求 |
| `prompt.credentialRequired.passphrase.target.json` | 目标私钥口令请求 |
| `prompt.credentialRequired.certificate.hop.json` | 跳板普通证书请求 |
| `prompt.credentialRequired.externalCertificate.target.json` | 指定 keyRef 的外部证书请求 |
| `prompts.credentialRequired.password.request.json` | 单字段密码回答 |
| `prompts.credentialRequired.privateKey.request.json` | 单字段 PEM 回答 |
| `prompts.credentialRequired.passphrase.request.json` | 单字段私钥口令回答 |
| `prompts.credentialRequired.certificate.request.json` | 单字段普通证书回答 |
| `prompts.credentialRequired.externalCertificate.request.json` | 单 keyRef 外部证书回答 |
| `prompts.credentialRequired.cancel.request.json` | 无凭据取消 |
| `error.upgradeRequired.credentialPrompt.json` | 能力缺失 |
| `error.policyDenied.credentialPrompt.json` | 非获授权附着方 |

全部使用测试专用假材料。授权证明及 SSE 请求、响应头通过 HTTP 集成测试检查，不写入普通 JSON golden。

### 7.2 更新现有三份

```text
p2-11/hello.response.json
p2-11/hello.response.degraded.json
p2-11/peer.hello.response.json
```

同步更新全部硬编码 hello，包括 `MeshCoreTests+DaemonIPC.swift` 中的 `meshHelloBody`。

### 7.3 注册和计数

以收尾 1 完成后的真实基线重新清点。按本次只读快照，预计：

| 项目 | 当前 | B.10 后 |
|---|---:|---:|
| `p2-09` golden | 4 | 18 |
| Swift 全量 golden | 125 | 139 |
| Go `TestAirTTYContractGoldens` 注册子测试 | 90 | 104 |
| Go 根目录 golden | 76 | 76 |
| Swift `AirTTYPromptKind` | 7 | 8 |
| SSE event type | 9 | 9 |

更新：

- Go `registerCredentialSplitGoldens`、`TestAirTTYContractGoldens`、相关类型和不变量断言。
- Swift `ConnectionContractRegistry`、`ConnectionGoldenRoundTripTests`、`ConnectionInvariantTests`、`ConnectionUnknownFieldTests`、`P209Rework1CoreTests`。
- 现有 `testR11_GoldenRegistryIncludesCertExternalSignAt125AndP209Count4` 的名称和断言同步更新。

Go 含材料回答的 golden 执行严格解码、结构语义及 `ErrCredentialsNotSerializable` 反向断言。其他合法结构执行正常 round-trip。Swift 执行合法发送模型的语义 round-trip。

非法样本由合法 golden 变异生成，至少覆盖重复键、大小写变体、未知字段、错误枚举、缺少绑定、错误 hop ID、错误 keyRef、额外材料、错误 prompt 种类及取消携带材料。不得将非法样本混入要求全部成功解码的目录登记。

## 8. 真实进程专项验收

### 8.1 Go SSH 协议夹具

复用：

```text
mesh/connsvc/p2_09_sshserver_test.go
mesh/connsvc/p2_09_fixture_test.go
mesh/connsvc/p2_09_reconnect_test.go
mesh/connsvc/p2_09_canary_test.go
mesh/connsvc/p2_09_scanner_test.go
```

覆盖目标、两跳、外部签名、证书、OTP、并发与故障注入。必须以真实 SSH 握手及服务器计数作为断言依据。

### 8.2 真实 OpenSSH sshd

新增：

```text
mesh/connsvc/p2_09_b10_sshd_test.go
```

测试入口：

```go
func TestP209B10RealSSHD(t *testing.T)
```

参考 `scripts/bench/terminal-bench.sh` 的临时 loopback sshd 启动方式。

- 仅绑定 `127.0.0.1` 随机高端口。
- 使用测试独立的临时 HOME、host key、authorized_keys、known_hosts、客户端密钥和证书。
- 不依赖用户真实 SSH 配置、生产服务器或个人 Keychain 条目。
- 不修改 `/etc/ssh`，不启动或停止系统 sshd 服务。
- 使用可控 TCP 连接中断或测试夹具持有的连接关闭模拟断线。
- 每次测试完整清理夹具进程及临时身份文件。

必须执行的子场景：

| 子场景 | 断言 |
|---|---|
| `InlinePEM` | 原 PTY 恢复，单项 PEM 请求，实际新认证成功一次 |
| `EncryptedPEM` | 只在确需解密时请求 passphrase，无重复输入 |
| `UserCertificate` | 使用指定证书成功，缺失时禁止裸钥降级 |
| `TwoHop` | 两跳和目标独立身份正确，统计各端成功认证数 |
| `DetachedThenReattached` | 无附着时保持等待，合法重附后恢复 |
| `Cancel` | 取消后新 shell 数为 0 |
| `ShellGeneration` | 原 PTY ID 不变，generation 正确递增，旧输入被拒绝 |

外部硬件签名协议用可控、实际执行签名与验签的 Go 测试来源补足。macOS Secure Enclave 的真实授权行为另列平台证据，不得将软件签名替身标成硬件实测。

专项验收显式要求真实 sshd 时，缺少可执行文件、无法启动、无可用测试身份等情况必须给出明确失败或未完成结论。禁止用 `SKIP` 获得通过记录。

### 8.3 平台真实链路

macOS 直装：

```text
App 终端驱动
→ AirTTYTerminalAttachment
→ ConnectionClient
→ netd 控制 socket
→ connsvc
→ sshcore
→ 临时 sshd
```

iOS：

```text
MobileTerminalSessionController
→ AirTTYTerminalAttachment
→ AirTTYInProcessRuntime / cbridge
→ 同一个 connsvc
→ sshcore
→ 临时 SSH 夹具
```

iOS 参考 `App/Tests/Prototypes/run-ios-concurrent-auth.sh` 建立独立 B.10 模拟器专项入口。不得直接使用旧并发认证脚本的通过结果代替本卡。

至少验证：

- macOS 与 iOS 保存的测试私钥自动恢复。
- 单字段口令请求和用户取消。
- macOS 书签不可访问。
- iOS Keychain 不可交互。
- 静默成功时零 App 提示、零系统授权 UI。
- 配置变化后无错误交付。
- 无附着的「需要认证」状态。

使用独立测试 service/account 和测试构建。涉及真实硬件、锁屏或 ACL 的场景无法执行时如实列为未验证。

## 9. 验收命令

所有命令从指定 worktree 执行。

### 9.1 Go 专项与全量

```sh
cd /Users/y/data/ios/sshmon-wt/p2-09/mesh

go test -count=1 -v \
  -run 'TestP209B10' \
  ./conn/... ./connsvc/... ./sshcore/... ./netd/... ./mobile/...

go test -count=1 -v \
  -run 'TestAirTTYContractGoldens|TestP209CredentialSplitGoldensAndSemantics|TestP209PasswordAReconnectScenario' \
  ./conn ./connsvc

go vet ./...

go test -count=1 ./...

go test -race -count=1 \
  ./conn/... ./connsvc/... ./sshcore/... ./netd/... ./mobile/...
```

并发和撤销测试至少重复 20 次：

```sh
go test -race -count=20 \
  -run 'TestP209B10(Concurrent|Detach|Owner|CrossSession|Cancel|PoolIdentity)' \
  ./conn/... ./connsvc/... ./sshcore/...
```

### 9.2 真实 sshd 专项

以下环境变量仅作为本卡新增测试夹具的强制执行开关：

```sh
cd /Users/y/data/ios/sshmon-wt/p2-09/mesh

AIRTTY_B10_REQUIRE_REAL_SSHD=1 \
go test -count=1 -v -timeout 10m \
  -run '^TestP209B10RealSSHD$' \
  ./connsvc
```

检查真实进程启动、SSH 成功认证、PTY 身份、shell 数量、输入隔离与进程清理证据。

### 9.3 Swift

```sh
cd /Users/y/data/ios/sshmon-wt/p2-09

swift test --disable-sandbox \
  --package-path Packages/SSHMonKit \
  --scratch-path .build/p2-09-spm \
  --filter 'P209B10|ConnectionGoldenRoundTripTests|ConnectionInvariantTests|ConnectionControlNegotiationTests|P209Rework1CoreTests'

swift test --disable-sandbox \
  --package-path Packages/SSHMonKit \
  --scratch-path .build/p2-09-spm
```

### 9.4 App 和 iOS 专项

```sh
./scripts/build-ios.sh
```

新增 B.10 模拟器脚本约定：

```sh
bash App/Tests/Prototypes/run-ios-b10-reauth.sh \
  "$SIMULATOR_UDID" \
  "$SSH_FIXTURE" \
  docs/refactor/phase-2-evidence/p2-09-b10-ios
```

主 agent 负责从实际可用模拟器和本卡夹具解析参数，并把最终完整命令写进结果文件。

macOS App 专项通过现有 App 测试目标执行新增的 `P209B10` 用例，记录实际构建目标、运行命令及断言输出。

### 9.5 最终门禁

```sh
cd /Users/y/data/ios/sshmon-wt/p2-09

./scripts/check-unwired-hooks.sh

./scripts/test-all.sh --track direct
```

最终要求：

- `.build/test-all/<时间戳>-<pid>/summary.txt` 明确为 **PASS**。
- 不使用 `--only` 代替验收。
- 不设置 `TEST_RUNNER_AIRTTY_NETD_KILL_FIXTURE_DIR`。
- 不复用返工 1 或收尾 1 的 summary。
- 验收使用本卡最终源码。
- B.10 专项测试和真实进程场景不得缺失。

## 10. 证据与结果文件

所有证据保存在 worktree 本地，不上传云端。

```text
docs/refactor/phase-2-evidence/
  p2-09-b10-baseline.log
  p2-09-b10-red-go.log
  p2-09-b10-red-swift.log
  p2-09-b10-green-go.log
  p2-09-b10-green-swift.log
  p2-09-b10-golden.log
  p2-09-b10-identity.log
  p2-09-b10-owner-race.log
  p2-09-b10-replay.log
  p2-09-b10-release.log
  p2-09-b10-canary.log
  p2-09-b10-real-sshd.log
  p2-09-b10-macos/
  p2-09-b10-ios/
  p2-09-b10-gate-summary.txt
```

专项日志至少记录：

- 基线 HEAD、测试命令、测试名、失败或通过摘要、退出码。
- 每个端点的挑战类型、请求次数、授权成功和拒绝次数。
- SSH 成功认证次数、shell 启动次数、PTY ID 是否保持、generation 变化次数。
- Keychain、书签、签名来源读取次数及交互次数。
- SSE 正常流、pending 快照、closed replay、旧 epoch 的处理计数。
- 一次性材料容器创建、消费、释放、未释放数量。
- 扫描范围、金丝雀分类、命中数量、正向对照结果。

禁止记录原始密钥、口令、证书、认证证明、完整请求体或能还原真实秘密的调试输出。RED 日志同样遵守此规则。

`docs/refactor/cards/P2-09.result.md` 追加：

```markdown
## B.10 附着态就地重新认证

### 基线与收尾 1 交接
### 契约版本与落实位置
### Go 子 agent 修改文件
### Swift 子 agent 修改文件
### 主 agent 整合与修改文件
### T1–T8 修复前失败、实现、修复后结果
### 真实 sshd 与平台链路
### 用户体验验收
### 删除与替换清单
### 全量命令及输出摘要
### direct 门禁 summary 路径与结论
### 未完成项
### 质询
```

T1–T8 每一项使用以下表格，不能只写「全部通过」。

| 测试名 | RED 原始证据 | 失败断言 | 实现位置 | GREEN 证据 | 结论 |
|---|---|---|---|---|---|

## 11. 必须删除或替换的旧行为

逐项确认：

- `sshCorePTY.promptOwner()` 按 map 遍历任取 interactive 附着方的行为。
- 已有获授权附着方却因平台材料缺失直接结束托管 PTY 的分支。
- B.10 回答仅凭 prompt ID 即可提交的路径。
- 原始材料进入通用可长期保留回答结构的路径。
- B.10 自动恢复中读取整套平台秘密再裁剪的路径。
- 凭据绑定失效后重新查询同 UUID 新记录的路径。
- SSE `.up` 或原始 replay 到达即可触发自动读取的路径。
- 自动书签读取失败后退回允许 UI 的解析路径。
- 指定证书缺失后改用其他证书、裸密钥或密码的路径。
- B.10 自动路径中可默认允许用户交互的 Keychain 或签名调用。

保留正常初次登录、普通认证提示、现有受支持认证方式及用户明确发起的交互能力。

## 12. 完成定义

以下全部满足才可标记 B.10 已实现待审：

- [ ] A.5、B.3、B.10 的冻结增量完整落地，Go / Swift / WIRE / golden 一致。
- [ ] T1–T8 全部具备可复核测试及证据。
- [ ] 可静默取得材料时，附着用户无感恢复，零新增弹窗。
- [ ] 需要输入时只复用一个现有口令提示。
- [ ] 无获授权附着时保留「需要认证」，无后台索取和持续重试。
- [ ] 原 PTY 身份保持，shell 换代与旧输入隔离符合原契约。
- [ ] 未授权、跨端点、旧实例、迟到和重复回答零错误交付。
- [ ] 取消、超时、拒签、验签失败零新增 shell。
- [ ] 正常和异常退出材料全部释放，扫描覆盖活连接和实际 pending 状态，正向对照有效。
- [ ] 真实 OpenSSH sshd 专项 PASS。
- [ ] macOS 与 iOS 平台专项具备真实执行证据。
- [ ] Apple 设计五维自查通过，现有认证提示的可访问性、键盘退出、单 Sheet、输入保密和交互反馈无新增 Critical / High。
- [ ] Go vet、test、race、Swift 测试、零假按钮脚本全部通过。
- [ ] 最终源码 `./scripts/test-all.sh --track direct` 为 PASS。
- [ ] progress、result、证据与删除清单完整。
- [ ] 无其他卡文件被覆盖，无 commit、push 或系统网络配置修改。

完成后交 Claude 按 `docs/refactor/REVIEW.md` 审查。B.10 与收尾 1 的结论分别列出，由 Claude 决定 P2-09 是否具备合入条件。

**不得自行将 P2-09 标记为审查通过。**

---

## 三、建议 Claude 派发前优先裁定的三点

1. **发起实例授权采用进程内随机证明。** 这是本稿新增的具体机制。当前公开的 `clientInstanceId`、`sessionId` 和 `accessScope` 无法独立满足 B.10 的发起实例限制。按本稿，App 冷启动后不能继承静默交付权，原 PTY 仍可安全等待认证。

2. **SSE 增加补发完成边界。** 这是为了避免客户端刚恢复 `.up` 就依据旧缓存读取秘密，随后才收到历史 `promptClosed`。若 Claude 选择其他等价方案，也必须通过 T4 的零读取与零重复提交断言。

3. **iOS 保留现有平台能力边界。** 两跳及完整外部证书链的正向验证由 Go、共享 Core 和 macOS 覆盖。若要求 iOS 产品同时新增多跳与外部证书来源，应单独冻结范围，避免在 P2-09 中隐含扩大认证能力。

这三项裁定完成后，实施卡即可派发。