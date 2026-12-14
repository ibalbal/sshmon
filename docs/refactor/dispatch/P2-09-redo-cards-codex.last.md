# P2-09 统一认证重做 · 四张实施卡

建议按 **三次 agy 运行、四张卡** 派发。

| 运行 | 卡片 | 合并原设计 | 执行方式 | 放行条件 |
|---|---|---|---|---|
| 第一次 | R1 Go 认证核心 | D1–D4 | Go 子 agent | 核心身份、授权、终止及并发测试通过 |
| 第一次 | R2 Swift 授权协调与 iOS 版本事务 | D5–D6 | Swift 子 agent，与 R1 并行 | Swift 授权、平台事务及跨语言契约测试通过 |
| 第二次 | R3 Go 业务迁移、OpenSSH 与输出 | D7–D9 | 最多两个子 agent | 全部业务切换至统一授权，真实 master 与输出专项通过 |
| 第三次 | R4 附着态恢复、删除与总验收 | D10–D11 | Go、Swift 各一个子 agent | B.10、删除清单、跨平台专项及最终 direct PASS |

D0 已由 Claude 和用户冻结，无须再派设计卡。

以下四张卡均以当前未提交 worktree 为实施起点。已核实基准文件存在，其 SHA-256 为：

```text
4f891f2942e6e1bc7a3ed4142808b9fcdeca15e8f793b325e4b2c8f093f754a1
```

本次只读核对还发现两处需要明确的执行安排。

- 原返工已经使用 `p2-09-r1-canary.log` 等文件。新卡统一使用 `p2-09-r1-redo-*` 至 `p2-09-r4-redo-*`，保留历史证据。
- R1、R2、R3 是连续迁移中的实施检查点。每次整合都必须执行全量门禁，但尚依赖下一卡的失败必须逐项说明。只有 R4 最终源码的 direct PASS 加全部专项通过，才算 P2-09 验收完成。

下文可以直接分别派发。

---

# P2-09-R1 · Go 认证核心

**执行方**：agy  
**优先级**：P2-09 合入阻断  
**原设计范围**：D1、D2、D3、D4  
**工作区**：`/Users/y/data/ios/sshmon-wt/p2-09`  
**分支**：现有 `refactor/p2-09`

## 0. 执行约束

- **只用 Gemini 4 Neon (XHigh)，禁止切换模型。**
- 最多两个子 agent。与 R2 同一次运行时，本卡只使用一个 Go 子 agent。
- 不要 monitor 子 agent。业务功能 `monitor` 必须正常实施和测试。
- 不 commit、不 push、不创建或切换分支。
- 不要用读文件工具读取 `.git`，版本及差异通过 Git 命令取得。
- 不重置、不覆盖当前未提交改动，不恢复整棵工作树。
- 不修改系统路由、DNS、系统代理、防火墙、系统 sshd 配置及用户 SSH 配置。
- 遇弹窗、锁屏或系统授权要求，只记录，不等待，不代替用户授权。
- 不上传任何源码、日志、截图或认证材料。
- 规格缺口写入结果文件「质询」，停在该项，继续无依赖的其他工作。
- 不修改冻结契约，不自行增加公开字段、授权方式或兼容降级。
- 不通过放宽断言、跳过测试、缩小扫描范围取得通过。

## 1. 唯一目标

建立 Go 唯一认证核心，使任何 SSH 传输的创建、借用、合并拨号和恢复都满足以下条件。

1. 只有 Go 可以构造实际 `AuthIdentity`。
2. 每次实际认证受一个不可逆终止的 `AuthAttempt` 控制。
3. 任何跨业务借用都需要有效 `AuthGrant`。
4. 连接池和并发拨号仅按不可变的完整身份工作，等待者永不换身份。

本卡提供 R3、R4 使用的统一能力。在此阶段禁止继续扩展会话身份采用逻辑。

## 2. 开工条件及输入

必须先读主工作区 `/Users/y/data/ios/sshmon/` 下的：

```text
docs/refactor/PLAN.md
docs/refactor/TASKS.md
docs/refactor/cards/ACTIVE.md
docs/refactor/cards/P2-09.md
docs/refactor/cards/P2-11-interface.md
docs/refactor/dispatch/P2-09-design-codex.last.md
docs/refactor/dispatch/P2-09-review-codex.last.md
docs/refactor/dispatch/P2-09-r1review-codex.last.md
docs/refactor/dispatch/P2-09-c1review-codex.last.md
```

重点依据 P2-11 末尾 2026-12-14 冻结修订、B.9、B.11–B.14，以及对 B.5、B.6、B.10 的替换条款。

再读当前 worktree：

```text
docs/refactor/cards/P2-09.progress.md
docs/refactor/cards/P2-09.result.md
docs/refactor/phase-2-evidence/p2-09-c1-baseline.patch
docs/refactor/phase-2-evidence/p2-09-c1-*
```

确认：

- P2-11、P2-02b-1a 已具备。
- 当前工作树即收尾 1 后保留的未提交实现。
- 基准补丁散列与派发说明一致。
- ACTIVE 无其他任务占用拟修改文件。
- 已记录当前 HEAD、修改文件、新增文件及测试基线。
- 先建立身份、尝试、授权、租约状态机和失败场景表，再开始大规模编码。

## 3. 文件归属

### 3.1 Go 子 agent A

负责认证核心、签名器、握手及池。

```text
mesh/sshcore/auth*.go
mesh/sshcore/agent_unix.go
mesh/sshcore/agent_other.go
mesh/sshcore/external_signer.go
mesh/sshcore/key_inspect.go
mesh/sshcore/types.go
mesh/sshcore/pool*.go
mesh/sshcore/pooled_transport.go
mesh/sshcore/probe_handshake.go
mesh/sshcore/probe_pooled.go
mesh/sshcore/crypto_agent_unix_test.go
mesh/sshcore/p2_09_*_test.go
```

允许按职责新增：

```text
mesh/sshcore/auth_identity*.go
mesh/sshcore/auth_attempt*.go
mesh/sshcore/auth_signer*.go
mesh/sshcore/auth_lease*.go
mesh/sshcore/p2_09_r1_redo_*_test.go
```

### 3.2 Go 子 agent B

仅在 R1 单独运行时启用。与 R2 并行时由同一个 Go 子 agent 承担。

负责连接声明、控制面、grant 登记、请求校验及 golden。

```text
mesh/proto/control_protocol.go
mesh/proto/control_protocol_test.go

mesh/conn/target.go
mesh/conn/credentials.go
mesh/conn/request_builder.go
mesh/conn/interfaces.go
mesh/conn/wire.go
mesh/conn/wire_stream.go
mesh/conn/planner_target.go
mesh/conn/engine.go
mesh/conn/sshconfig*.go
mesh/conn/trust_name.go
mesh/conn/errors.go
mesh/conn/contract_test.go
mesh/conn/credential_structure_test.go
mesh/conn/相关认证及规划测试
mesh/conn/WIRE.md
mesh/conn/testdata/contract/**

mesh/connsvc/service.go
mesh/connsvc/control_protocol.go
mesh/connsvc/http_routes.go
mesh/connsvc/http_plan_ticket.go
mesh/connsvc/http_maint.go
mesh/connsvc/http_stream.go
mesh/connsvc/http_trust_prompts.go
mesh/connsvc/http_util.go
mesh/connsvc/tickets.go
mesh/connsvc/sessions.go
mesh/connsvc/credentials.go
mesh/connsvc/session_adopt.go
mesh/connsvc/stream_lifecycle.go
mesh/connsvc/对应测试文件

mesh/netd/connsvc_hooks.go
mesh/netd/connsvc_local_pty.go
mesh/netd/daemon_startup.go
mesh/netd/control_protocol_test.go
mesh/mobile/runtime.go
mesh/mobile/platform_*.go
```

允许新增同目录 `auth_grant*.go`、`auth_control*.go`、`auth_identity*.go`、`p2_09_r1_redo_*_test.go`。

`netd`、`mobile` 仅限实际 Caller、账号作用域及代次接线和对应测试。

涉及旧字段删除导致的编译依赖，允许对以下文件作最小机械迁移：

```text
mesh/sshcore/portforward.go
mesh/sshcore/portforward_reconnect.go
mesh/connsvc/maintenance*.go
mesh/connsvc/stream_pty_ssh_open.go
mesh/connsvc/stream_pty_reconnect.go
mesh/connsvc/openssh/master_identity.go
```

机械迁移只负责接收新的身份与授权引用、移除失效参数和关闭旧绕行入口。业务行为完整迁移归 R3。

### 3.3 主 agent

独占：

```text
docs/refactor/cards/P2-09-R1.progress.md
docs/refactor/cards/P2-09-R1.result.md
docs/refactor/phase-2-evidence/p2-09-r1-redo-*
```

同一次运行中负责 R1 与 R2 的 golden 文件交接、门禁和跨端核验。

### 3.4 禁止修改

```text
App/**
Packages/**
mesh/ptyhost/**
mesh/agent/**
mesh/server/**
mesh/connsvc/openssh/**     除上述机械适配文件
docs/refactor/cards/*-interface.md
scripts/test-all.sh
scripts/check-unwired-hooks.sh
```

不自行升级或替换 `x/crypto`。如现有依赖无法满足冻结的认证调度要求，按第 5.2 节提交质询。

## 4. 保留与删除

### 4.1 必须保留

- `ConnectionTarget`、`ConnectionHop`、`DialCredentials`、`RoutePlan` 拆分。
- `DialCredentials`、`EndpointCredentials` 禁止序列化。
- `oneTimeCredentials` 及现有释放机制。
- `PooledClientMeta`。
- B.9 `externalSign` 结构化签名请求与 Go 验签。
- `inlineIdentity.publicKey`、FIDO2 精确 agent 匹配。
- 已有 agent I/O 截止时间、主动中断及 worker 收敛措施。
- 连接池引用计数、保活、idle TTL、失效通知和逐跳能力。
- 真实 SSH server、Unix agent、握手取消和池并发夹具。

### 4.2 必须删除或重写

| 位置 | 处理 |
|---|---|
| `pool_fingerprint.go` | 删除 `ConnectionFingerprint`、`ConnectionHopFingerprints`、`connectionFingerprintParts` 作为连接身份和复用依据的实现 |
| `pool.go` | 删除 `followSessionRecovery`、`canFollowRecovery`、`canFollowInitialPrompt`、`coalescePrompted`、`recoverySessionID`、`resolvedFP`、等待后动态换键 |
| `pool_dial.go` | 删除 `actualFP`、`hopIdentityChanged` 及认证成功后重写拨号身份 |
| `types.go` | 删除调用方可填写的 `ConnectionFingerprint`、`HopFingerprints`、`PoolOnly` |
| `pool_client.go` | 删除用于跨业务身份采用的 `Fingerprint()`、`HopFingerprints()` 依赖，改用受限身份引用 |
| `auth_session.go` | 将散落的 `authAttemptState` 终止逻辑收敛为完整 `AuthAttempt` |
| `agent_unix.go` | 删除 `ag.Signers()` 结果未经统一包装直接交给 SSH 认证的路径 |
| `session_adopt.go` | 整体删除，必要的目标结构校验迁回 `conn` |
| `tickets.go` | 删除 `issueTicketWithAdopted` |
| `sessions.go` | 删除 `adoptedPoolOnly`、会话自行保存的复用摘要 |
| `stream_lifecycle.go` | 删除 `sshReconnectIdentity` 及其 `recordCredentials`、`recordClient`、`applyToReconnectRequest` 等重建身份职责 |

下列函数不得换名保留原逻辑：

```text
adoptLiveSessionByID
adoptLiveSessionByServerID
liveConnectedSessionIdentityLocked
hopCredsMatchAdopted
sameTargetAuthIdentity
sameHopAuthIdentity
```

允许保留主机密钥指纹、公钥指纹、证书指纹等正常安全用途，不得把所有 `Fingerprint` 字样机械删除。

## 5. 实现步骤

### 5.1 唯一 AuthIdentity

建立私有字段、受控构造函数、不可变副本、禁止序列化的身份类型。

身份完整覆盖：

- 账号授权域、账号代次、实际引擎。
- 目标稳定 `ServerID`，快速连接独立临时 ID。
- 实际端点、规范化端口、用户名、配置别名。
- 有效认证策略、实际认证方法及因子。
- 期望公钥、完整用户证书指纹、证书要求。
- 外部 `keyRef`、授权来源、凭据修订及 agent 选择策略。
- 每一跳的稳定 ID 和同等身份信息，严格按外到内排序。
- peer、服务、信任名称、端口、作用域、信任修订、安全相关代理配置。

使用 `conn.TrustName`、`TrustNameForHop` 的唯一规范化结果。

密码采用当前 epoch 随机密钥产生域分离 HMAC-SHA256 标记，包含端点作用域。禁止普通口令摘要、持久化标记、导出标记。

OTP 原文不得进入身份。

公钥指纹计算底层公钥 blob，证书指纹计算完整 SSH 用户证书 blob，分别验证。

明确区分未解析请求约束和已确定身份。身份未确定时禁止查池、合并拨号或发布连接。自动选择的真实认证结果必须符合原始约束。

身份摘要仅用于内部索引，命中后完整比较。禁止仅按截断摘要判等。

跳板按照完整身份前缀复用。跳板转运授权不得取得 shell 权限。

### 5.2 AuthAttempt 不可逆终止

统一状态机：

```text
Created
  → Resolving
  → Authenticating
  → Authenticated
  → Committed

任一未提交状态 → Aborted
```

终止原因只记录第一次。终止后不得继续任何认证方法、签名、提示、认证成功提交、入池、授权激活或 shell 创建。

同一尝试覆盖目标、需实际认证的各跳、所有 signer、agent I/O、提示和握手。

必须包装并保留原有算法能力：

```text
ssh.Signer.Sign
ssh.AlgorithmSigner.SignWithAlgorithm
ssh.MultiAlgorithmSigner.Algorithms
ag.Signers() 返回的 signer
本地 PEM signer
外部 signer
ssh.NewCertSigner 返回的最终 signer
```

验签覆盖原始待签数据、预期公钥、签名算法和结果。拒签、空签名、坏签名、读取超时、声明不符全部不可逆终止。

统一控制密码、私钥口令、keyboard-interactive、主机验证及外部签名回调。

- 同端点、同次尝试只出现一次有效密码提示。
- 允许尚未签名的普通公钥候选被服务端拒绝后继续原策略。
- 保留独立 OTP、合法 MFA 和 partial success。
- 指定证书缺失时不得降级。

针对锁定的 `x/crypto v0.33.0`，必须证明终止后服务端收到的备用认证报文数量为零。只在握手返回后检查错误，不能满足此项。

优先采用统一签名器包装、同步中断本次握手连接及各提交点复核。若真实报文测试表明仍需修改依赖层调度，记录具体调用路径、失败报文及最小依赖调整方案，提交「质询」，不得私自维护第二套 SSH 协议栈。

取消顺序必须保证：

```text
原子终止
→ 禁止新回调
→ 取消 pending prompt
→ 主动中断本次 agent I/O 和握手
→ worker 收敛
→ 清除材料、Auth 数组与 signer 引用
```

共享跳板只释放本次租约。

### 5.3 AuthGrant 与控制面证明

落实：

```text
AirTTY-Auth-Instance
AirTTY-Auth-Offer
AirTTY-Auth-Handle
```

均为 32 字节随机值的无填充 base64url 编码，严格检查长度、规范编码、重复头及模式互斥。

新认证使用 Instance、Offer、顶层 `configVersion`，按需发送 credentials。

授权借用使用 Instance、Handle、顶层 `configVersion`，禁止同时出现 Offer 或 credentials。

