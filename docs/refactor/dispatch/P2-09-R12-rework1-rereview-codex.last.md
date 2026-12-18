# REJECT — 不可进入 R3/R4

返工 1 已解决部分核心问题，尤其是传输代次绑定、认证初始化竞态、业务会话参数隔离、SFTP 就绪等待和真实入口并发验收。但撤权原子性、恢复授权生命周期、认证因子证明、凭据隔离和 iOS 清单可信性仍存在阻断缺陷。

按首次审查的 16 个检查项统计，**7 项已闭合，9 项未闭合**。另发现本轮实现中的新增阻断问题。

已核实以下两次全量门禁均为无标记 **PASS**。

| 轨道 | 验收记录 |
|---|---|
| direct | `.build/test-all/20261216-144436-22888/summary.txt` |
| mas | `.build/test-all/20261216-145058-36484/summary.txt` |

本次为只读复审，未修改文件、未重新运行测试。结论依据当前源码、首次审查、冻结接口 B.21 和已有验收证据。由于没有独立的返工前快照，以下“新增”指本轮实现中首次识别的缺陷，无法逐行证明其引入时间。

下文 Go 文件以 `mesh/` 为根目录，Swift 文件在无歧义时省略目录。

---

# 一、首次审查逐项复核

## P0 级

| 编号 | 结论 | 复核结果及触发场景 |
|---|---|---|
| **P0-1** | **已闭合** | `connsvc/auth_grant.go:426–469`、`sshcore/pool_ops.go:99–143`、`pool_lease.go:77–99`。Grant 已绑定实际 TransportChain，借用按代次取引用并在探活后复核。双实例同身份分别建立 T1、T2，不能交叉借用。专项见 `connsvc/p2_09_rw1_cp4_test.go:102–157`。 |
| **P0-2** | **未闭合** | `connsvc/tickets.go:50–112`、`auth_grant.go:162–180,446–447`、`sshcore/pool_lease.go:202–243`。未消费 ticket 没有随撤权主动取消。channel 创建只有调用前检查，撤权期间迟到的 SSH Session 仍可能启动业务。跳板转运及恢复另有缺口，详见下文。 |
| **P0-3** | **未闭合** | `sshcore/auth_candidate.go:149–165,250–263,307–309` 已封住显式证书降级。`auth_kbd.go:113–156,173–193`、`auth_prompt_helpers.go:87–122` 仍将无法可靠分类的单问题当作 OTP。例如固定 PIN，或 instruction 含 MFA、问题为 Password 的挑战，可以产生不含密码标记且被认为可证明的身份。 |
| **P0-4** | **未闭合** | `FleetConfigurationManifest.swift:61–86`、`FleetCredentialVault.swift:178–222,320–349`、`FleetConfigurationStore.swift:29–39`。损坏 JSON、不可读、scope 不符和首次初始化保护已完成。但可解码清单仍可保留指向 J 的服务器，同时缺少 J 记录和材料描述，取得可信状态后 GC 删除 J 的剩余修订。 |
| **P0-5** | **未闭合** | `AirTTYHTTPClient.swift:46–55`、`ConnectionTransport.swift:94–100,116–128`、`ConnectionClient.swift:130–135,221–228`、`AirTTYAuthGrant.swift:268–285`。写入检查与实际异步 socket 写入之间仍有窗口。PTY 在激活后、异步 adopt 前退役，也可能继续交付成功。 |
| **P0-6** | **未闭合** | `AirTTYCredentialBinding+Snapshots.swift:86–141` 已收紧 HOST_SSH 和完整父链校验，iOS 旧编辑器保护也已接入。但 macOS 手动跳板先写新目标密码、后发布配置，期间旧目标可以取得新材料。见 `SSHJumpChannelEditorSheet.swift:235–246`、`AppModel+Identities.swift:235–267`、`AppModel+ServerManagement.swift:392–419`。 |

## P1 级

