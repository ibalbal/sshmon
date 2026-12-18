# 1. 裁定

**REJECT。当前不建议合入工作区，也不建议以现有 R1/R2 为基础继续 R3/R4。**

统一认证的总体方向成立，`AuthIdentity / AuthGrant / AuthAttempt` 的职责划分也值得保留。但现有实现仍存在授权与实际传输脱节、撤权无法阻止迟到操作、凭据来源混用，以及 iOS 可能误删整套凭据的问题。这些问题直接影响用户裁定的认证隔离与复用语义。

本次已核查主仓契约、任务卡、结果文件、worktree 的已跟踪及未跟踪改动、设计偏差、golden 交接和验收证据。第 5 次门禁 `.build/test-all/20261215-102205-98215/summary.txt` 确为 **PASS**。以下结论来自只读代码审查及已有证据，未修改文件，未重新运行测试。

下文文件位置均相对 `p2-09` worktree，Swift 文件在无歧义时省略目录。

# 2. 阻断项

## P0-1　AuthGrant 没有绑定实际传输代次，允许借用其他实例建立的连接

**位置**

- `mesh/connsvc/auth_grant.go:40–48,113–128,194–228`
- `mesh/connsvc/auth_control.go:189–201`
- `mesh/sshcore/pool_ops.go:149–155,219–228`
- `mesh/sshcore/pool_transit.go:18–46`

**触发场景**

同一账号、同一 ServerID、相同认证身份，实例 A 和 B 分别完成独立认证，建立 T1、T2，获得 H1、H2。

注册表只保存 `AuthIdentity`。借用时调用 `Pool.Borrow(identity)`，从池中选择身份相等的存活 entry。因此 H2 可以取得 T1，T1 失效后 H1 也可能取得 T2。

跳板同样存在问题。`authorizesTransit(prefix)` 证明该实例拥有某个覆盖此前缀的授权，却没有证明当前选中的跳板传输属于该授权。

**设计问题**

违反 B.12 的传输代次绑定与 B.18-1 的同实例跳板复用约束。身份相等只能证明传输的认证主体一致，无法证明当前请求拥有使用这条特定传输的权限。

**统一修法**

在认证提交时产生不可伪造的传输代次引用，Grant 绑定目标和实际使用的各跳传输。借用必须在同一授权操作中校验并取得对应租约。原传输消失后返回 `authRequired`，禁止搜索另一条等身份传输替代。

补充双实例、双传输、交叉借用、单条断开及跳板交叉借用测试。

---

## P0-2　撤权没有贯穿签票、握手、恢复和业务 channel 创建

**位置**

- `mesh/connsvc/auth_grant.go:141–170,194–208`
- `mesh/connsvc/auth_control.go:168–180,205–209`
- `mesh/connsvc/tickets.go:94–112`
- `mesh/connsvc/stream_lifecycle.go:147–160`
- `mesh/connsvc/stream_pty.go:35,62–68`
- `mesh/sshcore/pool_ops.go:57–85`
- `mesh/connsvc/maintenance_forwards.go:286–290`

**触发场景**

1. Offer 已签票，随后 revoke，再消费 ticket。Pending 虽已 Void，仍可以进入 `Authenticate`，直到提交时才发现授权失效。
2. SSH 已通过主机验证，正在等待 OTP，此时用户重置信任。`trustChanged` 只撤销 Active，旧 Pending 在 `activate` 时没有重新比较信任修订，仍可能提交。
3. 已取得租约，创建 shell 前撤权。PTY 路径只检查上下文和传输存活状态。
4. `Recover` 使用旧身份自身携带的账号代次，且 `OnCommit = nil`。等待共享拨号结束后直接按身份借用，没有重新核验等待者自己的恢复权限。

**设计问题**

当前 revoke 主要改变注册表状态。B.12–B.14 要求授权失效能终止实际认证和阻止后续业务提交。尤其恢复路径，持有旧身份本身就足以进入恢复流程，缺少独立的内部恢复授权。

**统一修法**

建立贯穿 Pending、Active 和内部恢复的可取消授权上下文。签票、消费、认证方法调度、签名、握手提交、等待唤醒、创建业务 channel 都验证该上下文。撤权、信任变化、配置变化和账号切换应主动取消对应尝试及提示，并在提交时校验每跳当前信任修订。

