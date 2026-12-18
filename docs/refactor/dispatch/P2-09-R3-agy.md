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