| 编号 | 结论 | 复核结果及触发场景 |
|---|---|---|
| **P1-1** | **未闭合** | `sshcore/auth_identity_decl.go:35–83,222–250`、`connsvc/auth_grant.go:239–257` 已统一声明构造。剩余缺陷在 `conn/request_builder.go:60–79,221–233`、`sshcore/pool_transit.go:89–125`。跳板声明证书 C，本次提供同 keyRef 的外部证书 C′，转运复用没有比较实际外部证书，可能直接沿用 C。 |
| **P1-2** | **已闭合** | `sshcore/auth_attempt.go:49–58`、`auth_session.go:202–229,329–356`。取消处理器在锁内完成发布，signer 元数据访问与撤销具备同步保护。已取消父 context 和并发清理的原始竞态已处理。 |
| **P1-3** | **已闭合** | `connsvc/auth_control.go:213–217,259–264`、`sshcore/pool_lease.go:89`。借用租约采用本次请求的 sessionMeta。monitor 后开 PTY、tmux A 后开 B、locale 改变均不继承首个业务参数。 |
| **P1-4** | **已闭合** | `AirTTYClientSFTP.swift:3–21,67–103`、`AirTTYSFTPWaiter.swift:60–85`、`ConnectionEventStore.swift:449–498`。句柄已移除长期材料持有，消费 ticket 前登记等待，101 后必须取得业务就绪及必要授权结果。终态先到、快照确认消失、epoch 变化均不交付、不重放。 |
| **P1-5** | **未闭合** | `ConnectionController.swift:65–104`、`AirTTYConnectionCredentials.swift:295–300`。macOS `usesSSHConfig` 路径仍可丢弃手输密码并使用 Bound 来源。另有显式密码策略绕过、iOS 覆盖声明冲突和维护操作取消后重新提示，详见下文。 |
| **P1-6** | **已闭合** | `connsvc/http_plan_ticket.go:47–85`、`auth_control.go:107–135`、`ConnectionClient+Authorization.swift:81–92`。无证明探测、409 转换、携材料 Offer 卸载及合法 Handle 卸载的矩阵已经实现。peer 不取得原始材料。 |
| **P1-7** | **未闭合** | `FleetCredentialVault.swift:357–411` 已处理编辑读取失败和迁移事务。但 `FleetCredentialVault+Material.swift:54–62` 对缺少公钥属性的旧 PEM 返回有私钥、无公钥。`FleetStore+Targets.swift:148,187–199,228–236` 在迁移前拒绝目标，`FleetCredentialEditor.swift:53–80` 同样拒绝编辑，形成无法连接和原地重新导入的闭环。 |
| **P1-8** | **未闭合** | 平台主动写入、生成、导入和 SE 替换已明显改善。外部同路径证书 C1→C2 在 `AirTTYConnectionCredentials.swift:44–48,84–90,129–140` 被重新解析后，`AirTTYCredentialBinding.swift:72–82` 可以登记新快照，但旧快照未必退役。`AirTTYCredentialBinding+Snapshots.swift:21–41,123–141` 仍可认可 C1 的旧授权。 |
| **P1-9** | **已闭合** | `connsvc/p2_09_rw1_cp4_test.go:29,69,102`、`p2_09_rw1_cp4_sshd_test.go:110–189` 已补专项。`p2_09_r1_redo_grant_more_test.go:185–194` 已修正失去传输仍签票的预期。真实 sshd 证据 `docs/refactor/phase-2-evidence/p2-09-r1-redo-real-sshd.log:1–8` 无跳过。 |

## C.1　已闭合

证据位置：

- `App/Tests/SSHMonAppTests/AirTTYNetdKillTests.swift:175,204–338,340–418`
- `P209Rework1MacCallerTests.swift:33–60`
- `docs/refactor/phase-2-evidence/p2-09-r12-rw1-R2W-cp4-c1.log:16–28`

真实生产入口并发场景已经覆盖三个实际需要 SSH 的业务。

| 检查项 | 结果 |
|---|---:|
| 授权入口 | 3 |
| Leader | 1 |
| 等待者 | 2 |
| 材料读取 | 1 |
| 新认证 ticket | 1 |
| 成功认证 | 1 |
| Handle 借用 | 2 |
| 后续额外读取、认证 | 0 |

QuickConnect 重启后重新询问一次、已保存来源 epoch 变化后重新读取、同轮取消和后台等待授权均有对应证据。