借用前后两次 `stillActive` 可以保留为防御检查，但不能承担整个授权生命周期。

---

## P0-3　显式证书仍可能降级为裸钥，部分实际认证因子未进入身份

**位置**

- `mesh/sshcore/external_signer.go:358–390`
- `mesh/sshcore/auth_keys.go:344–365`
- `mesh/sshcore/auth.go:140–179,338–379`
- `mesh/sshcore/auth_session.go:115–145`
- `mesh/sshcore/pool_ops.go:200–204`

**触发场景**

指定证书与私钥匹配时，`attachExplicitCertificateToSigners` 同时追加证书 signer 和原裸钥 signer，还保留其他候选。服务端拒绝证书但接受裸钥时，新认证仍有成功机会。

另一个场景是 keyboard-interactive 同一轮同时询问 Password 和 OTP。多问题分支统一记录 `challenge`，没有对其中的密码建立身份标记。恢复时更换密码，仍可能被视为相同因子。

**设计问题**

设计偏差第 7 节所述“缺少指定证书不降级”只覆盖了部分材料缺失路径。证书要求还必须约束实际认证结果。混合挑战同样存在身份无法证明的问题。

**统一修法**

由端点认证策略统一过滤所有来源的候选 signer，并在握手接受前核实实际因子满足证书和公钥要求。要求证书时不得发送裸钥备用认证。

密码问题统一经过一次性密码门控和 HMAC 标记，OTP 不进入身份。无法可靠区分因子的挑战不得直接认定为原身份恢复。

---

## P0-4　iOS 清单读取失败后仍执行 Keychain 回收，可能删除全部凭据

**位置**

- `App/iOS/Stores/FleetStore.swift:129–137`
- `App/iOS/Stores/FleetConfigurationStore.swift:13–20`
- `App/iOS/Stores/FleetConfigurationManifest.swift:70–89`
- `App/iOS/Stores/FleetCredentialVault.swift:70–75,138–160`

**触发场景**

启动时配置清单损坏、暂时不可读或解析失败，Vault 仍可能保留初始空清单。`loadLocalConfigurations()` 捕获错误后继续发布清单，随后执行 `collectGarbage()`。

GC 枚举整个 Keychain service，删除未被当前内存清单引用的修订及旧记录。在空清单情况下，已保存材料可能全部被删除。GC 也没有先限制在当前账号作用域内。

**设计问题**

违反 B.16 的失败保留旧版本与延迟回收要求。这是实际数据丢失风险，优先级最高。

**统一修法**

- 明确区分文件确实不存在、暂时不可读、损坏三种状态。
- 未取得可信已提交清单时禁止发布、提交和 GC。
- GC 在当前账号作用域内，基于经过验证的最新提交执行。
- 增加损坏清单、锁定状态、其他账号材料及并发提交期间 GC 的零删除测试。

---

## P0-5　Swift 快照退役无法阻止迟到发送和业务成功交付

**位置**

- `AirTTYAuthGrant.swift:108–111,139–160,197–221`
- `ConnectionClient+Authorization.swift:28–40,106–125`
- `AirTTYHTTPClient.swift:41–47`
- `ConnectionClient.swift:126–130,222–227,399–417`
- `AirTTYConnectionPresentation.swift:132–146,242–247`

**触发场景**

用户在连接建立期间删除服务器、修改地址、更换密钥或重置信任。

`run` 在调用 `perform` 前检查快照，但后续仍有异步连接及写入窗口。Pending 只保存 leader UUID，退役无法取得 Offer 主动撤销。业务成功后，即使 `activate` 发现版本失效，也只是尝试 revoke，调用方仍可能得到已经失效的业务成功结果。

提示绑定还可能在提示到达时，根据当前注册表重新构造，丢失原请求的修订身份。

**设计问题**

R2 §5.2 明确要求读取、编码、写入前验证，以及取消迟到操作。当前实现只能阻止部分旧 Handle 被继续保存。

`P209R2AuthorizationTests.swift:284–312` 甚至将迟到 leader 成功返回作为预期，固定了这个缺陷。

