# P2-09 统一认证身份与复用授权设计

**裁定建议：停止在当前 P2-09 实现上继续收尾。保留凭据拆分成果，重做连接身份、复用授权、并发拨号归属和 iOS 持久化部分。先修订契约，再拆卡实施。**

三轮审查的共同问题，是连接层一直没有一个能够同时回答以下三个问题的权威对象。

- 这条 SSH 连接实际使用什么身份完成了认证？
- 当前请求凭什么有权使用这条连接？
- 连接断开以后，谁有权决定下一次认证使用什么身份？

目前这三个问题分别由摘要、会话记录、拨号参数、等待者状态和平台凭据来源共同回答，无法建立完整的不变量。

我的建议是引入三个职责明确的对象。

| 对象 | 唯一职责 | 生命周期 |
|---|---|---|
| `AuthIdentity` | 定义认证身份是否相同 | 一次确定的认证身份 |
| `AuthGrant` | 证明某个主体有权使用该身份 | 授权创建至撤销 |
| `AuthAttempt` | 管理一次认证及其不可逆终止 | 单次认证尝试 |

连接池、ControlMaster、PTY、SFTP、monitor、转发和维护操作全部经过同一个授权入口。业务层不再自行判断身份相同，不再自行寻找可借用的活会话。

本次只读核查了主仓三份审查报告、主仓冻结接口及 `/Users/y/data/ios/sshmon-wt/p2-09` 的实际未提交源码。worktree 基线为 `378a7e5`，其中接口文档只到 B.8，以下契约补丁以**主仓 B.10.9** 为基准。未修改文件，未运行会写入构建目录的测试。

---

# 一、统一设计

## 1. 认证身份的定义

### 1.1 只有 Go 可以构造最终身份

建议在 `mesh/sshcore` 中定义内部不可变类型，`conn` 负责把规划结果转换为其输入，`connsvc` 负责授权。

概念模型如下。

```go
type AuthIdentity struct {
    Version       uint16
    AccountScope  AccountScope
    Engine        Engine
    Target        EndpointIdentity
    Hops          []EndpointIdentity // 外 → 内
    Peer          PeerIdentity
    Transport     TransportPolicyIdentity
}

type EndpointIdentity struct {
    RecordID      string
    Host          string
    Port          uint16
    Username      string

    ConfigAlias   string
    TrustName     string
    TrustPort     uint16
    TrustScope    string
    TrustRevision TrustRevision

    MethodPolicy  AuthMethodPolicy
    Factors       []AuthFactorIdentity
}

type AuthFactorIdentity struct {
    Method                 AuthMethod
    PublicKeyFingerprint   Fingerprint
    CertificateFingerprint Fingerprint
    CredentialBinding      CredentialBindingID
    PasswordTag            SecretTag
    SignerPolicy           SignerPolicy
}
```

这是内部模型草案，不是允许直接 JSON 编码的结构。真实实现应使用私有字段、受控构造函数和不可变副本。

**身份相等的定义是所有字段严格相等，包括有序跳板及每一跳的全部认证约束。**

身份摘要可以加速索引，但不能存在第二套身份计算规则。

```text
IdentityKey = HMAC-SHA256(
    processIdentityKey,
    canonicalEncode(AuthIdentity)
)
```

采用确定性的带类型、带长度编码。禁止通过字符串拼接构造主键，禁止截断摘要作为最终相等判断。

### 1.2 字段取舍

| 字段 | 是否进入身份 | 理由 |
|---|---|---|
| 账号及账号代次 | 必须 | 防止切换账号后继续使用上一账号的连接 |
| 实际目标 host、port | 必须 | 决定连接端点，包括默认端口规范化 |
| username | 必须 | SSH 远端账号不同 |
| `ServerID` | **必须** | 不同主机记录是不同授权边界，即使地址和用户名相同 |
| 快速连接的临时记录 ID | 必须 | 无保存记录时也不能使用空 ID 作为公共身份 |
| `sshConfigAlias` | 必须 | 同一地址可能使用不同身份、代理、信任策略 |
| 认证方式及显式身份策略 | 必须 | 指定证书、指定密钥、密码、自动选择的授权要求不同 |
| 实际认证成功的方法和因子 | 必须 | `automatic` 最终使用 agent A 或密码 B，结果不能视为相同 |
| 期望公钥指纹 | 必须 | 防止同一路径、同一 agent 下换钥后复用旧身份 |
| 完整用户证书指纹 | 必须 | 同一公钥可以获得不同主体、有效期或权限的证书 |
| 证书必需标志 | 必须 | 缺证书时不能降级为裸公钥 |
| 外部密钥 `keyRef` 及授权来源 | 必须 | 同一公钥可能对应不同安全设备或访问策略 |
| 密码身份标记 | 必须 | 相同主机、用户名下的旧密码 A 和新密码 B 必须隔离 |
| 密钥来源修订、身份文件策略、agent 选择策略 | 必须 | 路径或 agent socket 本身不能代表密钥身份 |
| 每跳 ID、端点、认证及信任身份 | 必须 | 任一跳改变都会改变完整连接身份 |
| `peerNodeID`、`peerService` | 必须 | `hostSSH`、子网及普通 SSH 不属于同一授权域 |
| `TrustName`、信任范围及信任修订 | 必须 | 防止信任重置、私网同址及跳板上下文混用 |
| 实际 SSH 引擎 | 必须 | sshcore 与 OpenSSH 的认证能力及连接实现不同 |
| `DialCommand`、代理与安全相关有效配置 | 必须 | 决定实际到达目标的方式及认证约束 |
| PTY、SFTP、exec、monitor、转发类别 | **禁止** | 同一认证连接应支持不同 channel |
| `sessionId`、`ptySessionId`、`attemptId` | 禁止 | 它们是业务对象或尝试的标识 |
| RTT、LAN/Relay 状态、当前 IP、候选顺序 | 禁止 | 合法动态路由变化不应导致重新认证 |
| 窗口尺寸、语言、命令、终端名称、timeout | 禁止 | 不改变 SSH 认证主体 |
| `authHandle`、客户端实例证明 | 禁止 | 它们属于授权层 |
| 原始密码、PEM、私钥口令、证书正文 | 禁止 | 遵守 B.1 和 B.4 |

补充三项重要裁定。

**第一，`ServerID` 应当进入身份。**

当前 `pool_fingerprint.go:95–97` 明确把它留给 eviction 使用。C1 已经证明这种做法能够导致不同记录之间误复用。

代价是用户保存两条完全相同的主机记录时，两条记录分别认证。我认为这是合理的安全边界，需要明确修订 Q47 中的「同一主机身份」。

