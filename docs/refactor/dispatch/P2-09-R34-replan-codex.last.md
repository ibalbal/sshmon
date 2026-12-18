# P2-09 R3 / R4 对照结论

**建议取消原 R3、R4 派发稿，合并为一张 v2 收尾卡。** 统一认证、连接复用、恢复、协议迁移的大部分工作已在 R1+R2 完成。剩余重点是 OpenSSH 安全边界、输出无损、平台静默读取及专项验收。

依据主仓库冻结契约 v2 和 `f635043f` worktree 现状，只读 `rg -n` 核对，未运行 git、测试或修改文件。下表按实际语义判定，已有部分覆盖但尚缺关键验收的项目归入「仍需做」。

## 一、R3 对照

| 条目 | 判定 | 依据或剩余工作 |
|---|---|---|
| §5.1 全业务统一授权 | 已完成 | `connsvc/business.go:126`，`TestP209RealSSHDIdentity`，`TestP209R1CWDContract`。PTY、monitor、SFTP、exec、维护和转发统一业务所有者。 |
| §5.1 grant 借用、独立授权 ID | 不再适用 | v2 改用 ConnKey、BusinessOwner、作用域代次。 |
| §5.2 后台转发 | 仍需做 | **Go·中**。已有 `TestP209ForwardMissingKeyLock`、`TestPullMonitorAndForwardWaitForProvider`。补损坏非空密钥、证书有效期及身份错配、禁止交互回调矩阵。 |
| §5.2 仅 sync 解锁 | 不再适用 | 缺 provider 时按 v2 等待其回归并恢复一次，不能一律锁死至 sync。 |
| §5.3 受管 master | 仍需做 | **Go·大**。已有独立 socket、代次和密码方法证明。`openssh/master.go:341` 仍缺 socket 属主核验，补置换至 mux 启动竞争、不可证明身份隔离。 |
| §5.3 发布、借用 grant | 不再适用 | master 归 netd 作用域管理。保留身份及禁止意外重拨要求。 |
| §5.4 PEM、helper、临时文件 | 仍需做 | **Go·中**。`http_internal.go:118–125` 已定位 PEM 读取、解析失败仍返回 nil。补失败拒绝、证书及取消矩阵。清理重试已有 `TestP209R1S5TempIdentityCleanupRetriesAfterRemoveError`。 |
| §5.5 诊断与 stderr | 仍需做 | **Go·大**。认证诊断已固定遮蔽，见 `TestUndeclaredAuthDiagnosticNotForwarded`。`stderr_stream.go:45–49` 业务流仍会驱逐旧字节，需无损背压、迟到输出及释放验证。 |
| §5.6 exec 输出 | 仍需做 | **Go·中**。`stream_exec.go:103–109` 越界整块丢弃，须保留合法前缀，验证双流共享 256 KiB、唯一终态及慢消费。 |
| §6.1 业务及转发测试 | 仍需做 | **Go·中**。已有真实三业务复用、身份隔离和恢复测试，补上述转发矩阵、维护释放、exec 不重放。 |
| §6.2 OpenSSH 测试 | 仍需做 | **Go·中**。已有 `TestP209C1Item7RealOpenSSHControlMasterLifecycle`、`TestOpenSSHJumpPasswordMethodProof`。补全业务矩阵及 socket、PEM 专项。 |
| §6.3 stderr、exec 测试 | 仍需做 | **Go·中**。补边界、并发、二进制、随机分块、取消及释放。固定遮蔽路径无需另造可恢复秘密的匹配器。 |
| §8 真实进程及门禁 | 仍需做 | **Go·中**。D3b:14–20 已通过真实 sshd、race、selftest。原四个 R3 强制入口未见，补等价专项并禁止 SKIP。 |

## 二、R4 对照