**统一修法**

用不携带原始材料的授权租约贯穿整个操作，包含原始快照、代次、Pending Offer 和取消状态。退役时取消在途操作，发送前最后一次检查，业务交付前再次检查。迟到成功必须关闭对应资源并返回失效错误。

提示确认必须关联发起请求时的不可变绑定。

---

## P0-6　注册表可以给旧目标重新签发当前修订，HOST_SSH 容忍范围过大

**位置**

- `AirTTYCredentialBinding.swift:77–83,294–345,409–446`
- `AirTTYCredentialIdentityBinding.swift:7–24,117–132`
- `mesh/conn/trust_name.go:46,70–79`
- `App/macOS/SFTP/Session/SSHSFTPSession+ConnectionAndNavigation.swift:105–120`
- `App/iOS/Settings/ServerEditorView.swift:398–420`

**触发场景**

同 UUID 的服务器已从 A 修改为 B，旧 SFTP 会话或旧编辑器仍持有 A 的目标。

`makeBindingLocked` 根据 UUID 取得当前修订。`matchesServer` 在双方均为 HOST_SSH 时无条件忽略 host、port，只检查末级跳板 ID，未完整验证有序父链和认证声明。

对于 HOST_SSH 加跳板，最终目标的实际地址仍具有认证意义。旧目标可能获取当前修订对应的材料。

iOS 编辑器还有更直接的路径。它比较最初打开编辑器时的 `existing` 与草稿，再按 UUID 读取当前保存密码。如果期间该 UUID 已改址，可能将 B 的密码用于 A。

**设计问题**

B.16 和 R2 §5.3 要求材料与实际目标、来源、每级跳板和修订共同绑定。当前实现存在根据旧目标重新取得新权限的入口。

**统一修法**

注册表应以当前完整规范化声明为准校验目标、稳定 ID、凭据引用、认证策略、完整跳板链及修订。仅对无跳板、确实使用 peer 自身动态 SSH 端口的 HOST_SSH 放宽占位字段。

编辑器和存量会话持有原始快照。目标发生变化时，禁止根据 UUID 自动换取新版本。

---

## P1-1　AuthIdentity 仍有第二套不完整的身份推导

**位置**

- `mesh/connsvc/auth_grant.go:249–257`
- `mesh/conn/target.go:24,90`
- `mesh/sshcore/auth_identity_decl.go:34–59`
- `mesh/sshcore/auth_session.go:139–145`
- `mesh/sshcore/pool_transit.go:73–101`

`targetConstraint` 对清理部分字段后的 Target 做 JSON 摘要。实际代理命令等 `json:"-"` 字段不会参与比较，而 `declareChain` 明确把代理命令与跳板别名纳入身份。

同一 SSH 配置别名的有效代理发生变化时，旧 Handle 存在继续通过请求约束校验的路径。

同时 `recordSignedKey` 主动丢弃来源，身份中缺少完整的凭据来源修订。跳板借用对无 inline 材料直接视为一致，存在期望公钥时也未必验证本次实际 PEM。

**统一修法**：复用唯一的规范化身份声明构造器，分别比较声明部分与已认证因子。补齐来源修订，无法证明材料一致时重新认证。设计偏差第 7 节第 1 项涉及 B.11 的取舍，需要契约裁定。

## P1-2　AuthAttempt 初始化与 signer 清理存在并发竞态

**位置**

- `mesh/sshcore/auth_attempt.go:45–49,104–109`
- `mesh/sshcore/auth_session.go:196–212,366–367`

已取消的父 context 可以使 `AfterFunc` 在 `a.stop` 赋值完成前运行，`abort()` 随即调用尚未初始化的 `a.stop()`，存在数据竞争及 panic 风险。

`trackSigners` 在锁内复制 `externalRefs` 的 map 引用，解锁后读取。撤销路径同时 `clear` 该 map。

**统一修法**：在生命周期锁下完成取消处理器发布，保证取消与初始化有确定顺序。signer 元数据使用不可变副本或全程受锁保护。增加已取消 context 和 signer 注册期间取消的 barrier + race 测试。

## P1-3　复用传输时继承首个业务的会话参数

