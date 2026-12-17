# P2-09-R1 重做 · Golden 交接（冻结）

> 执行：Claude（Go 子代理），2026-12-14。冻结后不再修改样本；如确需修改，只在文末追加「变更」节并说明原因。
> 依据：`docs/refactor/cards/P2-11-interface.md`「P2-09 统一认证身份修订」B.5（补丁 B）、补丁 C（B.3）、B.11–B.13；`mesh/conn/WIRE.md` §1.1、§2 第 19 行、§12.1。
> Go 注册：`mesh/conn/credential_structure_test.go` `registerCredentialSplitGoldens`（p2-09 断言 13 份）、`TestAirTTYContractGoldens`（严格解码 + 往返 + 未知字段拒绝）、`mesh/conn/p2_09_r1_redo_wire_test.go`（语义）。

## 数量

| 范围 | 磁盘 | Go 注册 |
|---|---|---|
| 全量 `mesh/conn/testdata/contract/**/*.json` | 134（原 125，+9） | 134（顶层 76 + 子目录注册） |
| `p2-09/` | 13（原 4，+9） | 13 |

Swift 注册数量由 R2 子代理报告。

## 公共常量

| 名称 | 值 | 含义 |
|---|---|---|
| `configVersion` | `8995b92a-8495-4400-b8aa-74063f602c17` | 示例平台认证快照版本（v4 UUID，小写规范形式） |
| 目标证书指纹 | `SHA256:GVOl36vdibt4iCp/DHr/WYKGBJCwSptJZcp31hzSlQw` | `inlineIdentity.certificateFingerprint` 示例（完整证书 blob 的 SHA256，无填充标准 base64） |
| 外部密钥证书指纹 | `SHA256:G9JfxCPOV9zQC7tEptSlk8KtEMP1bSYGBOoYJ1ORKNo` | `externalKeys[].certificateFingerprint` 示例 |

## 新增 golden（`mesh/conn/testdata/contract/p2-09/`）

| 文件 | Go 类型 | 字段含义 | 条款 |
|---|---|---|---|
| `ticket.authOffer.request.json` | `TicketRequest` | 新认证 ticket：`target`、可选 `credentials`、顶层 `configVersion`、`kind`、`pty`。请求头另带 Instance + Offer（不在 body） | 补丁 C 模式 1；B.12 |
| `ticket.authHandle.request.json` | `TicketRequest` | 借用 ticket：`target`、`configVersion`、`kind`；**无** `credentials`；请求头 Instance + Handle | 补丁 C 模式 2 |
| `test.authHandle.request.json` | `TestRequest` | 借用 test：`target`、`configVersion`、`timeoutSeconds`；无 `credentials`、无 `sessionId` | 补丁 C；B.5（sessionId 非授权） |
| `deploy-key.authHandle.request.json` | `DeployKeyRequest` | 借用 deploy-key：`target`、`configVersion`、`publicKey` | 补丁 C |
| `forwards.sync.authHandle.request.json` | `ForwardsSyncRequest` | 借用 forwards/sync（有启用规则）：`serverId`、`target`、`configVersion`、`rules` | 补丁 C |
| `auth.revoke.request.json` | `AuthRevokeRequest`（空结构） | `POST /v1/conn/auth/revoke` 的 body，恒为 `{}`；头 Instance + Handle；成功 204 | B.12 撤销 |
| `target.certificateFingerprint.json` | `ConnectionTarget` | 目标 `inlineIdentity{hasCertificate:true, certificateFingerprint}`、`externalKeys[].certificateFingerprint`、跳板 `inlineIdentity{kind:none, hasCertificate:true, certificateFingerprint}` | 补丁 B（B.5） |
| `error.policyDenied.authGrant.json` | `APIError` | `{code: policyDenied, reason: authGrantDenied, stage: channel, retryable: false}`，HTTP 403 | B.12 错误分类 |
| `error.upgradeRequired.authGrant.json` | `APIError` | `{code: upgradeRequired, upgrade: {target: localNetd, requiredVersion: "1.0", missingCapabilities: ["conn.authGrant"]}}`：本机 netd hello 缺 `conn.authGrant` 时客户端呈现的错误；Go netd 总声明该能力，不产生此错误 | B.12；能力门槛 |