跳板使用自己的稳定记录 ID。不能把最终目标的 ServerID 塞进每个跳板的身份，否则两台目标主机通过同一跳板时又需要重复认证。

**第二，密码使用进程内带密钥标记。**

```text
PasswordTag =
    HMAC(Kepoch, "password/v1" || endpointScope || passwordBytes)
```

`Kepoch` 由 netd 启动时随机产生，永不持久化、输出或跨实例复用。

不得使用普通 SHA256(password)，不得把这个标记交给 Swift，也不得把摘要作为客户端证明。

用户重新输入相同密码时，可以在同一 epoch 中识别为相同身份。重新输入不同密码时得到不同身份。

**第三，私钥口令和 OTP 需要区分。**

私钥口令用于解锁本地密钥，实际 SSH 主体由公钥、证书和密钥授权来源决定。保存的口令、PEM 或其他材料发生替换时，通过凭据修订隔离。

一次性 OTP 不进入身份。否则每次 MFA 都会产生新身份。需要记录的是已经完成的认证因子及其策略。

如果 Claude 要继续保留原卡「任意原始凭据字节不同均不复用」的严格语义，可额外加入带密钥的材料版本标记。但必须明确这会限制同一密钥通过不同来源恢复的能力。

我建议冻结为**认证主体、授权来源及凭据修订相同**，保留密码的独立区分。

---

## 2. 解决最容易被忽略的问题：拨号之前未必知道身份

现有实现反复出现漏洞的直接原因，是试图在尚未取得认证材料时计算一个可用于查池的完整身份。

这里必须定义两个状态。

```text
AuthIntent
    ↓ 解析身份要求、取得授权、确定材料
Resolved AuthIdentity
    ↓ SSH 实际认证与一致性验证
AuthenticatedTransport
```

`AuthIntent` 仅描述请求约束，不能作为连接池主键。

例如以下请求：

```text
host=prod
user=ops
authMethod=automatic
credentials=nil
```

它可能代表：

- 使用系统 agent 中的公钥 A。
- 使用已保存密码 B。
- 使用一次性密码 C。
- 使用要求证书的外部密钥 D。
- 请求使用另一条已认证连接。

它本身没有唯一的 `AuthIdentity`。

因此规定：

1. 身份未确定时禁止查池和合并拨号。
2. 持有有效 grant 时，从 grant 取出已经确定的身份。
3. 新认证时，由认证入口解析实际选择的身份。
4. 自动选择还无法确定实际成功方法时，只能在独立的认证尝试内完成，禁止建立公共的空身份条目。
5. 成功后按实际接受的认证身份发布连接。
6. 如果成功身份不满足原始约束，关闭连接，不得发布。

对首次同时打开 PTY 和 SFTP 的体验，可由 Swift 的共享 `ConnectionClient` actor 对**同一个明确的凭据来源和同一次用户授权动作**排队。第一个操作取得有效 grant 后，其余操作使用 grant。

这个队列不参与 SSH 身份判断，也不能根据 ServerID 把不同的认证动作合并。

---

## 3. 复用授权：引入 `AuthGrant`

### 3.1 为什么直接拿 AuthIdentity 查池仍然不安全

以下字段即使全部正确，也不能证明持有请求的人获得了复用权限。

```text
serverID
host
username
publicKeyFingerprint
certificateFingerprint
jumpChain
```

它们可能出现在主机配置、计划响应和共享状态中。

如果知道这些字段就能使用已认证连接，知道别人的公钥和主机配置就可能获得相应终端权限。

因此池必须只接受来自授权服务的内部引用。

```go
type AuthGrant struct {
    // 所有字段私有，不可序列化
    identity       AuthIdentity
    epoch          Epoch
    caller         CallerIdentity
    clientInstance InstanceBinding
    configVersion  ConfigVersion
    permissions    GrantPermissions
    generation     uint64
    revoked        bool
}
```

建议接口按下列职责区分。

```go
Authenticate(ctx, intent, credentials, owner)
    -> (TransportLease, AuthGrant, error)

Borrow(ctx, grant, intent, operation)
    -> (TransportLease, error)

Recover(ctx, recoveryGrant, policy)
    -> (TransportLease, error)

Revoke(grant)
```

`Borrow` 没有凭据参数，没有认证回调，没有拨号能力。

`Recover` 只能由已经获授权的内部长期持有者调用。

从类型层面消除 `PoolOnly` 的必要性。

### 3.2 authHandle 的交付方式

我建议采用**客户端生成随机候选值，netd 在认证成功后登记激活**的方式。

它与 netd 生成并签发随机 handle 具有相同的服务端授权语义，同时避免在现有 ticket、PTY、SFTP、exec 和 SSE 中新增敏感响应。

特别是现有 `ticket` 在真正 SSH 认证之前就已经返回，不能把 ticket 签发当作认证成功。

流程如下。

```text
App 启动
  生成进程内实例证明 I

首次打开 monitor
  生成独立随机候选 H
  发送 I + Auth-Offer:H + 配置版本 + 凭据

netd
  建立 pending 记录
  完成 SSH 认证
  核实实际 AuthIdentity
  原子登记 H → AuthGrant
  发布 connected

随后打开 PTY / SFTP / 转发
  发送 I + Auth-Handle:H + 配置版本
  不读取 Keychain
  不发送原始凭据

netd
  验证 grant
  比较完整身份与请求约束
  按 AuthIdentity 借用连接
```

候选值使用 32 字节密码学安全随机数，base64url 无填充。

候选值在认证完成前没有任何权限。失败、取消、超时或 ticket 失效时销毁。不得将已使用、已撤销的相同候选值重新绑定到新身份。

服务端只保存带域分离的摘要，并校验：

- 当前 netd epoch。
- 实际控制通道 Caller。
- 客户端实例证明。
- 账号及账号代次。
- 当前授权范围。
- 原始认证身份及配置修订。
- grant 是否已经撤销。
- 当前连接及其代次是否仍然有效。

持有 handle 不允许修改目标、用户名、认证方式、跳板或凭据来源。

**携带 `authHandle` 的请求禁止同时携带 `credentials`。**

这个规定直接消除 C1 中 iOS 已保存主机转发同时携带凭据与活会话 ID 的歧义。

### 3.3 生命周期

