# P2-09-R1 重做 · Go 认证核心状态机与失败场景表

> 执行：Claude（Go 子代理），2026-12-14。依据：`P2-11-interface.md` 末尾「P2-09 统一认证身份修订」B.11–B.17、B.9、B.10.1–B.10.9；`dispatch/P2-09-R12-agy.md` R1 章；`P2-09-design-codex.last.md`；三轮审查。
> 本文先于大规模编码写成，实现以本文为准；实现中如需偏离，在文末「变更」节追加。

## 0. 三个对象与唯一入口

| 对象 | 位置 | 唯一职责 | 构造者 |
|---|---|---|---|
| `sshcore.AuthIdentity` | `mesh/sshcore/auth_identity*.go` | 判定「两条认证传输是否同一身份」 | 只能由 sshcore 在**实际认证成功后**用请求声明 + 实际因子 + `IdentityContext` 构造；私有字段、无 JSON、`String()` 脱敏 |
| `sshcore.authAttempt` | `mesh/sshcore/auth_attempt*.go` | 一次实际认证（目标 + 需认证的各跳）的不可逆终止 | `Pool.Authenticate` / `Pool.Recover` 内部 |
| `connsvc.authGrant` | `mesh/connsvc/auth_grant*.go` | 证明某实例有权借用某身份 | 只在 `OnCommit`（认证成功、身份核验后、入池前）原子激活 |

连接池只剩三种操作（`mesh/sshcore/pool*.go`），**调用方不能再填写任何摘要**：

| 操作 | 输入 | 能否拨号 | 能否提示 | 结果 |
|---|---|---|---|---|
| `Pool.Authenticate(ctx, req, opts)` | 完整认证输入（可含材料）+ `IdentityContext` | 是（独立 attempt，不进公共 flight） | 是（按 opts） | 成功：按**实际**身份发布并返回；`opts.OnCommit` 返回错误则 abort、零发布 |
| `Pool.Borrow(ctx, identity)` | 已确定身份（只能来自 grant 或长期持有者） | **否** | **否** | 命中且存活→租约；否则 `ErrAuthRequired`，零拨号 |
| `Pool.Recover(ctx, identity, req, opts)` | 原身份 + 无材料请求 | 是（仅按原身份因子收窄的方法） | 按 opts（后台为否） | 成功身份必须 == 原身份，否则 abort、零发布；同身份并发合并为一个 flight |

## 1. AuthIdentity

### 1.1 状态

```text
AuthIntent（请求约束，未确定）
   │  Authenticate / Recover：独立 attempt 内握手
   ▼
Resolved（握手成功 + 实际因子已记录 + 声明一致性核验通过）
   │  canonicalEncode → HMAC(Kproc, enc) 作内部索引键
   ▼
Published（入池，flight 关闭；身份不可变）
```

身份未确定（Intent）时：不查池、不建/不加入 flight、不发布。

### 1.2 字段（全部进入规范化编码，带类型 tag + 长度前缀，禁止字符串拼接）

整体：`version`、账号授权域 `accountScope`、账号代次 `accountGeneration`、实际引擎（`sshcore`）、`peerNodeId`（小写）、`peerService`（`SUBNET_TCP|HOST_SSH|""`）、`DialCommand` 的 HMAC、`knownHostsPath`（展开）。

每个端点（跳板按外→内，最后是目标；跳板身份 = 截至该跳的**前缀**，角色 `transit`；目标角色 `target`）：

| 字段 | 说明 |
|---|---|
| `role` | `transit` / `target`：直连堡垒机作为目标与作为跳板是不同身份（G09） |
| `recordID` | 目标 `ServerID`；跳板 `hop.ID`。目标 ServerID 为空 → 每次 attempt 随机临时 ID（快速连接永不与他人共享） |
| `host` / `port` / `username` / `configAlias` | host 小写去方括号，端口规范化 22 |
| `trustName` / `trustPort` / `trustScope` / `trustRevision` | 来自 `conn.TrustName` / `TrustNameForHop`（connsvc 经 `IdentityContext.Trust` 注入），修订由 connsvc 在 accept(replace)/reset/remove 时递增 |
| `methodPolicy` | 规范化 authMethod |
| `agentPolicy` | `identityAgent` 原值 + 解析出的 socket 路径列表 |
| `keyPaths` | `privateKeyPath`、`identityFiles`、`certificatePath`（展开） |
| `expectedPublicKey` | `inlineIdentity.publicKey` 的 blob SHA256 |
| `requireCertificate` / `certificateFingerprint` | 声明要求证书及其完整证书 blob SHA256 |
| `externalKeys` | `keyRef` + 公钥 blob SHA256 + 证书指纹（有则） |
| `factors[]` | **实际**发送过的认证因子，按发送顺序：`publickey{source(agent/file/inline/external), keyFP, certFP, keyRef}`、`password{tag}`、`keyboard-interactive{passwordTag | otp}` |