| 条目 | 判定 | 依据或剩余工作 |
|---|---|---|
| §5.1 能力及恢复状态机 | 已完成 | `TestP209ProviderCapabilityGate`、`TestPullAttachedPTYWaitsForProvider`、`TestSSHCoreAckShellGenerationBlocksStaleInputUntilAck`。 |
| §5.2 原身份、版本 | 已完成 | `TestScopeMixedRecovery`、`TestP209RealSSHDIdentity`。使用 AuthIdentity 和稳定 credentialRevision。 |
| §5.2 Owner、Attachment 证明 | 不再适用 | v2 以定向 provider、活动业务及实例绑定替代。 |
| §5.3 credentialRequired wire | 不再适用 | 改为 `prompt.kind=credential`，替代实现见 `TestP209ProviderOnlyWire`。 |
| §5.4 回答及一次性材料 | 已完成 | v2 等价实现 `wire_prompt.go:135–163`、`TestProviderMaterialFields`、`TestProviderDisconnect`。旧 PTY 证明容器删除。 |
| §5.5 平台静默读取 | 仍需做 | **Swift·中**。macOS Keychain 已禁止交互，但 `CredentialsStore+SSHKeyVault.swift:227–260` 书签缺静默及 stale 严格拒绝。`MobileKeychainStore.swift:63–71` 缺禁止交互 LAContext。 |
| §5.6 SSE 补发、去重 | 已完成 | v2 定向投递见 `TestPromptBrokerDirectedReplay`、`AirTTYProviderEvents.swift:237,291,335`。 |
| §5.6 Through、旧附着闸门 | 不再适用 | 私有提示不进入公共历史，取消旧补发游标及证明等待机制。 |
| T1 材料与 PTY 恢复 | 仍需做 | **Go＋Swift·中**。已有 `TestPullEncryptedKey`、`TestPullTransitCertificate`，补目标加两跳、外部证书、原 PTY 换代联合验证。 |
| T2 精确池及 agent 命中 | 仍需做 | **Go＋Swift·小**。池命中已覆盖，补精确 agent 命中零平台读取计数。 |
| T3 分离及重附着 | 已完成 | `TestP209PasswordAReconnectScenario`、`testRecoveryWhileAttachedAndAfterProviderReconnect`、`testColdResumeRegistersOnlyForLaterRecovery`。 |
| T4 并发及补发 | 仍需做 | **Go＋Swift·中**。已有 `TestSSEProviderIsolation`，补双真实连接、重复应答竞争及 POST 响应丢失不重交。旧证明选举不适用。 |
| T5 配置与归属 | 已完成 | `testResolvedTransitStillRequiresRecordAtExactIndexAndRevision`、`testWrongEndpointKindAndRevisionFailBeforeRead`，D5b、fix2 退役乱序证据。 |
| T6 终止及 MFA | 已完成 | `TestP209R1NativeAgentRefusalStopsPasswordFallback`、`TestP209R1B3IndependentOTPPreservedAfterPubkey`、`TestScopeLastRecoveryLeaves`。 |
| T7 释放及活对象 | 仍需做 | **Go＋Swift·中**。已有 `TestPullHandshakeMaterialUnreachable`，补回答排队、迟到、撤销窗口及 Swift 长期对象扫描。 |
| T8 新旧端协商 | 已完成 | `TestRuntimeControlProtocol`、`testMissingProviderStopsBeforeSubscription`、`TestPullPeerZeroMaterial`。旧 grant 能力断言删除。 |

### R11、删除及平台专项

