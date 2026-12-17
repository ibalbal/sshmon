# 总体裁定

**修改后同意派发。当前 B.20 与返工卡不宜原样交给子代理。**

首次审查的 P0、P1 判断维持。Claude 对绝大多数问题的处理方向正确，但目前仍有四处需要在开工前完成设计裁定。

| 项目 | 裁定 | 核心原因 |
|---|---|---|
| A. B.20-1 | 修改建议 | 公钥因子可以不记获取渠道，授权来源、凭据修订仍必须参与身份 |
| B. B.20-2 | 部分反对 | 同意服务端容错，反对把客户端无谓取材整体推迟到 BACKLOG |
| C. B.20-3 | 修改建议 | 缺少代次产生、原子提交、恢复后授权归属、撤权并发的明确规则 |
| D. B.20-4 | 同意，补充边界 | R2 内存撤权、R4 持久化事务合理，需要覆盖实际材料写入入口 |
| E. 返工卡 | 修改建议 | P0/P1 编号齐全，仍缺跨端契约、若干验收断言和调用链 |
| F. BACKLOG | 部分调整 | N5 涉及凭据决策的部分、peer 取材应移回本轮 |
| G. 执行顺序 | 建议分阶段 | 保留一张返工卡、一次正式复审，内部设置设计与集成检查点 |

本次已对照主仓规格、原派发卡、首次审查、R3/R4 计划及未提交 worktree 的相关实现。全程只读，未修改文件，未读取 `.git` 内部文件，未重新运行测试。

---

# A. B.20-1 公钥因子与来源修订

**裁定：同意公钥因子不记录获取渠道，修改其余表述。**

## A.1 必须区分三个概念

| 概念 | 示例 | 是否参与身份 |
|---|---|---|
| 实际认证因子 | 底层公钥指纹、完整证书指纹、外部 keyRef、密码 HMAC | 必须 |
| 授权来源与策略 | 指定身份档案、指定外部设备、agent 选择策略、凭据修订 | 必须 |
| 本次获取渠道 | 从 inline PEM、文件或 agent 取得同一把获准密钥 | 通常不需要 |

因此，`recordSignedKey` 不记录 `inline / agent / 文件` 本身可以接受。

例如，用户明确授权使用密钥 K，首次从 Keychain 提供，之后恢复时 agent 正好持有同一把 K。在授权来源、选择策略、证书要求和凭据修订都未变化的前提下，允许恢复更符合用户体验。

但下列情况不能因此判为同一身份：

- 用户从指定身份档案 A 切换到 B，即使两者拥有相同公钥。
- 从指定硬件密钥切换到软件私钥。
- 同一路径重新生成密钥。
- 同一公钥换发不同用户证书。
- 从要求证书改为允许裸钥。
- 同一凭据记录发生修订。

这也是 B.11 明确列出「凭据来源修订」的原因。

## A.2 目前 B.20-1 没有真正解决 P1-1

worktree 中：

- `mesh/sshcore/auth_identity_decl.go:34–59` 已包含代理命令、跳板别名等声明。
- `mesh/sshcore/auth_identity.go` 的 `endpointIdentity` 没有完整的来源修订字段。
- `mesh/conn/target.go` 的目标和跳板线上结构也没有完整的逐端点凭据修订。
- `mesh/connsvc/auth_grant.go:249–257` 仍使用 Target JSON 摘要。

**只删除 `targetConstraint` 的 JSON 摘要，无法自动补齐来源修订。**

建议定义唯一的声明模型，由 Go 根据实际规划结果构造：

```go
type AuthDeclaration struct {
    header    identityHeader
    endpoints []EndpointDeclaration // 外跳 → 内跳 → 目标
}

type AuthIdentity struct {
    declaration AuthDeclaration
    factors     []EndpointFactors
}
```

其中 `EndpointDeclaration` 要覆盖来源授权、来源修订、认证策略、期望密钥与证书、agent 策略等。

`configVersion` 继续作为整个客户端不可变快照的授权版本。它不能单独代替跳板自己的来源修订，否则两台目标主机共享同一跳板时，可能因为目标快照版本不同而重复认证跳板。

建议主代理明确冻结逐端点的非敏感来源标识及修订表示。如果现有 wire 不足，应由接口卡补齐，不能让 Go 和 Swift 各自猜测。

## A.3 与 P0-3 不冲突，但必须补充实际因子验证

要求证书时，以下三道检查缺一不可：

1. 候选 signer 过滤阶段，只允许符合声明的证书及底层公钥。
2. 实际认证调度阶段，禁止裸钥及替代密码绕过证书要求。
3. 握手接受阶段，验证最终认证满足声明。

独立 MFA 仍然允许。

另一个必须注意的细节是，当前 `auth_session.go` 记录的是 `sentFactors()`，`pool_dial.go` 在握手完成后直接取用。

**签过名或发送过密码，并不必然证明该因子被服务端接受。**

这会影响身份恢复，也会影响 P1-5 的「记住密码」。必须区分尝试过的因子与能够确认参与成功认证的因子。无法证明时，不允许把该因子作为后续恢复或密码保存的依据。