`passwordTag = HMAC-SHA256(Kepoch, "airtty/auth/password/v1" ‖ len‖endpointScope ‖ len‖password)`；`Kepoch` 为进程启动随机 32 字节，永不输出。OTP 原文不进入身份，只记 `otp` 因子。

不进入身份：业务通道、sessionId、ptySessionId、attemptId、证明、RTT/路由/候选、窗口、语言、命令、timeout、BypassTUN、原始材料。

### 1.3 相等

`Equal` = 规范化编码逐字节相等。HMAC 摘要只作 map 键；命中后再 `bytes.Equal(enc)`。无截断判等。

## 2. AuthAttempt 状态机

```text
Created ──resolve()──▶ Resolving ──handshake()──▶ Authenticating ──ok──▶ Authenticated ──commit()──▶ Committed
   │                       │                          │                      │
   └──────────────abort(reason)（任何未提交状态，只记第一次原因）───────────────┴──▶ Aborted（终态）
```

`abort(reason)` 的固定顺序（同步执行于调用者 goroutine，保证在回调返回前完成）：

1. 原子置 `Aborted`，记录第一原因；之后所有 `check()` 返回该原因。
2. 禁止新回调：所有 signer 包装、password / passphrase / keyboard-interactive / hostKey / externalSign 回调入口先 `check()`。
3. 取消 pending prompt（每个 `Ask` 用 attempt 派生 ctx）。
4. 主动关闭本次 attempt 注册的 agent 连接与**握手 net.Conn**（`attemptConn`：Write 在 abort 后直接返回错误，不写任何字节）。
5. 握手 worker 收敛（`handshakeSSH` 等待或宽限后台回收）。
6. 清除材料、`Auth` 数组、signer 引用（`revoke`）。

**零备用报文的机制**：x/crypto v0.33.0 在一个方法失败后会调度下一方法，且 keyboard-interactive 在回调前就写出请求（`client_auth.go:549–555`）。本实现不改依赖层：所有终止条件都在回调/签名包装内**同步** abort，abort 在返回 x/crypto 之前关闭并封闭 `attemptConn`，因此后续任何 `writePacket` 均失败，服务端收到的备用认证报文为 0。

提交点复核：握手返回后、`OnCommit`（grant 激活）前、入池前、开业务 channel 前，各 `check()` 一次。

### 2.1 签名包装 `attemptSigner`

按底层能力选择三种包装之一，保证 `pickSignatureAlgorithm` 行为不变：`ssh.Signer` → 仅 `Sign`；`ssh.AlgorithmSigner` → 加 `SignWithAlgorithm`；`ssh.MultiAlgorithmSigner` → 加 `Algorithms()`。覆盖：`ag.Signers()`、本地 PEM、外部 signer、`ssh.NewCertSigner` 结果。每次签名：`check()` → 底层签名 → 校验非空、`Format` 与请求算法一致（证书算法取底层算法）、用底层公钥 `Verify(data, sig)`；任一失败 → `abort(ErrAuthFailed)` 后返回错误。成功则记录因子。

## 3. AuthGrant 状态机（connsvc）

```text
               ticket/test/deploy/forwards（新认证：Instance+Offer+configVersion）
                                │ 登记 pending（offerDigest 墓碑化：永不再绑定）
                                ▼
 Pending（零权限） ──认证成功+身份核验+attempt 有效（OnCommit 原子）──▶ Active ──revoke/账号变/信任重置/实例错──▶ Revoked（终态）
     │                                                                    │
     └─ 失败/取消/过期/revoke ──▶ Void（终态，offer 不可再用）                 └─ 传输死亡：Borrow 返回 authRequired（零拨号）；同身份 Recover 成功后可继续借用
```

授权绑定：`epoch`（进程内注册表，重启即失效）、实际 Caller（`LocalPTYCaller` 的 UserID/NodeID）、账号域与代次、实例证明摘要、`AuthIdentity`、`configVersion`、目标约束摘要（请求目标的非敏感规范化）、授权范围 `shell`（目标）、传输代次。

证明：`AirTTY-Auth-Instance` / `-Offer` / `-Handle` 均为 32 字节随机数的无填充 base64url（43 字符），严格校验长度、字母表、规范编码、单值。服务端只存 `HMAC(Kproof, purpose ‖ value)`，比较用 `subtle.ConstantTimeCompare`。

