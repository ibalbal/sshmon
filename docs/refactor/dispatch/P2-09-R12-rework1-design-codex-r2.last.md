# 第二轮裁定

**同意进入接口冻结，但建议先修改第 3、4、5 项的部分语义。** 其中第 5 项有明确的技术依赖，必须在派发实现前解决。

本轮额外核对了 worktree 的 Go 依赖版本、SSH 认证结果处理、控制面握手、SSE 快照机制、Swift 密码确认路径及 R3 原卡。全程只读，未修改文件，未运行测试。

| 项目 | 裁定 |
|---|---|
| 1. K2 路由判定 | **同意，采用 HTTP 409** |
| 2. 恢复后 Handle | **同意，补充恢复竞争规则** |
| 3. 提前撤权与墓碑 | **修改，上限后的重新握手方案不成立** |
| 4. K4 结果承载 | **同意提前接入，修改 SFTP 生命周期与 R3 范围** |
| 5. K7 材料使用确认 | **修改，当前 SSH 库无法直接提供所需证明** |
| 6. K1 来源修订 | **同意，明确修订的身份语义** |
| 7. 实施规模 | **建议检查点 0 独立完成，保留一次正式返工** |

---

# 1. K2 路由判定

**同意。选择 HTTP 409 + `needsSSHAuthorization`。**

我认为 409 优于 200 + 结构化结果。

现有 `/ticket` 的成功语义是已经签发可消费的 ticket。如果改用 200 表达尚未签发，需要将所有成功响应改为联合类型，并重新审查现有调用方是否误用空 ticket。