## A.4 跳板无法证明材料一致时重新认证

同意，但不能机械地将「本次没有 inline 材料」等同于必须重新认证。

符合 B.18-1 的有效跳板转运授权，本身可以证明此前已完成相应认证。借用条件应该是：

- 同一账号、实例、Caller。
- 完整跳板前缀声明一致，包括逐跳来源修订。
- 对应转运授权及其实际传输代次有效。
- 本次没有提出冲突的材料或新的显式身份要求。
- 本次如提供材料，必须验证其实际内容与原因子一致。

若只剩一个未限定的 agent，既无确定密钥约束，也无法证明原来源仍有效，就重新认证。

否则，共享一个 OTP 跳板的两台主机仍会重复询问 OTP，破坏 B.18-1 的设计目的。

### 建议替换 B.20-1

> 公钥认证因子记录实际认证公钥指纹、完整用户证书指纹及适用的 keyRef，不以 inline、agent、文件等材料获取渠道区分同一获准密钥。授权来源、凭据来源修订、密钥选择策略、完整证书要求仍属于目标及各跳的认证声明。Go 使用唯一规范化声明构造器生成请求约束和 AuthIdentity，覆盖实际解析后的代理配置与跳板别名，禁止另行摘要 Target JSON。跳板借用须验证有效转运授权、对应传输代次、完整前缀声明及本次提供材料的一致性。缺少 inline 材料本身不构成一致性证明。不能证明时执行新的明确认证。要求证书时，所有认证来源均须满足证书策略，禁止裸钥或其他因子绕过该要求。

---

# B. B.20-2 peer 卸载

**裁定：同意服务端处理语义，反对将客户端避免无谓取材全部延期。**

## B.1 服务端语义基本正确

建议冻结以下矩阵。

| 最终规划 | 请求 | 服务端行为 | `authGrant` |
|---|---|---|---|
| SSH | 合法 Offer | 实际认证并提交授权 | `active` |
| SSH | 合法 Handle | 借用指定传输 | 缺省 |
| 自动 HOST_SSH 卸载 peer | Offer，含或不含材料 | Void、释放材料、继续 peer | `void` |
| 自动 HOST_SSH 卸载 peer | 合法 Handle | 校验后继续 peer，保留原授权 | 缺省 |
| 自动 HOST_SSH 卸载 peer | 无证明 | 直接执行 peer | 缺省 |
| 显式 PEER、本机、纯 resume | Offer、Handle 或原始材料 | 按原契约拒绝 | 不适用 |
| 任意请求 | Handle 与材料混用 | `invalidRequest` | 不适用 |

有四点需要补进契约。

**第一，例外严格限定于 Go 将自动 HOST_SSH 请求卸载到 peer。**

不能将 `engine == netd` 作为允许证明和凭据的充分条件。否则普通 PEER 请求也会绕过 B.3、B.9 的发送门禁。

**第二，Handle 的校验范围要补全。**

除了实例、Caller、账号、目标，还要检查 epoch、账号代次、configVersion、授权状态、权限和原始 HOST_SSH 规范化声明。

这里校验的是请求对原授权的归属。peer 业务本身仍须通过自己的访问权限校验。

**第三，peer 请求不应依赖 SSH 传输仍然存活。**

我建议明确将「证明归属校验」与「SSH 传输借用」分开。当前 Handle 对应 SSH 传输已经断开时，只要证明仍可验证且没有撤权，peer 自身服务仍然可以继续。不能为了使用 peer metrics 而触发一次 SSH 重认证。

**第四，材料必须在签发 ticket 之前释放。**

`http_plan_ticket.go:43–51` 目前先执行 `validateStreamPlan`，`tickets.go:50–84` 又会从请求构造一次性容器。

不能只调整验证顺序。必须确保卸载后传给 `issueTicket` 的请求已经不含材料，且不进入 session、一次性容器、诊断或对端。

## B.2 为什么本轮应该避免先读材料

这件事的影响超过一次额外 Keychain 查询。

例如：

- QuickConnect 只有一次密码，monitor 首先打开并被卸载到 peer，材料被消费，随后 PTY 反而需要重新询问。
- iPhone 尚未解锁，Keychain 暂时不可访问，本来可以直接使用的 peer SFTP 却失败。
- 旧私钥缺少元数据，本来无需 SSH 的请求触发了持久化迁移。
- 私钥需要用户交互，打开资源监控时意外弹出解锁提示。

这些都直接涉及 P1-5、P1-7 和用户体验。

返工卡第 29 行要求「未走 SSH 的路径不读原始材料」，B.20-2 却明确允许自动卸载多读一次。

**两条原文存在实际冲突，必须在派发前消除。**

## B.3 推荐方案：只对存在歧义的请求进行无材料路由判定

不建议让所有 SSH 请求先额外执行一次 `/plan`。

还有一个实现细节，当前：