### 3.1 权限矩阵

| 请求 | 新认证（Offer） | 借用（Handle） | 无模式头 |
|---|---|---|---|
| 本机 SSH 新 ticket（pty 新建 / sftp / exec / monitor） | 允许，可带 credentials | 允许，禁止 credentials；零拨号零提示 | 400 |
| `test` / `deploy-key` | 同上 | 同上 | 400 |
| `forwards/sync`（有启用规则且 SSH） | 同上 | 同上 | 400 |
| `forwards/sync` 无启用规则 / local / `PEER_*` / plan / engine-options / trust / events / cwd / pty.resume | 400 | 400 | 允许（原规则） |
| `POST /v1/conn/auth/revoke` | — | Instance+Handle，body `{}`；本实例 204 幂等，跨实例/未知 403 | 400 |

### 3.2 错误分类

| 条件 | 结果 |
|---|---|
| 缺头、混用 Offer/Handle、重复头、格式错、借用带 credentials、缺/错 configVersion | 400 `invalidRequest` |
| 伪造/未知 handle、跨实例、跨账号、configVersion 不符、目标约束不符、权限不足、offer 重用、pending offer 当 handle | 403 `policyDenied` |
| 合法授权但传输不可用 | `authRequired`，零拨号 |
| 已升级流失败 | 既有结构化终态 |

## 4. 连接池与 flight

```go
entries map[identityKey][]*poolEntry   // 命中后完整比较 enc
flights map[identityKey]*dialFlight    // 仅 Recover 使用；identity 创建后不可变
```

`dialFlight` 完成只有两种：`result.identity == flight.identity` 或 `result == nil`。等待者唤醒后：自身 ctx 有效 → 重新 `Borrow(identity)`（不继承发起者结果对象），失败按 `ErrAuthRequired`/重试一次 flight。单个等待者取消只退出自己的等待。

跳板：每跳前缀身份独立入池（`transit`）。`Recover` 先按前缀身份逐跳 `Borrow`，存活即复用（I08 只认证目标），否则对该跳前缀 `Recover`。`Authenticate` 的跳板在同一 attempt 内新拨号认证，成功后按前缀身份发布。

## 5. A → B

| 情形 | 处理 |
|---|---|
| Recover(A) 中用户输入/取得的材料产生身份 B | `B != A` → abort(A attempt)，零发布，返回 `ErrAuthRequired`；不建 B |
| 显式新认证得到 B | 新 attempt、新 grant；A 的等待者、PTY、转发、monitor、handle 均不受影响也不继承 |
| 等待 A flight 的匿名 / 空 sessionId 等待者 | flight 身份不可变，只可能得到 A 或失败 |

## 6. 失败场景表（RED 输入 → 期望）

| 编号 | 场景 | 当前代码行为（RED） | 期望（GREEN） | 测试 |
|---|---|---|---|---|
| A01 | 原生 agent 拒签，服务端接受静态密码 | 继续 password，认证成功 | 零 password 报文，`authFailed` | `TestP209R1NativeAgentRefusalStopsPasswordFallback` |
| A02 | agent 签名挂死，ctx 超时 | 有界，但未统一 abort | 有界返回，零后续认证报文 | `TestP209R1HungAgentSignTimeoutAbortsAttempt` |
| A03 | 外部 signer 空/坏签名 | C1 已 abort（BASELINE） | `authFailed`，零备用报文 | `TestP209R1BadOrEmptyExternalSignatureIsTerminal` |
| A04 | 取消密码，服务端接受无问题 kbd-int | 发出 kbd-int 请求并被接受，事后才丢弃 | 零 kbd-int 报文 | `TestP209R1PasswordCancelSendsNoKeyboardInteractivePacket` |
| A05 | 跳板认证取消 | 目标零认证（需确认） | 目标端点认证次数 0 | `TestP209R1HopAbortStopsDownstreamAuthentication` |
| A06 | 握手成功后、发布前 abort | — | 零入池、零 grant | `TestP209R1AbortAfterHandshakeBeforePublish` |
| A09 | 活连接是否仍持有 signer/材料 | — | 包装 signer 已 revoke | `TestP209R1LiveTransportRetainsNoAuthCallbacksOrKeys` |
| I03 | 同地址/用户/密钥，不同 ServerID | 第二次复用第一条传输 | 分别认证 | `TestP209R1IdentitySeparatesServerIDs` |
| W02 | 匿名转发等待者在 A 恢复 flight 上，flight 得到 B | 跟随 B | 不跟随 B（authRequired） | `TestP209R1AnonymousForwardWaiterCannotFollowB` |
| W03 | 两个未确定身份的自动请求并发 | 合并到同一 flight | 各自独立 attempt | `TestP209R1UnresolvedRequestsNeverCoalesce` |
| W(sid) | 同/空 sessionId、同 ServerID 跟随 | 可跟随 | 不跟随 | `TestP209R1SessionIdentifiersNeverAuthorizeFlightFollowing` |
| G01 | 只知道目标与 sessionId，无授权 | 按 ServerID/ID 采用活会话 | 无模式 400；Offer 则独立认证 | `TestP209R1GrantRejectsPublicIdentifiersOnly` |
| G04 | handle 与 credentials 混用 | 头被忽略 | 400，零拨号 | `TestP209R1GrantRejectsMixedRequestBeforeDial` |
| G05 | 认证前把 Offer 当 Handle | 头被忽略，200 | 403 | `TestP209R1PendingOfferHasNoAuthority` |
| G06 | ticket 签发后、消费前撤权 | — | 零新增 channel | `TestP209R1RevokeBetweenTicketIssueAndConsume` |