`configVersion` 为非空随机 UUID。纯 resume 不得替换。

服务端只保存受保护的证明摘要，使用恒定时间比较。授权至少绑定：

```text
epoch
实际 Caller
账号及代次
实例证明摘要
完整 AuthIdentity
configVersion
授权范围
传输代次
```

ticket 签发不能激活授权。SSH 实际认证成功、身份核验完成、attempt 仍有效后原子激活，再发布连接成功。

实现：

```http
POST /v1/conn/auth/revoke
```

请求带 Instance、Handle，body 为 `{}`。本实例撤销幂等返回 204，跨实例返回 403。

错误分类：

| 条件 | 结果 |
|---|---|
| 缺字段、混用、重复头、格式错误 | 400 `invalidRequest` |
| 伪造、跨实例、跨账号、版本不符、目标不符、权限不足 | 403 `policyDenied` |
| 合法授权对应传输不可用 | `authRequired`，零拨号 |
| 已升级流失败 | 既有结构化终态 |

账号切换、配置失效、信任重置、撤销、epoch 变化立即阻止后续借用和迟到提交。

过期、取消及未消费的 Offer 作废，不得重新绑定另一身份。

### 5.4 连接池与拨号合并

统一表达三种操作，具体 Go 内部名称可按现有命名风格实现。

| 操作 | 权限 |
|---|---|
| NewAuthentication | 明确的新认证授权，允许解析材料 |
| Borrow | 有效 grant，只能借用现有传输 |
| Recover | 长期对象持有的内部授权，只能恢复原身份 |

要求：

1. 身份未确定的请求不得进入公共 flight。
2. flight 创建后身份不可改变。
3. 成功只能返回完全相同身份的传输，失败不返回任何传输。
4. 等待者唤醒后重新校验自身授权、上下文、身份及传输代次。
5. 单个等待者取消不影响其他有效授权。
6. 校验授权和取得 lease 必须原子完成。
7. ticket 签发、消费、业务 channel 创建前分别复核。
8. A 恢复取得 B 材料时终止 A。只有明确新认证可以建立 B。
9. A 的等待者、PTY、转发、monitor、handle 不能继承 B。
10. Borrow 不得拨号或提示。

## 6. RED-first 测试

以下名称为本卡新增测试的固定入口。允许表驱动子测试。

先保存行为 RED，再实现，再用相同输入和断言取得 GREEN。已由 C1 正确保护的行为记录 `BASELINE GREEN`，补新增调用链反例。纯编译失败不能代替行为 RED。

### 6.1 身份矩阵

| 风险 | 测试名 | 必须断言 |
|---|---|---|
| I03 | `TestP209R1IdentitySeparatesServerIDs` | 同地址、用户名、密钥，不同记录分别认证 |
| I04 | `TestP209R1IdentityDetectsSamePathKeyReplacement` | 相同路径换钥隔离 |
| I05 | `TestP209R1IdentitySeparatesFullCertificates` | 同公钥不同证书隔离 |
| I06 | `TestP209R1RequiredCertificateNeverDowngrades` | 禁止裸钥和密码降级 |
| I07 | `TestP209R1OrderedHopIdentityMatrix` | 两跳顺序、ID、用户名、密钥任一改变均隔离 |
| I08 | `TestP209R1TargetDisconnectReusesLiveHopPrefixes` | 仅目标重新认证 |
| I09 | `TestP209R1PeerTrustAndRevisionIsolation` | peer、TrustName、TrustScope、信任修订隔离 |
| 初审 B1 | `TestP209R1DistinctPasswordsNeverShareRecovery` | 同端点密码 A、B 不合并 |
| 初审 B6、复审 R9 | `TestP209R1EngineAndExplicitIdentityMatrix` | 目标及各跳 FIDO2、精确 agent、GSSAPI、PKCS11、显式密钥优先级 |
| 复审 R9 | `TestP209R1AgentCannotSwallowIdentityMismatch` | 解密成功后材料与声明不符立即失败 |
| B.11 | `TestP209R1IdentityExcludesChannelAndDynamicRoute` | 业务、命令、窗口、RTT、路由变化不改变身份 |
| B.11 | `TestP209R1PasswordTagsAreEpochScopedAndNonExportable` | epoch 隔离、无普通口令摘要、不可导出 |

### 6.2 授权矩阵

| 风险 | 测试名 |
|---|---|
| G01，已知目标及 sessionId 无授权 | `TestP209R1GrantRejectsPublicIdentifiersOnly` |
| G02，错误实例 | `TestP209R1GrantRejectsWrongInstance` |
| G03，错误版本 | `TestP209R1GrantRejectsWrongConfigVersion` |
| G04，handle 和 credentials 混用 | `TestP209R1GrantRejectsMixedRequestBeforeDial` |
| G05，认证前使用 Offer | `TestP209R1PendingOfferHasNoAuthority` |
| G06，ticket 签发后撤权 | `TestP209R1RevokeBetweenTicketIssueAndConsume` |
| G07，App、netd 重启及切换账号 | `TestP209R1GrantEpochAccountAndInstanceInvalidation` |
| G08、C1 P0-2，附着不能取得复用权 | `TestP209R1AttachmentCannotMintGrant` |
| G09，跳板转运不能开 shell | `TestP209R1HopTransitGrantCannotOpenShell` |
| B.12，证明格式、重复头 | `TestP209R1ProofHeaderStrictness` |
| B.12，撤销幂等及独立授权 | `TestP209R1GrantRevokeIsolationAndIdempotency` |
| B.12，未命中零拨号 | `TestP209R1BorrowMissNeverDialsOrPrompts` |
| 初审 S7 | `TestP209R1TicketReleaseAndFailedResponseMatrix` |

### 6.3 等待者矩阵

| 风险 | 测试名 |
|---|---|
| W01、复审 R6 | `TestP209R1WaiterAKeepsIdentityWhenRecoveryReceivesB` |
| W02、C1 P0-3 | `TestP209R1AnonymousForwardWaiterCannotFollowB` |
| W03 | `TestP209R1UnresolvedRequestsNeverCoalesce` |
| W04 | `TestP209R1ConcurrentAuthorizedRecoveryDialsOnce` |
| W05 | `TestP209R1CancelledWaiterDoesNotCancelOtherLeases` |
| 同 sessionId、空 sessionId、同 ServerID 旁路 | `TestP209R1SessionIdentifiersNeverAuthorizeFlightFollowing` |
| 授权等待期间失效 | `TestP209R1WaiterRevalidatesGrantAfterWake` |

### 6.4 认证终止矩阵

| 风险 | 测试名 | 必须断言 |
|---|---|---|
| A01、C1 P0-4 | `TestP209R1NativeAgentRefusalStopsPasswordFallback` | 零备用密码报文、零 shell |
| A02、复审取消阻塞 | `TestP209R1HungAgentSignTimeoutAbortsAttempt` | 有界返回，零后续认证 |
| A03、初审 S1、复审 R1 | `TestP209R1BadOrEmptyExternalSignatureIsTerminal` | `authFailed`，无备用认证 |
| A04、复审 P0 | `TestP209R1PasswordCancelSendsNoKeyboardInteractivePacket` | 即使服务器接受无问题挑战也零备用报文 |
| A05 | `TestP209R1HopAbortStopsDownstreamAuthentication` | 后续端点认证次数为零 |
| A06 | `TestP209R1AbortAfterHandshakeBeforePublish` | 零入池、零 grant |
| A07 | `TestP209R1RevokeAfterLeaseBeforeChannel` | 零新增业务 channel |
| A08、初审 B3 | `TestP209R1SinglePasswordPromptAndIndependentOTP` | 密码去重，合法 MFA 正常 |
| A09、初审 S3、复审 R3 | `TestP209R1LiveTransportRetainsNoAuthCallbacksOrKeys` | 活连接无法再取得材料及 signer 私钥 |
| 复审 P0 | `TestP209R1PassphraseCancelCannotFallThroughAgent` | 不吞取消 |
| 算法兼容 | `TestP209R1SignerWrapperPreservesAlgorithmNegotiation` | RSA SHA-2、证书、FIDO2 能力不退化 |
| 初审 S7 | `TestP209R1HandshakeCancellationAndTimeoutReleaseWorkers` | 真实握手取消、超时和服务关闭均收敛 |

A01–A05 必须统计真实 SSH 服务端收到的认证方法和报文。`shellCount == 0` 仅是其中一项断言。

并发测试使用可控 barrier，不靠任意 sleep 制造竞态。

## 7. Golden

Go 子 agent 是 R1、R2 并行期间 JSON golden 的唯一写入者。

保留并更新：

```text
mesh/conn/testdata/contract/
  plan.request.json
  plan.response.json
  ticket.*.request.json
  test.request.json
  deploy-key.request.json
  forwards.sync.request.json
  p2-09/target.inlineIdentity.json
  p2-09/ticket.request.credentials.json
  p2-09/prompt.externalSign.cert.json
  p2-09/error.invalidRequest.credentialsNotAllowed.json
  p2-11/hello.response.json
  p2-11/hello.response.degraded.json
  p2-11/peer.hello.response.json
```

新增至少：

```text
p2-09/ticket.authOffer.request.json
p2-09/ticket.authHandle.request.json
p2-09/test.authHandle.request.json
p2-09/deploy-key.authHandle.request.json
p2-09/forwards.sync.authHandle.request.json
p2-09/auth.revoke.request.json
p2-09/target.certificateFingerprint.json
p2-09/error.policyDenied.authGrant.json
p2-09/error.upgradeRequired.authGrant.json
```

文件名中的 Offer、Handle 表示请求情景，JSON body 不得包含认证证明。证明头由 HTTP 集成测试验证。

新增 `CapabilityAuthGrant` 并登记 `ControlCapabilities()`。与 R2 同步能力断言。`conn.credentialPrompt` 的完整实现归 R4，未实现前不得虚报能力。

保持 `PEER_*` 业务原能力前置条件。

更新 `registerCredentialSplitGoldens`、`TestAirTTYContractGoldens`、WIRE 对应章节和各项数量断言。

当前 worktree 全量 JSON golden 为 125 份，`p2-09/` 为 4 份。按实际新增及注册重新计数，分别报告磁盘数量、Go 注册数量和 Swift 注册数量。

## 8. 验收命令

从指定 worktree 执行：

```sh
cd /Users/y/data/ios/sshmon-wt/p2-09/mesh

go test -count=1 -v \
  -run 'TestP209R1|TestP209C1|TestAirTTYContractGoldens|TestP209CredentialSplitGoldensAndSemantics' \
  ./conn/... ./connsvc/... ./sshcore/... ./proto/...

go test -race -count=20 \
  -run 'TestP209R1(Waiter|Concurrent|Cancelled|Revoke|Abort|NativeAgent|HungAgent|PasswordCancel)' \
  ./sshcore/... ./connsvc/...

go vet ./...
go test -count=1 ./...
go test -race -count=1 \
  ./conn/... ./connsvc/... ./sshcore/... ./netd/... ./mobile/...
```

真实进程专项新增：

```sh
AIRTTY_P209_REQUIRE_REAL_SSHD=1 \
go test -count=1 -v -timeout 10m \
  -run '^TestP209R1RealSSHDIdentityAndGrant$' ./connsvc
```

必须覆盖真实认证、原身份复用、撤权及跨 ServerID 隔离。真实 Unix agent 与可控 SSH server 的报文专项单独保留。

由主 agent 在 R1、R2 交接后统一执行：

```sh
cd /Users/y/data/ios/sshmon-wt/p2-09

swift test --disable-sandbox \
  --package-path Packages/SSHMonKit \
  --scratch-path .build/p2-09-redo-spm

./scripts/check-unwired-hooks.sh
./scripts/test-all.sh --track direct
```

真实 OpenSSH master 的完整验收归 R3，R1 保留现有 master 回归用例及其执行结果。

禁止设置 `TEST_RUNNER_AIRTTY_NETD_KILL_FIXTURE_DIR`。不得将 `--only` 结果当作全量验收。

## 9. 交付及完成定义

证据目录：

```text
docs/refactor/phase-2-evidence/
  p2-09-r1-redo-baseline.log
  p2-09-r1-redo-red-go.log
  p2-09-r1-redo-green-go.log
  p2-09-r1-redo-identity.log
  p2-09-r1-redo-grant.log
  p2-09-r1-redo-attempt.log
  p2-09-r1-redo-auth-packets.log
  p2-09-r1-redo-waiter-race.log
  p2-09-r1-redo-real-sshd.log
  p2-09-r1-redo-golden.log
  p2-09-r1-redo-deletion.log
  p2-09-r1-redo-gate-summary.txt
```

结果文件必须包含：

- 实际修改文件和各子 agent 归属。
- AuthIdentity 字段及相等性清单。
- AuthAttempt 终止点与认证报文计数。
- AuthGrant 状态和权限矩阵。
- 每个测试的 RED、GREEN、失败断言、命令、退出码及证据位置。
- 旧符号删除清单。
- R3、R4 尚需接线的入口。
- 全量门禁 summary 路径、实际结论、未完成项和质询。

**放行条件**：身份、授权、认证终止和并发矩阵全部通过，核心中不存在动态换键、空身份查池或会话身份采用回退。之后才允许 R3 使用本卡核心。

---

# P2-09-R2 · Swift 授权协调与 iOS 版本事务

**执行方**：agy  
**原设计范围**：D5、D6  
**工作区**：`/Users/y/data/ios/sshmon-wt/p2-09`  
**并行关系**：可与 R1 同一次运行

## 0. 执行约束

- **只用 Gemini 4 Neon (XHigh)，禁止切换模型。**
- 最多两个子 agent。与 R1 同一次运行时，本卡只使用一个 Swift 子 agent。
- 不要 monitor 子 agent。保留业务 `monitor` 的完整功能。
- 不 commit、不 push、不建分支、不切换分支。
- 不要用读文件工具读取 `.git`。
- 保留当前未提交改动，不 reset、不批量覆盖。
- 不修改系统网络、用户 SSH 配置、Keychain 安全属性及现有授权范围。
- 遇弹窗或锁屏只记录，不等待。
- 不上传任何材料。
- 规格缺口写「质询」并停在该项。
- 不自行修改公开契约，不新增认证方式、页面或界面布局。
- 不修改 Go、WIRE.md 和 JSON golden。
- 不放宽已有测试及安全门禁。

## 1. 唯一目标

让 Apple 平台始终对同一不可变认证快照执行正确授权操作，并保证任意配置编辑、进程中断、钥匙串写入失败或迟到确认都不会把凭据交给错误身份。

用户应当能够在同一有效授权下打开终端、SFTP、monitor 和转发，不重复读取或提交原始凭据。

## 2. 开工条件

读取主工作区：

```text
docs/refactor/PLAN.md
docs/refactor/TASKS.md
docs/refactor/cards/ACTIVE.md
docs/refactor/cards/P2-11-interface.md
docs/refactor/dispatch/P2-09-design-codex.last.md
docs/refactor/dispatch/P2-09-review-codex.last.md
docs/refactor/dispatch/P2-09-r1review-codex.last.md
docs/refactor/dispatch/P2-09-c1review-codex.last.md
```

重点 B.9、B.10.2、B.10.3、B.10.7、B.10.9、冻结修订 B.3、B.11–B.13、B.16。

读取 worktree 的 P2-09 progress、result、C1 基准补丁及相关 Swift 测试。

开工前完成：

- 确认 R1 与 R2 分别持有 Go 和 Swift 目录。
- 明确请求模式、证明头、configVersion 位置和错误码。
- 主 agent 登记共享 golden 文件名及交接时间。
- 在 Go golden 尚未完成时，先用 Swift 测试内存样本执行 RED，不修改 Go 文件。
- 对涉及已有提示及交互的调用方遵守仓库 Apple 设计规范，不改页面布局。