- `mesh/connsvc/http_plan_ticket.go` 的 `/plan` 调用 `Planner.Plan`。
- `mesh/conn/planner.go:46–49` 的 `Plan` 默认按 PTY 执行。
- monitor 和 SFTP 的卸载发生在 `PlanFor` 的业务类型分支。

因此，**直接调用现有 `/plan` 不能解决问题。**

我推荐优先考虑复用 `/ticket` 增加一种契约明确的无材料判定模式，仅适用于可能卸载的自动 HOST_SSH 请求。

```text
自动 HOST_SSH monitor / SFTP
    ↓
无证明、无材料的 ticket 请求
    ↓
Go 按实际 kind 规划
    ├─ peer → 直接签发正常 ticket
    └─ SSH  → 返回明确的 needsSSHAuthorization 结果
                  ↓
             进入统一授权协调器
                  ↓
             Handle 或 Offer 请求
```

优点：

- peer 成功路径仍然只有一次 ticket 往返。
- 明确的普通 SSH 请求不增加往返。
- Swift 不复制 Planner。
- peer 路径不触碰 Keychain、QuickConnect 或旧材料迁移。
- 不需要依赖可能过期的规划缓存。

`needsSSHAuthorization` 是建议新增的控制结果，需要 Claude 冻结。不能直接复用普通 `authRequired` 并让 Swift 猜测原因。

如果两次请求之间路由发生变化，最终仍以 Go 对 ticket 的规划为准，B.20-2 的 Offer 作废规则继续作为竞态保护。不得把意外卸载视为一次性材料已经认证成功。

另一种可接受方案是扩展 `/plan` 支持显式 `kind`，但对 peer 请求会多一次往返，我更倾向前一种。

## B.4 与 B.19-1 的衔接

`authGrant` 的含义必须严格限定为 **本请求提交的 Offer 最终处置结果**。

- `active` 才能将 Offer 保存为 Handle。
- `void` 释放本次 Pending，并结束这一轮等待协调。
- Handle 请求缺省，保留已有 Handle。
- 无 Offer 请求缺省。
- 携带 Offer 却缺少必要结果时，不得自行推断激活。

还需要单独解决 SFTP。

`mesh/conn/WIRE.md:230–234` 明确规定 SFTP 是裸字节流，没有 `route` 首帧。`AirTTYClientSFTP.swift:29–44` 当前收到任意首个服务端字节就调用 `activation.succeed()`，peer SFTP 同样可以产生字节。

**R3 不能简单写成「流首帧增加 authGrant」就结束。**

建议 SFTP 在现有可重放的会话 `connected` SSE 状态及对应快照携带非敏感处置结果，绑定 sessionID 和 epoch。不得向 SFTP 裸字节流添加私有前缀。

我建议本轮先冻结所有业务的结果承载位置。SSHCore 与 peer 可以随本轮授权完成流程一起接入，OpenSSH master 的可验证激活仍归 R3。若坚持全部字段延期，R2 至少必须证明 peer SFTP 不会激活虚假 Handle。

---

# C. B.20-3 传输代次、撤权与内部恢复

**裁定：方向完全正确，现有文字不足以作为两个子代理的共同实现规格。**

这是本轮最重要的部分。

## C.1 推荐统一模型

```text
Swift 不可变认证快照
        │
        ├── configVersion
        ├── Instance
        └── Offer / Handle
                │
                ▼
Go AuthGrant ──────────────── 授权有效性与撤销
        │
        ├── AuthIdentity       已确认认证主体
        ├── TransportChain     实际传输代次
        └── RecoveryAuthority  按业务派生的受限恢复权
                │
                ▼
        业务 OperationLease
                │
                ▼
        PTY / SFTP / monitor / exec / forward
```

Swift 不构造 `AuthIdentity`，也不需要知道 Go 的传输代次值。

跨语言共享的是授权生命周期、失效条件、请求和响应语义。传输引用完全由 Go 内部管理。

## C.2 Go 传输代次引用

建议采用类似以下内部结构，名称可以调整。

```go
type TransportRef struct {
    pool       *Pool
    generation *transportGeneration
}

type transportGeneration struct {
    serial uint64
}

type TransportChain struct {
    hops   []TransportRef
    target TransportRef
}

type committedTransport struct {
    identity AuthIdentity
    chain    TransportChain
}
```

`transportGeneration` 必须是非零大小、不可修改的内部对象，或采用池内永不复用的 generation ID。所有字段私有，不允许从 wire 构造。

推荐规则：

1. 每次成功建立独立物理 SSH 传输时，产生新的代次对象。
2. 新建跳板及目标传输先处于未发布状态。
3. 借用已存在跳板时直接保留实际借用的代次引用。
4. 整条链认证成功后，将完整身份与实际传输引用一次提交。
5. 传输被移除时，该引用永久失效。
6. 新建的等身份传输具有不同引用。

`TransportRef` 不应该直接强持有完整 `poolEntry`、SSH 客户端及 dialer 闭包，否则撤销记录容易延长连接和材料生命周期。可以让池维护代次到活动 entry 的索引。