C.1 指定场景通过。下述其他取消窗口仍需独立修复。

---

# 二、本轮必须修复的 P0 / P1

## P0-A　撤权未覆盖 ticket、迟到 channel 和跳板转运

**违反 K5-2、K8-3。关联 P0-2。**

### 1. 未消费 ticket

`connsvc/http_plan_ticket.go:65–85`、`tickets.go:50–112`、`http_stream.go:44–49,74,123–124`。

Offer 签票后执行 revoke，ticket 与一次性凭据容器仍然存在。SSHCore 在后续 `auth_control.go:234–241` 可以拒绝认证，但 ticket 本身仍可能被消费并进入升级流程。

OpenSSH 路径更严重。`auth_control.go:132–135,156–162` 已将 Offer 置为 Void，`stream_pty_openssh.go:47–69` 仍可取得凭据并启动 SSH。

R3 承担受管 OpenSSH master 的激活工作。本轮 K5 已明确要求取消未消费 ticket。

### 2. SSH channel 迟到成功

`sshcore/pool_lease.go:202–243` 的 `NewSession`、`Dial`、`Listen` 等只有调用前授权检查。

可构造以下顺序。

1. 授权检查通过，服务端延迟响应 channel open。
2. 客户端撤权，收到 204。
3. SSH channel 返回成功。
4. `connsvc/remote_process_ssh.go:25–42,79–89` 继续启动 shell 或 SFTP。
5. `stream_exec.go:38–50,84–89` 继续发布结果及发送命令。

`auth_publication.go:58–82` 只检查自身发布状态，不能阻止已被撤销的 Grant 发布迟到结果。

现有 `RevokeAfterLeaseBeforeChannel` 覆盖调用前撤权，缺少调用已进入但尚未返回的窗口。

### 3. 跳板借用

`sshcore/pool_transit.go:29–56` 在授权锁内选定跳板代次，随后返回没有绑定原转运授权的 PooledClient。探活期间撤销唯一授权该前缀的 H1，另一个 Pending 请求仍可能在 `pool_dial.go:218–225` 打开新隧道。

必须将跳板转运权限延续至实际拨号和提交，并对迟到成功关闭资源。

## P0-B　恢复提交没有核验仍有效的业务恢复权

**违反 K8-5、K8-6。**

`connsvc/auth_recovery.go:50–60,140–167,215–251`。

`rr.end()` 标记业务恢复权结束并递减计数。`commitRecovery()` 校验 `f.participants`，却没有校验参与者对应的恢复权是否仍然有效。

最后一个业务已经结束、等待 goroutine 尚未执行 `leaveFlight()` 时，`participants` 仍可大于零，恢复提交仍能执行 `Publish()` 并将授权恢复为 Active。

现有 `p2_09_rw1_cp3_recovery_test.go:309–313` 在 `rr.end()` 后额外调用普通 Borrow，使 `replacementAllowed` 生效，掩盖了单独结束业务的窗口。

必须增加只执行 `rr.end()`、不触发额外 Borrow 的提交屏障测试。

## P0-C　认证调度器仍可长期保留原始密码和私钥

**违反原始材料生命周期要求及 K7、K9 对应的释放约束。**

关键引用链：

- `sshcore/auth.go:43,54–59`，`candidateBuilder` 持有一份包含原始材料的 `authSpec`。
- `auth_kbd.go:18–37,102–146`，候选回调捕获 builder。
- `auth_candidate.go:210–220,268–274`，`close()` 清理 queue、current、newKbd，仍保留 sent 和 accepted 候选及其回调。
- `pool_handshake.go:127,143–156`，SSH ClientConfig 通过 `AuthCallback` 捕获 scheduler。

当前 x/crypto v0.55.0 的握手 transport 保留配置引用。即使 `auth_session.go:335–343` 清除了 endpointAuth 内的材料，builder 中独立复制的材料仍有可达引用链。

这是对象生命周期问题。现有检查候选队列为空的测试不能证明凭据已经释放。

必须在归属计算完成后解除所有候选回调及材料引用，并补充覆盖已发送、已拒绝、已接受候选的释放测试。