## 3. 文件归属

### 3.1 子 agent A · Swift Core 与 macOS

相对于 `Packages/SSHMonKit/Sources/`：

```text
SSHMonCore/Connection/**
SSHMonCore/Metrics/AirTTYMonitorStreamRunner.swift
SSHMonCore/Models/AirTTYExec.swift
SSHMonCore/Models/SSHConnectionConfiguration.swift
SSHMonCore/Testing/FakeConnectionService.swift
SSHMonCore/Testing/FakeConnectionRequests.swift
SSHMonCore/Testing/FakeConnectionHandlesAndServices.swift
SSHMonCore/Testing/FakePTYSessionService.swift
SSHMonSSHMac/Credentials/**
SSHMonSSHMac/SSH/SSHCoordinator.swift
```

App：

```text
App/Shared/InProcess/AirTTYConnectionPresentation.swift
App/Shared/InProcess/AirTTYCredentials.swift
App/macOS/App/AppModel.swift
App/macOS/App/AppModel+ConnectionMaintenance.swift
App/macOS/App/AppModel+Identities.swift
App/macOS/App/AppModel+ServerManagement.swift
App/macOS/App/AppModel+SSHKeychain.swift
App/macOS/App/ApplicationDelegate.swift
App/macOS/Fleet/ConnectionController.swift
App/macOS/Fleet/AirTTYPortForwardStore.swift
App/macOS/SFTP/Session/SSHSFTPSession+ConnectionAndNavigation.swift
App/macOS/Settings/Servers/ServerInspectorPortForwardsSection.swift
App/macOS/Terminal/Session/AppModel+PortForwards.swift
App/macOS/Terminal/Session/SSHTerminalSession+Connection.swift
App/macOS/Terminal/Session/SSHTerminalSession+ConnectionTarget.swift
App/macOS/Terminal/Session/TerminalConnectionDriver.swift
App/macOS/Workbench/Bots/AppModel+WorkbenchBotIO.swift
```

测试：

```text
Packages/SSHMonKit/Tests/SSHMonCoreTests/Connection*.swift
Packages/SSHMonKit/Tests/SSHMonCoreTests/P209*.swift
Packages/SSHMonKit/Tests/SSHMonCoreTests/FakeConnectionServiceTests.swift
Packages/SSHMonKit/Tests/SSHMonCoreTests/AirTTYAttachmentSocketTestHelpers.swift
Packages/SSHMonKit/Tests/SSHMonSSHMacTests/
  *Credential*.swift
  *Identity*.swift
  *SSHCoordinator*.swift
  HybridSSHEngineTests.swift
  MeshCoreTests+DaemonIPC.swift
  P209*.swift
App/Tests/SSHMonAppTests/P209*.swift
App/Tests/SSHMonAppTests/*Authentication*.swift
```

### 3.2 子 agent B · iOS

单独运行 R2 时可使用。和 R1 并行时由同一 Swift 子 agent 承担。

```text
App/iOS/MobileKeychainStore.swift
App/iOS/MobileAppModel.swift
App/iOS/SSHMonIOSApp.swift
App/iOS/MobileTerminalSessionController.swift
App/iOS/MobileTerminalSessionController+BridgeAndPreview.swift
App/iOS/Stores/FleetStore.swift
App/iOS/Stores/FleetStore+Targets.swift
App/iOS/Stores/TerminalStore.swift
App/iOS/Stores/AuthStore.swift
App/iOS/Fleet/FleetHostDetailView.swift
App/iOS/Fleet/FleetListView.swift
App/iOS/Fleet/List/FleetDeviceIdentity.swift
App/iOS/Terminal/NewSessionSheet.swift
App/iOS/Terminal/TerminalSessionPage.swift
App/iOS/PortForward/MobilePortForwardSheet*.swift
App/iOS/SFTP/MobileSFTPBrowserSheet*.swift
App/iOS/Settings/Server*.swift
App/iOS/Settings/LocalServersView.swift
App/iOS/Testing/MobileIOSFeatureVerificationSuite*.swift
```

允许新增：

```text
App/iOS/Stores/FleetCredential*.swift
App/iOS/Stores/FleetConfiguration*.swift
App/iOS/MobileKeychainStore+*.swift
App/Tests/Prototypes/*P209R2*.swift
App/Tests/Prototypes/run-ios-p209-r2.sh
```

服务器、跳板持久化结构如实际位于 `SSHMonCore/Models/`，由子 agent A 负责对应模型文件，登记具体文件后交付只读类型给 iOS 实现。

不得增加凭据存储位置。允许在现有配置目录和 Keychain 范围内实现不可变版本。

### 3.3 主 agent

独占：

```text
docs/refactor/cards/P2-09-R2.progress.md
docs/refactor/cards/P2-09-R2.result.md
docs/refactor/phase-2-evidence/p2-09-r2-redo-*
```

### 3.4 禁止修改

```text
mesh/**
Packages/SSHMonKit/Package.swift
Packages/SSHMonKit/Sources/SSHMonCore/Terminal/**
Packages/SSHMonKit/Sources/SSHMonCore/Testing/FakeTerminalPTYTransport.swift
Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/**
Packages/SwiftTerm/**
docs/refactor/cards/*-interface.md
scripts/test-all.sh
scripts/check-unwired-hooks.sh
```

R1 和 R2 的生产、测试、证据及交付文件必须零重叠。

## 4. 保留与删除

### 4.1 保留

- `AirTTYConnectionTarget`、`AirTTYDialCredentials`、`AirTTYCredentialSource`。
- `AirTTYCredentialIdentityBinding`、`AirTTYCredentialBindingRegistry` 已有身份及 ABA 防护。
- `AirTTYBoundCredentialSource`。
- `AirTTYQuickConnectCredentialSource` 对一次性目标与已存跳板来源的区分。
- `AirTTYOneTimeOverrideCredentialSource`。
- `AirTTYConnectionHTTP.validatedCredentialsForSend` 已有发送门禁。
- `AirTTYCancelDrainController`、`jsonWithCancelDrain`、`revokeUnconsumedTicket`。
- `AirTTYExternalSignPayload.build`、`AirTTYExternalSignMac` 本地重建与验证。
- `P209Closure1CoreTests`、`P209Closure1AppTests` 中仍有效的安全断言。
- `MobileKeychainBackend` 可注入能力及 Keychain 属性读取能力。
- `FakeConnectionService` 仅保存脱敏元数据的措施。

### 4.2 删除或重写

| 位置 | 处理 |
|---|---|
| `ConnectionClient` | 删除通过活 sessionId 推断复用授权的逻辑 |
| `AirTTYMonitorStreamRunner`、`SSHCoordinator` | 删除专为跨业务身份采用而传递活 sessionID 的链路 |
| `ConnectionController` | 删除 monitor 成功后凭 `sessionID + credentials:nil` 请求转发复用 |
| `AirTTYPortForwardStore` | 删除依赖活终端或监控 sessionID 的授权传递 |
| `TerminalSessionPage`、`FleetHostDetailView` | 删除向转发界面传入活 `activeSessionID` 作为复用凭证 |
| `MobilePortForwardSheet+Operations` | 删除已保存凭据与活 session ID 同时提交 |
| `MobileSFTPBrowserSheet+Operations` | 删除仅凭 UUID 或活会话回取材料 |
| `AirTTYQuickConnectCredentialSource` | 禁止耗尽后清除 `inlineIdentity`、改为 `automatic` 或重复使用原始输入 |
| `MobileKeychainStore` | 删除 `backfillLegacyInlineKeyMetadata`、`unextractableInlineKeyMarker` 及绘制阶段 PEM 懒回填 |
| `readInlineKeyMetadata` | 改为严格属性读取，禁止自动读取 PEM |
| `saveServerKeyMaterial`、`saveJumpSecrets` | 重写涉及已引用固定键的就地覆盖 |
| `FleetStore.upsertServer`、`upsertJumpChannel` | 删除先写 JSON、逐项覆盖 Keychain、失败回滚 JSON 的事务模拟 |
| `saveLocalConfigurations` | 改造为完整版本清单的原子提交入口 |

保留正常 sessionID 用途，包括会话管理、提示归属、关闭、纯 resume 和 cwd。不得将其重新解释为跨业务认证授权。

## 5. 实现步骤

### 5.1 ConnectionClient 唯一协调授权

由共享 `ConnectionClient` 管理进程内证明及授权生命周期。

- 每次进程启动生成随机根密钥。
- 按用途分离 Instance、候选 Offer、PTY owner 和 attachment。
- 同一候选 Offer 仅在实际认证成功后作为 Handle 使用。
- 每次新认证独立生成 Offer。
- 复用权、内部恢复权、当前附着应答权彼此隔离。
- 禁止将证明放入配置、Keychain、存档、Fake、日志、诊断、SSE 或 URL。

Swift 只做本地授权和快照协调。不得自行构造 Go `AuthIdentity`，不得复制引擎选择逻辑。

同一明确凭据来源及同一次授权动作的并发业务可以排队：

```text
首次明确授权
→ 读取一次材料
→ 发送 Offer
→ 实际认证成功
→ 后续请求使用 Handle
```

不得仅按 `ServerID` 或同地址合并不同授权动作。

ticket 签发、HTTP 101、对象创建均不能单独作为 SSH 认证成功证明。

按各业务既有成功边界接线。若无法区分 OpenSSH 独立认证成功与已激活复用授权，记录具体协议缺口，不自行新增响应字段。

### 5.2 请求发送门禁

统一覆盖：

| 请求 | 行为 |
|---|---|
| 新 SSH ticket、test、deploy-key、启用 SSH 转发 | Instance + Offer + configVersion，按需读取材料 |
| 已获授权借用 | Instance + Handle + configVersion，零原始材料 |
| local、PEER、plan、engine-options、trust、events | 禁止 Offer、Handle 和 credentials |
| 无需 SSH 的转发同步 | 零材料 |
| HOST_SSH | 保留合法认证路径 |
| 纯 resume | 不读取、不发送原始凭据，不替换版本 |
| cwd | 保持 `{sessionId}` |

读取、编码、写入前按冻结契约验证已协商能力和绑定有效性。

注册 `authGrantCapability`，加入 `AirTTYProtocolHandshake.baseline`。

任何已检测到的 epoch 变化、账号变化、配置变化、删除、换钥、信任重置都必须撤销本地授权，取消迟到操作，并按契约执行服务端撤销。

B.9 已排除的 hello 与请求之间尚未观察到的实例替换竞态不扩大处理。

### 5.3 统一不可变认证快照

`AirTTYCredentialIdentityBinding` 至少覆盖：

```text
账户及代次
ServerID 或独立临时记录 ID
实际主机、端口、用户名
peerNodeId、peerService
sshConfigAlias
有序跳板 ID 与端点
credentialRef
认证方式
期望公钥
keyRef
完整证书指纹
配置修订及凭据修订
```

同一不可变快照跨业务共享一个随机 UUID `configVersion`。

禁止从密码、PEM、私钥口令及其普通摘要生成版本。

读取前、读取完成后、发送前及迟到保存确认时重新核对绑定。

账号切换、同 UUID 改址、改用户名、换 peer、换钥、证书轮换、跳板编辑和删除都使旧快照失效。

### 5.4 iOS 不可变 Keychain 修订

每个服务器和跳板凭据按以下身份定位：

```text
(accountScope, recordKind, recordID, credentialRevision, field)
```

配置清单记录材料修订和预期存在的字段。不同修订之间禁止逐字段补齐。

提交顺序：

1. 固定当前根清单版本 R0。
2. 产生新配置和凭据修订 R1。
3. 在现有 Keychain 内使用全新版本键写入完整材料。
4. 核对字段完整性、记录归属和目标绑定。
5. 确认当前清单仍为 R0，拒绝迟到提交。
6. 原子发布同时引用服务器和跳板修订的新根清单。
7. 发布新内存状态，撤销受影响的旧授权。
8. 延迟回收无引用材料。

第 6 步是唯一可见提交点。

跳板编辑影响多个服务器时，所有引用必须在同一次提交中更新。

配置提交失败保持完整旧版本。禁止依靠回滚已经覆盖的旧 Keychain 项恢复一致性。

删除、账号切换、用户确认记住密码也必须通过受约束入口。

### 5.5 旧密钥迁移

- 列表、详情绘制、目标构造及规划只能读取无敏感元数据。
- 旧记录缺少公钥元数据时，只能在获授权认证或明确编辑保存时迁移。
- 使用合法传统加密 RSA PEM 与正确私钥口令验证迁移。
- 暂时不可读、设备锁定、权限不足不得产生永久不可提取标记。
- 缺材料不得寻找其他服务器、其他修订或其他来源补齐。
- 现有单级跳板和证书能力边界保持不变。

### 5.6 全部调用方迁移

覆盖 macOS、iOS 的终端、SFTP、monitor、转发、连接测试、deploy-key、快速连接以及已有 exec 调用方。

自动转发取得独立操作 ID，经共享授权协调器借用。

保证：

- 持有有效授权的后续业务零 Keychain、零 PEM、零私钥口令读取。
- 快速连接一次性输入耗尽后仍可借用有效传输。
- 传输和授权均失效时，执行明确的新授权或返回认证要求。
- 不缓存原始密码以维持复用体验。
- 不在后台任务、Task 捕获、Fake 历史或错误对象里长期保存材料。

## 6. RED-first 测试

### 6.1 共享授权

| 风险 | 测试名 |
|---|---|
| I01，同一授权并发业务 | `testR2ConcurrentChannelsResolveCredentialsOnce` |
| I02，monitor → PTY | `testR2MonitorThenPTYUsesActivatedHandle` |
| I03，不同主机记录隔离 | `testR2IdenticalEndpointsWithDifferentServerIDsNeverShareGrant` |
| I10、初审 B4 | `testR2QuickConnectConsumedSourceCanBorrowSFTP` |
| 初审 B4，已存跳板 | `testR2QuickConnectSeparatesConsumedTargetAndSavedHop` |
| 初审 S6 | `testR2MonitorTaskRetainsNoSecretOverrides` |
| 初审 S6、复审 R3 | `testR2FakeAndActorRetainNoCredentialsOrProofs` |
| 初审 S8、复审 R5 | `testR2ForbiddenRoutesPerformZeroCredentialReadsEncodesAndWrites` |
| B.9 | `testR2HostSSHStillAllowsAuthorizedAuthentication` |
| G04 | `testR2HandleAndCredentialsCannotBeEncodedTogether` |
| G05 | `testR2TicketAndUpgradeDoNotActivatePendingOffer` |
| G07 | `testR2EpochAccountAndColdStartInvalidateProofs` |
| B.12 | `testR2RevokeCancelsPendingAndLateOperations` |
| B.12 | `testR2MissingGrantCapabilityFailsBeforeReadingSecrets` |
| 复审 R5 | `testR2TicketCancellationBeforeHeadersAfterHeadersAndMidBody` |
| 初审 S7 | `testR2UpgradeFailureRevokesUnconsumedTicket` |
| 初审 B6、复审 R9 | `testR2TargetAndHopMetadataRequireNoPEMRead` |
| B.9、初审 S1 | `testR2ExternalSignRebuildsAndVerifiesBoundCertificatePayload` |

### 6.2 iOS 持久化故障注入

以下每项都必须使用独立存储实例或真实测试进程重启重新加载，不能只在原内存对象上断言。