现在的：

```go
Pool.Borrow(ctx, identity)
```

建议删除其业务授权用途，统一改成受限形式：

```go
Pool.Borrow(ctx, authority, sessionMeta)
Pool.Recover(ctx, recoveryAuthority, request, options)
Pool.Authenticate(ctx, pendingAuthority, request, options)
```

`authority` 必须由可信内部授权入口产生。仅传 `AuthIdentity` 或由调用方拼装一个引用，都不足以获得业务权限。

## C.3 授权注册表及提交点

```go
type authGrant struct {
    state         grantState
    principal     principalBinding
    configVersion string
    declaration   AuthDeclaration
    identity      AuthIdentity
    transports    TransportChain
    permissions   permissionSet
    lifetime      *authorizationLifetime
}
```

其中 `principalBinding` 包含 epoch、Caller、账号及代次、实例证明摘要。

建议将授权状态明确为：

```text
Pending ──认证成功并原子提交──→ Active
   │                              │
   ├──取消 / 失效 / peer──→ Void   ├──撤权──→ Revoked
                                  │
                                  └──原传输消失──→ Suspended
```

`Suspended` 不具备普通借用权限。

当前 `pool_ops.go:219–228` 先调用 `OnCommit(identity)`，随后才创建 target entry。这种顺序无法将目标实际代次绑定进 Grant。

建议改为：

```text
建立未发布目标 entry
→ 汇集实际跳板与目标代次
→ 校验 Pending、身份、信任修订、账号、取消状态
→ 原子登记 Grant 与发布实际连接
→ 返回业务租约
```

任何一步失败，都不得留下可借用连接或 Active Grant。

## C.4 原子借用与撤权

现在 `auth_control.go:189–201` 的两次 `stillActive` 检查，不能解决所有并发窗口。

必须规定明确的原子生效点：

- 授权校验和增加实际传输租约引用，在同一个受保护操作内完成。
- 借用期间如需执行网络探活，在探活完成后再次验证授权及同一传输代次。
- 创建业务 channel 前，必须通过受授权的业务入口。
- 授权撤销和业务创建许可之间具有确定顺序。

避免在全局授权锁内执行网络 I/O、用户提示、agent 签名或等待 flight。

当前 `pool_transit.go` 已存在持有 pool 锁时调用授权函数的路径。新设计必须统一锁顺序，禁止另一条路径持有 grant 锁再反向进入 pool 锁。

我倾向将**授权校验、代次登记、租约取得的短临界区**收敛到统一的内部管理入口。撤权先在临界区内标记失效，再在锁外取消关联工作。

另一个重要边界是，已经成功创建的业务、尚未完成的业务和未来新建业务必须分别定义。P0-2 至少要求失效后没有新的业务提交，迟到成功必须关闭。不能为了取消一条授权，直接断开其他合法主体仍在使用的共享跳板。

## C.5 信任修订还有一个原审查未单独点名的入口

本次额外核查发现：

- `mesh/connsvc/http_trust_prompts.go:65,92,116` 会推进授权信任修订。
- `mesh/conn/trust_name.go:239` 中，用户在握手提示里接受变更后的主机密钥，会直接调用 `AcceptWithScope`。
- `mesh/conn/trust.go:266` 是实际信任变更入口。

当前授权修订推进主要位于 HTTP 处理器。

这意味着，即使返工增加 Pending 提交时比较 `trustRev`，握手内部完成的信任替换仍可能没有推进对应修订。

**建议纳入 P0-2，本轮必须修复。**

统一到实际信任变更提交点，覆盖 HTTP、握手提示、替换、删除及重置。信任键使用完整的规范化名称、端口及作用域。

还要明确区分首次接受未知主机与替换已信任主机，避免首次正常信任操作反过来取消自身。替换发生时，旧修订上的其他在途认证和授权必须失效。

## C.6 独立恢复授权

推荐：

```go
type RecoveryAuthority struct {
    principal     principalBinding
    configVersion string
    identity      AuthIdentity
    origin        TransportChain
    owner         recoveryOwner
    permissions   recoveryPermissions
    lifetime      *authorizationLifetime
}
```

其生命周期：

- 仅由已获授权、已完成认证的长期业务派生。
- 绑定原身份、原授权域、业务对象及允许的恢复能力。
- 不携带原始材料。
- 不允许转化为普通 Handle。
- 不允许仅凭 sessionID、PTY ID 或 Identity 创建。
- 配置退役、账号变化、信任失效、相关撤权或业务结束时失效。
- App 失去附着与 PTY 托管恢复权分离，保持 B.10 已冻结的行为。

业务权限矩阵建议直接写入返工卡：

| 业务 | 内部恢复权 |
|---|---|
| 托管 SSHCore PTY | 原身份恢复，平台补材按 B.10、R4 接通 |
| monitor | 原身份非交互恢复 |
| 转发 | 原身份非交互恢复，缺材料锁定 `authRequired` |
| SFTP | 原流结束，新开重新验证 |
| exec、deploy-key | 不自动重放 |
| 纯 resume | 只获得相应附着权限 |
| 跳板 | 仅限对应前缀转运 |