## P0-D　显式密码策略及因子身份仍可绕过

**违反 K1-5、K7-3、K7-5。关联 P0-3、P1-5。**

`sshcore/auth.go:149–153`、`auth_candidate.go:250–264,299–336`。

`authMethod=password` 当前限制了候选类型，但握手成功时只强制检查证书策略，缺少对应的密码接受检查。

现有测试直接固定了两个不符合冻结语义的成功结果：

- `p2_09_rw1_outcome_test.go:140–158`，指定密码，服务端零问题挑战成功，没有使用密码仍建立连接。
- 同文件 `160–183`，明确提供的错误密码被拒绝，随后改用提示取得的另一个密码，最终连接成功。

另外，`auth_candidate.go:327–335` 按密码 HMAC 去重统计候选。两次不同候选提交相同文本时，可能被归为一个候选，产生不可靠的 `passwordAccepted=true`。

必须分别落实显式覆盖密码的实际接受要求、候选级归属、混合挑战的一次性门控及不可证明状态。

## P0-E　macOS 手动跳板可能把 B 的密码用于 A

**违反 K9-6、K9-9。关联 P0-6。**

同 UUID 跳板从 A 修改为 B：

1. `SSHJumpChannelEditorSheet.swift:235–246` 先保存手动凭据。
2. `AppModel+Identities.swift:235–267` 按原 `.jump(id)` 删除旧材料并写入 B 的密码。
3. `SSHMaterialStorage.swift:47`、`AirTTYCredentialBinding.swift:444–451` 推进修订，此时注册表仍描述 A。
4. `AppModel+ServerManagement.swift:392–419` 后续异步等待旧业务关闭，再发布 B。
5. 此期间重新以 A 创建来源，`AirTTYConnectionCredentials.swift:253–258,376–382` 可以读取 B 的材料。

这个窗口已经影响运行时授权隔离，不能整体推迟到 R4 的持久化事务。

## P0-F　iOS 可信清单判定不足

**违反返工卡检查点 1 的零删除要求。关联 P0-4。**

除前述悬空跳板外，还有一个独立窗口。

`FleetCredentialVault.swift:284–291` 只核验本次新写入的字段。启动加载已有清单时，清单描述的修订可能已经缺少实际 Keychain 字段，仍然取得可信状态。随后 `320–349` 的 GC 可以删除旧的完整修订。

必须保证引用不完整、修订缺失时禁止回收。这里不要求自动使用旧密码回退连接。

同文件 `219–222` 与 `FleetConfigurationStore.swift:29–33` 还存在读取最新版本和发布之间的并发窗口。另一写入者可以在两者之间提交新版本，导致旧版本先被发布。后续 GC 的版本复核无法撤销此前发布的旧状态。

---

## P1-A　维护操作的 Go / Swift wire 语义不一致

**违反 K4、K9-7、K10。**

Go 端：

- `connsvc/http_util.go:225–235`
- `maintenance.go:48–57,315,359`
- `maintenance_forwards.go:206`
- `maintenance_authentication_test.go:144–165,233–239`

交互式 test、deploy-key 或 forwards/sync 在认证失败、用户取消时，可以返回 HTTP 200 且没有 `authOutcome`。现有 Go 测试明确要求该行为。

Swift 端：

- `ConnectionClient.swift:278,396,424`
- `AirTTYAuthGrant.swift:139–185,292–298`

携 Offer 的响应缺少结果会进入协议错误。此时 `discard` 已经以 `endingRound=false` 唤醒等待者，外层再处理取消也不能纠正已完成的处置。

**结果是用户取消可能变成协议错误，同轮等待者可能再次发起认证。**

应统一认证未完成时的结构化失败响应。认证已成功、后续业务失败的情况仍须独立表达授权结果和业务结果。

## P1-B　维护操作发布点过早

`connsvc/http_util.go:175–179`、`maintenance.go:54–57`、`auth_publication.go:71–82`。

JSON Encode 成功可能仅表示写入了 HTTP 缓冲区。客户端在实际刷新前断开，授权发布对象已经标记完成，无法在后续写出失败时撤销这次新授权。