**位置**

- `mesh/sshcore/pool_lookup.go:47`
- `mesh/connsvc/stream_lifecycle.go:147–160`
- `mesh/connsvc/stream_pty.go:68`
- `mesh/sshcore/interactive.go:265,280`

先启动 monitor 再打开持久终端，或先打开 tmux A 再打开 tmux B，借用得到的 `pc.Meta()` 仍可能是首次认证请求的会话参数。

将持久会话名、locale 排除在认证身份之外是正确的，但每次业务必须使用自己的参数。现有 `crypto_interactive_test.go:408` 手动使用 `WithMeta`，生产路径没有对应重绑定。

**统一修法**：传输只持有认证与连接属性，业务租约从当前请求生成不可变会话参数。

## P1-4　SFTP 句柄长期持有原始材料，延迟借用失败无法正确恢复

**位置**

- `AirTTYAuthGrant.swift:89–94,153–158`
- `ConnectionClient+Authorization.swift:6–40,114–123`
- `AirTTYClientSFTP.swift:9–19,29–44,67–72`
- `ConnectionClient.swift:168–188`

`Lease.mode.authenticate` 包含密码、私钥及口令。SFTP 句柄保存 `AirTTYAuthActivation`，后者持续持有该 Lease，即使激活成功或失败后仍然如此。

另有一个时序问题。SFTP 在 HTTP 101 后已经离开 `run`，后续消费 ticket 才发生的 `authRequired` 不能进入统一借用失败重认证流程。

**统一修法**：将短生命周期材料和授权状态拆开，完成请求发送后释放材料。将首个业务成功或失败纳入统一授权完成流程，及时淘汰失效 Handle。只在明确尚未产生业务副作用时允许重新认证。

## P1-5　Bound、QuickConnect、OneTimeOverride 的授权分组不一致

**位置**

- `AirTTYConnectionCredentials.swift:282–295`
- `App/macOS/App/AppModel+Identities.swift:335–350`
- `App/macOS/Fleet/ConnectionController.swift:82–99,117–124,181–205`
- `App/macOS/App/AppModel+ConnectionMaintenance.swift:45–52,73–83,94–100`
- `App/iOS/Stores/FleetStore+Targets.swift:39–49`
- `ConnectionClient+Authorization.swift:99–102`

存在三个方向相反的问题。

- 已有有效 Handle 时，手输错误密码重新测试跳板，仍可能直接借用旧授权而显示成功。Fleet 的记住密码流程也可能确认一个没有实际参与认证的手输密码。
- macOS 测试连接、部署公钥即使匹配已保存目标，仍传入 `registry: nil`，脱离已保存快照的统一失效机制。
- iOS 未保存动态 HOST_SSH 传递 nil 来源，授权入口每次创建独立临时来源，PTY、SFTP、转发可能分别认证。

**统一修法**：已保存且未覆盖的请求共享 Bound 快照。显式覆盖建立独立的一次性授权动作，同时保留原记录的失效关联。临时连接在同一用户动作及其跨业务生命周期内共享临时记录。只有材料确实被消费并认证成功后，才允许确认保存。

另需区分 leader 被用户取消与普通可恢复失败。`AirTTYAuthGrant.swift:181–185` 无差别唤醒等待者，可能导致用户刚取消又被下一路重新询问。

## P1-6　B.18 peer 卸载仅覆盖无材料 Offer

**位置**

- `mesh/conn/planner.go:138–147`
- `mesh/connsvc/http_plan_ticket.go:43–51,124–128`
- `mesh/connsvc/auth_control.go:61–70`
- `ConnectionClient+Authorization.swift:76–78,101–120`
- `mesh/connsvc/p2_09_r1_redo_b18_test.go:83–96`

默认自动引擎下，HOST_SSH 的 monitor 或 SFTP 可能被规划到 peer。

现有测试覆盖无材料 Offer 的 Void。实际调用若携带 credentials，会在 Void 之前被 `validateStreamPlan` 拒绝。若同一目标已有 PTY 建立的 Handle，则可能直接得到 invalidRequest。

**统一修法**：由 Go 的统一规划结果决定是否需要 SSH 授权，在读取材料前完成必要的路由判定。已携带 Handle 而最终卸载到 peer 的语义需要补充契约裁定。