### 共享恢复 flight 还必须绑定授权域

当前 `pool_ops.go:57–85` 只按身份查找和等待恢复 flight。

建议至少按以下条件分组：

```text
账号及代次
+ Caller
+ 客户端实例
+ 完整 AuthIdentity
+ 原传输授权归属
+ 兼容的恢复权限
```

等待者在唤醒后必须重新检查自己的恢复授权，并取得这次 flight 明确提交的传输引用。

禁止唤醒后重新调用 `Borrow(identity)` 搜索其他传输。

单个等待者取消不得影响其他有效等待者。所有有效参与者退出后，才终止共享尝试。

### 还需要裁定恢复成功后的 Handle 行为

原设计稿 `P2-09-design-codex.last.md:325–326` 曾提出，原身份恢复成功后重新绑定仍有效的授权。B.20-3 又要求原传输消失返回 `authRequired`。

建议明确为：

> 普通 Borrow 在原代次丢失后立即失败，不得自行换取其他传输。只有从原授权派生的合法 Recover，在同一授权归属、身份完全一致且原授权仍有效时，才可以在恢复提交点原子更新该授权对应的代次。禁止重新绑定其他等身份 Grant。

这样 PTY 恢复成功后，同一客户端再打开 SFTP，不会又认证一次。

如果 Claude 决定 Handle 永远严格绑定单代次，也可以，但必须设计同一实例取得恢复后新授权的明确机制，否则恢复后的跨业务体验会退化。

## C.7 Swift 无材料授权租约

目前的问题在 `AirTTYAuthGrant.swift:89–94,153–158`。Lease 直接包含携带材料的 `mode`，随后又被 `AirTTYAuthActivation` 及 SFTP 句柄长期保存。

建议拆分为：

```swift
struct AuthorizationLease: Sendable {
    let operationID: UUID
    let snapshot: AirTTYAuthSnapshot
    let generation: UInt64
    let authorization: AuthorizationReference
    let lifetime: AuthorizationLifetime
}

enum AuthorizationReference: Sendable {
    case pending(offer: AuthProof)
    case borrowed(handle: AuthProof)
}
```

其中：

- `snapshot` 只含不可变绑定及修订。
- `lifetime` 提供线程安全的取消和失效状态。
- `AuthProof` 仅驻留内存，禁止记录和序列化。
- 原始材料只能存在于 leader 的短生命周期读取、编码及发送范围内。

Coordinator 必须保存 Pending Offer，且在读材料前就登记。否则退役时无法主动撤销该 Offer。

对于业务操作，建议统一流程：

```text
能力校验
→ 路由授权需求判定
→ 固定原始快照
→ acquire 或进入等待队列
→ leader 按需读取材料
→ 再校验
→ 编码
→ socket 写入前校验
→ 发送后释放材料
→ 等待业务结果
→ 原子验证并交付
```

`AirTTYHTTPClient.swift:41–47` 的实际写入发生在异步 `transport.connect()` 之后。因此仅在 `perform` 之前校验不够，必须将租约有效性贯穿到实际写入点。

迟到成功统一执行：

```text
拒绝交付
→ 关闭本次业务资源
→ 必要时关闭未消费 ticket
→ 撤销本次无效授权
→ 返回授权失效错误
```

还必须处理一个额外竞态：**撤权请求可能先于 Pending Offer 到达 netd。** 如果先 revoke 返回未知证明，迟到 Offer 随后正常登记，撤权就失效了。

建议由主代理冻结处理办法，例如为已提交发送的取消操作建立同实例、同 epoch 的防迟到登记记录，配合取消及响应收敛。不能单纯发送一个忽略错误的异步 revoke 就认为撤权完成。

---

# D. B.20-4 档案材料变化

**裁定：同意 R2/R4 分界，建议补充实际写入时机和失败处理。**

| R2 当前必须做 | R4 可以做 |
|---|---|
| 独立内存认证修订 | macOS 不可变 Keychain 修订 |
| 依赖服务器及跳板快照退役 | 持久化配置原子提交 |
| Pending 取消、Active revoke | 崩溃恢复与旧版本回收 |
| 原位置换钥及证书轮换检测 | 旧持久化记录迁移 |
| 迟到认证与迟到保存拒绝 | 跨进程完整事务 |

需要强调，撤权不能只挂在 `persistIdentities()` 或 `syncBoundTargets()` 上。

`AppModel+Identities.swift` 中实际写入发生于：

- `82–100`，保存密钥、密码、口令。
- `114–117`，清除密码与口令。
- `184–211`，重新生成密钥。
- `227–237`，导入密钥并写入 Keychain。
- `242–257`，手动跳板材料写入。

其中一些操作发生在最终保存档案之前。

建议建立统一的材料变更入口。只要某项材料已经成功改变，就推进对应内存修订并使依赖快照失效，即使后续配置保存失败，也不能继续把旧快照视为安全有效。