| 设计第五节 | 测试名 |
|---|---|
| iOS-01，写密码后终止 | `testR2RestartAfterWritingNewPassword` |
| iOS-02，写私钥后终止 | `testR2RestartAfterWritingNewPrivateKey` |
| iOS-03，私钥口令写入失败 | `testR2PassphraseWriteFailureKeepsCompletePreviousRevision` |
| iOS-04，写完材料但未提交配置 | `testR2RestartBeforeManifestCommit` |
| iOS-05，提交配置但未回收旧版本 | `testR2RestartAfterManifestCommitBeforeGC` |
| iOS-06，跳板影响多个服务器 | `testR2JumpEditAtomicallyUpdatesAllDependentServers` |
| iOS-07，同 UUID 改地址、用户、密钥、peer | `testR2SameUUIDIdentityChangesInvalidateOldSources` |
| iOS-08，旧终端迟到确认 | `testR2LatePasswordConfirmationCannotOverwriteNewRevision` |
| iOS-09，设备锁定和暂时不可读 | `testR2TemporaryKeychainFailureNeverPersistsUnavailableMarker` |
| iOS-10，传统加密 RSA PEM | `testR2AuthorizedMigrationOfRealEncryptedLegacyRSAPEM` |
| iOS-11，列表、详情、目标构造 | `testR2RenderingAndPlanningReadZeroRawSecrets` |

另外必须覆盖：

| 审查风险 | 测试名 |
|---|---|
| 初审 S2 P0 | `testR2OldTerminalCannotSendNewServerPasswordToOldEndpoint` |
| 初审 S2，替换跳板 | `testR2OldTerminalCannotReadReplacementJumpSecrets` |
| 复审 R2，配置落盘失败 | `testR2ManifestWriteFailureKeepsPreviousDiskAndMemoryState` |
| C1 P0-5，部分提交 | `testR2PartialJumpKeychainWriteNeverCrossesRevision` |
| C1 P0-5，重启错配 | `testR2CrashAtEveryPersistenceBoundaryNeverCrossesEndpoint` |
| C1 P1-1，iOS 已保存主机转发 | `testR2SavedHostForwardFromLiveTerminalUsesGrantOnly` |
| C1 P1-1，monitor 发起转发 | `testR2SavedHostForwardFromLiveMonitorUsesIndependentOperationID` |
| C1 P1-7，旧记录懒回填 | `testR2LegacyMetadataLookupNeverReadsPEMDuringRendering` |
| C1 P1-7，永久哨兵 | `testR2LegacyKeyMigrationRetriesAfterUnlock` |

核心断言：

```text
错误端点收到其他修订凭据次数 = 0
有效授权借用时取材次数 = 0
未授权绘制和规划时原始秘密读取次数 = 0
迟到确认覆盖新版本次数 = 0
```

不得使用无效密文 `AAAA` 代替合法加密 RSA PEM 的可用性回归。

### 6.3 macOS 真实调用方

```text
testR2MacMonitorStartsForwardWithoutCredentialReread
testR2MacMonitorThenPTYUsesSameAuthorization
testR2MacOneTimeOverrideIsConsumedAndReleased
testR2MacIdentityRotationInvalidatesPendingSave
testR2MacCertificateMetadataPreservesFullFingerprint
testR2MacSFTPAndExecDoNotInferAuthorityFromSessionID
```

必须覆盖实际 `ConnectionController`、`AirTTYPortForwardStore` 和现有终端驱动调用。

## 7. Golden

R2 只读 R1 写入的 JSON。

负责更新：

```text
ConnectionContractRegistry.swift
ConnectionGoldenRoundTripTests.swift
ConnectionInvariantTests.swift
ConnectionUnknownFieldTests.swift
ConnectionControlNegotiationTests.swift
P209Rework1CoreTests.swift
MeshCoreTests+DaemonIPC.swift
```

覆盖：

- 既有 4 份 P2-09 golden。
- R1 新增的 Offer、Handle、revoke、证书指纹和错误样本。
- 新建 SSH 请求顶层 `configVersion`。
- resume 不得更新版本。
- `inlineIdentity.publicKey` 与 `certificateFingerprint`。
- `externalKeys[].certificateFingerprint`。
- hello 新能力，包含硬编码 `meshHelloBody`。

替换旧的固定 125、4 数量测试名称和断言，保留完整集合核验。

HTTP 测试直接检查证明头，严禁保存完整证明值。

## 8. 验收命令

```sh
cd /Users/y/data/ios/sshmon-wt/p2-09

swift test --disable-sandbox \
  --package-path Packages/SSHMonKit \
  --scratch-path .build/p2-09-r2-spm \
  --filter 'P209R2|P209Closure1|P209Rework1|ConnectionCredentialSplit|ConnectionControlNegotiation|ConnectionGoldenRoundTrip|ConnectionInvariant|ConnectionUnknownField'

swift test --disable-sandbox \
  --package-path Packages/SSHMonKit \
  --scratch-path .build/p2-09-r2-spm

./scripts/build-ios.sh
```

新增独立 iOS 实际执行入口：

```sh
bash App/Tests/Prototypes/run-ios-p209-r2.sh \
  "$SIMULATOR_UDID" \
  docs/refactor/phase-2-evidence/p2-09-r2-redo-ios
```

由实施 agent 获取实际模拟器 UDID，保存展开后的完整命令。

必须有真实进程重启、实际测试 Keychain 与配置重新加载证据。仅 iOS 编译通过不能作为事务验收。

macOS 测试使用仓库现有 SSHMon App 测试目标运行。

主 agent 汇合后执行：

```sh
cd /Users/y/data/ios/sshmon-wt/p2-09/mesh

go vet ./...
go test -count=1 ./...
go test -race -count=1 \
  ./conn/... ./connsvc/... ./sshcore/... ./netd/... ./mobile/...

cd ..

./scripts/check-unwired-hooks.sh
./scripts/test-all.sh --track direct
```

R2 参与 R1 真实 sshd 身份授权专项，R3 完成后重跑真实 master 的 Swift 调用链。不能用 Fake 代替最终跨端验证。

## 9. 交付及完成定义

```text
docs/refactor/phase-2-evidence/
  p2-09-r2-redo-baseline.log
  p2-09-r2-redo-red-swift.log
  p2-09-r2-redo-green-swift.log
  p2-09-r2-redo-authorization.log
  p2-09-r2-redo-ticket-cancel.log
  p2-09-r2-redo-binding.log
  p2-09-r2-redo-ios-transaction.log
  p2-09-r2-redo-ios-restart.log
  p2-09-r2-redo-legacy-pem.log
  p2-09-r2-redo-zero-secret-reads.log
  p2-09-r2-redo-golden.log
  p2-09-r2-redo-macos/
  p2-09-r2-redo-ios/
  p2-09-r2-redo-gate-summary.txt
```

结果文件逐项列出调用方迁移、Keychain 版本提交点、重启结果、读取次数、失败断言、测试原始输出和未完成项。

**放行条件**：Swift 唯一授权协调成立，iOS 全部持久化中断场景验证通过，旧终端无法读取或覆盖新身份的材料，UI 绘制及规划不读取原始秘密。

---

# P2-09-R3 · Go 全业务迁移、OpenSSH 受管 master 与输出

**执行方**：agy  
**原设计范围**：D7、D8、D9  
**依赖**：R1 核心接口与行为检查通过  
**工作区**：`/Users/y/data/ios/sshmon-wt/p2-09`

## 0. 执行约束

- **只用 Gemini 4 Neon (XHigh)，禁止切换模型。**
- 最多两个子 agent，不要 monitor 子 agent。
- 不 commit、不 push、不建分支、不切换分支。
- 不要用读文件工具读取 `.git`。
- 不重置当前 worktree，不覆盖 R1、R2 已完成工作。
- 不修改系统路由、DNS、代理、防火墙、系统 sshd 或用户配置。
- 遇弹窗、锁屏只记录，不等待。
- 不上传任何文件或凭据。
- 规格缺口写「质询」并停在该项。
- 不改冻结契约、Swift、页面布局及验收判定标准。
- 不把无法证明的 OpenSSH 认证主体推定为已获授权身份。

## 1. 唯一目标

将所有 Go SSH 业务接入 R1 的统一授权、租约及恢复模型，并保证 OpenSSH 兼容连接具备可验证的复用边界和正确的诊断、业务输出生命周期。

## 2. 开工条件

阅读主工作区 PLAN、TASKS、ACTIVE、P2-11 冻结修订 B.9、B.11–B.17、设计稿第三节和第五节、三次审查。

读取 worktree：

```text
docs/refactor/cards/P2-09-R1.progress.md
docs/refactor/cards/P2-09-R1.result.md
docs/refactor/cards/P2-09-R2.result.md
docs/refactor/phase-2-evidence/p2-09-c1-baseline.patch
```

R2 尚未交付时可先进行 Go 独立实现，跨端验收等待 R2。

R1 至少已提供：

- 唯一身份构造入口。
- 完整 AuthAttempt。
- AuthGrant 登记、撤销和校验。
- 原子 Borrow、明确新认证、受限 Recover。
- 身份不变的连接池和 flight。
- Go wire、控制面证明及初始 golden。

若上述能力缺失，登记 R1 具体依赖缺口，不在业务层创建替代实现。

## 3. 文件归属

### 3.1 子 agent A · SSHCore 业务及恢复

```text
mesh/connsvc/http_plan_ticket.go
mesh/connsvc/http_maint.go
mesh/connsvc/http_stream.go
mesh/connsvc/http_sessions.go
mesh/connsvc/tickets.go
mesh/connsvc/sessions.go
mesh/connsvc/session_adopt.go
mesh/connsvc/stream_lifecycle.go
mesh/connsvc/stream_pty.go
mesh/connsvc/stream_pty_hosted.go
mesh/connsvc/stream_pty_ssh_open.go
mesh/connsvc/stream_pty_reconnect.go
mesh/connsvc/stream_monitor.go
mesh/connsvc/stream_sftp.go
mesh/connsvc/stream_ssh_errors.go
mesh/connsvc/stream_ssh_route.go
mesh/connsvc/remote_process_ssh.go
mesh/connsvc/maintenance.go
mesh/connsvc/maintenance_forwards.go
mesh/connsvc/maintenance_mesh.go
mesh/sshcore/portforward*.go
mesh/sshcore/forward_*_test.go
mesh/sshcore/auth_keys.go
mesh/sshcore/external_signer.go
```

测试归属：

```text
mesh/connsvc/p2_09_c1_adopt_test.go
mesh/connsvc/p2_09_identity_test.go
mesh/connsvc/p2_09_reconnect_test.go
mesh/connsvc/p2_09_release_test.go
mesh/connsvc/p2_09_r3_business*_test.go
mesh/sshcore/p2_09_r3_forward*_test.go
```

同职责既有非 OpenSSH 测试可同步迁移。

### 3.2 子 agent B · OpenSSH、诊断与输出

```text
mesh/connsvc/openssh/**
mesh/connsvc/openssh_runtime.go
mesh/connsvc/helper_grant.go
mesh/connsvc/http_internal.go
mesh/connsvc/http_internal*_test.go
mesh/connsvc/stream_pty_openssh.go
mesh/connsvc/remote_process_maintenance.go
mesh/connsvc/maintenance_managed_forwards.go
mesh/connsvc/stream_exec.go
mesh/connsvc/stream_openssh_test.go
mesh/connsvc/stream_pty_openssh_test.go
mesh/connsvc/openssh_integration_test.go
mesh/connsvc/maintenance_openssh_test.go
mesh/connsvc/p2_09_c1_openssh_lifecycle_test.go
mesh/connsvc/p2_09_askpass_scan_test.go
mesh/connsvc/p2_09_r3_openssh*_test.go
mesh/connsvc/p2_09_r3_exec*_test.go
```

### 3.3 主 agent 独占共享入口

```text
mesh/connsvc/service.go
mesh/connsvc/credentials.go
mesh/connsvc/http_util.go
mesh/connsvc/remote_process.go
mesh/connsvc/p2_09_fixture_test.go
mesh/connsvc/p2_09_sshserver_test.go
mesh/connsvc/contract_maintenance_test.go
mesh/connsvc/contract_test.go
mesh/conn/WIRE.md
mesh/conn/testdata/contract/p2-09/**
mesh/conn/testdata/contract/q41/**
mesh/conn/contract_test.go
mesh/conn/credential_structure_test.go

docs/refactor/cards/P2-09-R3.progress.md
docs/refactor/cards/P2-09-R3.result.md
docs/refactor/phase-2-evidence/p2-09-r3-redo-*
```

主 agent 先确定 `remoteProcess`、认证 lease、清理回调及输出接口，再交给两个子 agent。共享文件全程单一写入者。

### 3.4 禁止修改

```text
App/**
Packages/**
mesh/ptyhost/**
mesh/server/**
mesh/agent/**
mesh/proto/**               除非已有冻结修订的机械同步获明确指派
docs/refactor/cards/*-interface.md
scripts/test-all.sh
scripts/check-unwired-hooks.sh
```

R1 的身份构造、grant 权限模型及池不允许在本卡复制或另建第二份。

## 4. 保留与删除

### 4.1 保留

- R1 的统一身份、attempt、grant 和 lease。
- R2 的客户端请求语义。
- 原 `SessionLifecycle`、`PromptBroker`、托管 PTY、shell 换代和输入隔离机制。
- 后台转发独立非交互主机信任检查。
- B.9 的 cwd 零拨号与严格凭据拒绝。
- OpenSSH 私有控制目录及已有 `ProxyCommand=/usr/bin/false` 防回退措施。
- 临时身份文件清理重试、明确错误报告。
- 真实 OpenSSH master、SSH server、受控 helper 测试夹具。
- 现有 exec 的 262144 字节上限、唯一终态及两秒写入预算。

### 4.2 必须删除或重写

| 旧路径 | 处理 |
|---|---|
| `session_adopt.go` | 若 R1 尚未物理删除，完成删除并验证无引用 |
| `adoptedSessionIdentity` | 全部调用方归零 |
| `maintenanceWithAdoption` | 删除，维护操作统一授权 |
| `sshReconnectIdentity` | 删除剩余字段、快照和回填 |
| `sshCorePTY.snapshotIdentity`、`recordClientIdentity` | 改为持有 R1 不可变身份及内部恢复授权 |
| `PoolOnly`、`adoptedPoolOnly` | 删除所有残余 |
| `storedReq` | 禁止长期持有 `ConnectionRequest`，改为非敏感恢复参数 |
| `sanitizeBackgroundDialOptions` | 删除复制旧摘要、解除 PoolOnly 和继承交互上下文的逻辑 |
| `maintenance_managed_forwards.go` | 删除独立保存 `creds.Secrets()` 及跨规则材料副本 |
| `master_identity.go` | 删除 `masterFingerprint`、`ForwardIdentity` 独立认证身份计算 |
| `openSSHForwardIdentity` | 改为使用 R1 统一身份与授权 |
| `Options.Fingerprint` | 删除外部指定复用身份的入口 |
| `http_internal.go` | 删除旧加密 PEM 无法核验时返回成功的分支 |
| `stderr_stream.go` | 删除认证原文先截断和业务字节静默驱逐 |
| `service.go` | 删除先 `clearAuthAll()`、后等待诊断收敛的关闭顺序 |

必须重写 `TestP209C1Item4StderrStreamBoundedMemory` 中要求驱逐早期合法业务输出的断言。

必须迁移 `TestP209C1Point3ForwardManagerAdoptsConnectionFingerprint` 等依赖旧身份采用模型的测试，保留其真正的复用与隔离需求。

## 5. 实现步骤

### 5.1 全业务统一授权