B.19-1 延后到 R3 的 `authGrant` 响应字段无法解决请求阶段已经被拒绝的问题。

## P1-7　iOS 编辑与旧材料迁移绕过完整授权事务

**位置**

- `FleetConfigurationStore.swift:109–127`
- `ServerEditorView.swift:283–286,318–320,398–420`
- `JumpChannelsView.swift:192–197,234`
- `MobileAppModel.swift:340–351`
- `FleetHostDetailView.swift:317–325`

`editableSecrets` 使用 `try?` 将读取失败转换为空材料。用户打开编辑器时钥匙串暂时不可读，随后仅修改名称并保存，可能覆盖已有密钥或密码。

旧材料迁移又在连接能力及实际路由确认前执行。服务器迁移成功、跳板迁移失败时，存在磁盘已提交部分变化而注册表尚未同步的窗口。

**统一修法**：显式区分未修改、用户主动清空和读取失败。旧记录迁移进入授权 leader 的准备阶段，主机及依赖跳板一次提交，一次发布。未使用 SSH 的路径不得读取原始材料。

## P1-8　身份档案原位换钥、证书轮换及密码变化未可靠撤权

**位置**

- `App/macOS/App/AppModel+Identities.swift:82–117,184–211,406–424`
- `AirTTYCredentialBinding.swift:427–461`

同一身份 UUID、同一 Keychain URI 下重新生成密钥，或仅更新、清除密码，现有注册表投影可能保持相同，旧 Handle 继续有效。

**统一修法**：在已知认证材料发生变化时推进独立的内存认证修订，递归退役依赖服务器和跳板的快照，并显式 revoke。持久化不可变修订事务可以按 B.19-2 归 R4，当前内存授权失效必须在 R2 完成。

## P1-9　任务卡要求的关键验收用例及证据缺失

主仓 `docs/refactor/dispatch/P2-09-R12-agy.md:643,655,734–743,775` 明确要求的下列专项，在 worktree 中没有找到对应实现或完整证据。

| 必需专项 | 审查结果 |
|---|---|
| `TestP209R1WaiterRevalidatesGrantAfterWake` | 缺失 |
| `TestP209R1RevokeAfterLeaseBeforeChannel` | 缺失 |
| `TestP209R1RealSSHDIdentityAndGrant` | 缺失 |
| `p2-09-r1-redo-real-sshd.log` | 缺失 |

现有 `TestP209R1RevokeBetweenIssueAndConsume` 覆盖部分场景，未覆盖上述撤权窗口。真实 netd 进程测试也不能替代任务卡指定的真实 sshd 专项。

此外，`mesh/connsvc/p2_09_r1_redo_grant_more_test.go:185–203` 仍预期已失去传输的 Handle 可以成功签票，需要按 B.12 一并修正。

# 3. 非阻断项，建议登记 BACKLOG

| 项目 | 位置 | 建议 |
|---|---|---|
| 隐式全局注册表 | `SSHTerminalSession+ConnectionTarget.swift:31–35`、`ConnectionController.swift:117–124` | 将注册表与 ConnectionService 作为同一连接依赖注入终端、SFTP、Fleet。Presentation 只负责交互展示。 |
| 观察者生命周期 | `AirTTYConnectionPresentation.swift:86–130`、`ConnectionClient+Authorization.swift:183–187` | 注册退休观察者时保留取消令牌，停止观察时解除订阅。增加观察代次，避免旧 Task 更新新客户端状态，并清理残留错误展示。 |
| 授权注册表长期增长 | `mesh/connsvc/auth_grant.go:55,140–156`、`AirTTYAuthGrant.swift:115–117` | 明确撤销记录及 retired 集合的生命周期，设计有界存储，同时保留 epoch 内防重放保证。 |
| 账号真实代次 | `mesh/connsvc/auth_control.go:39–50` | 按 B.18-3、B.19-3，在账号层落地后接入同账号重新登录代次及真实 accountScope。 |
| 重复认证目标比较 | `ServerDefinition.swift:193–200`、`SSHJumpChannel.swift:146–149` | 逐步消除原始字段比较与线上端点投影的重复。涉及实际凭据错用的调用点按上述 P0/P1 立即修复。 |