对于外部文件原地变化，至少覆盖平台已观察到的变化及下一次实际材料解析时发现的变化，不要求 R2 引入轮询或每次借用都读取 PEM。

仅修改显示名称等非认证字段，继续遵守 B.19-4，不撤权。

---

# E. 返工卡完整性与并行边界

**裁定：P0-1 至 P0-6、P1-1 至 P1-9 编号齐全，仍需补充以下内容。**

## E.1 需要增加的阻断验收

| 归属 | 建议补入返工卡的要求 |
|---|---|
| P0-1 | 新认证、恢复、转发、跳板均禁止以裸 Identity 作为借用授权。断开 T1 后 H1 不得取得 T2 |
| P0-2 | 覆盖握手确认替换主机密钥的非 HTTP 信任变更入口 |
| P0-2 | 撤权早于 Offer 登记、共享恢复 leader 取消、最后等待者退出、恢复成功后代次归属 |
| P0-3 | 证书被拒但裸钥和密码可成功时，确认实际零降级报文。区分发送过和实际成功的因子 |
| P0-4 | 首次安装与可信清单缺失分开处理，验证 scope、清单结构及引用完整性 |
| P0-5 | 实际 socket 写入窗口、升级后窗口、业务返回窗口、提示应答和密码保存窗口 |
| P0-6 | 校验原始快照，覆盖跳板缺失、循环、父链变化及动态 HOST_SSH 端口 |
| P1-1 | 明确逐目标、逐跳来源修订及 wire 表示 |
| P1-4 | SFTP 首次失败、裸流交付、HTTP 101 后授权失败、未确定副作用时禁止重放 |
| P1-5 | 证明用户覆盖材料实际参与成功认证。旧 Handle、agent、peer 服务成功均不能代替 |
| P1-6 | peer 自动卸载零无谓取材，证明未进入 ticket、session、对端 |
| P1-7 | 旧记录迁移完成后一次性发布有效新快照，避免 leader 被自己的迁移退役后重复取材 |
| P1-8 | 覆盖生成、导入、清除、同 URI 替换及部分写入成功 |
| P1-9 | 原卡指定真实 sshd 命令、无跳过证明、完整日志及原身份复用、撤权和跨 ServerID 隔离 |

### C.1 仍缺一项明确要求

返工卡第 31 行涵盖三个重新授权场景，但首次审查列出了四个。

请补上：

> 已保存来源在 netd epoch 变化后，能在新的明确授权过程中重新读取已保存材料，完成认证，后续业务零重复读取。

另外，并发测试必须从真实生产入口发起。

不能继续由测试先手工构造同一个 QuickConnect source，再注入 PTY、SFTP 和转发。这只能证明协调器能共享，无法证明生产调用方确实共享。

建议将断言写成：

```text
提示期间
授权入口 = 3
leader = 1
waiter = 2
材料读取 = 1
新认证 ticket = 1
SSH 实际认证 = 1

激活完成后
Handle 借用 = 2
额外材料读取 = 0
额外 SSH 认证 = 0
三个业务均可用
```

### 共同测试要求还遗漏了一处 sleep

返工卡第 34 行列出了 Swift 的等待，遗漏首次审查点名的：

`mesh/sshcore/forward_reconnect_test.go:304`

这里的 `time.Sleep(120 * time.Millisecond)` 也应替换为重拨停止事件、可控时钟或明确调用计数。

### 自动重认证的错误分类需要修正

`ConnectionClient+Authorization.swift:114–123` 当前对 `.authRequired` 和 `.policyDenied` 都可能执行一次新认证。

不得将所有 `policyDenied` 都转换成新认证。显式授权拒绝、账号不匹配、目标不一致、撤权和权限不足，不应触发新的材料读取或弹窗。

应冻结可重试原因、是否允许交互、是否已经发生业务副作用三个条件。

## E.2 P0-4 应独立先做

**同意，而且建议作为 R2-W 的第一个独立检查点。**

当前数据删除风险已经可以从以下调用链直接确认：

```text
FleetConfigurationStore.loadLocalConfigurations()
→ reload 失败
→ 仍然 publishCommittedConfiguration()
→ collectGarbage()
→ 使用空清单或过期清单删除 Keychain 项
```

这里还有一个返工卡容易引入的新问题：

> 无可信已提交清单时禁止发布、提交、GC。

如果逐字实现，首次安装可能无法保存第一台服务器。

建议改为以下状态机：

| 加载结果 | 发布 | 提交 | GC |
|---|---|---|---|
| 可信已提交清单 | 允许 | 允许 | 允许 |
| 确认首次初始化 | 允许空状态 | 允许首次原子提交 | 禁止，直至首次可信提交 |
| 可信旧版配置 | 允许受限加载 | 允许受控迁移 | 禁止清理未确认归属材料 |
| 暂不可读、损坏、scope 不符 | 保留此前可信状态 | 禁止 | 禁止 |
| 版本过期、并发写入 | 不发布过期版本 | 拒绝过期提交 | 禁止基于旧版本回收 |

