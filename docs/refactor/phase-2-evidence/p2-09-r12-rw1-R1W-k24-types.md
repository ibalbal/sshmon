# P2-09 返工 1 · R1-W → R2-W 交接：K2 / K4 / K5-5 / K6 共享类型（检查点 2，只定义不接线）

依据 `docs/refactor/cards/P2-11-interface.md` B.21 K2、K4、K5-5、K6、K10-2。Go 定义在 `mesh/conn/auth_outcome_wire.go`；golden 在 `mesh/conn/testdata/contract/p2-09/`（R1-W 唯一写入，R2-W 只读并在 Swift 注册表登记）。检查点 2 不接线：netd 尚不发送 `authOutcome`、不返回 409 / 503 / 新 reason，也**不声明** `conn.authOutcome` 能力（检查点 3 接线完成后声明）。

## 1. 结构 `AuthOutcome`（Swift `AirTTYAuthenticationOutcome`）

```json
{"grant":"active","passwordAccepted":true,"hopPasswordAccepted":["bastion-outer"]}
```

| 字段 | 类型 | 规则 |
|---|---|---|
| `grant` | `"active"` \| `"void"` | 必填；其他值、缺失 → 协议错误 |
| `passwordAccepted` | bool | 可选，`false` 时省略（Go `omitempty`）；`grant == "void"` 时出现（无论 true/false）即协议错误 |
| `hopPasswordAccepted` | [string] | 可选，空时省略（出现空数组即协议错误）；`void` 时出现即协议错误；元素非空、不重复，且必须是本次请求声明的跳板 `id`（Go `AuthOutcome.Validate(declaredHops)`） |

未知字段、尾随 JSON → 协议错误（严格解码）。不含证明、因子、摘要、指纹。

## 2. 承载位置（K4-2）

| 业务 | Go 类型 / 常量 | 位置 |
|---|---|---|
| PTY 新建 | `PTYSessionControlMessage.AuthOutcome *AuthOutcome`（`json:"authOutcome,omitempty"`） | `session` 控制消息顶层 `authOutcome` |
| exec | `ExecFrameAuth byte = 5` | 帧类型 5，payload 为 UTF-8 JSON `AuthOutcome`；首个 route 帧（4）之前、至多一次 |
| monitor | `MonitorKindAuth = "auth"`，`MonitorAuthMessage{kind, authOutcome}`（严格解码，`kind` 必须为 `auth`、`authOutcome` 必填） | `SM2\t{"kind":"auth","authOutcome":{…}}\n`，首个 route 行之前、至多一次 |
| SFTP | `StateEvent.AuthOutcome *AuthOutcome`（`omitempty`） | SSE `state` 事件顶层 `authOutcome`（首次 `connected` 起） |
| test / deploy-key / forwards/sync | 嵌入 `MaintenanceAuthOutcome{AuthOutcome *AuthOutcome}`（`omitempty`）到 `TestResponse`、`DeployKeyResponse`、`ForwardsSyncResponse` | 2xx 响应 JSON 顶层 `authOutcome` |
| Handle / 无 Offer / 纯 resume | — | 缺省（键不出现） |

注意：`conn.DeployKeyResponse` 由类型别名改为结构体（嵌入 `sshcore.DeployKeyResult` + `MaintenanceAuthOutcome`），JSON 形状只增加可选顶层 `authOutcome`。

## 3. 错误码与原因（K2、K5-5、K6）

| Go 符号 | wire | HTTP | golden |
|---|---|---|---|
| `ErrCodeNeedsSSHAuthorization` / `NeedsSSHAuthorizationError()` | `{"code":"needsSSHAuthorization","stage":"auth","retryable":false,"message":"SSH authorization is required for this route"}` | 409 | `error.needsSSHAuthorization.json` |
| `ErrCodeAuthCapacityExceeded` / `AuthCapacityExceededError()` | `{"code":"authCapacityExceeded","stage":"auth","retryable":false,"message":"authorization capacity of this netd epoch is exhausted"}` | 503 | `error.authCapacityExceeded.json` |
| `AuthRequiredReasonError(reason)` | `{"code":"authRequired","stage":"auth","reason":<reason>,"retryable":false,"message":…}` | 沿用 authRequired 现状态码 | `error.authRequired.<reason>.json` |

`reason`（`proto.DenyReason` 常量）：`AuthRequiredTransportRecovering = "transportRecovering"`、`AuthRequiredTransportUnavailable = "transportUnavailable"`、`AuthRequiredConfigVersionChanged = "configVersionChanged"`、`AuthRequiredCredentialsRequired = "credentialsRequired"`。两条新码已加入 `ErrorCode.Valid()`，`Retryable()` 均为 false。客户端行为按 K6 表（需匹配 `code` + `reason`，`message` 仅展示）。

## 4. 能力