所有 RED 的原始输出保存在 `p2-09-r1-redo-red-*.log`。测试体（输入与断言）RED/GREEN 保持一致；连接池 API 删除引起的调用差异只存在于 `p2_09_r1_redo_adapter_test.go` 一个文件中（RED 版本调用旧 API，GREEN 版本调用新 API），差异在日志中说明。

## 7. 变更（实施期，2026-12-14/15）

以下为实施中相对上文设计的偏差，均已落在代码与测试里；涉及产品/契约取舍的列入 `p2-09-r1-redo-questions.md` 质询。

1. **publickey 因子不含来源**。身份里的公钥因子只有 keyFP / certFP / keyRef，不记「inline / agent / 文件」来源：主体是密钥本身，同一把 inline 密钥后来由 agent 提供仍是同一身份。口令因子为 `HMAC(epoch key, "airtty/auth/password/v1" ‖ ServerID|host|port|user ‖ pw)`；kbd-int 因子只记来源类别（password / otp / challenge），OTP 原文不入身份。
2. **新认证不查池、不合并；跳板前缀按 B.18-1 仅作转运借用**。`Authenticate` 不加入 flight，目标端点每次都新认证。没有转运授权时（`DialOptions.AuthorizeTransit == nil`），对不同目标各自认证跳板（`TestBastionNewAuthenticationsStayIndependentAndRecoverReusesTransit` 保留此语义）。B.18-1 裁定后：connsvc 为每次 Offer 认证注入 `AuthorizeTransit = pendingGrant.authorizesTransit`——只有**同一客户端实例**（实例摘要、caller、账号代次均相同）的某个 Active 授权，其身份的跳板前缀与候选前缀逐跳 `Equal`（`AuthIdentity.CoversTransit`）时，才可借用该存活转运连接（`Pool.borrowTransit`，`sshcore/pool_transit.go`）。候选还须：声明部分（除因子外全部字段）与本次声明逐字节相等；本次请求为该跳提供的材料与记录的因子一致（口令须标记相等、私钥/证书须指纹相等；无法核验的加密私钥不借用；无 inline 材料（agent/提示/OTP）视为一致）。借用后本次身份的跳板因子复制自被借前缀，所以新身份的前缀与之全等；转运不授予该跳任何业务权限。口令标记作用域改为「端点身份记录 ID|host|port|user」（跳板用 hop ID，而非目标 ServerID），否则同一跳板在不同目标下标记不同、无法全等。测试：`TestP209R1TransitPrefixBorrowedOnlyForSameInstanceGrant`（sshcore，带 OTP 跳板两个目标只问一次；另一实例再问；不同跳板口令不借用）、`TestP209R1SameInstanceBorrowsBastionTransitAcrossTargets`（connsvc，同实例跳板认证 1 次、他实例 2 次）。
3. **跳板恢复在同一 attempt 内完成**，不单独开跳板 Recover flight：`Recover(identity)` 对每级前缀先 `Borrow(prefix)`，借不到的级别在同一 attempt 内按受限因子重建；最终身份必须与 identity 完全 `Equal`，否则零发布、`ErrAuthRequired`。
4. **`SyncForwards` 带材料时每次都新认证**（与 Offer 语义一致）；借用走 `SyncForwardsAs(identity)`。带请求的替换认证失败时撤下旧路由（旧路由不再被一个失败的新身份「保留」）。
5. **`RequiredExternalCertRefs` 删除**，由声明规则替代：`externalKeys[].certificateFingerprint` 已声明而本次没有对应证书 → `ErrAuthRequired`（无裸钥降级）。转发重连规格只保存指纹，不保存证书。
6. **AuthGrant 注册表**（`connsvc/auth_grant.go`）：每 epoch 随机 Kproof；Offer/Handle/Instance 只存 `HMAC(Kproof, purpose‖value)`，常量时间比较；状态 Pending → Active（只在 `OnCommit`，于发布前原子激活）→ Revoked，或 Pending → Void；绑定 caller、账号域+代次、实例摘要、configVersion、目标约束摘要（去掉 timeout / bypass / 语言 / 持久会话名等展示字段）、AuthIdentity。Offer 只能用一次（重放 403）。借用在取租约前后各校验一次授权（撤权后的租约立即释放），ticket 消费时重新校验（G06）。
7. **账号代次**：netd 没有账号代次计数器（`state_tx.go` 不在可写范围内）。实现为 connsvc 内观测：以 `LocalPTYCaller().UserID` 为账号域（无该钩子时为 `local`），域变化即代次 +1 并撤销全部授权；切回原账号代次不回退。见质询 Q3。
8. **信任修订**：connsvc 记录每个信任名的修订号，`trust reset / remove / accept(replace)` 时 +1 并撤销包含该名的授权；修订号进入身份，所以旧身份不可再借用或恢复。
9. **OpenSSH ControlPath**：`openssh/master_identity.go` 机械改为 `sshcore.OpenSSHMasterKey(req, IdentityContext{})`，即与 AuthIdentity 同一声明逻辑 + 材料域分离标签。其直接后果是不同 ServerID 不再共享 ControlMaster（用户裁定的 ServerID 隔离）；`openssh/control_test.go` 对应断言随之反转。OpenSSH 不发 grant（B.15），Handle 指向 OpenSSH 引擎 → 403；OpenSSH 的完整迁移属 R3。
10. **`upgradeRequired.authGrant` golden 只供客户端**：Go netd 总在 hello 中声明 `conn.authGrant`，不会产生该错误。
11. **测试名对齐**：G04 实现为 `TestP209R1GrantMixedAndMalformedProofs`（含混用、重复、短值、缺 Instance、缺/坏 configVersion、Handle 带 credentials、无需 SSH 的转发同步带证明、plan 带证明）；G06 实现为 `TestP209R1RevokeBetweenIssueAndConsume`。另增 `TestP209R1RevokeIdempotentAndCrossInstance`、`TestP209R1BorrowMissIsAuthRequiredWithoutDial`、`TestP209R1TrustResetRevokesGrant`、`TestP209R1AccountSwitchRevokesGrant`、`TestP209R1OfferReplayDenied`。
12. **纯 resume 的 golden**：`ticket.pty.request.json` 撤回 `configVersion`（见 golden 交接「变更 1」）。
13. **旧测试的迁移方式**：原先依赖「同 ServerID/sessionId 采用活连接」或「并发新认证合并为一次拨号」的 connsvc/netd/mobile 测试，改为「首个业务 Offer 认证，其余业务 Handle 借用」（`TestHTTPStreamTicketsShareSSHConnection`、`TestP209IdentityReuseMultiHopAndExternalKeys`、`TestP209C1Point3SingleAuthPerHost`、`TestP209ReleaseMatrix/4_pool_hit`）；断言的复用次数（dials=1、auths=1）不变。`TestSSHCoreReconnectWhileDetached` 的交互变体改为「原身份为口令 → 后台恢复无材料而等待 → 附着后提示同一口令（按口令标记核对）」，不再允许恢复时从 none 换成口令身份（B.13）。
14. **B.18-2 Offer 落到 peer 路由**：规划为 netd（peer）引擎的请求携带 Offer 时不再 400；netd 校验 configVersion 后登记并立即 Void 该 Offer（之后当 Handle 用或重放均 403），请求按 peer 语义继续。Handle 落到 peer 路由仍 400；local、无启用规则的 forwards/sync 仍 400。测试 `TestP209R1OfferOnPeerRouteIsVoidedNotRejected`。
15. **B.18-4 configVersion 不匹配**：实例、caller、账号、目标均匹配而仅 configVersion 不同的借用返回 `authRequired`（HTTP 400，stage auth），不借用、不拨号；其余不匹配仍为 403 `authGrantDenied`。测试 `TestP209R1ConfigVersionMismatchBorrowIsAuthRequired`。客户端换快照版本后必须对旧 Handle 显式 revoke（Swift R2 侧检查项）。
16. **B.18-3 账号代次**：维持现状（`Caller.UserID` 变化 + netd 进程 epoch）；同账号重新登录不推进代次——按裁定记 BACKLOG（`docs/refactor/BACKLOG.md` 不在本子代理可写范围，请主代理登记）。