GC 应与提交使用同一写入协调机制，覆盖完整的写新修订、发布清单与回收过程。

仅在 GC 开始前重新读取一次清单仍然不够，新的修订可能已经写入 Keychain，但尚未发布清单。

遗留的无账号标识材料，如无法可靠证明归属，应保留。

## E.3 主代理必须提前冻结的契约

R1-W 和 R2-W 在文件目录上可以并行，但目前在语义上仍然相互依赖。

建议 Claude 在派发前补一份短接口增量，至少冻结以下项目。

| 编号 | 契约 | 必须明确 |
|---|---|---|
| K1 | 认证声明 | 来源标识、来源修订、跳板 ID、完整证书策略、临时记录 |
| K2 | 路由判定 | 自动 HOST_SSH 的无材料请求模式、业务 kind、SSH 所需结果 |
| K3 | Offer/Handle | peer 卸载适用范围、证明校验、Void、禁止混用 |
| K4 | 结果交付 | `authGrant` 各业务位置、SFTP SSE、缺省及错误语义 |
| K5 | 撤权 | Pending 与 Active、先撤权后到达、重复撤权、失败收敛 |
| K6 | 错误与重试 | `invalidRequest`、`policyDenied`、`authRequired`、允许重认证的原因 |
| K7 | 材料使用确认 | 哪些信号能够证明本次人工输入实际参与成功认证，可否记住 |
| K8 | 恢复 | 内部恢复权派生、失效、共享 flight、恢复后 Handle 归属 |
| K9 | Swift protocol | source 快照和准备阶段、授权结果、取消与失效、Fake 对应行为 |
| K10 | Golden | JSON、HTTP 证明头断言、能力协商、错误矩阵、WIRE 同步归属 |

其中 K7 值得单独强调。

`authGrant: active` 只能证明取得复用授权，不能证明某个密码被服务器接受。例如同一次请求中提供密码，但 SSH 实际使用 agent 密钥成功。此时不能保存该密码。

优先方案是让显式覆盖限定相应认证策略，并建立本次材料确实被使用的可信完成结果。无法证明时禁止记住。需要新增非敏感结果信息时，由 Claude 统一冻结，不能靠 Swift 从 `.connected` 推断。

另外，原 R3 卡第 19 行明确禁止修改 Swift，第 464 行将跨语言 golden 同步安排到 R4，而 B.19-1 要求 R3 同时完成两端实现。

**这项归属冲突也必须现在消除。**

## E.4 Golden 与文件归属

建议保留原 R1/R2 的分工：

- Claude 先冻结契约及状态机。
- R1-W 是 `mesh/conn/testdata/contract/**` 和 `mesh/conn/WIRE.md` 的唯一写入者。
- R2-W 只读共享 golden，维护 Swift 解码、编码、协议替身和注册表断言。
- 主代理统一核对磁盘、Go 注册和 Swift 注册数量。
- 主代理负责总门禁、结果文件和跨端真实场景。

还有一个小冲突，原 R1 卡把版本不符列入 403，B.18-4 已裁定仅 configVersion 不匹配返回 `authRequired`。worktree `WIRE.md:423` 仍保留旧说法，应统一修正。

---

# F. BACKLOG 归类

| 条目 | 裁定 | 理由 |
|---|---|---|
| N1 注册表注入 | 保留 BACKLOG，附条件 | 完整依赖注入重构可延期，错误注册表导致错误授权的生产路径必须本轮解决 |
| N2 观察者生命周期 | 部分移回本轮 | 解绑和旧 Task 影响新客户端授权的部分属于 P0-5，纯展示清理可延期 |
| N3 注册表有界 | 保留 BACKLOG | 有界策略可单独设计，但不得通过简单删除撤销记录破坏防重放 |
| N5 原始字段比较 | 涉及凭据决策的部分移回本轮 | 已直接影响已保存来源选择、编辑、保存和删除 |
| B.20-2 peer 多读材料 | 移回本轮 | 涉及一次性材料消费、解锁提示、迁移与错误失败 |
| B.18-3 / B.19-3 真实账号代次 | 保留 BACKLOG | 用户已接受平台能力边界，当前阶段仍须正确处理可观察账号切换 |

## N5 为什么不能整体延期

本次核查到实际使用 `hasSameAuthenticationTarget` 的位置包括：

- `AppModel+ConnectionMaintenance.swift:96`
- `AppModel+Identities.swift:247,336`
- `AppModel+ServerManagement.swift:219`
- `ServerEditorView.swift:398`
- `FleetConfigurationStore.swift:44`

这些调用直接决定是否读取已保存密码、是否清除旧凭据，或者是否沿用材料。

因此应该明确：

> 所有决定凭据读取、继承、覆盖、保存、删除及授权分组的调用方，本轮迁移到统一规范化声明与不可变绑定验证。仅用于非安全相关界面刷新、展示比较的旧辅助函数，可以留到 BACKLOG。

N1、N2 同理。可以延期的是全面清理工作，不能保留实际的错误授权窗口。

---