| 业务 | 初次使用 | 断线后 |
|---|---|---|
| SSHCore PTY | 新认证或有效 grant | 原身份 Recover，平台补材交 R4 |
| monitor | 新认证或有效 grant | 原身份非交互恢复 |
| SFTP | 新认证或有效 grant | 原流结束，新开重新验证授权 |
| exec | 新认证或有效 grant | 不自动重放命令 |
| 转发 | 新认证或有效 grant | 原身份非交互恢复 |
| test、deploy-key | 新认证或有效 grant | 禁止隐式换身份 |
| cwd | 已授权原会话传输 | 零新增拨号、零认证 |
| resume | 原 PTY 附着权限 | 不获得跨业务复用权 |

所有业务必须先经过统一授权入口，取得对应 lease 后才能创建 channel。

重点闭合：

- monitor 已认证后无材料新开 PTY。
- 不同 ServerID 下同地址另有 agent 连接。
- 以 B 配置重新附着原 A 会话，不能取得 A 的 SFTP 和转发授权。
- monitor 首次借用成功后，断线仍可按原策略非交互恢复。
- 转发使用独立操作 ID。
- 自动转发不得再次解析已用密码、PEM 或私钥口令。
- 维护操作的执行阶段只持有连接、lease 和安全元数据。

### 5.2 后台转发

统一将以下不可恢复的认证材料问题归入 `authRequired`：

```text
缺少密码
缺少口令
缺少私钥或证书
路径不存在或不可访问
路径变成目录
空文件
非空损坏私钥
损坏证书
证书已过期
证书尚未生效
密钥类型不符
公钥或证书身份不符
外部密钥来源不可用
```

进入该状态后：

- 定时重拨停止。
- 新入站不能触发拨号。
- 不发平台材料提示。
- 不保留原交互 `HostKeyCallback`。
- 仅下一次有效且获授权的 `forwards/sync` 解锁。

网络故障继续使用现有恢复策略。

### 5.3 netd 受管 OpenSSH master

受管 master 状态：

```text
PendingAuthentication
→ Verified
→ Invalidated
→ Closed
```

创建的 master 必须具备：

- netd 独占私有目录。
- 独立随机 ControlPath。
- 实际 master 实例及代次验证。
- socket 类型、所属和实例一致性校验。
- 目标及每一跳完整认证身份的可靠证明。
- 对应 R1 grant 和原始授权范围。

只有实际身份能够完整证明时才允许发布可复用 grant。

下列情形如无法证明实际主体，保留兼容认证，各业务独立认证：

```text
复杂 ssh_config
未限定多钥 agent
GSSAPI
外部 PKCS#11
外部 FIDO2
非受控跳板
```

禁止仅凭目标配置、ControlPath、socket 存在、候选公钥或调试日志推断已认证身份。

授权借用必须：

- 不传入 PEM、密码、证书原文或私钥口令。
- 不提供 askpass 授权。
- 不加载其他身份。
- 不建立新网络连接。
- 在 socket 消失、置换、代次变化时失败关闭。

必须覆盖 master 校验成功与实际 mux 启动之间的竞争窗口。

OpenSSH 不接入 B.10 平台静默补材。

### 5.4 旧加密 PEM、helper 及临时身份文件

当已定位暂存身份文件时，必须先验证实际材料，再允许 askpass 返回口令。

以下均拒绝：

- 文件不可读取。
- 解析失败。
- 缺口令或口令错误。
- 无法取得完整公钥。
- 解密结果与声明公钥不符。
- 指定证书缺失或与密钥不符。

askpass 取消终止本次认证，不能继续备用身份。

目标和每一跳临时文件在认证成功、失败、取消、超时及提前退出时立即清理。

删除失败实施有界重试、明确错误报告并保留清理责任，禁止无声吞错。

### 5.5 认证诊断与业务 stderr 分离

建立明确的数据来源边界。

```text
master 认证诊断
→ 原始字节流完整匹配
→ 安全诊断
→ 限制诊断长度

远端业务 stderr
→ 原始字节
→ 有界背压
→ 业务输出
```

认证诊断要求：

1. 完整多模式匹配，支持任意分块。
2. 支持包含和重叠模式。
3. 支持跨 32 KiB 截断位置。
4. 新增 askpass 材料先登记，再交付。
5. 纳入 helper token、各跳材料和约定编码。
6. 完成脱敏后才能截断诊断。
7. 清零自有原始缓冲、模式副本及可恢复秘密的状态。
8. 无法保证安全时只返回结构化白名单错误。

认证已经结束后，不得为了处理迟到 stderr 长期保留原始秘密或可恢复其内容的匹配器。无法区分来源的后续认证诊断不得公开。

服务关闭、成功、失败、取消、超时和提前退出使用同一释放顺序，防止 `g.clearAuthAll()` 过早执行。

### 5.6 exec 输出

stdout 和 stderr 共用一次原子计数及唯一终态。

| 情形 | 结果 |
|---|---|
| 64 KiB + 1 | 全部保留 |
| 262143 字节 | 全部保留 |
| 262144 字节 | 正常完成 |
| 262145 字节 | 保留合法前缀，关闭远端 channel，明确超限 |
| 两流合计超限 | 同一超限终态 |
| 慢消费者 | 有界背压 |
| 消费者取消或超时 | 两秒本地写入预算 |

超限终态严格为：

```text
exitCode = 1
error.code = outputLimitExceeded
```

不能按单个 chunk 是否跨界丢弃其全部合法前缀。不能按进入可驱逐缓冲后的剩余字节计数。

## 6. RED-first 测试

### 6.1 业务及转发

| 风险 | 测试名 |
|---|---|
| I01 | `TestP209R3OneGrantAcrossPTYMonitorSFTPExecAndForward` |
| I02、C1 P0-1 合法连接失败 | `TestP209R3MonitorThenHostedPTYBorrowsExactTransport` |
| C1 P0-1 误借其他连接 | `TestP209R3MonitorThenPTYCannotBorrowOtherServerAgentConnection` |
| C1 P0-2、G08 | `TestP209R3ResumeAsBCannotBorrowOriginalAForSFTPOrForward` |
| C1 P0-3、W02 | `TestP209R3BackgroundForwardCannotFollowChangedPTYIdentity` |
| W06、C1 P1-3 | `TestP209R3BorrowedMonitorCanRecoverOriginalIdentityNonInteractively` |
| 初审 B1 | `TestP209R3DistinctPasswordsAndHopCredentialsRecoverIndependently` |
| 初审 B5 | `TestP209R3ForwardAuthRequiredStopsTimerAndInboundDial` |
| 复审 R8 | `TestP209R3ForwardKeyAndCertificateFailureMatrix` |
| C1 P1-5 | `TestP209R3NonEmptyCorruptedPrivateKeyLocksForward` |
| 初审 B5 | `TestP209R3BackgroundForwardHasNoInteractiveTrustCallback` |
| 复审 R3 | `TestP209R3ManagedForwardRetainsNoSecretsAfterMasterAuth` |
| 初审 S7 | `TestP209R3DeployAndMaintenanceReleaseAllCopiesBeforeRemoteWork` |
| C1 P1-1 | `TestP209R3ForwardUsesIndependentOperationIDWithLiveMonitorAndPTY` |
| B.9-1 | `TestP209R3CWDRequiresOriginalSessionAccessAndNeverDials` |
| B.13 | `TestP209R3ExecIsNeverReplayedAfterDisconnect` |

### 6.2 OpenSSH

| 风险 | 测试名 |
|---|---|
| OpenSSH-01 | `TestP209R3RealMasterSecondOperationUsesNoCredentials` |
| OpenSSH-02、C1 P1-2 | `TestP209R3RealMasterMonitorThenPTYTicketMaintenanceAndForward` |
| OpenSSH-03 | `TestP209R3MasterSocketRemovedBetweenCheckAndMuxNeverRedials` |
| OpenSSH-04 | `TestP209R3ReplacedControlSocketCannotBeBorrowed` |
| OpenSSH-05、C1 P1-6 | `TestP209R3LegacyEncryptedPEMVerificationFailsClosed` |
| OpenSSH-06 | `TestP209R3AskpassCancellationStopsAlternativeAuthentication` |
| OpenSSH-07、初审 S5 | `TestP209R3MasterTemporaryIdentityReleaseMatrix` |
| OpenSSH-08 | `TestP209R3UnverifiableOpenSSHNeverPublishesGrantOrCoalesces` |
| C1 P1-2 | `TestP209R3OpenSSHQuickConnectSFTPWithExhaustedSource` |
| 初审 S4 | `TestP209R3MasterExit255AndDelayedHelperNeverLeak` |
| 复审 R4 | `TestP209R3HostedOpenSSHPTYUsesSameDiagnosticBoundary` |
| 复审卡死问题 | `TestP209R3InheritedStderrCannotHangWaitOrClose` |
| 初审 S5 | `TestP209R3TemporaryIdentityDeletionFailureRetainsCleanupResponsibility` |

真实 master 的第二次操作禁止再次传入 PEM 和口令。

必须记录网络连接数量、认证成功次数、master 实例代次、独立 channel 数、helper 调用次数和临时文件实际删除时间。

### 6.3 stderr 及 exec 输出

| 风险 | 测试名 |
|---|---|
| stderr-01、C1 P1-4 | `TestP209R3RedactionAcrossEvery32KiBTruncationOffset` |
| stderr-02 | `TestP209R3RedactionBytewiseRandomAndMultipleChunkBoundaries` |
| stderr-03 | `TestP209R3RedactionOverlappingAndContainedPatterns` |
| stderr-04 | `TestP209R3HelperTokenCrossesAuthenticationCompletion` |
| stderr-05、初审 S4 | `TestP209R3LateStderrAfterProcessExitCannotLeak` |
| stderr-06、C1 P1-4 | `TestP209R3ExecOutputBoundary64KiBAnd256KiB` |
| stderr-07 | `TestP209R3ConcurrentStdoutStderrShareOneLimitAndTerminalFrame` |
| stderr-08 | `TestP209R3SlowDisconnectedCancelledAndTimedOutConsumers` |
| stderr-09 | `TestP209R3RemoteBinaryStderrIsByteExact` |
| stderr-10 | `TestP209R3StreamingRedactionMatchesWholeInputReference` |
| C1 P1-4 | `TestP209R3ServiceCloseCannotClearRedactorBeforeDiagnosticBoundary` |
| 初审 S4 | `TestP209R3RedactionClearsOriginalBackingArrayAndMatcherState` |
| B.17 | `TestP209R3UnprovableDiagnosticSourceReturnsStructuredErrorsOnly` |
| B.17 | `TestP209R3OverLimitPreservesLegalPrefixAndClosesChannel` |

随机分块测试必须记录可复现 seed，使用完整输入参考实现作对照。

## 7. Golden

复用 R1 的请求黄金样本。

检查并按冻结要求更新：

```text
mesh/conn/testdata/contract/q41/exec.exit.json
mesh/conn/testdata/contract/q41/exec.timeout.json
mesh/conn/testdata/contract/q41/exec.output-limit.json
mesh/conn/testdata/contract/q41/exec.error.json
mesh/conn/testdata/contract/test.openssh.response.json
mesh/conn/testdata/contract/forwards.sync.openssh.response.json
```

允许在 `p2-09/` 补充：

```text
error.authRequired.transportUnavailable.json
error.policyDenied.identityMismatch.json
forwards.authRequired.response.json
```

不得为认证证明添加响应字段，不得添加 OpenSSH 独立身份 wire 模型。

如新增跨语言 golden，需要登记 R4 的 Swift 注册表同步项，由 R4 完成跨端验证。

## 8. 真实进程专项及验收命令

从 worktree 执行：

```sh
cd /Users/y/data/ios/sshmon-wt/p2-09/mesh

go test -count=1 -v \
  -run 'TestP209R3|TestP209R1|TestP209C1' \
  ./conn/... ./connsvc/... ./sshcore/...

go test -race -count=20 \
  -run 'TestP209R3(Concurrent|Background|MasterSocket|ReplacedControl|ServiceClose|Slow|BorrowedMonitor)' \
  ./connsvc/... ./sshcore/...
```

真实 master 及 sshd 强制专项：

```sh
AIRTTY_P209_REQUIRE_REAL_SSHD=1 \
AIRTTY_P209_REQUIRE_REAL_MASTER=1 \
go test -count=1 -v -timeout 15m \
  -run '^TestP209R3Real(OpenSSHMaster|SSHD)(Lifecycle|BusinessMatrix)$|^TestP209C1Item7RealOpenSSHControlMasterLifecycle$' \
  ./connsvc
```

新增四个入口：

```text
TestP209R3RealOpenSSHMasterLifecycle
TestP209R3RealOpenSSHMasterBusinessMatrix
TestP209R3RealSSHDLifecycle
TestP209R3RealSSHDBusinessMatrix
```

使用系统 OpenSSH 可执行文件和临时 loopback sshd，仅绑定 `127.0.0.1` 随机高端口。

使用独立 HOME、host key、authorized_keys、known_hosts、临时身份文件及控制目录。禁止使用个人 SSH 配置和生产服务器。

真实进程专项显式要求执行时，缺少 sshd、启动失败或跳过必须记录为失败或未完成，不能以 SKIP 判通过。

全量：

```sh
go vet ./...
go test -count=1 ./...
go test -race -count=1 \
  ./conn/... ./connsvc/... ./sshcore/... ./netd/... ./mobile/...

cd ..

swift test --disable-sandbox \
  --package-path Packages/SSHMonKit \
  --scratch-path .build/p2-09-redo-spm

./scripts/check-unwired-hooks.sh
./scripts/test-all.sh --track direct
```

## 9. 交付及完成定义

```text
docs/refactor/phase-2-evidence/
  p2-09-r3-redo-baseline.log
  p2-09-r3-redo-red-go.log
  p2-09-r3-redo-green-go.log
  p2-09-r3-redo-business-matrix.log
  p2-09-r3-redo-forward-recovery.log
  p2-09-r3-redo-real-sshd.log
  p2-09-r3-redo-real-master.log
  p2-09-r3-redo-master-isolation.log
  p2-09-r3-redo-legacy-pem.log
  p2-09-r3-redo-stderr.log
  p2-09-r3-redo-exec-limit.log
  p2-09-r3-redo-release.log
  p2-09-r3-redo-deletion.log
  p2-09-r3-redo-gate-summary.txt
```

结果中明确列出两类 OpenSSH 连接及其实际验证依据：

1. 可证明完整身份并允许无材料复用。
2. 必须独立认证且不发布 grant。

**放行条件**：所有 Go 业务都经统一授权，C1 P0-1 至 P0-3、P1-1 至 P1-6 的 Go 路径闭合，真实 master 复用与不复用场景通过，合法业务输出无字节损坏。

---

# P2-09-R4 · B.10 附着态恢复、删除与跨平台总验收

**执行方**：agy  
**原设计范围**：D10、D11  
**依赖**：R1、R2、R3  
**工作区**：`/Users/y/data/ios/sshmon-wt/p2-09`

## 0. 执行约束

- **只用 Gemini 4 Neon (XHigh)，禁止切换模型。**
- 最多两个子 agent，Go 与 Swift 各一个。
- 不要 monitor 子 agent。
- 不 commit、不 push、不建分支、不切换分支。
- 不要用读文件工具读取 `.git`。
- 不 reset，不覆盖前序工作及历史证据。
- 不修改系统网络、用户 SSH 配置、系统 sshd、Keychain ACL、accessibility、access group 或同步属性。
- 遇弹窗、锁屏只记录，不等待。
- 不上传文件、日志、截图或材料。
- 规格缺口写「质询」并停在该项。
- 不扩展 iOS 认证能力，不新增页面、Sheet、Alert 或第二套重连循环。
- 不修改冻结契约或验收判定标准。