| 事件 | 处理 |
|---|---|
| 首次认证成功 | 激活 grant |
| 从相同身份的连接池借用 | 验证 grant 后取得独立 lease |
| 某个 channel 关闭 | 释放 lease，不影响其他 channel |
| 最后一个 channel 关闭 | 按既有 idle TTL 保留连接 |
| 底层传输断开 | grant 进入 suspended，禁止新增借用 |
| 原身份 A 成功恢复 | 对仍有效的同身份授权重新绑定传输代次 |
| 新身份 B 认证成功 | 创建新 grant，旧 A grant 不随之变化 |
| 配置身份变更、账号切换、信任重置 | 撤销对应授权及其 pending 操作 |
| App 新进程 | 无法继承旧实例证明及 handle |
| netd 重启 | 全部 grant、摘要密钥及传输失效 |

App 崩溃后继续托管的 PTY 使用宿主内部持有的恢复授权。它与已经消失的 App 进程持有的外部 grant 分开管理。

### 3.4 与 B.10 实例证明的关系

**建议合并底层证明机制，保留不同权限。**

B.10 当前冻结了：

- `AirTTY-Reauth-Owner`
- `AirTTY-Reauth-Attachment`

建议扩展为以下体系。

| 证明 | 作用 |
|---|---|
| `AirTTY-Auth-Instance` | 证明本次请求来自同一个进程内授权实例 |
| `AirTTY-Auth-Handle` | 证明有权借用某一个确定身份 |
| `AirTTY-Reauth-Owner` | 证明有权为某个 PTY 恢复原认证身份 |
| `AirTTY-Reauth-Attachment` | 证明当前仍是该次有效附着 |

以上证明可以由同一个进程内随机根密钥通过独立用途标签派生。根密钥永不发送，证明之间不得互相替代。

```text
进程内随机根密钥
  ├─ 实例证明
  ├─ PTY 专属 owner 证明
  └─ 各次独立 attachment 证明
```

B.10 仍然要求实际 `.owner`、可交互附着、当前附着代次及 pending prompt 全部有效。

持有 SFTP 复用权不代表有权要求用户交出私钥。持有 PTY 控制权也不自动取得静默读取 Keychain 的权限。

另外，实例证明在这里是进程内秘密持有证明，不能独立抵抗已经读取进程内存、控制令牌和所有请求头的本机攻击者。现有控制 socket、UID、Caller 和 cbridge 边界仍然必须保留。

---

## 4. 连接池、等待者与重拨

### 4.1 连接池只接受完整身份

建议池内部只剩两张核心表。

```go
entries map[IdentityKey]*poolEntry
flights map[IdentityKey]*dialFlight
```

每个 `dialFlight` 的 identity 创建后不可改变。

```go
type dialFlight struct {
    identity AuthIdentity
    done     chan struct{}
    result   *poolEntry
    err      error
}
```

完成条件只有两个。

```text
成功：result.identity == flight.identity
失败：result == nil
```

不存在 `resolvedFP`。

不存在等待者能决定自己是否可以跟随另一个身份的布尔条件。

等待者被唤醒后必须重新验证自身授权、请求上下文及身份，不能直接继承拨号发起者的权限。

### 4.2 A → B 的处理

这是本次设计最重要的裁定。

假设 PTY、monitor、转发原来共用身份 A。传输断开后，用户重新输入密码 B。

```text
A 的恢复尝试
    ↓
发现新材料不属于 A
    ↓
结束 A 的尝试
    ↓
仅在明确获得重新认证授权后创建 B 的新尝试
    ↓
B 认证成功
    ↓
只给 B 的授权发起者建立新连接和新 grant
```

| 请求者 | 可否自动跟随 B |
|---|---|
| 明确提交 B、获得新认证授权的前台操作 | 可以，作为新的 B 尝试 |
| 原 PTY 的普通自动恢复 | 不可以 |
| 明确携带 A 的等待者 | 不可以 |
| 持有 A handle 的 SFTP | 不可以 |
| 原 monitor | 不可以 |
| 后台转发 | 不可以 |
| 无 session ID 的等待者 | 不可以 |
| 具有相同 ServerID 的另一个终端 | 不可以 |
| 后续明确取得 B grant 的新操作 | 可以 |

对于原托管 PTY，我建议第一版采用最保守且最容易证明正确的规则：

**原 PTY 只能原身份恢复。改变认证主体必须明确新建连接。**

如果产品将来需要保留原 `ptySessionId` 并允许用户主动换身份，需要新增独立的前台 `ReauthenticateAsNewIdentity` 契约，明确授权、旧输入处置和 `shellGeneration` 更新。不要将它隐含在现有 `credentialRequired` 中。

### 4.3 跳板连接

每个跳板有自己的完整前缀身份。

```text
J1      = Identity(Hop1)
J2      = Identity(Hop1, Hop2)
Target  = Identity(Hop1, Hop2, Target)
```

目标重拨时，若 J1、J2 的授权和连接仍有效，只对目标重新认证。

如果 Hop2 的密钥改变：

```text
J1              可继续使用
J2              必须重新认证
经过 J2 的目标   必须重新认证
```

跳板的授权应限于后续连接所需的 `direct-tcpip` 等能力。不能因为获准通过跳板建立目标连接，就自动取得在跳板上开交互式 shell 的权限。

### 4.4 各业务统一行为

| 业务 | 首次借用 | 底层连接断开后 |
|---|---|---|
| SSHCore PTY | 有效 grant | 原身份精确恢复，必要时 B.10 |
| monitor | 有效 grant | 原身份非交互恢复，缺材料进入现有失败或等待语义 |
| SFTP | 有效 grant | 原流结束，新开必须重新获得有效授权 |
| exec | 有效 grant | 禁止自动重放命令 |
| 转发 | 有效 grant | 原身份非交互恢复，缺材料锁定 `authRequired` |
| `test`、`deploy-key` | 有效 grant 或明确新认证 | 不隐式切换身份 |
| `cwd` | 原 session 所属的已授权连接 | 零新增拨号、零认证 |
| PTY resume | 原 PTY 附着权限 | 不生成新的连接复用授权 |

`resume` 可以恢复原有终端画面和控制权，但不能把附着时提交的 B 配置写入原来使用 A 的宿主身份，更不能据此获得 A 的 SFTP 或转发权限。

---

## 5. 认证尝试必须具有不可逆终止态

### 5.1 当前 x/crypto 确实无法仅靠回调返回错误解决