# G. 是否拆成两步

**建议一张返工卡、四个内部检查点、一次正式复审。**

不建议将整个 Go 做完后才开始 Swift。那样会浪费可以独立完成的工作，也容易在最后阶段才发现契约无法表达。

推荐顺序：

| 检查点 | 主代理 | R1-W | R2-W |
|---|---|---|---|
| 0. 规格冻结 | 确定 K1–K10、状态机及失败矩阵 | 核对 Go 可实现性 | 核对 Swift 可实现性 |
| 1. 独立风险关闭 | 审核行为 RED | 身份、实际因子、代次、AuthAttempt | **优先完成 P0-4**，随后编辑安全 |
| 2. 授权核心 | 核对跨端 golden | Grant、撤权、Recover、转运授权 | 无材料 Lease、快照、等待队列、发送门禁 |
| 3. 全调用链闭合 | 集成真实客户端与 netd | 迁移现有业务、删除裸身份借用 | 迁移生产来源及调用方、SFTP 完成流程 |
| 4. 正式验收 | 全门禁、证据、结果文件，送一次复审 | Go race、真实 sshd | iOS 模拟器、真实 macOS 调用方 |

其中检查点 0 是接口审查，检查点 1–3 是同一轮返工的内部验收，不消耗新的正式返工轮次。

特别建议将以下内容列为进入检查点 3 的前置条件：

- 已证明 H2 永远不能取得 T1。
- 已证明正常复用仍然只认证一次。
- 已证明撤权能够取消在途认证及阻止迟到交付。
- 已证明 iOS 配置加载失败零删除。
- 已证明 peer 卸载不消耗一次性材料。
- 两端对共享错误、激活、重试矩阵结论一致。

如果这些核心行为还未成立，就不应继续大规模迁移业务调用方。

---

# 最终建议修订清单

## 一、B.20 修订

### B.20-1

- [ ] 区分公钥获取渠道、授权来源、凭据修订。
- [ ] 明确目标及各跳的来源修订表示。
- [ ] 唯一声明构造器覆盖完整有效配置。
- [ ] 要求证书时禁止所有降级路径，验证实际成功因子。
- [ ] 跳板借用绑定实际转运代次，保留合法 OTP 跳板复用。

### B.20-2

- [ ] peer 容错仅适用于自动 HOST_SSH 卸载。
- [ ] Handle 校验完整授权归属，不消费、不激活。
- [ ] Offer 立即 Void，材料在 ticket 构造前释放。
- [ ] 为可能卸载的请求提供 Go 权威、无材料的判定方式。
- [ ] 明确 `authGrant` 缺省、`active`、`void` 的语义以及 SFTP 的结果承载位置。

### B.20-3

- [ ] AuthGrant 原子绑定实际目标及各跳的代次引用。
- [ ] 明确授权校验、租约取得、业务提交与撤权的并发顺序。
- [ ] 明确 Pending、Active、Suspended、Revoked、Void 生命周期。
- [ ] 覆盖所有信任变更提交入口。
- [ ] 独立恢复权按业务派生，flight 按授权归属隔离。
- [ ] 明确原身份恢复成功后合法授权如何更新代次。
- [ ] Swift 使用无材料租约，贯穿实际发送和最终业务交付。
- [ ] 处理 revoke 早于 Pending 登记的迟到请求。

### B.20-4

- [ ] R2 覆盖实际材料写入、生成、导入、清除和已观察到的替换。
- [ ] 依赖服务器与各跳快照递归退役。
- [ ] 部分写入成功也不得继续认可旧授权。
- [ ] R4 保留 macOS 持久化修订、崩溃一致性及回收。

## 二、返工卡修订

- [ ] 开工前冻结 K1–K10，明确跨端 golden 唯一写入者。
- [ ] P0-4 作为独立首个检查点，补首次安装及并发 GC 边界。
- [ ] P0-2 增加握手内部信任替换和恢复后代次测试。
- [ ] P1-4 明确 SFTP 授权完成与禁止重放的边界。
- [ ] P1-5 增加实际材料使用证明及错误覆盖密码测试。
- [ ] P1-6、P1-7 统一为无需 SSH 时零无谓取材。
- [ ] C.1 补已保存来源重启后重新读取，以及真实生产入口并发测试。
- [ ] 补 `forward_reconnect_test.go:304` 的确定性测试改造。
- [ ] N2、N5 涉及授权正确性的部分移回本轮。
- [ ] 明确 R3 两端 `authGrant` 实现责任，消除原卡禁止修改 Swift 的冲突。
- [ ] 维持行为级 RED → GREEN、真实 sshd、Go race、iOS 专项、direct 全量 PASS 和完整删除审计。

**最终意见：不需要重新推翻 AuthIdentity / AuthGrant / AuthAttempt 的总体设计，也不需要增加第二轮返工。需要在这一次返工开始前，把传输归属、来源修订、peer 取材及恢复后授权四个关键语义定死。** 这四处决定了最终实现能否同时满足身份隔离、一次认证和长期可维护性。