| 条目 | 判定 | 依据或剩余工作 |
|---|---|---|
| §8.1 结构白名单 | 仍需做 | **Go·中**。`p2_09_schema_test.go:85–89` 仍直接跳过非字符串时间值。补嵌套对象负例、自定义编码、逐路由成败及真实 deploy-key、forward sync 成功扫描。 |
| §8.2 金丝雀 | 仍需做 | **Go＋Swift·中**。`p2_09_canary_test.go:381,424,447` 已有七类、活对象、正向对照及 askpass。补逐跳证书、定向 provider、慢消费者、master 和 Swift actor/Task。五类旧授权证明扫描不再适用，保留 Instance 隐私检查。 |
| §9 旧授权及采用链 | 已完成 | D3b:7–8。`session_adopt.go`、lastReq、旧授权协议及清空辅助符号未见生产命中。`external_signer.go:265–266` 拒绝内嵌证书，`prompt_json.go:22` 结构化签名。 |
| §9 剩余命中 | 仍需做 | **Go·小**。`master_identity.go:27–36`、`remote_process_maintenance.go:97` 仍有 masterFingerprint、ForwardIdentity、openSSHForwardIdentity，实际委托公开声明键。核实并统一命名。`business.go:126` 保留无秘密 ConnectionRequest，按 v2 记录用途。 |
| §10.1 临时 sshd | 仍需做 | **Go·中**。D3b 已验证三业务、身份恢复、换配置、零重拨。补加密 PEM、证书、两跳、取消及旧代次输入组合。 |
| §10.2 真实 master | 仍需做 | **Go·中**。与 R3 §6.2、§8 合并一次验收。 |
| §10.3 macOS | 仍需做 | **Swift·中＋真机**。已有真实 netd 并发认证测试，补完整终端恢复、书签拒绝及硬件签名。 |
| §10.4 iOS | 仍需做 | **Swift·中＋真机**。D5b:17 已通过模拟器真实 cbridge 三进程 SFTP，补终端恢复、锁屏、受保护数据及真机重启。 |
| §10.5 用户体验 | 仍需做 | **Go＋Swift·中**。汇总复用、路由变化、idle、冷启动、重启及不可证明身份场景，补缺失的端到端证据。 |

## 三、建议合并卡：P2-09-R34 · v2 安全与产品验收收尾

| 项目 | 建议 |
|---|---|
| 目标 | 保持 v2 契约冻结，闭合 OpenSSH、输出无损、静默读取、R11 和跨平台验收。预计整体 **大**，以测试和边界修复为主。 |
| Go A | `mesh/connsvc/openssh/**`、`http_internal.go`、`stream_exec.go`、master 及 helper 专项。 |
| Go B | `mesh/sshcore/portforward*`、`connsvc/p2_09_*test.go`、provider 恢复及 R11，真实 sshd 夹具。 |
| Swift | `Packages/SSHMonKit` 凭据与 provider 测试、`App` macOS/iOS 凭据读取、终端恢复及 `App/Tests/Prototypes`。 |
| 验收 | mesh 下 `go vet ./...`、`go test -race -count=1 ./...`，强制真实 sshd/master 专项，关键竞争 `-race -count=20`。根目录 `scripts/e2e/selftest.sh`、`swift test --disable-sandbox --package-path Packages/SSHMonKit`、iOS pull bridge、`./scripts/check-unwired-hooks.sh`、`./scripts/test-all.sh --track direct` 及 `--track mas`。 |
| 交付 | 按 v2 语义记录覆盖矩阵、删除检索、真实认证次数及双轨 summary。无需恢复旧测试协议或旧授权模型。 |

**现有门禁基线已核实**，以下两份 `summary.txt:10` 均为 PASS：

- direct：`.build/test-all/20261217-223825-25882/summary.txt`
- mas：`.build/test-all/20261217-224454-39721/summary.txt`

| 实测条件 | 是否必须真机 |
|---|---|
| 硬件 Secure Enclave、用户在场、实际触摸认证 | 是 |
| iOS 锁屏、受保护数据、Face ID/Touch ID、设备进程重启 | 是 |
| 真实 OpenSSH ProxyJump 别名、ssh_config 地址解析 | 需真实 OpenSSH 环境，可在 Mac 本机隔离夹具完成，无需生产服务器 |
| sshd、多跳、证书、master 竞争、R11、模拟器 cbridge | 可自动化，无需等待真机 |

**建议先关闭自动化部分，真机证据单列。** 当前最值得优先处理的是 PEM 验证失败放行、stderr 驱逐、exec 越界丢数据及 R11 时间字段漏检这四个已定位的实现缺口。