按照只读要求，本次仅提出登记建议，没有修改 `BACKLOG.md`。

# 4. 对 C.1–C.4 的逐条结论

## C.1　两处测试改写

### AirTTYNetdKillTests

**结论：改写合理，需增加独立回归用例。**

`AirTTYNetdKillTests.swift:78,419` 改用隔离的已保存密码来源，符合测试重启后自动重建连接的目标。

一次性密码在首次认证后已经消费。netd 重启意味着旧 epoch 和 SSH 传输都消失，重新询问符合用户裁定。为追求无感重连而长期保留一次性密码，反而破坏一次性语义。

需要补齐以下行为测试。

- QuickConnect 重启后重新询问一次。
- 用户取消后所有同轮等待者结束。
- 无后台交互权限时进入明确的等待授权状态。
- 已保存来源能在新授权时重新读取。

### AirTTYConcurrentAuthenticationScenario

**结论：旧断言应删除，新断言仍不充分。**

`AirTTYConcurrentAuthenticationScenario.swift:157–161,220–250` 中，等待三路 ticket 的旧设计与客户端 leader 排队模型冲突，确实会产生等待死锁。

新测试保留了三路业务最终连接、提示顺序和单条传输回收等有效断言。

但 `issued.count <= 1` 只在处理新提示时抽样，允许零 ticket，也不能证明另外两个业务已经进入等待队列。同时测试每轮手工共享一个 QuickConnect 来源，无法覆盖生产代码从不同入口分别构造凭据来源的情况。

建议增加确定性 barrier，在 leader 提示期间确认三路均已进入授权入口、恰好一个 leader、两个 waiter、一次材料读取和一个 ticket。再确认激活后其余两路仅借用。

## C.2　stopObserving、测试辅助及注册表注入

**结论：生命周期修复合理，依赖注入进入 BACKLOG。**

`AirTTYConnectionPresentation.swift:117–130` 使用客户端对象身份检查，能够防止旧夹具停止正在使用的新客户端。`AirTTYTerminalTestSupport.swift:64–73` 将测试观察与 teardown 成对管理，也是合理改进。

但 `SSHTerminalSession.connectionParameters()` 经 `AirTTYConnectionPresentation.shared.bindingRegistry` 获取领域依赖，造成终端正确性取决于当前哪个客户端正在被 UI 观察。第 2 次门禁暴露的污染正是这一依赖的后果。

建议由会话构造方注入服务和注册表，测试直接注入独立实例。单独考虑此项可以进入 BACKLOG，涉及错误发放凭据的实际路径仍须本卡修复。

## C.3　端点单一来源修复

**结论：默认别名回归已修，完整身份等价性尚未成立。**

`AirTTYTarget+Configuration.swift:62–91` 与 `AirTTYCredentialBinding.swift:409–455` 的统一投影方向正确。

| 场景 | 判断 |
|---|---|
| `usesSSHConfig: true` 的默认端口与别名 | 已修，比较 `sshConfigAlias` 必要 |
| 显式端口、空白 username、档案 username 回退 | 投影一致 |
| 合法已解析跳板链 | 仅计算最终端点时，空数组加 `hasHops` 可以成立 |
| 跳板缺失、循环、解析失败 | 实际构造会失败，注册表投影不能单独证明目标有效 |
| 无跳板 HOST_SSH | 动态端口容忍有合理依据 |
| HOST_SSH 加跳板 | 容忍过宽，必须校验最终实际端点 |
| 直连 peer、本机节点 | 应绕开 SSH 授权入口，现有主要发送闸门符合方向 |
| 自动选择 peer 卸载 | Offer 带材料及已有 Handle 路径仍有缺陷 |

`jumpChain: [] + hasHops` 可以支持端点投影优化，不能替代完整链的身份验证。P0-6 和 P1-6 必须解决。

## C.4　身份档案载入及变更同步

**结论：常规入口基本覆盖，凭据实际内容变化仍有遗漏。**

已核查：