## 1. 唯一目标

在 R1–R3 的统一认证体系上完成托管 SSHCore PTY 附着态原身份恢复，并以跨平台真实调用链、全量泄漏扫描、旧路径删除和最终门禁证明 P2-09 可以交付审查。

## 2. 开工条件

先读主工作区：

```text
docs/refactor/PLAN.md
docs/refactor/TASKS.md
docs/refactor/cards/ACTIVE.md
docs/refactor/cards/P2-11-interface.md
docs/refactor/dispatch/P2-09-design-codex.last.md
docs/refactor/dispatch/P2-09-b10-agy.md
docs/refactor/dispatch/P2-09-review-codex.last.md
docs/refactor/dispatch/P2-09-r1review-codex.last.md
docs/refactor/dispatch/P2-09-c1review-codex.last.md
```

重点 B.9、B.10.1–B.10.9、末尾统一认证修订及用户裁定。

旧 `P2-09-b10-agy.md` 仅继承未被新契约替换的实施细节、T1–T8、golden 和真实进程要求。其中要求保留 `ConnectionFingerprint`、`sshReconnectIdentity`、旧摘要恢复的文字全部失效。

读取 worktree：

```text
docs/refactor/cards/P2-09-R1.{progress,result}.md
docs/refactor/cards/P2-09-R2.{progress,result}.md
docs/refactor/cards/P2-09-R3.{progress,result}.md
docs/refactor/phase-2-evidence/p2-09-c1-baseline.patch
```

确认前序三卡已释放文件，并已提供真实身份、授权生命周期、不可逆终止、版本事务和业务迁移实现。

## 3. 文件归属

### 3.1 Go 子 agent

```text
mesh/proto/control_protocol.go
mesh/proto/control_protocol_test.go

mesh/conn/interfaces.go
mesh/conn/wire*.go
mesh/conn/credentials.go
mesh/conn/prompts*.go
mesh/conn/lifecycle*.go
mesh/conn/contract_test.go
mesh/conn/credential_structure_test.go
mesh/conn/pty_contract_test.go
mesh/conn/WIRE.md
mesh/conn/testdata/contract/p2-09/**
mesh/conn/testdata/contract/p2-11/hello.response.json
mesh/conn/testdata/contract/p2-11/hello.response.degraded.json
mesh/conn/testdata/contract/p2-11/peer.hello.response.json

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
mesh/connsvc/auth_grant*.go
mesh/connsvc/p2_09_*_test.go

mesh/sshcore/types.go
mesh/sshcore/prompt_json.go
mesh/sshcore/auth*.go
mesh/sshcore/external_signer.go
mesh/sshcore/pool*.go
mesh/sshcore/p2_09_*_test.go

mesh/netd/control_routes.go
mesh/netd/control_protocol_test.go
mesh/mobile/runtime.go
```

允许新增同目录：

```text
credential_prompt*.go
reauth_*.go
p2_09_b10_*_test.go
p2_09_r4_*_test.go
```

`netd` 与 `mobile` 优先复用现有委派，只有确实缺少冻结接口接线时才修改生产入口。

### 3.2 Swift 子 agent

```text
Packages/SSHMonKit/Sources/SSHMonCore/Connection/**
Packages/SSHMonKit/Sources/SSHMonCore/Testing/FakeConnection*.swift
Packages/SSHMonKit/Sources/SSHMonCore/Testing/FakePTYSessionService.swift
Packages/SSHMonKit/Sources/SSHMonSSHMac/Credentials/**
Packages/SSHMonKit/Tests/SSHMonCoreTests/Connection*.swift
Packages/SSHMonKit/Tests/SSHMonCoreTests/P209*.swift
Packages/SSHMonKit/Tests/SSHMonCoreTests/AirTTYAttachmentSocketTestHelpers.swift
Packages/SSHMonKit/Tests/SSHMonSSHMacTests/*Credential*.swift
Packages/SSHMonKit/Tests/SSHMonSSHMacTests/*Identity*.swift
Packages/SSHMonKit/Tests/SSHMonSSHMacTests/P209*.swift
Packages/SSHMonKit/Tests/SSHMonSSHMacTests/MeshCoreTests+DaemonIPC.swift

App/macOS/App/AppModel.swift
App/macOS/App/AppModel+ServerManagement.swift
App/macOS/App/AppModel+Identities.swift
App/macOS/App/AppModel+SSHKeychain.swift
App/macOS/Mesh/MeshDaemonController+Authentication.swift
App/macOS/Terminal/Session/SSHTerminalSession+Connection.swift
App/macOS/Terminal/Session/SSHTerminalSession+ConnectionTarget.swift
App/macOS/Terminal/Session/TerminalConnectionDriver.swift

App/iOS/MobileKeychainStore*.swift
App/iOS/MobileAppModel.swift
App/iOS/MobileTerminalSessionController*.swift
App/iOS/Stores/FleetStore*.swift
App/iOS/Stores/FleetCredential*.swift
App/iOS/Stores/AuthStore.swift
App/iOS/Stores/TerminalStore.swift
App/iOS/Testing/MobileIOSFeatureVerificationSuite*.swift

App/Shared/InProcess/AirTTYConnectionPresentation.swift
App/Shared/InProcess/AirTTYCredentials.swift
App/Shared/ConnectionPrompts/AirTTYAuthenticationPromptView*.swift
App/Shared/ConnectionPrompts/AirTTYConnectionPromptViews.swift
App/Shared/ConnectionPrompts/AirTTYConnectionStatusView.swift

App/Tests/SSHMonAppTests/P209*.swift
App/Tests/SSHMonAppTests/*Authentication*.swift
App/Tests/Prototypes/*B10*.swift
App/Tests/Prototypes/run-ios-b10-reauth.sh
```

视图仅限既有提示复用、枚举适配和真实状态接线。

### 3.3 主 agent

独占：

```text
docs/refactor/cards/P2-09-R4.progress.md
docs/refactor/cards/P2-09-R4.result.md
docs/refactor/cards/P2-09.progress.md
docs/refactor/cards/P2-09.result.md
docs/refactor/phase-2-evidence/p2-09-r4-redo-*
```

负责最终删除核验、跨卡证据索引和总门禁。

如发现 R1–R3 仍有旧符号，允许在前序卡已经授权的 Go 或 Swift 文件范围内删除残留。提前登记具体文件和唯一写入者。

### 3.4 禁止修改

```text
docs/refactor/cards/*-interface.md
Packages/SSHMonKit/Package.swift
Packages/SSHMonKit/Sources/SSHMonCore/Terminal/**
Packages/SSHMonKit/Sources/SSHMonCore/Testing/FakeTerminalPTYTransport.swift
Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/**
Packages/SwiftTerm/**
mesh/ptyhost/**             仅使用现有真实附着和访问权限接口
scripts/test-all.sh
scripts/check-unwired-hooks.sh
```

不修改其他卡占用文件，不扩展 OpenSSH 自动补材。

## 4. 保留与删除

### 4.1 必须保留

- R1 AuthIdentity、AuthAttempt、AuthGrant、原身份恢复授权。
- R2 不可变配置快照、证明机制和 Keychain 版本事务。
- R3 业务租约、非交互转发恢复和 OpenSSH 能力边界。
- `SessionLifecycle`、`PromptBroker`、现有 `/prompts/{id}`。
- `sshCorePTY`、原托管 PTY 和 `ReplaceShell`。
- `shellGeneration`、旧输入隔离、回放偏移。
- SSE 原始序号、256 条 replay ring、snapshot、snapshotEnd。
- B.9 结构化 `externalSign`。
- 现有认证提示队列与密码、私钥口令交互。

### 4.2 必须删除或重写

- `sshCorePTY.promptOwner()` 通过 map 遍历任取首个 interactive 附着方。
- `sshCorePTY.attached` 只保存 bool 的授权模型。
- 已获授权附着但缺平台材料时直接结束托管 PTY 的路径。
- `sameHostedTarget` 缺少完整认证绑定却用于授权的判断。
- B.10 仅凭 prompt ID 即可提交回答的路径。
- 凭据进入通用长期回答、历史事件和普通提示缓存的路径。
- SSE `.up` 或原始 replay 一到就启动自动取材。
- B.10 读取整套秘密再裁剪字段。
- 旧绑定失效后按同 UUID 查询新记录。
- 自动书签读取失败后回退允许 UI 或重新申请权限。
- 指定证书缺失后改用裸钥或密码。
- 任何遗留的 `ConnectionFingerprint` 复用、`sshReconnectIdentity`、`adoptedSessionIdentity`、`PoolOnly`、`recoverySessionID`、`resolvedFP` 跟随、`session_adopt.go` 与 iOS PEM 懒回填。

## 5. 实现步骤

### 5.1 能力和状态机

登记：

```text
Go CapabilityCredentialPrompt = "conn.credentialPrompt"
Swift credentialPromptCapability
```

加入双方必需能力集合。与 `conn.credentialSplit`、`conn.authGrant` 一起验证。

旧端能力不足返回 `upgradeRequired(localNetd)`，零凭据读取、编码与发送。

仅适用于已创建的托管 SSHCore PTY。

恢复顺序：

```text
原 SSH 断线
→ 原 Lifecycle
→ 授权下的原身份精确池命中
→ 原身份可用的非交互来源
→ 缺平台独有材料
   ├─ 无合法附着：等待
   └─ 有合法附着：credentialRequired
```

无合法附着时：

```text
state = reconnecting
error.code = authRequired
省略 retryInSeconds
```

保留 PTY，不新增 ticker、轮询或独立退避。

合法附着到达后，先按其 sessionId 重放等待状态，再启动一次有效尝试。

成功后保留原 `ptySessionId`。只有真正重建 shell 时增加 `shellGeneration`，发出既有换代事件并拒绝旧代次输入。

### 5.2 身份、版本和附着授权

- 使用原始不可变 `AuthIdentity` 和受限内部恢复授权。
- `configVersion` 使用 R2 的不可变快照版本。
- 新建 SSH PTY 按冻结修订在请求体顶层登记版本。
- 纯 resume 不替换版本。
- Go 每次实际认证产生至少 128 bit 不可预测 `attemptId`。
- 同次认证的各跳、目标、证书、口令、签名共享 attemptId。
- 每个单项请求独立 promptId。

复用 R2 的证明管理，落实：

```text
AirTTY-Reauth-Owner
AirTTY-Reauth-Attachment
```

Owner 每个 PTY 独立，Attachment 每次新建或重新附着独立。两者为 32 字节无填充 base64url。

服务端获选附着要求全部满足：

1. 当前 epoch 和原 PTY。
2. 已成功 `AttachStream`。
3. 根据真实 Caller 确定 `accessScope == owner`。
4. session 存活、允许交互、未分离、未撤销。
5. 非显式 observe。
6. 原 owner 和当前 attachment 证明均有效。
7. 原认证身份、版本及恢复授权一致。

优先保留当前有效应答方。重新选择时按 attachment generation 确定性选择最新合格附着。

控制权与凭据应答权独立。禁止仅凭 controller、controlLease、设备名、clientInstanceId 或 interactive 授权。

原应答方失效后，先撤销旧 attempt、pending 和材料，再允许下一位应答。

冷启动不能继承原进程静默交付权。

### 5.3 `credentialRequired` wire

使用现有 SSE `event: prompt`，不增加 SSE event type。

新增：

```text
Go PromptCredentialRequired
Swift AirTTYPromptKind.credentialRequired
```

严格实现 B.10.4 规定的独立载荷。

| 字段 | 约束 |
|---|---|
| promptId、sessionId、attemptId | 对应当前 pending |
| endpoint | 目标或唯一 hopId |
| host、port、username | 实际认证端点 |
| needed | password、privateKey、passphrase、certificate |
| publicKeyFingerprint | 按材料要求提供 |
| keyRef | 仅适用的外部密钥 |
| configVersion | 原始不可变版本 |

禁止携带 `promptText`、`signRequest`、`questions`、credentials、证书正文、证明及其他无关装饰字段。

其他 PromptKind 拒绝 `credentialRequired` 专属载荷。

### 5.4 回答及一次性材料

沿用：

```http
POST /v1/conn/prompts/{id}
```

成功回答只允许对应单个字段。

| needed | 唯一合法材料 |
|---|---|
| password | `password` |
| privateKey | `privateKeyPEM` |
| passphrase | `passphrase` |
| 普通 certificate | `certificatePEM` |
| 外部 certificate | `externalKeyCertificates` 中原 keyRef 的唯一一项 |

直接使用单端点 `EndpointCredentials`，禁止嵌套 target、hops。

`accepted:false` 必须带 `reason:"cancelled"`，禁止材料。

严格拒绝重复键、大小写变体、未知字段、空材料、null、错误类型、多字段、错误 keyRef、路径 ID 不一致和混合回答。

| 结果 | HTTP |
|---|---|
| 合法回答或取消 | 204 |
| 结构及种类错误 | 400 `invalidRequest` |
| 无应答权或绑定不一致 | 403 `policyDenied` |
| 未知 prompt | 404 `invalidRequest` |
| 已处理的历史 prompt | 409 `invalidRequest` |

非法回答不消耗合法 pending。

一次性容器至少绑定：

```text
epoch
PTY
获选附着及代次
promptId
attemptId
endpoint
needed
configVersion
```

原子完成授权核验和提交。遵守既有锁序，禁止在锁内进行平台查询、网络认证或阻塞 UI。

覆盖回答入队未消费、取消竞争、取走后分离、认证成功未入池、取得 lease 未开 shell 等窗口。

### 5.5 平台静默读取

实施冻结协议：

```swift
public protocol AirTTYReauthenticationCredentialSource: Sendable {
    func readSilently(
        _ request: AirTTYCredentialChallenge
    ) async throws -> AirTTYCredentialReadResult
}
```

结果处理：

| 结果 | 行为 |
|---|---|
| `available` | 仅返回请求项 |
| `interactionRequired` | 仅密码、私钥口令可复用现有输入界面 |
| `unavailable` | 不换身份，按原因取消或安全等待 |
| `invalidated` | 撤销本地授权及待发送材料 |

macOS Keychain：

- 使用 `CredentialsStore(allowInteraction: false)`。
- 每次查询新建 LAContext，设置禁止交互。
- 通过 `kSecUseAuthenticationContext` 传入。
- 不重用交互认证上下文，不调用 `evaluatePolicy`。
- 不以修改 ACL、扩展查询、切换后端或允许 UI 重试解决失败。

macOS 书签：

- 使用适用的 `.withSecurityScope`、`.withoutUI`、`.withoutMounting`。
- 拒绝 stale 及安全范围失败。
- 成对取得和释放安全范围访问。
- 禁止弹出文件选择器及遍历其他身份。

iOS：

- `MobileKeychainStore` 提供逐字段禁止交互查询。
- 使用新的禁止交互 LAContext。
- 锁定或受保护数据不可用时不触发 Face ID、Touch ID 或系统口令输入。
- 保持现有单级跳板及认证能力。
- 对不支持的来源安全拒绝。

不可导出的私钥继续使用 B.9 `externalSign`。只缺证书时只请求证书。

静默成功不展示技术提示。确需用户输入时只复用现有密码或私钥口令界面，回答仍属于原 `credentialRequired`。

### 5.6 SSE 补发与去重

客户端订阅发送：

```http
AirTTY-Credential-Prompt: 1
```

服务端在订阅与截取初始事件的同一临界区确定最新序号：

```http
AirTTY-Event-Through: <epoch>:<seq>
```

规则：