`p2_09_rw1_cp3_publication_test.go:82–100` 只覆盖直接 Write 返回错误的情况。

必须覆盖缓冲写成功、最终刷新失败的路径，落实 K4-3。

## P1-C　共享恢复及转发恢复权生命周期错误

### 交互恢复绑定首个请求

`connsvc/auth_recovery.go:143–165` 直接将首个交互请求的 context 取消绑定到整个 flight。

即使另一个合法 PTY 正在等待，首个请求退出也会取消整轮。尚未使用首个请求专属提示或材料时同样如此。

需要区分普通参与者退出与实际依赖的交互授权失效。

### 转发恢复后重新同步

`sshcore/portforward_reconnect.go:289`、`portforward.go:221–232,254–264,290–292`、`connsvc/maintenance_forwards.go:299,317–322`。

转发恢复后的 pooled lease 绑定旧恢复权 rr1。随后同一 Handle、同一代次重新同步，转发管理器保留旧租约并释放新租约，维护层却结束 rr1、安装 rr2。

下一次入站连接可能在 `auth_recovery.go:80–84` 被拒绝，尽管同步已经返回 Active。

## P1-D　K9 实际写入、最终交付及 epoch 等待者窗口

除了 P0-5 的迟到发送和交付，还有两处独立问题。

- `ConnectionClient+Authorization.swift:81–89`，无证明 HOST_SSH 探测直接执行 `perform(nil,nil)`。如果最终卸载至 peer，业务成功路径缺少原快照最终有效性复核。
- `AirTTYAuthGrant.swift:236–254,340–359,375–390`，`resetAll()` 提升 generation 后以普通继续信号唤醒旧 Pending 的等待者。等待者可在新 generation 下直接建立 Offer。`ConnectionClient+Authorization.swift:95–107` 在重新成为 leader 后、调用 `prepareLeader` 前没有重新完成原操作代次检查。

材料生命周期也需要收紧。`ConnectionClient.swift:221–222` 在等待 ticket 响应后才构造 `withoutCredentials`，`AirTTYStreamTicket.swift:14–24` 和 `AirTTYHTTPClient.swift:50–55` 的作用域跨越响应等待，未建立 K9-2 要求的明确发送后释放边界。

## P1-E　显式密码覆盖的客户端接线仍有遗漏

**macOS**

`ServerEditorSheet.swift:324–334` 可以产生手输密码提交，`ConnectionController.swift:77–87` 却仅在 `!configuration.usesSSHConfig` 时接收，随后无条件 discard。

`ServerDefinition.swift:77,322` 表明该配置默认可以为 true。最终通过 `AirTTYConnectionCredentials.swift:295–300` 创建 Bound 来源，存在借用旧 Handle 的路径。

**iOS**

`FleetCredentialEditor.swift:107–125` 对已保存私钥的主机使用一次性密码时保留原始目标及 inline private key 声明，只提交密码和跳板材料。

`AirTTYCredentialIdentityBinding.swift:186–196` 仅改变认证方法。Go `conn/request_builder.go:81–92` 要求私钥声明和 PEM 存在性一致，因此合法的一次性密码部署公钥请求会被拒绝。

必须补充同一业务请求经过 Swift 编码、Go 校验和实际认证的跨端用例。

---

# 三、指定重点的独立判断

| 检查点 | 结论 |
|---|---|
| 授权绑定实际传输代次 | 通过，普通 Borrow 已按代次隔离 |
| 恢复授权 | 不通过，业务结束后仍有迟到提交窗口 |
| 撤权原子性 | 不通过，ticket、channel、跳板转运仍有漏洞 |
| K4 发布点及客户端激活 | 部分通过，维护响应、刷新失败和最终交付仍需修复 |
| SFTP 等待 | 通过，指定的 SSE 等待及禁止重放语义成立 |
| K6 重试决策 | 核心分支通过，取消、epoch 等待者和维护错误映射仍存在缺口 |
| K7 记住密码依据 | 不通过，候选去重和显式密码接受策略不完整 |
| K9 退役 | 不通过，异步写入、最终交付、外部证书变化未完全覆盖 |
| iOS 清单状态机 | 部分通过，可信性、缺失材料及并发发布仍存在风险 |
| 跨端 wire | 不通过，维护取消和 iOS 密码覆盖存在具体不一致 |