- `AppModel.swift:12–20,145–153`，启动载入及注册表同步。
- `AppModel+Identities.swift:52–59,108,117,148`，保存、清理、删除。
- `AppModel+BackupAndPower.swift:46–51`，导入恢复。
- `AppModel+Identities.swift:406–424`，同步绑定服务器及跳板。

认证方式、密钥路径、证书路径、书签、agent 等字段有所变化时，`syncBoundTargets` 可以引发注册表更新。因此，不能笼统地认定所有非 username 变化都没有覆盖。

真正的缺口在于同路径换材料、同 Keychain URI 重新生成密钥、公钥或证书内容变化、仅修改密码及口令。这些操作可能不改变现有注册表比较所使用的字段。

**归属建议明确如下。**

- **R2 必修**：可观察到的认证身份变化、内存快照退役、在途取消、旧 Handle 撤销。
- **R4 处理**：macOS 不可变 Keychain 修订、持久化配置原子提交、崩溃恢复及旧修订回收。

# 5. 测试质量与删除审计

| 审查项 | 结论 |
|---|---|
| R1 RED → GREEN | 证据可信，sshcore 8 项、connsvc 2 项、B.18 4 项具有行为级失败记录 |
| R2 初始 RED | 不充分。缺少新类型导致的编译失败只能证明接口不存在，删除旧断言无法证明新行为曾经失败 |
| 端点及档案回归 | 有旧实现失败、修复后通过的对照证据，可以证明回归有效性，不能据此认定整个 R2 都满足行为级先红后绿 |
| Golden | 交接数量与现有结构相符，全量 134 份、P2-09 13 份 |
| 删除清单 | 已核查结果文件列出的 R1 旧指纹、跟随、采用、旧 Acquire 等主要符号，以及 R2 旧路径，未发现这些列名实现仍然残留 |
| 第 5 次门禁 | PASS 有效，但缺少专项及存在错误预期，不能据此判定契约已经满足 |

### 关于 sleep 与放宽超时

没有发现足以认定通过普遍放宽超时掩盖门禁失败的证据。但仍存在依赖调度时间的测试。

- `P209R2AuthorizationTests.swift:31,302`，100 ms。
- `P209R2MacCallerTests.swift:115,152`，100 / 150 ms。
- `P209R2TicketAndMetadataTests.swift:115`，50 ms。
- `mesh/sshcore/forward_reconnect_test.go:304`，120 ms。

这些等待尤其不适合证明“没有重复认证”“没有迟到发送”“等待者没有提前继续”。应替换为可控 barrier、调用计数和明确的完成事件。

### R2 仍需补齐的默认配置路径

除默认 `usesSSHConfig: true` 之外，建议至少覆盖以下组合：

1. 默认 `.automatic` 认证、空用户名、默认 agent 和 SSH 配置解析。
2. 默认自动引擎下 HOST_SSH 的 monitor、SFTP 卸载。
3. peer 动态 SSH 端口覆盖默认 22，包含有跳板及无跳板两种情况。
4. 已有有效 Grant 后输入错误的手动覆盖密码。
5. 未保存动态主机从真实 PTY、SFTP、转发入口分别发起连接。
6. 旧配置 JSON、缺少材料元数据、Keychain 暂时不可读。
7. 同 UUID 改址、跳板父链变化、同路径换钥及证书轮换。

iOS 的 24 项通过及 9 项真实进程重启证据有价值。但 `App/Tests/Prototypes/run-ios-p209-r2.sh:36–49` 没有将实际 `FleetConfigurationStore`、`FleetStore+Targets` 和完整编辑器调用链纳入对应专项，不能据此排除本次发现的启动 GC 与编辑器问题。

---

**复审准入建议**：优先完成传输代次绑定、贯穿授权生命周期的取消与提交验证、iOS 失败安全，以及凭据来源和快照统一。随后补齐真实 sshd、撤权窗口、双实例及生产调用方的行为测试，再运行完整门禁。

B.19 已明确归属 R3 的显式 `authGrant` 响应及 OpenSSH 受管 master、归属 R4 的 macOS 持久化修订，以及已裁定进入 BACKLOG 的账号真实代次，均未作为本次独立拒绝理由。**当前 REJECT 由 R1/R2 自身尚未闭合的契约问题决定。**