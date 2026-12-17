# P2-09 返工 1 · R1-W · K1 wire 交接（供 R2-W）

依据：P2-11 B.21 K1-1、K10-2。Go 为唯一写入方，R2-W 只读并在 Swift 注册表登记。

## 字段

| 位置 | JSON 字段 | Go 字段 | 说明 |
|---|---|---|---|
| `ConnectionTarget` | `credentialRevision`（可选键，`omitempty`） | `conn.ConnectionTarget.CredentialRevision string` | 目标有效授权来源及其材料的修订；不透明，非敏感 |
| `ConnectionHop`（`jumpChain[]` 每项） | `credentialRevision`（可选键，`omitempty`） | `conn.ConnectionHop.CredentialRevision string` | 该跳有效授权来源及其材料的修订 |

未设置时不出现在 JSON 中（不得用空串或固定默认值占位）。

## 校验规则（Go：`conn.ValidateCredentialRevisions`，在 `resolveSSHAuth` 中执行）

1. **适用请求**：本机需要 SSH 的新认证（Instance + Offer）与借用（Instance + Handle）请求——`ticket`（pty/exec/monitor/sftp）、`test`、`deploy-key`、有启用 SSH 规则的 `forwards/sync`。
2. **必填**：目标及**客户端声明的每一跳**都必须携带。
3. **格式**：规范 36 字符随机 UUID（v4，RFC 4122 变体）；大小写不敏感，比较与身份声明一律按小写（`3F2C…` 与 `3f2c…` 为同一修订）。拒绝：非 v4（如 v1）、带花括号、带空白、非 UUID、空串、缺失。
4. **失败**：`400 invalidRequest`，`reason: "authGrantInvalid"`，`stage: "channel"`，固定 message（golden `p2-09/error.invalidRequest.credentialRevision.json`）。校验在任何拨号、提示、材料读取之前。
5. **不参与判断的请求**（plan、engine-options、纯 resume、local、peer 等）：字段可出现，不校验、不要求、不参与任何判断（Swift 不得为填充它读取材料）。
6. **Go 解析的 ProxyJump 跳板**（客户端目标无 `jumpChain`、由 ssh_config `ProxyJump` 解析出的跳板）：不是客户端声明，不要求客户端提供；Go 在声明构造器内确定稳定来源标识（`id = "sshconfig:<alias>"`）与有效来源修订（Go 生成，规范 v4 形式，覆盖别名、有效配置及身份文件的可验证元数据，同一 netd 进程内稳定）。这些跳板只出现在 Go 返回的 `plan.target.jumpChain` 中；Swift 解码时应接受，不应回传或改写。
7. **QuickConnect**（`serverId` 为空）：Go 以 `"tmp:" + credentialRevision` 作为临时记录 ID，同一次授权动作（同一修订）内借用重建声明得到同一身份；不同动作（不同修订）互不共享。
8. **绑定**：`credentialRevision` 进入唯一声明构造器（`sshcore.DeclareAuth`）的规范编码；Handle 借用时请求声明（含各端点修订）必须与授权身份的声明逐字节相等，否则 `403 policyDenied`（`reason: "authGrantDenied"`）。

## Golden（`mesh/conn/testdata/contract/p2-09/`）

新增：

| 文件 | 类型 | 含义 |
|---|---|---|
| `target.credentialRevision.json` | `ConnectionTarget` | 正向：目标 + 两跳各带修订 |
| `ticket.authOffer.credentialRevision.invalid.request.json` | `TicketRequest` | 反向：目标修订为 v1 UUID（非法），Offer 请求须 400 |
| `ticket.authHandle.credentialRevision.missingHop.request.json` | `TicketRequest` | 反向：跳板缺修订，Handle 请求须 400 |
| `error.invalidRequest.credentialRevision.json` | `APIError` | 上述 400 的错误体 |

已更新（新认证 / 借用请求情景现在必须带目标修订 `3f2c8a51-9d4e-4b7a-8c1f-2e6d5a9b0c13`）：
`ticket.authOffer.request.json`、`ticket.authHandle.request.json`、`test.authHandle.request.json`、`deploy-key.authHandle.request.json`、`forwards.sync.authHandle.request.json`。

`p2-09/` 目录现共 **17** 份（原 13 + 4）。Go 注册：`conn/credential_structure_test.go` `registerCredentialSplitGoldens`。

其余 K10-2 golden（`authOutcome`、`needsSSHAuthorization`、`authRequired.*`、`authCapacityExceeded`、能力等）属检查点 2–3，本检查点不产出。

## Go 测试

- `conn`：`TestP209RW1K1CredentialRevisionWire`（严格解码 / 往返 / 未设置不序列化）。
- `connsvc`：`TestP209RW1K1RevisionRequiredOnProofRequests`（缺失、非 v4、跳板缺失、花括号、空白 → 400 golden；零拨号；plan 携带非法值被忽略）、`TestP209RW1K1RevisionBindsGrant`（换修订借用 403、同修订大小写不同借用成功且零认证）。
- RED 日志：`p2-09-r12-rw1-R1W-cp1-k1-RED.log`；GREEN 见 `p2-09-r12-rw1-R1W-cp1.md`。

## 变更记录（R2-W 开工后）

- 2026-12-15（检查点 1 收尾）：**字段、校验规则、golden 均未改变**（R2-W 无需改动）。仅补充：
  - Go 侧校验函数签名简化为 `conn.ValidateCredentialRevisions(plan.Target)`，对已规划目标的目标与每一跳统一校验（Go 解析的 ProxyJump 跳板携带 Go 派生修订，故同样通过）；对客户端行为无影响。
  - Go 解析的 ProxyJump 链内同一别名出现两次 → `400 invalidRequest`（Go 内部规则，客户端不构造此类跳板，无 Swift 影响）。
  - WIRE.md §12 golden 计数（`p2-09/` 17 份、全量 138 份）与 §12.1 `credentialRevision` 条目已同步。
  - GREEN 测试另含 `conn` `TestP209RW1K1CredentialRevisionValidation`（反向 golden 必被拒、正向 golden 与大写修订通过、错误体与 golden 一致）。