## 修改的既有 golden

| 文件 | 修改 |
|---|---|
| `p2-09/ticket.request.credentials.json` | 顶层加 `configVersion`；目标 `inlineIdentity` 加 `certificateFingerprint`（`hasCertificate:true`）；`externalKeys[0]` 加 `certificateFingerprint`（凭据绑定了该 keyRef 的证书） |
| `p2-09/target.inlineIdentity.json` | 目标 `inlineIdentity` 加 `certificateFingerprint` |
| `plan.request.json`、`plan.response.json` | `hasCertificate:true` 的 `inlineIdentity` 加 `certificateFingerprint`（JSON 重新以 2 空格缩进写出，语义不变） |
| `ticket.{pty,exec,monitor,sftp}.request.json`、`test.request.json`、`deploy-key.request.json`、`forwards.sync.request.json` | 顶层加 `configVersion`（这些都是本机 SSH 请求，需认证模式） |
| `p2-11/hello.response.json`、`hello.response.degraded.json`、`peer.hello.response.json` | `capabilities` 末尾加 `conn.authGrant` |

## 校验规则（Swift 侧对齐）

- 证明头：32 字节随机数的无填充 base64url，43 字符，规范编码，单值；Instance 必带，Offer/Handle 恰一。
- 400 `invalidRequest`，`reason: "authGrantInvalid"`：缺头、混用、重复、格式错、借用带 `credentials`、缺失或非法 `configVersion`。
- 403 `policyDenied`，`reason: "authGrantDenied"`：伪造、未知、跨实例、跨账号、`configVersion` 或目标不符、Offer 当 Handle。
- `configVersion`：规范 36 字符 UUID v4，大小写不敏感（Swift `UUID().uuidString` 的大写形式可接受），服务端按小写比较。
- `certificateFingerprint`：`SHA256:` + 无填充标准 base64 的 32 字节摘要；`hasCertificate:true` 必填、`false` 禁止；外部密钥绑定证书时必填。
- `ControlCapabilities()` 新增 `conn.authGrant`；不声明 `conn.credentialPrompt`（R4）。

## 变更

### 变更 1（2026-12-14，connsvc 接线时发现）

- `ticket.pty.request.json`：**撤回**顶层 `configVersion`。原因：该样本是纯 `resume`（`pty.resume` 非空）。补丁 C 规定纯 resume 禁止携带 Auth-Offer / Auth-Handle，且「纯 resume 不得替换」平台认证快照版本；netd 对纯 resume 携带 `configVersion` 返回 400 `authGrantInvalid`。上表「修改的既有 golden」中 `ticket.pty.request.json` 一项因此作废；`ticket.{exec,monitor,sftp}.request.json`（HOST_SSH / 子网，均需本机 SSH）保持不变。
- 规则补充（Swift 侧对齐）：`configVersion` 只出现在需要本机 SSH 的新建请求；local、`peerService: peer`、纯 resume、无启用规则的 forwards/sync 一律不带（带则 400 `authGrantInvalid`）。

### 变更 2（2026-12-15，B.18 裁定）

golden 样本无增删改；仅校验规则调整，Swift 侧对齐：

- 携带 Offer（且 configVersion 合法）的请求若被规划为 peer 路由（engine=netd，如 HOST_SSH monitor 卸载到对端），netd 返回正常结果（200），该 Offer 被立即作废，不产生授权。Handle 落到 peer 路由仍 400 `authGrantInvalid`。
- 借用时 `configVersion` 与授权登记值不同：由「403 `authGrantDenied`」改为 `authRequired`（HTTP 400，`stage: auth`，无 `reason`），不借用、不拨号；客户端须先 `POST /v1/conn/auth/revoke` 旧 Handle，再以新 Offer 认证。上文「校验规则」中 403 列表里的「`configVersion` … 不符」一项据此作废（目标不符仍 403）。