1. 支持能力的客户端补发完成后才能自动读取。
2. 空补发通过已提交游标与 Through 比较立即完成。
3. snapshot 必须完整收到对应 snapshotEnd。
4. 不支持的订阅者过滤 `credentialRequired`，保持原始序号及其他事件顺序。
5. `promptClosed` 只更新 pending 快照，已发布事件不可变。
6. 按 `(epoch, sessionId, attemptId, promptId)` 去重。
7. 每个有效提示最多一个读取或交互任务、一次有效提交。
8. prompt 早于 PTY session 帧到达时，仅暂存安全元数据。
9. 必须等待当前 handle 安装、授权确认和身份核对。
10. 分离、关闭、epoch 变化、失效和服务停止取消未完成任务。
11. POST 响应丢失不得重新提交原始材料。
12. SSE 重连不得自行创建新的认证尝试。

## 6. RED-first 测试

以下 T1–T8 全部是阻断项。保留原 B.10 派发稿对应测试名，增强统一身份断言。

### T1 · 平台材料及原 PTY 恢复

```text
TestP209B10ReconnectInlinePEMTargetAndTwoHops
TestP209B10ReconnectInlineCertificateTargetAndTwoHops
TestP209B10ReconnectExternalCertificateTargetAndTwoHops
TestP209B10ReconnectEncryptedPEMRequestsPassphraseOnlyWhenNeeded
TestP209B10ReconnectPreservesHostedPTYAndShellGeneration
testB10ResolvesOnlyRequestedEndpointAndField
testB10MacReauthResolvesBoundInlineAndExternalCertificates
```

对应初审 B2、复审 R7 及附着态恢复缺口。

逐端点验证材料、有效认证次数、证书身份、原 PTY ID、generation 和旧输入隔离。

### T2 · 池和 agent 精确命中

```text
TestP209B10ExactPoolHitNeverRequestsCredentials
TestP209B10ExactAgentHitNeverRequestsPlatformMaterial
TestP209B10AgentMismatchCannotBypassDeclaredIdentity
TestP209B10PoolIdentityChangedWhileWaiting
testB10PoolAndAgentHitPerformZeroPlatformReads
```

精确池命中零重新认证。精确 agent 命中仅完成所需协议认证，零平台材料请求。身份 A 的等待者永不获得 B。

### T3 · 无附着、分离和重附着

```text
TestP209B10DetachedMissingMaterialWaitsForOwner
TestP209B10DetachWhilePromptPendingRevokesAttempt
TestP209B10DetachAfterAnswerBeforeConsume
TestP209B10AuthorizedReattachIssuesExactlyOnePrompt
TestP209B10ResumeStillRejectsCredentials
TestP209B10ForwardRecoveryNeverPrompts
TestP209PasswordAReconnectScenario
testB10ResumeDoesNotResolveDialCredentials
testB10DetachedStateUsesAuthenticationRequiredPresentation
```

无人附着时无重复提交口令 A、无后台读取或持续重拨。合法附着后只启动一次有效请求。

### T4 · 附着授权、并发和补发

```text
TestP209B10OnlyInitiatingOwnerCanAnswer
TestP209B10ConcurrentResponsesConsumeExactlyOnce
TestP209B10CrossSessionAttemptEndpointAndInstanceRejected
TestP209B10OwnerReplacementRevokesLateAnswer
TestP209B10ReplayAndSnapshotContainOnlySafePromptMetadata
TestP209B10ColdStartCannotInheritOwnerProof
TestP209B10NewestEligibleAttachmentSelection
testB10ReplayClosedPromptNeverReadsOrAnswers
testB10PendingReplayDeduplicatesReadAndSubmission
testB10InterruptedSnapshotAndEpochChangeCancelPendingWork
testB10PromptBeforeHandleAdoptionWaitsForVerifiedOwner
testB10LostPOSTResponseDoesNotResendCredentialBytes
testB10EmptyReplayAndThroughBoundary
testB10RingOverflowRequiresCompleteSnapshot
```

至少使用两条真实控制连接。

必须直接记录补发完成前：

```text
Keychain 读取次数 = 0
书签读取次数 = 0
交互次数 = 0
凭据 POST 次数 = 0
```

### T5 · 配置变更与材料归属

```text
TestP209B10HostedIdentityIncludesOrderedJumpChain
TestP209B10WrongKeyAndCertificateRejectedBeforeUse
TestP209B10OriginalPTYRejectsIdentityChangeToB
testB10BindingInvalidatesOnAddressUserPeerOrJumpChange
testB10SameIDKeyRotationInvalidatesExistingChallenge
testB10AccountSwitchRevokesPendingCredentialRead
testB10ConfigurationChangesBetweenReadAndSend
testB10IOSFleetMutationAndLateConfirmationCannotCrossIdentity
testB10QuickConnectNeverReusesConsumedSecret
```

对应初审 S2、复审 R2、C1 P0-2、P0-5 及 R2 事务验收。

错误端点收到材料次数必须为零。

### T6 · 不可逆终止和 MFA

```text
TestP209B10CancelStopsAllAuthenticationMethods
TestP209B10TimeoutStopsAuthenticationAndReleasesMaterial
TestP209B10ExternalSignRefusalAndInvalidSignatureAreTerminal
TestP209B10NativeAgentRefusalAndTimeoutAreTerminal
TestP209B10RequiredCertificateCannotFallbackToBareKeyOrPassword
TestP209B10CancelBeforePoolAndShellCommit
TestP209B10IndependentOTPStillWorks
testB10CredentialPromptFallsBackToExistingPasswordOrPassphraseUI
testB10CancelledPromptNeverReopensOrSigns
```

对应复审认证取消 P0、C1 P0-4 和设计 A01–A09。

所有禁止成功路径同时检查：

- 备用认证报文。
- 成功认证次数。
- 已发布传输。
- 新 grant。
- 新 shell。

### T7 · 释放、泄漏和活对象

```text
TestP209B10CredentialEnvelopeReleaseMatrix
TestP209B10RejectedAndLateBodiesReleaseImmediately
TestP209B10PromptCredentialsCannotMarshalOrFormat
TestP209B10CanaryPendingSnapshotReplayAndLiveHolders
TestP209B10CanaryScannerPositiveControls
TestP209B10ServiceCloseAndBlockedAgentCancelBounded
testB10SwiftCancelsAndReleasesCredentialReadTasks
testB10SwiftDescriptionErrorsAndFakeRetainNoSecrets
```

覆盖原 B.4 七个释放点，以及：

```text
prompt timeout
prompt cancellation
detach
owner replacement
instance replacement
invalid answer
duplicate answer
late answer
answer queued but never consumed
EOF
认证成功后入池前撤销
取得 lease 后开 shell 前撤销
```

### T8 · 新旧端及能力协商

```text
TestP209B10ControlHelloAdvertisesCredentialPrompt
TestP209B10LegacyAttachmentStaysAuthRequired
TestP209B10NetdPromptRouteUsesSharedAuthorization
TestP209B10PeerPTYDoesNotRequireOrForwardSSHCredentials
testB10MissingCredentialPromptCapabilitySendsZeroCredentials
testB10MissingCredentialSplitCapabilitySendsZeroCredentials
testB10MissingAuthGrantCapabilitySendsZeroCredentials
testB10UnnegotiatedCredentialEventIsProtocolError
testB10InstanceChangeInvalidatesCredentialPromptAuthorization
```

同时验证 netd 和 cbridge，不增加 `PEER_PTY`、`PEER_PTY_CTRL` 的前置能力。

## 7. Golden

Go 子 agent 唯一写 JSON，Swift 负责读取及注册。

在 `mesh/conn/testdata/contract/p2-09/` 新增以下 14 份：

```text
ticket.pty.reauth.request.json

prompt.credentialRequired.password.target.json
prompt.credentialRequired.privateKey.hop.json
prompt.credentialRequired.passphrase.target.json
prompt.credentialRequired.certificate.hop.json
prompt.credentialRequired.externalCertificate.target.json

prompts.credentialRequired.password.request.json
prompts.credentialRequired.privateKey.request.json
prompts.credentialRequired.passphrase.request.json
prompts.credentialRequired.certificate.request.json
prompts.credentialRequired.externalCertificate.request.json
prompts.credentialRequired.cancel.request.json

error.upgradeRequired.credentialPrompt.json
error.policyDenied.credentialPrompt.json
```

`ticket.pty.reauth.request.json` 使用冻结修订的顶层 `configVersion`。不重复在 `pty` 内再发一份。

同步更新三份 hello golden、双方能力常量、所有硬编码 hello、WIRE §1.1、§2、§4、§12 及认证章节。

保留独立 `externalSign` 变体，普通提示不得混入 B.10 字段。

Go 含材料的回答 golden 执行严格解码与禁止序列化反向断言。其他合法结构执行语义 round-trip。

从合法样本生成非法变体：

```text
重复键
大小写变体
未知字段
错误枚举
缺少绑定
错误 hopId
错误 keyRef
错误材料
多项材料
取消携带材料
普通提示混入 B.10 字段
```

按 R1–R3 最终数量重新计算。禁止照抄旧派发稿的 139、104 等预计数量。

## 8. R11 最终安全验收

这是独立阻断项，不能由 direct PASS 替代。

### 8.1 结构白名单

新增：

```text
TestP209R4WireSchemaRejectsNestedObjectInTimeField
TestP209R4WireSchemaChecksCustomMarshalTypes
TestP209R4EveryHTTPRouteHasSuccessFailureAndSchemaCoverage
TestP209R4RealDeployKeyAndForwardSyncSuccessAreScanned
```

必须修复 `p2_09_schema_test.go` 对 `time.Time` 直接跳过检查的问题。

将 `ticket.expiresAt` 替换为带未知嵌套字段的对象时必须失败。

按 HTTP 方法、路由、成功/失败、适用响应类型建立清单，包括新 revoke 路由、helper 和升级流。

必须包含真实成功的 `/deploy-key`、`/forwards/sync`。不得以重复样本数量冒充路由覆盖率。

### 8.2 金丝雀

保留七类独立材料：

```text
目标密码
目标私钥
目标私钥口令
目标证书
外部密钥证书
第一跳密码
第二跳私钥
```

新增逐跳证书及五类证明角色：

```text
Instance
Offer
Handle
Owner
Attachment
```

Offer 成功后同值转为 Handle，按不同使用阶段验证。使用独立测试会话分别构造 Offer 和 Handle 的泄漏对照。

先证明材料实际到达认证入口，再扫描：

- HTTP 请求及响应。
- 成功与错误响应。
- SSE 实时流、pending snapshot、replay 和慢消费者。
- 日志、诊断、错误、格式化结果。
- 活 PTY、atomic.Pointer、pool、flight、lease、ForwardManager。
- OpenSSH master、helper、诊断处理器。
- Swift actor、长期 Task、Fake、Keychain 以外的配置及存档。

新增：

```text
TestP209R4AllCredentialAndProofCanariesReachExpectedBoundary
TestP209R4CanariesAcrossLiveSnapshotReplayAndSlowConsumer
TestP209R4LiveAtomicPoolForwardAndMasterHolders
TestP209R4ScannerDetectsEncodedAndNestedPositiveControls
TestP209R4KeygenAndAskpassOnlyReachAuthorizedResponse
testR4SwiftLiveActorTaskAndFakeLeakMatrix
testR4ProofsNeverPersistAcrossRestart
```

禁止：

- `nonExtCanaries` 等排除特定金丝雀的做法。
- 扫描前清空 `PromptText` 或修改已发布事件。
- 只在连接关闭后扫描。
- 只检查已被 Take 清空的原容器。
- 测试手工调用 `clearAuthAll()` 替代真实生命周期。
- 跳过 atomic、pool、ForwardManager 或自定义 wire 类型。
- 将畸形 JSON 当作通过。

正向对照必须检出原始字节、嵌套 JSON、Base64、证书二进制、私有字段和可变缓冲。

`keygen`、`askpass` 只允许在规定的合法响应中出现相应材料。

## 9. 删除总清单

对生产代码逐项检索，包含新增未跟踪文件。

```sh
rg -n \
  'ConnectionFingerprint|ConnectionHopFingerprints|sshReconnectIdentity|adoptedSessionIdentity|PoolOnly|adoptedPoolOnly|recoverySessionID|resolvedFP|followSessionRecovery|canFollowRecovery|canFollowInitialPrompt|coalescePrompted|hopIdentityChanged|issueTicketWithAdopted|maintenanceWithAdoption|adoptLiveSessionByID|adoptLiveSessionByServerID|liveConnectedSessionIdentityLocked|hopCredsMatchAdopted|masterFingerprint|openSSHForwardIdentity' \
  mesh/conn mesh/connsvc mesh/sshcore \
  -g '*.go' -g '!*_test.go'
```

```sh
rg -n \
  'backfillLegacyInlineKeyMetadata|unextractableInlineKeyMarker|sanitizeRetainedRequestMeta|targetSecrets|forwardStatusTarget' \
  App Packages/SSHMonKit/Sources mesh \
  -g '*.swift' -g '*.go' -g '!*_test.go'
```

另外人工追踪：

- `session_adopt.go` 已删除。
- `ConnectionRequest` 不再进入长期对象。
- `PooledClient.lastReq`、`LastRequest()` 旧路径不存在。
- `ForwardIdentity` 不再独立计算认证身份。
- 旧 `Target` 敏感字段及手工清空代码不存在。
- `externalSign` 不下发原始签名数据。
- `ExternalKeySpec.PublicKey` 不接受内嵌证书兼容分支。
- `activeSessionID` 不承担跨业务认证授权。
- iOS 绘制及目标构造不触发原始秘密读取。
- 不存在隐藏的第二套池键、认证协调器、恢复循环或按 ServerID 采用身份。

检索命中必须逐项解释。测试名称、合理的公钥指纹及原有 session 管理字段按用途区分。

## 10. 真实进程与平台专项

### 10.1 临时 sshd

新增：

```text
mesh/connsvc/p2_09_b10_sshd_test.go
TestP209B10RealSSHD
```

至少包含：

```text
InlinePEM
EncryptedPEM
UserCertificate
TwoHop
DetachedThenReattached
Cancel
ShellGeneration
OriginalIdentityRejectsReplacement
```

真实统计认证成功次数、shell 数量、PTY ID、generation、旧输入拒绝和临时文件清理。

使用独立 loopback 夹具，不修改系统 SSH 配置，不依赖用户真实凭据。

### 10.2 真实 OpenSSH master

重跑 R3 全部真实 master 专项。

验证：

- monitor 建立受管 master。
- 随后 PTY、SFTP、exec、test、deploy-key 和转发均不提交原始材料。
- socket 消失和置换零重新拨号。
- 无法证明身份的兼容认证不发布授权。
- 临时身份文件及认证诊断释放。
- 业务 stderr 完整。
- exec 限额正确。

### 10.3 macOS

实际链路：

```text
App 终端驱动
→ AirTTYTerminalAttachment
→ ConnectionClient
→ netd 控制 socket
→ connsvc
→ sshcore
→ 临时 sshd
```

验证保存私钥自动恢复、证书、书签不可访问、单项口令、用户取消、配置变化、无附着等待。

### 10.4 iOS

实际链路：

```text
MobileTerminalSessionController
→ AirTTYTerminalAttachment
→ AirTTYInProcessRuntime / cbridge
→ connsvc
→ sshcore
→ 临时 SSH 夹具
```

验证现有单跳、保存密钥恢复、Keychain 禁止交互、版本失效、真实进程重启及无错误交付。

模拟器专项、真机专项分别报告。Secure Enclave、硬件要求用户在场、设备锁定等实际条件无法执行时，记录未验证，不得将软件替身标成硬件实测。

### 10.5 用户体验验收