K6 的正常决策分支见 `AirTTYAuthProtocolDecisions.swift:106–120`、`ConnectionClient+Authorization.swift:124–151`、`connsvc/auth_borrow.go:45–82`。`policyDenied` 不自动重新认证、`transportRecovering` 保留 Handle、允许原因最多一次重认证，这些修改可以保留。

---

# 四、对主代理裁定的复核

| 裁定 | 意见 | 依据 |
|---|---|---|
| FIDO2 判定推迟到合法 Offer 的认证阶段 | **同意** | `conn/sshconfig_fido2.go:36–64`、`connsvc/auth_control.go:141–161`。符合 Planner 零原始材料、无法判定时返回授权需求的约束。OpenSSH 后续撤权仍须单独修复。 |
| Recover 恒不确认密码 | **同意** | `sshcore/pool_ops.go:139–142`。Recover 没有新的客户端 Offer 与独立保存事务，不应产生本次可记住材料的确认。 |
| 主机密钥替换后托管 PTY 以 policyDenied 结束 | **同意** | K5-4、K8-5 要求原身份恢复。主机信任身份已经改变，原恢复权不能继续使用。 |
| K9-9 迁移不撤销已有授权 | **有条件同意** | `AirTTYCredentialBinding.swift:201–232`。仅限能够证明材料、来源修订及授权声明均未改变的受控存储迁移。 |
| 悬空跳板引用不参与可信清单判定 | **不同意** | 返工卡检查点 1 明确要求引用结构不完整时不得取得可信状态。连接阶段拒绝目标无法保护此前启动 GC 删除的材料。 |

最后一项必须从 BACKLOG 提升为本轮阻断问题。

---

# 五、已知验收边界

| 已知边界 | 是否接受 |
|---|---|
| macOS 四类新增场景无独立改前 RED | **有限接受**。承认现有 GREEN 的执行证据，保留缺少改前失败证据的流程缺口。该项单独不足以否决。 |
| iOS 部分业务使用 FakeConnectionService，另有真实 cbridge 定向 | **有限接受**。可以证明调用层及部分桥接路径。当前发现的私钥目标密码覆盖问题说明，现有证据仍不足以证明编辑器到 Go 的完整 wire 一致性。 |
| Secure Enclave 使用软件 P-256 provider | **接受本阶段范围**。足以验证引用、签名接口和授权退役逻辑。硬件访问控制、设备锁定及真实 SE 行为留待真机验收。 |

---

# 六、可入 BACKLOG 的 P2 项

1. **跳板材料校验的锁内耗时。** `sshcore/pool_transit.go:29–38,102–107` 在注册表及池锁范围内执行私钥解析，可能阻塞其他授权操作。建议将可独立完成的解析提前。
2. **Go 自动生成 ProxyJump 的密码确认 ID。** `conn/proxyjump.go:60–68`、`sshcore/pool_dial.go:285–292` 与 `AirTTYAuthOutcome.swift:63–67` 需要补充可达性及跨端约束测试。当前默认引擎选择限制了触发范围，暂不作为独立阻断依据。

---

# 七、最终裁定

**REJECT。不批准进入 R3/R4。**

必须先解决以下六组问题：

1. ticket、channel、跳板转运、恢复提交的撤权原子性。
2. 原始认证材料释放、显式密码强制接受及可靠因子归属。
3. macOS 跳板目标与材料隔离、外部证书变化后的授权退役。
4. Swift 实际写入、最终交付及 epoch 等待者失效。
5. iOS 清单可信性、旧 PEM 迁移及密码覆盖请求一致性。
6. 维护操作授权结果、取消语义、发布失败处理和转发恢复权生命周期。

每组均需补充能够稳定触发上述窗口的确定性测试，并重新执行 direct、mas 全量门禁。

本次已经是唯一一轮返工后的正式复审。建议按 PLAN 的返工上限处理，由主代理重新拆分阻断项或重新裁定相关契约，保留本轮已验证闭合的实现及证据。**不应将这些阻断项随 R3/R4 一并带入。**