409 表示当前请求受到资源状态限制，调整请求后可以再次提交，符合这里的路由判定语义，也符合 [RFC 9110 §15.5.10](https://www.rfc-editor.org/rfc/rfc9110.html#section-15.5.10)。

现有 `mesh/connsvc/http_util.go:197–216` 也已经使用 409 表示其他结构化冲突。

建议冻结为：

```json
{
  "code": "needsSSHAuthorization",
  "stage": "auth",
  "retryable": false,
  "message": "SSH authorization is required for this route"
}
```

其中 `retryable: false` 很重要。这是授权状态机的内部转换，不能进入通用网络重试、认证错误提示或生命周期重连逻辑。

### 必须同时冻结五项约束

1. 仅限允许自动卸载且客户端无法确定最终路由的 HOST_SSH 请求，当前为 monitor、SFTP。
2. 首次请求不带 Instance、Offer、Handle、configVersion、credentials。
3. 返回 409 时未创建 ticket、session、Pending Grant、凭据容器或提示，也未拨号。
4. 客户端仅在收到该专用结果时进入授权协调器，最多进行一次路由判定转换。
5. 第二次请求仍由 Go 重新规划，若路由已经变成 peer，执行 B.20-2 的 Void 或 Handle 保留语义。

第 5 项还有一个容易遗漏的细节。若第二次请求携带的是 QuickConnect 一次性材料，最终却卸载到 peer，客户端应按**未实际认证**完成该次材料交付事务。不能将其误判为密码已经使用成功，也不能为了未来可能的借用而长期缓存材料。

对于后台无交互权限的请求，收到 409 后可以尝试有效 Handle。没有可用授权时，进入明确的等待授权状态，不主动弹窗。

### 建议冻结文字

> 允许自动卸载的 HOST_SSH monitor、SFTP 请求，首次以无认证证明、无 configVersion、无原始材料的方式请求 ticket。Go 按实际业务类型规划，peer 路径正常签票，需要本机 SSH 时返回 HTTP 409 `needsSSHAuthorization`，不产生任何认证或业务副作用。客户端仅在统一授权协调器内消费该结果，不进入通用重试及 UI 错误流程。带授权的后续请求仍以最终规划结果为准。

---

# 2. 恢复后 Handle

**同意。建议增加恢复代次的原子比较和竞争处理。**

你提出的 `Active → Suspended → Active` 是我推荐的最终方案。

需要补充的场景是：

```text
H1 → T1

T1 断开
H1 → Suspended

monitor 发起 Recover A
PTY 发起 Recover B

A 成功建立 T2
B 迟到建立 T3
```

即使 T2、T3 的 AuthIdentity 完全相等，也不能让 B 将已经恢复的 H1 从 T2 再次切换到 T3。

建议恢复授权包含一个固定的原始代次及恢复版本：

```go
type RecoveryAuthority struct {
    originGrant      grantReference
    originTransports TransportChain
    recoveryVersion  uint64
    identity         AuthIdentity
    owner            recoveryOwner
    permissions      recoveryPermissions
    lifetime         *authorizationLifetime
}
```

恢复提交必须原子检查：

- 原 Grant 仍是同一个授权。
- Grant 仍处于对应的 Suspended 状态。
- 原代次及 recoveryVersion 尚未被替换。
- 当前账号、实例、配置、信任修订仍符合要求。
- 实际恢复身份全等。
- 当前业务的恢复授权仍有效。

先提交的合法恢复结束该轮。其他等待者重新校验自身权限后取得明确提交的传输引用。

### 还有一项必须修改的客户端行为

当前 `ConnectionClient+Authorization.swift:114–123` 会在借用失败时淘汰并 revoke Handle。

引入 Suspended 后，如果继续沿用这种行为，可能发生：

```text
PTY 正在恢复
→ SFTP 借用 H1 得到 authRequired
→ Swift 自动 revoke H1
→ PTY 的恢复提交因此失败
```

这会直接破坏本次设计。

因此建议为 `authRequired` 增加可区分的原因，例如：

| 原因 | 客户端行为 |
|---|---|
| `transportRecovering` | 等待本授权恢复结果，不 revoke、不重新认证 |
| `transportUnavailable` | 无有效恢复正在进行，按业务权限决定是否明确重新认证 |
| `configVersionChanged` | 退役旧快照，不使用旧绑定重新认证 |
| `credentialsRequired` | 按交互和业务策略处理 |

具体命名由 Claude 统一冻结。

**普通 Borrow 不得启动 Recover。** 它可以观察已有恢复的结果，但不能自己取得内部恢复权限。

### 建议冻结文字

> 原传输失效使对应授权进入 Suspended，普通 Borrow 不得拨号或取得其他传输。仅从该授权合法派生的 Recover，可在原授权、原传输代次、恢复版本及身份仍一致时，原子更新该授权对应的传输代次。并发恢复只允许一次有效提交。客户端不得因观察到正在恢复的授权而撤销它或重复发起认证。

---

# 3. 提前撤权与墓碑

**修改。支持不改 wire，支持 Pending Offer 提前撤权和墓碑机制，反对「超过上限要求客户端重新握手」作为容量恢复方案。**

## 3.1 当前重新握手不会改变 epoch

worktree `mesh/connsvc/control_protocol.go:12–36` 中：

```go
func (s *Service) ControlInstanceID() string {
    return s.events.epoch
}
```

`handleHello` 只是返回当前实例和能力，并不会创建新 epoch。

因此：

```text
墓碑达到上限
→ 客户端重新 hello
→ 仍然是同一个 epoch
→ 墓碑仍然达到上限
→ 永久无法创建新授权
```

如果在重新握手时直接清空墓碑，迟到 Offer 又有机会重新登记，原来的安全保证随之失效。

## 3.2 未登记的 Offer 尚无法证明所有权

已有 Grant 可以根据服务端保存的 Instance 摘要验证归属。一个从未登记过的随机证明，服务端却没有历史归属信息。

所以提前撤权的准确语义应该是：

> 当前已认证 Caller 及客户端实例，预先禁止自己后续使用该证明值。

建议使用具有明确作用域的墓碑键：

```go
type tombstoneKey struct {
    principal principalBinding
    proof     [32]byte
}
```

这里的 `principalBinding` 至少覆盖当前控制 epoch、Caller、账号授权域和客户端实例摘要。处理账号代次变化时，旧请求还必须有独立的有效性检查，避免用重新观察到的账号代次给迟到请求重新赋权。

若证明已经属于另一个实例，则继续返回 403，不得修改对方授权。

## 3.3 本轮建议采用的有界策略

我建议将两种状态分开：

- 已登记的 Grant 与其终止记录。
- 尚未登记、由提前撤权产生的预撤销记录。

本轮至少做到：

1. 按实例及授权主体设置配额，同时设置全局保护上限。
2. 记录占用水位，防止某一个实例耗尽整个服务。
3. 已有合法授权的借用与撤销继续工作。
4. 达到容量限制后拒绝受影响授权域的新 Offer，返回独立、明确的容量错误。
5. 必须始终能够安全处理撤权。若无法登记新墓碑，应原子封闭对应授权域的新 Offer 入口，不能返回虚假的撤权成功。
6. 不通过普通 LRU、短 TTL 或重新 hello 删除仍可能生效的防重放记录。

可将「独立授权域代次轮换、有限证明有效期、可持续运行的回收协议」留给 N3，但至少要写清楚本轮容量耗尽后的恢复操作。

若用户希望 netd 长期运行且无需重启即可恢复容量，就需要额外的授权域轮换契约。普通 hello 无法承担这个职责。

### 建议冻结文字

> 对本实例尚未登记的候选证明执行 revoke 时，netd 在已认证主体及实例作用域内原子登记预撤销摘要并返回 204，任何后续匹配的 Offer 登记均返回 403。已登记证明按原归属严格校验。撤销记录在适用授权代次内不得无条件淘汰。注册表设置分主体及全局容量上限，容量不足时拒绝新的授权登记并保证已有授权仍可撤销，不以普通重新握手清除防重放状态。

---

# 4. K4 授权结果承载

**同意提前实现。建议修订三处。**

## 4.1 承载矩阵

| 请求 | 授权结果位置 |
|---|---|
| 新建 PTY | 首个 `session` 帧 |
| exec | 首个 `route` 帧 |
| monitor | 首个 `route` 帧 |
| SFTP | 对应 sessionID、epoch 的 SSE connected 状态及快照 |
| test | JSON 响应 |
| deploy-key | JSON 响应 |
| forwards/sync | JSON 响应 |
| Handle 请求 | `authGrant` 缺省 |
| 纯 resume | `authGrant` 缺省 |
| 不可验证 OpenSSH | 携带 Offer 时明确 `void` |

这里建议将认证结果组织为一个共享的非敏感结果类型，避免每个协议对象分别实现判断逻辑，例如：

```swift
struct AirTTYAuthenticationOutcome: Sendable {
    let authGrant: AuthGrantDisposition?
    let passwordAccepted: Bool?
    let hopPasswordAccepted: [String]?
}
```

实际 wire 是否平铺字段可按当前帧结构决定。

只在首次成功边界发布，后续动态 `route` 更新不得重新触发激活。

## 4.2 SFTP 结果必须具有独立可靠的完成边界

现有实现：

- `mesh/connsvc/events.go:170–194` 只保存每个 session 最新状态。
- session 关闭时会删除快照记录。
- `ConnectionEventStore.swift:450–492` 当前主要负责 SFTP 结束事件。
- `AirTTYClientSFTP.swift:29–44` 使用首个服务端字节激活。

因此不能只在第一次 `connected` 增加字段。

必须覆盖：

```text
connected 已发布
→ SSE 暂时断开
→ 新状态覆盖 connected
→ 客户端收到完整快照
```

以及：

```text
connected 已发布
→ session 很快结束
→ 客户端尚未观察到 connected
```

建议：

- netd 将本次初始授权结果作为不可变会话元数据保存，在适用的状态与完整快照中可重建。
- Swift 在消费 ticket 前建立对应的授权结果等待机制。
- `openSFTP` 在确认业务已建立和授权结果有效后，再交付可用句柄。
- 终态先到、完整快照确认会话消失、epoch 变化、取消或超时，均结束等待。
- 结果丢失时不推断激活，不重放已经可能产生副作用的 SFTP 操作。

SFTP 的裸字节流保持原样。

## 4.3 区分认证成功与业务成功

例如 deploy-key：

```text
SSH 认证成功
→ Grant 已提交
→ 部署公钥失败
```

以及 forwards/sync：

```text
SSH 认证成功
→ 一条转发成功
→ 另一条绑定端口失败
```

不能由客户端根据 `ok`、`statuses.contains(.active)` 推断授权结果。

建议明确：

- `authGrant` 表示实际认证授权处置。
- 业务成功与否由原业务响应表达。
- 若服务端已提交授权，却无法可靠交付该授权结果，必须有明确的撤销或失败收敛机制。
- 客户端未取得有效确认时不得保留候选 Handle。

## 4.4 R3 的范围不能只剩 master 和 golden

**这一点反对。**

原 `P2-09-R3-agy.md` 中还有：

- §5.1 全业务统一授权。
- §5.2 后台转发与恢复。
- §5.4 旧加密 PEM、helper、临时身份文件。
- §5.5 认证诊断与业务 stderr 分离。
- §5.6 exec 输出限制及无损交付。

其中部分授权迁移可以提前到 R1-W，但剩余职责必须逐项保留或显式重新归属，尤其 B.17 的认证诊断与原始输出。

建议将 R3 改为：

> R3 负责 R1/R2 尚未覆盖的全业务授权闭合、OpenSSH 受管 master、兼容认证边界、helper 与临时身份文件生命周期、认证诊断及业务输出，并允许修改实现上述职责所需的 Swift 授权结果接入与 golden。已由 R1/R2 完整实现且验收通过的通用授权结果协议不再重做。

---

# 5. K7 材料使用确认

**修改。这是本轮唯一需要先验证底层技术可行性的设计项。**

你的目标完全正确，但目前的实现依赖不足以直接满足「实际被服务端接受的因子集合」。

## 5.1 已核实的技术限制

worktree `mesh/go.mod` 当前锁定：

```text
go 1.24.0
golang.org/x/crypto v0.33.0
```

该版本 SSH 客户端内部具有 `authFailure`、`authPartialSuccess`、`authSuccess`，但结果由库内部处理。业务层提供 signer、PasswordCallback 和 KeyboardInteractive 回调时，只能知道自己提供过什么，不能直接取得每个方法的完整接受结果。

可对照 [x/crypto v0.33.0 client_auth.go](https://github.com/golang/crypto/blob/v0.33.0/ssh/client_auth.go)。

例如：

```text
密码 A 被提交
→ 服务端拒绝
→ agent 密钥 K 成功
→ SSH 握手最终成功
```

当前 `sentFactors()` 可能同时包含 A 和 K。用它推导 `passwordAccepted` 会错误保存密码 A。

## 5.2 推荐技术路径

较新版本的 `x/crypto/ssh` 已提供 `ClientAuthCallback`、`ClientAuthContext.PartialSuccessMethods` 和 `TriedMethods`，自 v0.53.0 引入，可用于明确跟踪认证方法的部分成功与失败。见 [Go SSH ClientAuthCallback](https://pkg.go.dev/golang.org/x/crypto/ssh#ClientAuthCallback)。

但 v0.53.0 的 [go.mod](https://github.com/golang/crypto/blob/v0.53.0/go.mod) 已要求 Go 1.25。

**建议检查点 0 独立验证一次依赖升级可行性。**

验证项至少包括：

- Go 工具链及项目最低版本。
- netd、iOS cbridge、MAS 构建。
- RSA、证书、agent、外部 signer 和多因子兼容。
- 已有取消与禁止降级行为。
- 每次认证方法与具体候选材料之间能否建立确定关联。

即使升级成功，该回调也只提供方法级结果，仍需通过统一的认证调度器关联具体候选、签名和端点。不能看到 `publickey` 已成功，就把此前尝试过的所有公钥都记为已接受。

不推荐为了这一项复制或长期维护第二套 SSH 认证协议实现。

## 5.3 Keyboard-interactive 的证明能力存在上限

[RFC 4252 §5.1](https://www.rfc-editor.org/rfc/rfc4252.html#section-5.1) 能表达认证请求部分成功及最终成功。

但 [RFC 4256 §3.2](https://www.rfc-editor.org/rfc/rfc4256.html#section-3.2) 规定 Keyboard-interactive 由服务端解释及验证整组回答，没有提供逐个回答的标准接受结果。

因此：

```text
Password + OTP 同轮挑战成功
```

能够证明本轮挑战成功，无法普遍证明服务端逐项验证了每个输入。

建议冻结为**可证明接受**，无法证明时拒绝保存。明确、可靠识别的密码仍须参与一次性门控与身份 HMAC，OTP 仍然不进入身份。

## 5.4 对外字段可以保留，但语义必须更精确

我赞成：

```json
{
  "authGrant": "active",
  "passwordAccepted": true,
  "hopPasswordAccepted": ["jump-id-1"]
}
```

无需暴露完整认证因子、密码摘要或密钥指纹集合。

但 `passwordAccepted` 必须表示：

> 本次操作中，由该请求或与之唯一关联的提示提交的指定密码，能够被证明参与了成功认证。

而不是：

> 当前 SSH 传输曾经使用密码认证成功。

因此下列情况必须为 false 或缺省：

- Borrow 旧传输。
- 借用已认证跳板前缀。
- peer 卸载。
- 未验证的 OpenSSH。
- agent 成功而人工密码未被采用。
- 无法区分被拒绝密码与成功密码。
- 当前请求的提示与被确认的密码来源不一致。

如果同一端点同一操作允许先提交静态密码，再通过提示输入另一个密码，那么单个布尔量不足以区分究竟哪一个成功。

建议本轮优先保证**每端点每次认证至多一个待记住的密码候选**。如果业务确实需要多个候选，再增加非敏感的候选关联 ID，而非提前扩展 wire。

## 5.5 更简单的方案是否存在

对于显式密码覆盖，存在更简单的可证明方案：

> 将该次认证限制为必须使用指定密码因子的策略，禁止其他独立认证方式绕过它，保留必要的附加 MFA。

这样，显式输入错误密码，即使 agent 能成功，也必须返回该次覆盖认证失败。

这正符合 P1-5 的用户意图。

但它无法单独解决 `.automatic`、多候选公钥及复杂 MFA 的完整实际身份问题。因此建议仍然建立唯一的认证结果跟踪机制。

### 建议冻结文字

> netd 区分已提供、已发送、部分成功、最终成功及无法证明的认证因子，仅将可确认参与成功认证的因子纳入实际身份。`passwordAccepted` 和 `hopPasswordAccepted` 只确认本次操作唯一关联的目标及跳板密码候选，不继承既有传输或借用前缀的认证结果。无法可靠确认时不得保存密码。显式密码覆盖要求该密码实际参与认证，禁止其他因子绕过。客户端保存前仍须验证原始绑定、修订及用户记住意图。

---

# 6. K1 来源修订 wire

**同意。这是当前最小且可维护的跨端方案。**

但建议对 `credentialRevision` 做以下定义。

## 6.1 它必须代表有效授权来源修订

当前 Swift 注册表有两类版本：

- `credentialRevision`，可能来自实际持久化凭据修订。
- `authRevision`，内存中的认证身份变化版本。

若只把已有可选 `credentialRevision` 原样写到 wire，macOS 同路径换钥、身份档案变化、清除密码等情况仍然可能无法区分。

建议将线上 `credentialRevision` 定义为：

> 当前端点有效授权来源及其材料修订的不透明标识，由平台注册表产生和维护。

它可以与底层 Keychain 修订相关联，但应当完整覆盖有效来源语义。

推荐使用随机 UUID，避免直接暴露内部计数器、Keychain 账户路径或持久化存储结构。

## 6.2 变化规则

| 操作 | 是否更换 `credentialRevision` |
|---|---|
| 修改显示名或备注 | 否 |
| 修改终端窗口尺寸、locale | 否 |
| 同路径换钥 | 是 |
| 证书轮换 | 是 |
| 密码、私钥口令更新或清除 | 是 |
| 从身份档案 A 切至档案 B | 是 |
| 改变认证来源或授权策略 | 是 |
| 新的 OneTimeOverride | 是 |
| 同一次 QuickConnect 动作跨业务使用 | 否 |
| 新的 QuickConnect 动作 | 是 |

修订标识应稳定到足以支持跨业务共享，不能在每次 `connectionTarget()` 调用时重新生成。

## 6.3 跳板复用

例如：

```text
Server A
  credentialRevision = RA
  Jump J revision    = RJ

Server B
  credentialRevision = RB
  Jump J revision    = RJ
```

A、B 的目标 ServerID 不同，各自认证。

J 的稳定 ID、完整前缀声明、授权域、来源修订和实际传输代次均符合要求时，可以共享转运。

注意：**跳板修订相同只是必要条件之一。** 仍需验证完整声明、对应转运授权和本次材料一致性。

## 6.4 字段必填范围

建议对新认证和借用路径明确要求适用端点具备修订。对旧设备、不具备该能力的客户端以及缺失声明的调用方，不允许用空字符串或固定默认值建立可复用身份。

纯 resume、完全不涉及 SSH 的 peer 请求及规划请求不得为了填充字段而读取材料。

由于新增字段会改变身份比较语义，应同时冻结能力协商、旧端行为和 golden。即使项目尚未对外发布，也不得让两端各自决定缺失字段的默认值。

### 建议冻结文字

> 目标及每个跳板增加非敏感、不透明的 `credentialRevision`，表示该端点有效授权来源及材料修订，由平台注册表为稳定记录或独立临时授权动作维护。认证来源或材料变化时更换，非认证字段变化时保持。相同跳板记录跨目标共享同一有效修订。Go 将其纳入对应端点声明，`configVersion` 继续表示完整不可变平台快照，两者均不得由原始材料或其普通摘要生成。

---

# 7. 规模与执行顺序

**我认为现在的工作量，不适合两个子代理拿到整张卡后直接各自连续实现到结束。**

问题主要来自跨层依赖和验收范围：

- Go 需要同时改变认证结果获取、传输池、恢复、撤权、票据、SSE、HTTP。
- Swift 需要同时改变注册表、凭据来源、授权协调器、HTTP 写入、业务完成、iOS 持久化及真实 App 调用方。
- 双方还必须同步修改错误矩阵、golden、密码确认和跨端结果交付。

建议保留一张返工卡，采用 **独立检查点 0 + 四个实施检查点 + 一次正式复审**。

## 检查点 0 · Claude 独立完成接口增量

**建议单独请 Codex 审一次接口增量，性质为卡前接口审查。**

符合 PLAN §1 第 11 条的高风险接口先审状态机要求，不占用正式返工后的复审次数。

检查点 0 必须完成：

- K1–K10 契约正文。
- 请求、响应及错误矩阵。
- Grant、Recover、取消、迟到交付状态机。
- SFTP 初始授权结果补发方案。
- K7 的底层可行性验证及依赖版本裁定。
- R1/R2/R3/R4 职责迁移表。
- 共享 golden 文件清单及唯一写入者。

不建议在 K7 尚未证明可实现的时候开始大规模编码。

## 四个实施检查点

| 检查点 | R1-W | R2-W | 通过条件 |
|---|---|---|---|
| 1. 基础安全 | 唯一声明、认证结果、AuthAttempt 竞态 | P0-4、清单状态机、GC、编辑安全 | 数据安全与真实认证因子专项通过 |
| 2. 授权核心 | 传输代次、Grant、撤权、恢复 flight | 不可变绑定、无材料 Lease、leader/waiter、发送门禁 | 跨实例、撤权窗口、迟到操作通过 |
| 3. 跨端接线 | ticket 判定、首帧、SSE、维护结果 | 所有业务完成流程、凭据来源、真实调用方 | 真实 netd 跨业务及 peer 场景通过 |
| 4. 删除与验收 | 删除旧借用入口、race、真实 sshd | 删除旧来源与比较路径、iOS 和 macOS 专项 | 主代理总门禁 PASS、证据与删除审计完整 |

每个检查点允许同一子代理分批完成工作，再由主代理检查原先冻结的行为断言。

不需要增加多个正式返工卡，也不应让实现代理在检查点之间自行修改协议。

如果 Claude 确实需要减少单个子代理的上下文压力，可以在检查点完成后更换同一职责的实现会话，使用 progress 文件交接。文件所有权和最终验收责任保持不变。

---

# 冻结用 K1–K10 一句话清单

以下文字可直接作为接口增量的十条总则，具体字段表和状态矩阵随正文附后。

| 编号 | 冻结文字 |
|---|---|
| **K1 · 身份声明** | Go 由唯一规范化声明构造器生成请求约束和 AuthIdentity，目标及每跳包含稳定记录 ID、有效授权来源的 `credentialRevision`、完整认证与信任策略及实际解析后的代理配置，`configVersion` 单独表示平台完整不可变快照。 |
| **K2 · 路由判定** | 可自动卸载的 HOST_SSH 请求首先无证明无材料申请 ticket，Go 按业务类型规划，peer 直接签票，需要本机 SSH 时返回无副作用的 HTTP 409 `needsSSHAuthorization`，由客户端统一授权协调器完成后续请求。 |
| **K3 · 请求模式** | 新认证使用 Instance、Offer、configVersion 及按需材料，借用使用 Instance、Handle、configVersion 且禁止材料，自动 HOST_SSH 最终卸载 peer 时合法 Handle 保留、Offer 作废并在签票前释放材料，其他禁止证明的路径维持原限制。 |
| **K4 · 授权结果** | 本次 Offer 的 `authGrant` 处置结果仅为 `active` 或 `void`，通过 PTY session 首帧、exec 与 monitor route 首帧、SFTP 可恢复的 SSE 状态及快照、维护操作 JSON 响应明确交付，无 Offer 时缺省，缺少必要确认时禁止激活。 |
| **K5 · 撤权** | Pending、Active、Suspended 及其派生操作均受可取消授权生命周期约束，撤权与登记、借用、恢复、业务提交具有确定原子顺序，提前撤权登记受主体约束的防重放摘要，容量不足时拒绝新授权且不得丢失撤权保证。 |
| **K6 · 错误与重试** | `needsSSHAuthorization` 仅用于内部路由转换，`policyDenied` 禁止自动重认证，`authRequired` 须区分恢复中、传输失效、配置变化及材料缺失，只有原因允许、具备相应授权且确认无业务副作用时才可进行一次明确重认证。 |
| **K7 · 材料确认** | netd 只确认本次操作中可证明参与成功认证的具体密码候选，通过 `passwordAccepted` 和 `hopPasswordAccepted` 表达目标及跳板结果，借用、卸载、未经采用或无法证明的材料均不得记住，保存前必须复核原始不可变绑定。 |
| **K8 · 传输与恢复** | AuthGrant 原子绑定实际目标及有序跳板传输代次，普通 Borrow 只能取得对应代次，独立 RecoveryAuthority 仅能恢复原身份，并在原授权、原代次及恢复版本仍有效时原子更新该授权，等待者须按自身权限重新验证。 |
| **K9 · Swift 授权协调** | `ConnectionClient` 通过统一无材料 AuthorizationLease 管理不可变快照、Pending Offer、Handle、取消和业务完成，串行协调同源并发授权，贯穿读取、编码、实际写入和最终交付，退役后取消在途操作、拒绝迟到成功并释放对应资源。 |
| **K10 · 跨端契约验收** | 所有新增字段、能力、错误码、状态转换及授权结果使用统一版本化契约和共享 golden，由 Go 单一写入、Swift 同步验证，覆盖真实业务、故障注入、撤权竞态、材料释放、一次认证及旧实现删除。 |

---

**最终结论：建议冻结上述 K1–K10 总则，检查点 0 重点解决 K7 的认证结果可观测性、K5 的容量恢复机制和 K8 的 Suspended 客户端行为。**

这三项确定后，我同意按照一张返工卡、两个实现子代理、四个内部实施检查点和一次正式复审推进。