worktree 锁定 `golang.org/x/crypto v0.33.0`。我核对了本机模块源码及对应的[上游 client_auth.go](https://github.com/golang/crypto/blob/v0.33.0/ssh/client_auth.go)。

三个关键行为：

- `client_auth.go:72–114` 中普通认证错误可能继续选择其他认证方法。
- `356–359` 中 signer 返回错误会结束当前公钥方法。
- `549–555,593–594` 中 keyboard-interactive 可以在 challenge 回调执行前直接收到服务器成功响应。

因此，仅给 `PasswordCallback`、`KeyboardInteractive` 和 `PublicKeysCallback` 增加 `abortedErr()` 检查，仍然不够。

SSH 的合法多因素认证还需要保留服务端的 partial success 语义，见 [RFC 4252 §5.1](https://www.rfc-editor.org/rfc/rfc4252#section-5.1)。

### 5.2 统一 AuthAttempt

```text
Created
  → Resolving
  → Authenticating
  → Authenticated
  → Committed

任何尚未提交的状态
  → Aborted
```

`Aborted` 不允许恢复。

一个 attempt 覆盖目标、需要新认证的各跳、口令解密、外部签名、原生 agent 和 MFA。

必须统一包装：

- `ssh.Signer.Sign`
- `ssh.AlgorithmSigner.SignWithAlgorithm`
- `ssh.MultiAlgorithmSigner.Algorithms`
- 原生 `ag.Signers()` 返回的 signer。
- 本地 PEM signer。
- 外部密钥 signer。
- `ssh.NewCertSigner` 产生的最终 signer。
- password、passphrase、keyboard-interactive、host key、externalSign 回调。
- agent 的连接、枚举、读写截止时间和取消。

包装时保留原 signer 实现的算法接口，尤其需要防止 RSA SHA-2、FIDO2 和证书协商因类型包装发生退化。

每次签名必须核对期望公钥、算法、签名结果以及原始待签名数据，拒绝空签名和无效签名。

### 5.3 错误分类

| 事件 | 行为 |
|---|---|
| 服务端不接受尚未签名的候选公钥 | 可按已经授权的自动策略继续 |
| 合法 MFA 要求下一因子 | 继续当前 attempt |
| 用户取消 | 立即 abort |
| agent 拒签、签名超时 | 立即 abort |
| 外部签名失败或验签失败 | 立即 abort |
| 空签名、损坏密钥、无法核验声明 | 立即 abort |
| 指定证书缺失或不匹配 | 禁止裸密钥和密码降级 |
| 附着授权失效 | abort 当前 attempt，保留原 PTY 等待状态 |
| 网络不可达、纯传输中断 | 交给原 Lifecycle 分类恢复 |

### 5.4 最稳妥实现

**推荐在锁定的 x/crypto 版本上维护范围极小、可审查的认证控制补丁，并争取上游支持。**

原因是 `ssh.AuthMethod` 的关键方法未导出，外部包装层无法完整控制认证方法选择，也不能可靠判断所有认证因子的实际成功结果。

建议补丁只提供两项能力：

1. 在认证调度循环、实际发送新的认证方法之前、接受认证成功之前，检查 attempt 的终止状态。
2. 报告真正被接受的认证方法、公钥及 partial success，用于构建和核实最终身份。

不改变 SSH 密码算法、密钥交换或协议格式。

同时保留外部防线：

```text
Abort
  → 原子记录第一个终止原因
  → 禁止所有后续回调及签名
  → 取消 PromptBroker 请求
  → 关闭本次 attempt 的 agent 连接
  → 关闭本次握手 transport
  → 等待握手 worker 收敛
  → 清除认证材料
```

已经借用的跳板传输只释放本次租约，不关闭其他业务正在使用的共享传输。

若 Claude 不接受维护依赖补丁，可以采用统一 signer 包装、同步关闭底层连接、握手结果复核、入池复核和开 shell 前复核的实现。该方案需要通过真实协议报文测试证明没有备用认证请求。

我不会仅凭这种实现通过「零备用认证报文」的设计审查。

---

## 6. OpenSSH ControlMaster

### 6.1 推荐保留复用能力，但必须收紧边界

Q47 和 Q49 已经明确要求 OpenSSH 的 PTY、SFTP、监控及维护操作共用已认证 master。

因此不建议直接永久取消 OpenSSH 复用。

推荐改为：

```text
明确认证
  → 启动 netd 私有的独立 master
  → 完成认证及身份验证
  → 发布 AuthIdentity + master generation
  → 激活 AuthGrant
  → 所有业务通过该 master 打开独立 channel
```

master 的索引同样使用完整的 `AuthIdentity`。ControlPath 只是内部传输位置，不是复用凭证。

master 必须具有独立的随机生成路径，位于 netd 独占的受保护目录。比较完整身份和 master 实例代次，验证路径所属、socket 类型与当前实例一致。

现有 `openssh/argv.go:102` 已经在复用路径加入 `ProxyCommand=/usr/bin/false`，这是值得保留的防线。

OpenSSH 官方文档明确说明，普通 ControlMaster 从连接在找不到控制 socket 时可能重新建立网络连接。因此仅设置 `ControlPath`、`BatchMode=yes` 或事前执行一次 `-O check` 都不够。[OpenSSH ssh_config(5)](https://man.openbsd.org/ssh_config.5#ControlMaster)

复用进程必须：

- 不取得任何原始认证材料。
- 不具备 askpass 授权。
- 不加载额外认证身份。
- 不允许自行建立新的网络连接。
- master 消失时返回连接失效，由上层授权入口决定是否重新认证。

更彻底的实现可直接建立受控 mux passenger，通过 Unix socket 传递独立的 stdio 文件描述符。OpenSSH 已定义该机制。[OpenSSH PROTOCOL.mux](https://github.com/openssh/openssh-portable/blob/master/PROTOCOL.mux)

### 6.2 必须承认 OpenSSH 的能力限制

系统 OpenSSH 对以下情况可能无法可靠报告实际被服务器接受的完整认证主体。

- 任意 `ssh_config` 中的多身份选择。
- 未限定 agent 的多把密钥。
- GSSAPI。
- 由外部程序托管的 PKCS#11/FIDO2 身份。
- 含外部命令的非受控跳板认证。

仅凭 socket 出现、配置文件摘要或解析 `ssh -v` 日志，不能证明最终身份。

我的建议分为两类。

| 类型 | 能力 |
|---|---|
| 可严格限定并验证认证身份的受管 master | 支持同一授权域内的无材料复用 |
| 无法确定实际认证主体的系统认证 | 保留兼容连接能力，不发布可跨操作借用的 grant，不参与按配置合并拨号 |

第二类应明确为 Q47/Q49 的契约例外。没有证明实际身份的实现不得自称满足第一类要求。

如果首轮无法完成可靠的受管 master 实现，先在 OpenSSH 上关闭跨操作无材料复用，保留 PTY、SFTP、exec、monitor、test、deploy-key 和转发需要时独立认证的能力。

**用户体验代价**是部分复杂主机打开第二种业务时可能再次触摸安全密钥、输入口令或完成系统认证。

这个取舍必须由 Claude 明确裁定，因为它改变了用户已经确认的 Q47/Q49。

---

## 7. iOS 配置与 Keychain 的一致性

### 7.1 当前实现必须重做

当前 worktree 中：

- `FleetStore.swift:406–418` 先写服务器 JSON，再修改多个 Keychain 项。
- `FleetStore.swift:460–466` 对跳板采取相同顺序。
- `MobileKeychainStore.swift:284–293` 分别保存不同材料。

无论把配置还是 Keychain 放在前面，只要覆盖原来的固定键，都存在进程中断产生错配的窗口。

进程内锁和 mutation revision 无法覆盖进程被杀后的恢复。

### 7.2 推荐采用不可变修订记录

保留原有 Keychain 后端、access group、可访问性和文件保护策略。

配置只保存一份具有原子提交点的版本化清单。

```json
{
  "schemaVersion": 2,
  "revision": "catalog-r8",
  "servers": [
    {
      "id": "server-1",
      "authRevision": "server-r3",
      "credentialRevision": "credential-r9",
      "host": "prod.example",
      "username": "ops",
      "publicKeyFingerprint": "SHA256:...",
      "jumpRefs": [
        {
          "id": "jump-1",
          "authRevision": "jump-r5"
        }
      ]
    }
  ],
  "jumps": []
}
```

Keychain 项采用不可复用的新版本键。

```text
(accountScope, recordKind, recordID, credentialRevision, field)
```

例如：

```text
account-1/server/server-1/r9/password
account-1/server/server-1/r9/privateKey
account-1/server/server-1/r9/passphrase
```

每项值都绑定相同修订、记录归属和端点身份。允许按字段保存，以维持 B.10 的单项禁止交互读取。

清单中记录哪些字段应当存在。不能把缺失字段解释成空密码。

### 7.3 提交流程

```text
1. 固定旧清单修订 R0。
2. 创建新的不可变认证修订 R1。
3. 使用全新 Keychain 键写入 R1 所需材料。
4. 完成全部写入及归属、完整性验证。
5. 确认当前清单仍为 R0。
6. 原子提交完整的新配置清单 R1。
7. 发布内存状态，撤销受影响的旧授权。
8. 延迟回收不再被引用的旧 Keychain 项。
```

第 6 步是唯一可见提交点。

服务器和跳板必须处于同一个事务清单，或者由同一个原子根清单引用不可变的服务器及跳板清单。

修改跳板时同步更新所有受影响服务器的身份修订。账号切换、删除和迟到的密码记住确认也必须走同一提交入口。

### 7.4 进程中断结果

| 中断位置 | 重启后结果 |
|---|---|
| 新 Keychain 写入之前 | 使用旧配置和旧材料 |
| 新密码已写，私钥写入失败 | 使用旧版本，新密码成为孤儿 |
| 全部新材料写完，配置尚未提交 | 使用旧版本 |
| 配置原子替换完成 | 使用完整新版本 |
| 新配置已提交，旧材料尚未删除 | 使用新版本，旧项等待回收 |
| Keychain 暂时不可访问 | 返回 unavailable，禁止跨版本读取 |
| 新版本缺少必需材料 | 安全失败，禁止寻找旧版本补齐 |

回收只能删除已经确认不属于当前清单、仍有效读事务及正在提交事务的项。启动时遇到配置损坏或读取受限，禁止盲目清理。

该模型通过单一可见提交点实现一致性，不假定文件系统和 Keychain 可以参加同一个原子事务。

### 7.5 删除绘制时 PEM 懒回填

删除 `MobileKeychainStore.readInlineKeyMetadata` 中读取旧 PEM 并写永久哨兵的分支。

旧记录缺少元数据时：

```text
未迁移
  → 用户明确发起连接或编辑保存
  → 获授权读取旧材料
  → 使用统一密钥解析能力验证
  → 提取公钥、算法及证书指纹
  → 按新修订事务提交
```

界面绘制、目标展示、列表刷新、路由规划不得读取 PEM。

暂时锁定、缺权限、缺口令、读取失败与永久格式损坏必须分别处理。不能因为一次读取失败就永久禁用已有密钥。

对传统加密 RSA PEM，使用经过验证的 Go 密钥解析能力或对应的平台实现，在获得口令后完整解密验证。不要继续扩展一套不完整的 Swift DER 猜测逻辑。

自动读取继续遵守 B.10 的无交互限制，采用独立 `LAContext` 和 `interactionNotAllowed`。[Apple Keychain 认证参数](https://developer.apple.com/documentation/security/ksecuseauthenticationuifail?changes=__4&language=objc)

---

## 8. stderr 脱敏与合法输出

### 8.1 先分离两个数据源

当前 `openssh/stderr_stream.go` 有两个独立设计错误。

- `282–296` 先截断认证原文，再做完整秘密匹配。
- `35–58` 把真正面向调用者的 stderr 当作可驱逐环形日志。

推荐从进程结构上分离。

```text
master 认证进程 stderr
    → 认证诊断脱敏器
    → 有界诊断记录

mux 业务 channel stderr
    → 原始字节
    → exec 输出计数器
    → ExecFrameStderr
```

认证诊断不应进入远端 `ExecFrameStderr`。远端程序的正常 stderr 也不应被当作本地登录诊断无条件替换。

对于无法证明认证阶段与后续字节边界的 OpenSSH 进程，认证进程的原始诊断默认不向外暴露，只提供白名单结构化错误。不得通过等待若干毫秒推断管道已经排空。

### 8.2 正确的流式多模式脱敏算法

建议使用 Aho–Corasick 或等价的完整多模式匹配器。

令：

```text
P = 当前可能出现的全部非空秘密字节串
L = P 中最大模式长度
```

每个流独立维护匹配状态和待提交字节。

```text
对每个输入字节：
    推进多模式匹配状态
    记录所有完整匹配覆盖的原始字节区间
    合并相交、包含及重叠区间
    只提交已不可能被未来匹配覆盖的字节
    被覆盖部分输出统一脱敏标记
    清零已处理原始字节

EOF：
    完成剩余匹配
    提交能够确认安全的剩余内容
    清零状态与模式材料
```

简单正确的实现可以始终保留最后 `L−1` 个尚未确定的原始字节，并保留跨边界匹配覆盖信息。优化实现可以仅保留仍可能构成模式前缀的后缀。

必须满足：

- 在原始字节流中匹配，不能先转成有损 UTF-8 字符串。
- 支持跨任意 chunk 的匹配。
- 重叠秘密必须整体覆盖。
- 只有脱敏后的输出可以截断为 32 KiB 诊断尾部。
- 禁止先截断原文再调用 `strings.ReplaceAll`。
- 新增 askpass 材料必须先注册脱敏模式，再交付给子进程。
- helper token、各跳材料及约定编码形式纳入相同机制。
- 原始缓冲、匹配状态、模式副本均属于 B.4 临时材料。

如果密钥材料过大导致匹配器超过明确资源上限，关闭原始诊断输出，返回结构化错误。禁止转为未脱敏输出。

还有一个不可忽略的生命周期约束：master 认证完成后可能仍有迟到字节。若必须立即释放原始材料，就必须保证后续 master 诊断永远不会重新进入可公开输出。不能继续保留一份可恢复秘密的匹配器来绕过 B.4。

### 8.3 exec 输出严格遵守 WIRE.md

依据 worktree `mesh/conn/WIRE.md:147,151,153`：

- stderr 保持原始字节。
- stdout 和 stderr 合计上限 262144 字节。
- 超限关闭远端会话。
- 唯一终态为 `exitCode=1`、`error.code=outputLimitExceeded`。
- 超时或取消后的本地写入预算继续使用 2 秒。

建议统一用一个输出仲裁器负责两个输入流的计数及写帧。

```text
remaining = 262144 - emitted

收到 n 字节：
    accepted = min(n, remaining)
    写出 accepted 字节
    emitted += accepted

    如果 n > accepted：
        原子设置 outputLimitExceeded
        关闭远端 channel
        结束两个输出泵
        只发送一次终态
```

具体边界：

| 输出量 | 结果 |
|---|---|
| 64 KiB + 1 | 全部保留 |
| 256 KiB − 1 | 全部保留 |
| 恰好 256 KiB | 合法 |
| 256 KiB + 1 | 保留上限内字节，明确超限 |
| stdout 200 KiB + stderr 100 KiB | 合计超限 |
| 慢消费者 | 有界背压，禁止静默丢弃 |
| 消费者永久不读取 | 按超时及 2 秒预算关闭 |

当前 `stream_exec.go:98–125` 在包含跨界字节的整个 chunk 上直接返回超限，建议同时改正，保留上限以内的合法前缀。

---

# 二、P2-11 B.x 契约补丁原文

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

# 三、当前 worktree 的迁移与删除清单

## 1. 建议整体删除重写

以下路径相对于 `sshmon-wt/p2-09`。

| 当前文件 | 删除或替换内容 |
|---|---|
| `mesh/connsvc/session_adopt.go` | **整个删除**，包括 `adoptLiveSessionByID`、`adoptLiveSessionByServerID`、`liveConnectedSessionIdentityLocked`、`hopCredsMatchAdopted`、`sameTargetAuthIdentity` |
| `mesh/sshcore/pool_fingerprint.go` | 删除现有 `ConnectionFingerprint`、`ConnectionHopFingerprints` 及多来源身份计算，改用唯一身份构造器 |
| `mesh/sshcore/pool.go:190–390` | 删除 `followSessionRecovery`、`canFollowRecovery`、`canFollowInitialPrompt`、`resolvedFP`、`recoverySessionID`、`coalescePrompted` 等动态改键规则 |
| `mesh/sshcore/types.go:281–` | 删除可由调用方填写的 `ConnectionFingerprint`、`HopFingerprints`、`PoolOnly` |
| `mesh/sshcore/pool_dial.go` | 删除 `actualFP`、`hopIdentityChanged` 等拨号后重写身份的逻辑 |
| `mesh/connsvc/sessions.go` | 删除 `fingerprint`、`adoptedPoolOnly` 及重复身份副本 |
| `mesh/connsvc/tickets.go` | 删除 `issueTicketWithAdopted`、身份采用后丢弃凭据的分支 |
| `mesh/connsvc/stream_lifecycle.go` | 删除 `sshReconnectIdentity` 及其推导、应用和回填逻辑 |
| `mesh/connsvc/openssh/master_identity.go` | 删除独立的 `masterFingerprint`、`ForwardIdentity` 身份计算 |
| `mesh/connsvc/openssh/stderr_stream.go` | 删除截断原始认证数据和静默驱逐业务字节的实现 |
| `App/iOS/MobileKeychainStore.swift` | 删除绘制路径的 PEM 懒回填、永久不可提取哨兵、固定键覆盖更新 |
| `App/iOS/Stores/FleetStore.swift` | 删除先写 JSON、逐项覆盖 Keychain、失败后尝试回滚 JSON 的事务模拟 |

这里的整体删除针对具体职责和符号。连接池的引用计数、保活、idle eviction 等功能可以继续使用。

## 2. 迁移调用方

### Go

- `http_plan_ticket.go` — 请求模式验证、grant 校验和 pending 授权。
- `stream_pty_ssh_open.go` — 接收统一授权，删除新 PTY 自行恢复摘要。
- `stream_pty_reconnect.go` — 持有不可变的原身份恢复授权。
- `stream_pty_hosted.go`、`stream_pty_openssh.go` — 附着权限与复用权限彻底分开。
- `stream_exec.go`、`stream_sftp.go`、`stream_monitor.go` — 取得统一 lease。
- `maintenance.go` — 删除 `maintenanceWithAdoption`。
- `maintenance_forwards.go`、`maintenance_managed_forwards.go` — 使用独立操作 ID 和授权。
- `portforward.go`、`portforward_reconnect.go` — 删除背景参数改写及成功后采纳新摘要。
- `agent_unix.go`、`auth.go`、`auth_keys.go`、`external_signer.go` — 所有认证来源进入统一 attempt。
- `pool_handshake.go`、`probe_handshake.go` — 共用认证终止机制。
- `http_internal.go:95–135` — 删除旧 PEM 无法读取、解析、核验时返回成功的分支。
- `service.go:156–183` — 统一关闭顺序，不提前清掉仍被诊断处理使用的材料。

### Swift / App

- `ConnectionClient` 成为实例证明、grant 和前台认证协调的唯一持有者。
- `AirTTYTerminalAttachment` 持有不可变身份快照与内部授权引用。
- `AirTTYCredentialIdentityBinding` 补齐认证方式、期望公钥、证书、账号和持久化修订。
- `AirTTYCredentialSource` 区分新认证取材、已授权借用和 B.10 单项材料读取。
- macOS `ConnectionController` 自动转发改为显式 grant。
- iOS `TerminalSessionPage`、`FleetHostDetailView`、`MobilePortForwardSheet+Operations` 和 SFTP 调用方删除活 session ID 复用旁路。
- 快速连接的一次性输入消费后，仅保留有效 grant 和无敏感身份快照。

## 3. 建议保留的成果

当前 worktree 仍然有相当多的有效工作。

| 成果 | 建议 |
|---|---|
| `ConnectionTarget` / `DialCredentials` / `RoutePlan` 拆分 | 保留 |
| 禁止凭据直接 JSON 序列化、调试文本脱敏 | 保留 |
| `oneTimeCredentials` | 保留并扩展绑定对象 |
| `PooledClientMeta` | 保留 |
| B.9 `externalSign` 结构化载荷与本地重建 | 保留 |
| `inlineIdentity.publicKey`、FIDO2 精确 agent 判定 | 保留 |
| ticket 取消回收与响应排空 | 保留 |
| agent I/O 截止时间及主动关闭 | 保留并接入统一终止态 |
| OpenSSH 临时文件清理重试 | 保留 |
| B.9 `cwd` 零拨号行为 | 保留并补充访问授权 |
| 真实 SSH server、agent、master 测试夹具 | 保留 |
| 已有金丝雀、释放点及 SSE 快照测试 | 保留并加强 |

---

# 四、是否丢弃当前 worktree 的部分实现

**是。建议有选择地重做，不建议整棵 worktree 作废。**

判断依据是当前实现已经形成多套互为补偿的状态。

```text
ConnectionFingerprint
    ↕
sshReconnectIdentity
    ↕
adoptedSessionIdentity
    ↕
PoolOnly
    ↕
recoverySessionID
    ↕
resolvedFP
```

C1 的新增 P0 正是这些状态在不同调用链中复制、遗失或重新解释造成的。

例如：

- monitor → PTY 丢失采用摘要。
- B 附着到 A 后，从新附着记录取得 A 的摘要。
- 后台转发因空 `PromptSessionID` 被允许跟随 B。
- monitor 的首次借用限制延续到正常重连。
- iOS 同时携带保存凭据与活会话 ID，转为维护操作 ID 冲突。

继续逐条修复无法建立可验证的统一状态机。

建议将当前源码状态作为审查和回归基准保存，后续在独立实施分支中重建上述模块。不要直接对尚未提交的工作区执行批量删除或 reset。

## 拆卡方案

先审接口状态机，再并行实现互不重叠的部分。

| 卡号 | 唯一目标 | 主要验收条件 |
|---|---|---|
| P2-09-D0 | Claude 冻结 B.11–B.17 和权限状态机 | 所有失败、竞态、版本边界及 Q47 例外有裁定 |
| P2-09-D1 | 唯一 AuthIdentity | 目标及每跳完整身份矩阵通过，唯一构造入口 |
| P2-09-D2 | AuthAttempt 与认证终止 | 所有 signer 拒签、取消及超时零备用认证 |
| P2-09-D3 | AuthGrant 与控制面证明 | 跨实例、跨账号、伪造、撤销、迟到请求全部拒绝 |
| P2-09-D4 | SSHCore 连接池和拨号合并 | 只按完整身份匹配，等待者永不换键 |
| P2-09-D5 | Swift 统一授权协调 | 同一授权只取材一次，后续借用零取材 |
| P2-09-D6 | iOS 配置与 Keychain 版本事务 | 所有中断点重启后无凭据错配 |
| P2-09-D7 | Go 全部业务迁移 | PTY、SFTP、exec、monitor、维护、转发统一 lease |
| P2-09-D8 | OpenSSH master 授权边界 | 受管 master 精确复用，无法验证时安全拒绝 |
| P2-09-D9 | stderr 与 exec 输出 | 完整脱敏、零静默丢失、准确限额 |
| P2-09-D10 | B.10 附着态恢复 | 原身份恢复、真实附着授权、SSE 补发安全 |
| P2-09-D11 | 删除旧路径及跨平台验收 | 旧符号归零、真实调用链、完整证据和总门禁 |

建议依赖关系：

```text
                     D0 契约
                        │
          ┌─────────────┼─────────────┐
          D1            D2            D6
          │             │
          D3            │
          ├──── D5      │
          D4 ───────────┘
          │
          ├──── D7
          ├──── D8 ──── D9
          │
          └──── D10
                 │
                D11
```

D9 中独立的多模式匹配器可以提前并行制作。D7、D8、D10 涉及共享服务入口时，由主卡先冻结接口和文件归属。

所有中间卡都不能把旧的身份采用路径继续作为生产回退。D11 完成前不宣告 P2-09 验收通过。

---

# 五、必须测试的风险矩阵

以下项目建议全部列为阻断验收。

## 1. 身份与授权

| 编号 | 测试 | 必须断言 |
|---|---|---|
| I01 | 同一 grant 并行打开 PTY、SFTP、monitor、exec、转发 | 一次认证、一条传输 |
| I02 | monitor → 新 PTY | 不重新认证，不借用其他连接 |
| I03 | 相同地址和用户名，不同 ServerID | 不复用 |
| I04 | 相同路径替换密钥 | 不复用 |
| I05 | 相同公钥，不同用户证书 | 不复用 |
| I06 | 指定证书缺失 | 不降级为裸密钥或密码 |
| I07 | 交换两跳顺序、修改任一跳用户名或密钥 | 最终身份隔离 |
| I08 | 目标断线，两跳仍然存活 | 只认证目标 |
| I09 | 相同地址，不同 peer、TrustName 或信任修订 | 不复用 |
| I10 | 快速连接一次性来源已经耗尽 | 有效 grant 仍能打开 SFTP |
| G01 | 仅知道 host、ServerID、公钥及 sessionId | 无权借用 |
| G02 | 正确 handle、错误实例证明 | 拒绝 |
| G03 | 正确实例、错误 configVersion | 拒绝 |
| G04 | 同时发送 handle 与 credentials | 400，零拨号 |
| G05 | 认证尚未成功时使用候选证明 | 拒绝 |
| G06 | ticket 签发后、消费前撤销授权 | 零新增 channel |
| G07 | App 重启、netd 重启、账号切换 | 旧证明失效 |
| G08 | B 附着到 A 后请求 SFTP | 不得获得 A 的复用权 |
| G09 | 获授权的跳板转运 | 不得在跳板开启 shell |

## 2. 等待者和认证终止

| 编号 | 测试 | 必须断言 |
|---|---|---|
| W01 | PTY 从 A 改为 B，同时显式 A 等待 | A 不取得 B |
| W02 | 同时存在无 session ID 的后台转发 | 转发不取得 B |
| W03 | 多个未确定身份的自动请求 | 不使用空身份合并 |
| W04 | 相同 A 的并发恢复 | 最多一次有效拨号 |
| W05 | 某等待者取消 | 其他授权等待者不受影响 |
| W06 | monitor 首次借用后断线 | 能按原策略非交互恢复 |
| A01 | 原生 agent 拒签，服务器接受备用密码 | 零密码提交、零 shell |
| A02 | agent 签名超时或挂死 | 有界取消、零后续认证 |
| A03 | 外部 signer 返回坏签名或空签名 | 零备用认证 |
| A04 | 用户取消密码，服务器接受无问题 keyboard-interactive | 零后续认证报文 |
| A05 | 任一跳取消 | 不开始后续端点认证 |
| A06 | 握手成功后、入池前取消 | 零已发布连接 |
| A07 | 已取 lease、创建 shell 前撤权 | 零新增 shell |
| A08 | 公钥加独立 OTP | 正常完成，不误判取消 |
| A09 | 认证结束后保持连接存活 | 无原始材料及 signer 私钥引用 |

A01–A05 必须统计真实服务端收到的认证方法和报文。只检查 `shellCount == 0` 不足以证明没有备用认证。

## 3. OpenSSH

- 真实 OpenSSH master 首次认证后，第二次操作不传任何 PEM、密码或私钥口令。
- 首次由 monitor 建立 master，随后 PTY、SFTP、test、deploy-key、转发按授权使用。
- 在 master 校验成功和 mux 启动之间删除 socket，断言零新网络认证。
- 置换 ControlPath 对应 socket，禁止借用。
- 传统加密 PEM 无法读取、无法解析、口令错误、公钥不匹配全部安全失败。
- askpass 取消后禁止其他身份成功。
- master 认证失败、提前退出、取消、超时、helper 延迟和服务关闭，全部清除临时材料。
- 无法验证实际身份的兼容主机，验证不会错误发布复用授权。

## 4. iOS 持久化

对每一个持久化步骤进行故障注入和真实重启验证：

1. 写入新密码后终止进程。
2. 写入私钥后终止进程。
3. 写入私钥口令失败。
4. 写完新材料、提交配置前终止进程。
5. 配置提交后、旧版本回收前终止进程。
6. 跳板编辑影响多个服务器。
7. 同 UUID 更改地址、用户名、密钥或 peer。
8. 旧终端的迟到保存确认。
9. 设备锁定、Keychain 暂时不可读。
10. 合法传统加密 RSA PEM 迁移。
11. 绘制列表、展开详情、刷新目标，断言原始秘密读取次数为零。

核心断言只有一个：**任意时刻，错误端点收到其他修订凭据的次数必须为零。**

## 5. stderr 与泄漏扫描

- 秘密在 32 KiB 截断点前后每一个可能偏移出现。
- 每字节分块、随机分块、多个跨块秘密。
- 模式存在包含关系及重叠关系。
- helper token 在认证完成边界跨块出现。
- 子进程退出后迟到 stderr。
- 64 KiB、256 KiB 及其相邻边界。
- stdout 和 stderr 并发达到总限额。
- 慢消费者、断开消费者、超时和取消。
- 远端合法二进制 stderr 输入输出逐字节相等。
- 随机分块脱敏结果与完整输入参考实现一致。

C1 的 `openssh/p2_09_c1_hardening_test.go:20–43` 当前明确要求早期数据被驱逐，该断言应删除并改为验证合法输出完整性。

## 6. 修复 R11 验收缺口

必须单独保留以下验收要求：

- `time.Time` 等自定义类型验证实际 wire 类型，不能直接跳过递归检查。
- 对每条 HTTP 路由建立成功响应、失败响应、允许字段的覆盖清单。
- `/forwards/sync` 和 `/deploy-key` 必须包含真实成功路径。
- SSE 实时、pending 快照、replay、慢消费者全部扫描。
- 除原有凭据金丝雀外，新增实例证明、offer、handle、owner、attachment 五类独立金丝雀。
- 覆盖 Go 活对象、Swift actor、Fake、后台任务及生命周期结束后的材料引用。
- 保存修改前的可复现失败日志和修改后的完整原始记录。

最后运行原有全量门禁、`-race`、Swift 测试和 iOS 真机专项。现有 direct PASS 可以作为回归基准，不能替代上述授权和故障注入验收。

---

# 六、最终用户体验

建议将「每主机只认证一次」明确为：

> 同一账号、同一客户端授权实例、同一主机认证身份，在有效 SSH 传输存活期间，终端、文件、监控和转发共享认证，无须重复提供凭据。

| 用户操作 | 是否需要再次认证 |
|---|---|
| monitor 在线后打开终端 | 不需要 |
| 同一主机打开多个终端 | 不需要 |
| 终端打开 SFTP、开启转发 | 不需要 |
| 一次性密码已经消费，但连接仍在 | 不需要 |
| LAN 与 Mesh 路由变化，原传输仍在 | 不需要 |
| SSH 传输断开，但原身份可以通过 agent 或 Keychain 静默恢复 | 重新进行协议认证，通常无需用户操作 |
| 密钥需要触摸、OTP 或用户确认 | 需要对应操作 |
| 修改主机地址、用户名、密钥、证书或跳板 | 需要新身份认证 |
| 两条不同的已保存主机记录指向同一地址 | 分别认证 |
| 原连接 idle 超时并关闭 | 需要重新建立认证 |
| App 冷启动后恢复仍存活的托管 PTY | 可按原附着规则接回 |
| App 冷启动后需要新开 SSH 业务 | 需要取得新的复用授权或重新认证 |
| netd 重启 | 重新认证 |
| 无法验证认证主体的复杂 OpenSSH 回退 | 可能按操作重新认证 |

**最终建议 Claude 先裁定四项设计决策。**

1. `ServerID` 属于认证隔离边界。
2. 连接复用必须持有显式 `AuthGrant`，彻底删除会话身份采用。
3. A → B 必须产生新的授权与认证尝试，所有 A 等待者禁止跟随。
4. 无法可靠证明认证身份的 OpenSSH 兼容模式允许例外，不以降低身份隔离来兑现复用承诺。

这四项定下来以后，P2-09 才有稳定的实现基础。当前最值得保留的是凭据拆分和真实测试夹具，最应该丢弃的是围绕连接摘要不断扩展的身份推断逻辑。