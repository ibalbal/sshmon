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