| 用户操作 | 预期 |
|---|---|
| monitor 在线后打开终端 | 无重复认证 |
| 同主机继续开终端、SFTP、转发 | 共享已授权传输 |
| 一次性密码已经消费 | 有效传输仍可借用 |
| LAN 与 Mesh 路由变化而传输仍存活 | 不重新认证 |
| 断线后可静默恢复原身份 | 自动恢复原 PTY |
| 密钥要求触摸或 OTP | 使用已有对应交互 |
| 修改主机、用户名、密钥、证书、跳板 | 新身份重新授权 |
| 不同主机记录指向相同地址 | 分别认证 |
| idle 超时关闭传输 | 需要重新建立认证 |
| 冷启动重新附着存活 PTY | 按原规则附着，无继承静默交付权 |
| 冷启动新开业务 | 取得新的有效授权 |
| netd 重启 | 旧授权失效 |
| 无法证明身份的 OpenSSH | 各业务独立认证 |

涉及现有提示交互的改动执行 Apple 设计五维自查，Critical、High 必须为 0。

## 11. 最终验收命令

### 11.1 Go

```sh
cd /Users/y/data/ios/sshmon-wt/p2-09/mesh

go test -count=1 -v \
  -run 'TestP209|TestAirTTYContractGoldens|TestWireTypesContainNoForbiddenCredentialFields' \
  ./conn/... ./connsvc/... ./sshcore/... ./proto/... ./netd/... ./mobile/...

go test -race -count=20 \
  -run 'TestP209B10(Concurrent|Detach|Owner|CrossSession|Cancel|PoolIdentity)|TestP209R1(Waiter|Revoke|Concurrent)|TestP209R3(Concurrent|ServiceClose)' \
  ./conn/... ./connsvc/... ./sshcore/...

go vet ./...
go test -count=1 ./...

go test -race -count=1 \
  ./conn/... ./connsvc/... ./sshcore/... ./netd/... ./mobile/...
```

### 11.2 真实 sshd 与 OpenSSH master

```sh
AIRTTY_B10_REQUIRE_REAL_SSHD=1 \
AIRTTY_P209_REQUIRE_REAL_SSHD=1 \
AIRTTY_P209_REQUIRE_REAL_MASTER=1 \
go test -count=1 -v -timeout 20m \
  -run '^TestP209B10RealSSHD$|^TestP209R1RealSSHDIdentityAndGrant$|^TestP209R3Real(OpenSSHMaster|SSHD)(Lifecycle|BusinessMatrix)$|^TestP209C1Item7RealOpenSSHControlMasterLifecycle$' \
  ./connsvc
```

上述环境变量为本轮测试夹具约定，实施时接入测试代码。不得影响生产行为。

必须核对测试列表和实际执行记录，不能让不存在的测试名因正则匹配零项而通过。

### 11.3 Swift

```sh
cd /Users/y/data/ios/sshmon-wt/p2-09

swift test --disable-sandbox \
  --package-path Packages/SSHMonKit \
  --scratch-path .build/p2-09-redo-spm \
  --filter 'P209|ConnectionCredentialSplit|ConnectionGoldenRoundTrip|ConnectionInvariant|ConnectionUnknownField|ConnectionControlNegotiation'

swift test --disable-sandbox \
  --package-path Packages/SSHMonKit \
  --scratch-path .build/p2-09-redo-spm

./scripts/build-ios.sh
```

### 11.4 iOS 与 App

```sh
bash App/Tests/Prototypes/run-ios-p209-r2.sh \
  "$SIMULATOR_UDID" \
  docs/refactor/phase-2-evidence/p2-09-r4-redo-ios-transaction

bash App/Tests/Prototypes/run-ios-b10-reauth.sh \
  "$SIMULATOR_UDID" \
  "$SSH_FIXTURE" \
  docs/refactor/phase-2-evidence/p2-09-r4-redo-ios-reauth
```

由主 agent 从实际可用模拟器及测试夹具取得参数，结果中保存完整命令。

macOS 实际 App 测试使用仓库现有 SSHMon scheme 与测试目标执行。

### 11.5 最终门禁

```sh
cd /Users/y/data/ios/sshmon-wt/p2-09

./scripts/check-unwired-hooks.sh
./scripts/test-all.sh --track direct
```

硬性要求：

- 最终源码对应的 `.build/test-all/<时间戳>-<pid>/summary.txt` 明确为 **PASS**。
- 不使用 `--only` 替代总验收。
- 不设置 `TEST_RUNNER_AIRTTY_NETD_KILL_FIXTURE_DIR`。
- 不复用 C1、R1、R2 或 R3 的历史 summary。
- 真实 SSH、master、iOS 事务、B.10 和泄漏专项必须独立通过。
- 总门禁运行期间禁止继续修改源码。

## 12. 交付及完成定义

```text
docs/refactor/phase-2-evidence/
  p2-09-r4-redo-baseline.log
  p2-09-r4-redo-red-go.log
  p2-09-r4-redo-red-swift.log
  p2-09-r4-redo-green-go.log
  p2-09-r4-redo-green-swift.log
  p2-09-r4-redo-golden.log
  p2-09-r4-redo-owner-race.log
  p2-09-r4-redo-replay.log
  p2-09-r4-redo-release.log
  p2-09-r4-redo-route-coverage.log
  p2-09-r4-redo-canary.log
  p2-09-r4-redo-live-holders.log
  p2-09-r4-redo-identity.log
  p2-09-r4-redo-reconnect.log
  p2-09-r4-redo-real-sshd.log
  p2-09-r4-redo-real-master.log
  p2-09-r4-redo-deletion.log
  p2-09-r4-redo-macos/
  p2-09-r4-redo-ios-transaction/
  p2-09-r4-redo-ios-reauth/
  p2-09-r4-redo-device/
  p2-09-r4-redo-gate-summary.txt
```

在原 `P2-09.result.md` 追加统一重做总交付章节，保留全部原始结果及历史退回记录。

必须包含：

```markdown
## 统一认证重做总交付

### 实施基线
### R1–R4 文件归属及修改清单
### 冻结契约落实位置
### 三轮审查阻断项关闭矩阵
### 设计第五节风险矩阵
### B.10 T1–T8
### Golden 实际注册及通过数量
### 真实 sshd 与 OpenSSH master
### macOS、iOS 和真机专项
### 凭据及证明泄漏扫描
### 旧符号和旧调用链删除
### 用户体验验收表
### 全量门禁及 summary
### 未完成项
### 质询
```

各项测试采用统一格式：

| 风险编号 | 测试名 | RED 原始证据 | 失败断言 | 实现位置 | GREEN 原始证据 | 结论 |
|---|---|---|---|---|---|---|

禁止只写“全部通过”。

**完成条件**：四卡功能闭合、三轮审查全部 P0/P1 有对应行为证据、旧路径删除、跨平台实际运行通过、最终 direct PASS。完成后交 Claude 审查，不自行标记 ✅。

---

# R1 + R2 合并为一次 agy 运行的调度指令

以下内容直接放在第一次派发的最前面，两张完整任务卡紧随其后。

## 主 agent 调度要求

本次运行同时执行 P2-09-R1 与 P2-09-R2，仅使用两个子 agent。

| 执行者 | 独占写入范围 |
|---|---|
| 子 agent A | R1 全部 Go、Go 测试、WIRE.md、JSON golden |
| 子 agent B | R2 全部 Swift、App、平台测试、Swift golden 注册表 |
| 主 agent | 两卡 progress、result、证据索引、跨端协调和总门禁 |

主 agent 和两个子 agent 全部只用 Gemini 4 Neon (XHigh)。禁止切换模型。不要 monitor。

### 一、启动前核验

```sh
cd /Users/y/data/ios/sshmon-wt/p2-09

git rev-parse HEAD
git status --short
git diff --stat

shasum -a 256 \
  docs/refactor/phase-2-evidence/p2-09-c1-baseline.patch
```

记录 HEAD、已有未提交文件、未跟踪文件和补丁散列。

禁止通过读取 `.git` 文件取得这些信息。

### 二、零重叠核验

| 文件集合 | R1 | R2 |
|---|---|---|
| `mesh/**` | 写 | 禁止写 |
| `mesh/conn/WIRE.md` | 写 | 只读 |
| `mesh/conn/testdata/contract/**` | 写 | 只读 |
| `Packages/SSHMonKit/**` | 禁止写 | 写 |
| `App/**` | 禁止写 | 写 |
| R1 progress/result | 主 agent | 禁止写 |
| R2 progress/result | 禁止写 | 主 agent |
| R1 证据 | 独立前缀 | 禁止写 |
| R2 证据 | 禁止写 | 独立前缀 |

本次已按基准补丁中的路径核验，Go 与 Swift/App 两组文件交集为零。运行时仍须对实际新增文件和拟修改清单再次取交集。

不得让两名子 agent 同时维护公共结果文件。

### 三、主 agent 先明确跨端约定

冻结输入对齐表：

| 项目 | 统一语义 |
|---|---|
| 新认证 | Instance + Offer + configVersion |
| 借用 | Instance + Handle + configVersion |
| Handle 与 credentials | 互斥 |
| configVersion | 顶层随机 UUID，同快照跨业务共享 |
| 授权激活 | SSH 实际认证成功后 |
| 授权撤销 | `/v1/conn/auth/revoke` |
| 未激活 Offer | 无权限 |
| 证明持久化 | 禁止 |
| 身份计算 | Go 唯一负责 |
| 平台责任 | 不可变配置快照与授权协调 |
| OpenSSH | 可证明的复用，不能证明的独立认证 |
| 纯 resume | 不换身份、不换版本、不取材 |
| B.10 | R4 接通，R1/R2 保留相应扩展边界 |

主 agent 检查两边实现依据一致，不在本次调度重新设计契约。

### 四、执行及门禁顺序

**第一步，保留基线。**

主 agent 记录现有修改和历史通过结果。旧 PASS 仅供对照。

**第二步，双方独立 RED。**

Go 优先验证：

```text
原生 agent 拒签仍发备用密码
无问题 keyboard-interactive 取消旁路
空 sessionId 跟随身份 B
不同 ServerID 复用
候选授权提前生效
```

Swift 优先验证：

```text
活 sessionId 与转发凭据冲突
快速连接授权复用
同 UUID 旧终端取到新材料
配置和 Keychain 中断错配
绘制时 PEM 懒回填
```

两边分别保存原始行为失败日志。

**第三步，独立实施。**

Go 子 agent 完成身份、attempt、grant、池和 wire。

Swift 子 agent 完成授权协调、绑定、平台事务和调用方迁移。

双方只通过主 agent 交接契约语义和已完成 golden 清单。

**第四步，交接 golden。**

Go 完成 JSON 后停止修改该批样本，交给 Swift 更新注册表及 round-trip 测试。

若发现契约歧义，由主 agent 写质询。禁止两边分别发明不同解释。

**第五步，独立快速测试。**

Go：

```sh
cd /Users/y/data/ios/sshmon-wt/p2-09/mesh

go test -count=1 -v \
  -run 'TestP209R1|TestAirTTYContractGoldens' \
  ./conn/... ./connsvc/... ./sshcore/... ./proto/...
```

Swift：

```sh
cd /Users/y/data/ios/sshmon-wt/p2-09

swift test --disable-sandbox \
  --package-path Packages/SSHMonKit \
  --scratch-path .build/p2-09-r2-spm \
  --filter 'P209R2|ConnectionGoldenRoundTrip|ConnectionControlNegotiation'
```

**第六步，主 agent 整合。**

确认双方停止修改共享验收输入，核验：

- 实际文件交集为零。
- Go 和 Swift 请求格式一致。
- 新认证、借用、拒绝、撤销、能力缺失五类场景端到端成立。
- 旧测试中依赖身份采用的断言已迁移。
- 任何未通过项均有明确归属。

**第七步，按顺序执行总门禁。**

```sh
cd /Users/y/data/ios/sshmon-wt/p2-09/mesh

go vet ./...
go test -count=1 ./...

go test -race -count=1 \
  ./conn/... ./connsvc/... ./sshcore/... ./netd/... ./mobile/...

cd ..

swift test --disable-sandbox \
  --package-path Packages/SSHMonKit \
  --scratch-path .build/p2-09-redo-spm

./scripts/build-ios.sh

./scripts/check-unwired-hooks.sh

./scripts/test-all.sh --track direct
```

总门禁只由主 agent 运行一次，两张卡引用同一份实际 summary。

R1、R2 本身的缺陷不得转嫁给 R3。确实依赖尚未迁移业务的失败，逐项列出测试名、具体依赖、后续负责卡和安全失败行为，不得伪报通过。

**第八步，交付。**

分别完成 R1、R2 的 progress 和 result，写明每名子 agent 修改文件、测试结果、停止位置和未完成项。

只在 R1 核心安全条件通过后放行 R3。R4 完成前禁止宣告整个 P2-09 验收通过。

---

## 三轮审查覆盖索引

为便于 Claude 审查，四张卡最终按下表交叉核验。表中“原 R”指此前返工编号。

| 历史阻断 | 负责卡 | 核验重点 |
|---|---|---|
| 初审 S1、原 R1 | R1、R2、R4 | 结构化签名、强制验签、不可变 SSE |
| 初审 S2、原 R2 | R2、R4 | 旧终端绑定、改址、迟到确认、持久化事务 |
| 初审 S3、S6、S7、原 R3 | R1–R4 | 活连接、回调、Task、Fake、维护与全部释放点 |
| 初审 S4、S5、原 R4 | R3、R4 | 诊断边界、临时文件、服务关闭 |
| 初审 S8、原 R5 | R1、R2、R4 | 能力、发送门禁、ticket 取消回收 |
| 初审 B1、原 R6 | R1、R3、R4 | 完整身份、并发等待者、逐跳恢复 |
| 初审 B2–B4、原 R7 | R1、R2、R4 | 认证终止、快速连接、附着态恢复 |
| 初审 B5、原 R8 | R3 | 后台转发停止重试 |
| 初审 B6、原 R9 | R1–R3 | 显式身份、FIDO2、旧 PEM 和证书 |
| 原 R10 | R1–R4 | 删除旧输入、旧身份和超期材料 |
| 原 R11 | R4 | 递归白名单、真实路由、活对象与金丝雀 |
| 原 R12 | R1、R3、R4 | cwd、golden 与完整交付 |
| C1 P0-1 | R1、R3 | monitor → 新 PTY 精确复用 |
| C1 P0-2 | R1、R3、R4 | B 附着 A 不取得 A 授权 |
| C1 P0-3 | R1、R3 | 后台转发不跟随 B |
| C1 P0-4 | R1、R4 | 原生 agent 拒签及超时不可逆终止 |
| C1 P0-5 | R2 | Keychain 与配置共同提交点 |
| C1 P1-1 | R2、R3 | 已保存主机转发操作 ID 冲突 |
| C1 P1-2 | R3 | OpenSSH 无材料复用 |
| C1 P1-3 | R3 | monitor 借用后的正常重连 |
| C1 P1-4 | R3 | stderr 泄漏、输出损坏及累计限额 |
| C1 P1-5 | R3 | 非空损坏私钥停止重试 |
| C1 P1-6 | R3 | 旧加密 PEM 无法核验时拒绝 |
| C1 P1-7 | R2 | iOS 绘制零取材及旧密钥迁移 |

**本次交付说明**：以上是四张实施卡全文及合并调度说明。我已只读核对主工作区冻结契约、原设计、三轮审查、旧 B.10 派发稿、C1 基准补丁和当前 worktree 相关实现。未修改任何文件，未执行会产生构建或测试文件的命令。卡片中的新增测试名、专项入口和证据文件均为派发要求，尚未实施。