`proto.CapabilityAuthOutcome = "conn.authOutcome"`：已定义常量，**尚未进入** `ControlCapabilities()`；`p2-09/hello.response.authOutcome.json` 是声明后的 hello 形状（在现 `p2-11/hello.response.json` 能力列表末尾追加 `conn.authOutcome`）。现 `p2-11/hello.response.json` 即「能力缺失」形状。

## 5. Golden 清单

正向（`p2-09/`，Go 注册表 `registerCredentialSplitGoldens`，严格解码 + 往返 + 未知字段拒绝；p2-09 总数 17 → 34）：

1. `ticket.monitor.routeProbe.request.json`（K2：HOST_SSH monitor，无证明、无 `configVersion`、无 `credentials`）— `TicketRequest`
2. `ticket.sftp.routeProbe.request.json`（K2：HOST_SSH sftp 同上）— `TicketRequest`
3. `error.needsSSHAuthorization.json` — `APIError`
4. `error.authCapacityExceeded.json` — `APIError`
5. `error.authRequired.transportRecovering.json` — `APIError`
6. `error.authRequired.transportUnavailable.json` — `APIError`
7. `error.authRequired.configVersionChanged.json` — `APIError`
8. `error.authRequired.credentialsRequired.json` — `APIError`
9. `pty.control.session.authOutcome.json` — `PTYSessionControlMessage`
10. `exec.frame.auth.json`（帧 5 payload，active + 密码 + 跳板）— `AuthOutcome`
11. `exec.frame.auth.void.json`（Offer → `void`）— `AuthOutcome`
12. `monitor.auth.json` — `MonitorAuthMessage`
13. `events.state.sftp.authOutcome.json` — `StateEvent`
14. `test.response.authOutcome.json` — `TestResponse`
15. `deploy-key.response.authOutcome.json`（`void`）— `DeployKeyResponse`
16. `forwards.sync.response.authOutcome.json`（两跳确认）— `ForwardsSyncResponse`
17. `hello.response.authOutcome.json` — `ControlHello`

反向（`p2-09/invalid/`，不进往返注册表；必须被拒，7 份）：

- `authOutcome.void.passwordAccepted.json`、`authOutcome.void.hopPasswordAccepted.json`（`void` 携带密码确认）
- `authOutcome.hopPasswordAccepted.duplicate.json`（重复 ID）
- `authOutcome.hopPasswordAccepted.undeclared.json`（`bastion-unknown` 不属于声明 `["bastion-outer","bastion-inner"]`；结构合法，须由「本次声明跳板」校验拒绝）
- `authOutcome.grant.missing.json`、`authOutcome.grant.unknown.json`
- `monitor.auth.void.passwordAccepted.json`

「Handle / 无 Offer 无 `authOutcome`」由现有 `pty-session-control.json`、`test.response.json`、`deploy-key.response.json`、`forwards.sync.response.json`、`events.state.json` 表达（均不含该键）。

Go 测试：`mesh/conn/p2_09_rw1_k24_wire_test.go`（`TestP209RW1K2K6ErrorGoldens`、`TestP209RW1K4AuthOutcomeGoldens`、`TestP209RW1K4AuthOutcomeReverseGoldens`）。

## 变更记录

- 2026-12-16（检查点 2 收尾，R1-W）：**类型、字段、golden 均未改动**。只改行为：K5-5 容量在检查点 2 已实现，netd 现在对超出配额的新 Offer 返回 `503 authCapacityExceeded`（`connsvc/http_util.go` `errorStatus` 映射 503；`needsSSHAuthorization` 同时映射 409，但检查点 2 仍不发出）。第 3 行所写「不返回 503」据此作废；409、新 `authRequired.reason`、`authOutcome` 承载及 `conn.authOutcome` 能力仍留检查点 3。

- 2026-12-16（检查点 3，R1-W，含中断前已落盘变更）本机 `ControlCapabilities()` 从 12 项增至 13 项，末项为 `conn.authOutcome`，依赖 `conn.credentialSplit` 和 `conn.authGrant`。同步 `p2-11/{hello.response,hello.response.degraded,peer.hello.response}.json`。peer hello 可宣告该能力，PEER 请求不要求它。新增 `p2-09/hello.response.authOutcomeMissing.json`（正向可解码，缺最后一项，本机协商必须拒绝），取代上文用 `p2-11/hello.response.json` 表示缺失的约定。p2-09 共 35 份正向、7 份 invalid。K2/K4 字段、帧号、承载顺序保持不变，已接线。K6 的 HTTP `authRequired` 沿用 400，根据 reason 分流。借用等待预算 10 秒，客户端 HTTP 超时须更长。

- 2026-12-16（检查点 3，R1-W 严格解码补测）字段和 golden 无新增。Go 对 `AuthOutcome` 与 `MonitorAuthMessage` 的字段名按原大小写精确匹配，重复键、显式 null 均拒绝。可选确认字段未提供时省略键。恢复不重发初始结果，SFTP 重放同一个已发布结果。
