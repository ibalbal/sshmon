# P2-09 契约 v2 · 按需拉取认证（冻结，Claude 2026-12-16）

依据：`P2-09-redesign-pull.md`（§2 产品行为、§8 Codex 修正、§9 威胁模型，用户 2026-12-16 批准，实施交 Codex）。
**取代**：`P2-11-interface.md` B.12（AuthGrant）、B.13 中的授权借用部分、B.18–B.21 中的 Offer / Handle / AuthGrant / authOutcome / 409 / 授权退役条款（K2、K3、K4、K5 的授权撤销部分、K6 的授权原因矩阵、K8 的授权绑定部分、K9 的 App 侧授权退役）。
**继续有效**：B.11 AuthIdentity（作内部实际身份）、K1 credentialRevision（按本文 §6 改为稳定）、K7 认证调度器与因子归属、K8 传输代次与原子提交（检查对象改为本文 §3）、B.14 认证尝试终止、B.15–B.17 中与授权协议无关的 OpenSSH 条款、iOS 清单状态机、wire 白名单与材料扫描。冲突时以本文为准。

## 1. 原则
- netd 是连接、作用域、生命周期的唯一所有者；App 是秘密材料的唯一所有者。两者之间**不存在跨进程授权状态**。
- 业务请求不携带任何凭据、授权证明或授权头。netd 只在本机实际拨号认证时，向**指定的** App 实例按端点、按修订拉取所需材料。
- 失效由结构保证：键不同不复用；作废 = 推进作用域代次并关闭其下全部资源；只在两个提交边界检查（§3）。
- 威胁模型：同用户恶意本机进程不在防护范围（OpenSSH 同级）；仍须满足 §5 三条保证。升级讨论见 BACKLOG（P2-09 收尾时）。

## 2. 连接键 ConnKey 与实际身份
- `ConnKey = AccountScope + AccountGeneration + ReuseDomain + (ServerRecordID | QuickConnectActionID) + EffectiveEngine + EffectiveRoutePolicy + OrderedEndpointDeclarations[]`。
- 端点声明（外→内）：角色（transit/target）、记录 ID、规范化 host/port/user、别名、认证策略（authMethod）、`credentialRevision`、有效密钥与证书指纹、外部密钥引用、agent 策略、信任域、信任修订。由唯一 `DeclareAuth` 构造。
- 不入键：RTT、自动直连 / 中继选择、终端尺寸、locale、命令、tmux 参数、超时。
- ReuseDomain：同一 App 实例族（同账号）的业务为一个域；CLI 默认独立域；跨域共享不在本轮。
- ConnKey 只用于定位与合并拨号。每条传输保留内部 `AuthIdentity`（实际接受的因子、不可证明标记）与 `TransportGen`。**恢复必须证明实际身份与原身份一致**，不可证明身份拒绝恢复。
- 跳板前缀共享：同一跳板记录、完整父链、transit 角色一致才共享。断开目标只释放其对跳板的引用；作废跳板级联终止经过它的全部目标。
- 不同 ServerRecordID 即使地址相同也不共享任何传输。

## 3. 生命周期所有者与两个提交边界
- 每个 ConnKey 对应一个作用域，持有：代次、传输集合、业务所有者集合、单飞 flight。
- **作废**（用户断开 / 忘记主机 / 删除记录、信任修订推进、账号切换、netd epoch 变化、QuickConnect 动作结束）：池锁内推进作用域代次、摘除索引、封闭新增；**锁外**取消 context、关闭传输与进程、等待清理。改配置**不**作废（旧键只服务已有业务，见 §7）。
- **传输提交边界**：首次认证提交、恢复提交时，原子核对作用域代次未变、实际信任修订、实际身份（恢复时与原身份一致）、仍有存活的需求者。任一不满足 → 关闭新传输，本次以失效结束。
- **业务提交边界**：新建的 channel / SFTP 子系统 / listener / 外部进程 / 托管会话，必须原子登记到仍存活的业务所有者（其作用域代次未变）。登记失败立即关闭，不对外发布成功（不写 connected、不启动命令、不交付流）。
- 其余环节不做授权检查，依赖统一 context 与资源所有权传播取消。ticket 是业务所有者的入口：作用域已作废时消费即失败，不重建 flight。转发断开后不在已作废作用域上重拨。OpenSSH master 进程、ControlPath、helper 归作用域所有。
- 单飞：同 ConnKey 并发请求合并为一次拨号；每个实际需要的端点与因子只取材一次。flight 持独立 context：普通参与者退出只减计数；最后一个参与者退出 → 取消拨号、禁止提交。

## 4. 凭据提供者（定向，取代广播提示）
- **登记**：App 实例以 `AirTTY-Instance` 打开事件流时声明 provider（`GET /v1/conn/events?provider=1`）。provider 的生命周期 = 该事件流连接；断开即注销。绑定 netd epoch 与账号域。iOS 进程内同语义。
- **全部提示定向**：password / passphrase / challenge / externalSign / hostKeyChanged / credential 一律只投递给选中的 provider 的事件流，不进公共历史，不广播，不重放给其他实例。重连只补发该 provider 仍待处理的提示。
- **选择**：优先 flight 发起请求所属实例；其退出且尚未供材时，从仍在 flight 中且有资格的 provider 参与者重选；已使用某 provider 专属一次性材料后不得换来源续本轮认证。无合格 provider → 本次 `authRequired(credentialsRequired)`，不挂起等待。
- **新提示 `credential`**（SSE 事件名 `prompt`，`kind:"credential"`）：`{promptId, flightId, attemptId, requestIds[], serverId, endpoint:{index, role, recordId, host, port, username}, credentialRevision, need:[password|privateKey|passphrase|certificatePEM|externalKeyCertificates]}`。外部签名仍用 `externalSign`，私钥不因签名导出。
- **应答** `POST /v1/conn/prompts/{id}`，`AirTTY-Instance` 必须等于被投递的 provider，否则 403；新增 `result: available|missing|stale|cancelled|unavailable`；`available` 时附对应材料字段。迟到、重复、错 provider 的应答拒绝且不影响本轮。
- **App 供材条件**：`requestIds` 中至少一个是本实例发起且仍在进行的业务；账号、记录、完整父链、端点、修订、材料种类全部与本实例当前快照一致；修订不是当前快照 → `stale`。不凭 `serverId + revision` 单独供材。
- **超时**：静默取材短预算（≤5 s）；交互沿用 120 s；全部受本轮剩余期限约束，多跳不重置。
- 材料只存在于本次握手；握手成功、失败、取消后，调度器、候选、builder、回调对材料的**全部**引用解除（可由测试证明）。

## 5. 威胁模型保证（必须实现并测试）
1. 其他本机调用方（CLI、脚本、其他实例）不能让 App 交出材料，也不能让 App 弹出密码框（§4 供材条件 + 定向投递）。
2. 已有连接复用限同 AccountScope + ReuseDomain。
3. 入站 mesh peer 请求、guest 附着、纯 netd 卸载永不取材、永不借用本机连接；本机发起、经 mesh 传输、在本机完成 SSH 握手的照常取材。

## 6. 修订与记住密码
- `credentialRevision`（认证修订）：跨进程、跨重启稳定，与不可变材料一一对应（macOS 冷加载不得重生成；iOS 沿用不可变修订存储）。
- **存储版本**与认证修订分离：首次持久化本次被服务器实际接受的同一候选，只推进存储版本，不改认证修订；替换已有材料才推进认证修订。
- 认证成功后 netd 向供材 provider 定向发送 `authResult {flightId, attemptId, endpoints:[{index, promptId, passwordAccepted}]}`（K7 调度器归属结果；候选级，不按密码文本去重）。`promptClosed(answered)` 不等于被接受。恢复、借用、不可证明的 OpenSSH 不产生确认。
- `authMethod=password` 时握手成功必须有被接受的密码因子，否则失败；未知单问题挑战不得当作 OTP 产生可证明身份。

## 7. 配置切换
- 新业务入口必须取当前配置快照再请求；禁止持有旧目标创建新业务。
- 旧键连接只服务已有业务；最后引用释放后立即回收；普通键 60 s 空闲回收；QuickConnect 动作结束即作废。
- 编辑主机 / 跳板不再主动关闭已有终端。转发：已建立的流跑完，新入站用新配置。`sessionNotFound` 自动重建不得把主动终止或旧配置失效变成旧目标的新 shell。

## 8. 恢复
| 场景 | 语义 |
|---|---|
| 托管 PTY 与连接仍在 | 按会话 ID 与控制权重新附着，零取材 |
| 传输失效，原身份可静默重建 | netd 恢复，传输提交边界核验原身份 |
| 需 App 供材而无 provider | `authRequired(credentialsRequired)`，释放半成品，不循环拨号 |
| provider 回来且原修订仍有效 | 只启动一次恢复 |
| 原修订已被替换 | 旧连接可继续；失去传输后结束原恢复，用户可用新配置新建 |
| 信任改变 / 主动断开 / 账号切换 | 作废，不恢复、不重建 |
新建与恢复可共享一次拨号，但恢复参与者须证明实际身份与原身份一致。

## 9. 错误
- `authRequired{reason: credentialsRequired | configChanged | transportUnavailable}`；`policyDenied`（信任改变、作废后的请求）；`cancelled`（用户取消本轮：其他参与者不立即接力弹窗）。
- 维护操作（test / deploy-key / forwards.sync）响应只表达业务结果与上述错误；认证失败或取消为结构化非 2xx，不返回无结果的 200。

## 10. 协议版本
- 删除能力 `conn.authGrant`、`conn.authOutcome`；新增并强制 `conn.credentialProvider`；保留 `conn.credentialSplit`。提升本机控制协议最低版本：旧端在任何取材、提示、副作用前 `upgradeRequired`。peer 原生协议不变。
- 删除请求内 `credentials` / `DialCredentials`、ticket 一次性材料容器、全链预读、Instance/Offer/Handle 授权头（保留 `AirTTY-Instance` 作实例标识）、各业务 authOutcome 承载位、409 `needsSSHAuthorization`、OpenSSH MasterKey 中依赖原始材料的摘要。WIRE.md 与 golden 同步。

## 11. 验收门
1. **状态机门**：确定性屏障逐一复现返工 1 复审的竞态（未消费 ticket、迟到 channel、跳板拨号、最后参与者退出后的恢复提交、转发重同步、OpenSSH 启动中作废），不依赖 race detector 碰运气。
2. **产品门**：真实 sshd 下 PTY + 监控 + SFTP 并发只认证一次；改配置后旧 PTY 连续、新业务走新配置；杀 App 后恢复语义按 §8；主动断开后零重拨；两个 App 实例 / CLI 不抢答。
3. **安全回归门**：跨语言 golden、金丝雀材料扫描、Go `-race ./...`、真实 OpenSSH e2e、真实 sshd、iOS 真实 cbridge、`./scripts/test-all.sh` direct + mas 无标记 PASS。

## 附：实施中裁定（Claude）
- 2026-12-16 D2a-1：provider 断流后，尚无来源的新提示立即以无 provider 失败；已投递且无可替代 provider 的提示，仅允许原实例在原期限内重连补收（与 §4「重连只补发该 provider 仍待处理的提示」一致）。
- 2026-12-16 D2a-2：`credential` 应答的材料字段名与 `need` 取值一致：`password`、`privateKey`、`passphrase`、`certificatePEM`、`externalKeyCertificates`。Swift 端（D4）按此对齐 golden。
- 2026-12-16 D2b：为恢复 connsvc 编译，D2b 允许对 `connsvc/openssh/**` 做仅签名迁移（不改行为），行为改造仍归 D3。
- 2026-12-17 D4b：未登录账号时的行为**不得比重设计前更严**。若重设计前未登录时 SSH 业务可用（对照 `.build/snapshots/p2-09-rework1-final.diff` 与基线中 `LocalPTYCaller` / ticket 路径），则 provider 登记与 SSH 业务在未登录时同样可用，账号域取 `local`；若原本就要求登录，保持原样并在报告中写明依据。D5a 允许为此修改 `mesh/connsvc/business.go`、`http_events.go` 及其测试。
- 2026-12-17 D5a：未登录时 SSH 原本可用（证据见 D5a 报告），按裁定统一取 `local`，接受。
- 2026-12-17 D5b：App 供材时的**端点匹配以 `recordId` + `role` + `index` + `credentialRevision` 为准**；`host` / `port` / `username` 只作展示与日志，不参与匹配（ssh_config 别名经 netd 解析后地址可能与 App 记录不同）。完整父链按各级 recordId 核对。
- 2026-12-17 fix2（用户要求一并修复，取代先前「不可证明」裁定）：OpenSSH 引擎下 `authMethod=password` 以 `LogLevel=VERBOSE` 认证阶段输出的 `Authenticated to … using "<method>"` 作为实际方法证明（经现有认证 stderr 脱敏通道解析，不公开原文）；方法不是 `password`（含 `none`）→ 该次认证失败、不提交连接；未取得证明行 → 同样失败。sshcore 引擎保持原强制检查。
- 2026-12-17 审查分级（用户确认）：P0 仅限安全 / 数据丢失 / 材料错给；P1 仅限用户可见功能失败；理论竞态、极窄窗口、威胁模型外问题为 P2 进 BACKLOG。

## 附：ACC M0 契约修订（2026-12-26 冻结，以 [`ACC-00-interface.md`](ACC-00-interface.md) 为准）
- **连接键所有者替换（替代 §2 `AccountScope + AccountGeneration`）**：
  - 去除「Mesh 账号拥有本机连接」前提，`ConnKey` 前缀改为纯值可比较的 `ConnScopeKey`（见 `ACC-00-interface.md §5.1`）：
    - `ScopeLocal(LocalHostID)`：本机直连 SSH、纯 SSH 跳板链，跨离线、登出、换号完全连续。
    - `ScopeMesh(LocalHostID, ServerFingerprint, UserID, OnlineSessionID)`：任一跳依赖 Mesh 传输（`HOST_SSH`、`SUBNET_TCP`、经 Mesh 跳板再 SSH、原生 Mesh PTY/SFTP/metrics）的完整依赖链均归属该次 `OnlineSessionID`，**按完整路径依赖判定，禁止仅按最终 `RouteKind` 判定**；对应上线关闭时原子作废并回收，禁止借新登录网络继续执行。
  - 规划产物（`RoutePlan` / `Ticket` / `BusinessOwner`）携带 `BoundConnectionScope{Key: ConnScopeKey, Dependency: MeshNetworkDependency}`，不可替换的内部网络依赖贯穿拨号、跳板、恢复、转发、SFTP、监控与 OpenSSH helper；删除全局 `AdvanceAccount`、`MeshDaemonController.switchAccount`、Swift `AirTTYCredentialBinding` 全局切号作废与动态 `connsvc_hooks.current()`。
- **全部 P2-09 安全与复用不变量保持不变**：
  - §3 两个提交边界（传输提交边界、业务提交边界）、记录退役顺序与跳板级联退役、`AuthIdentity` 实证恢复；
  - §4 定向 `AirTTY-Instance` provider（本机长期登记，每次 flight 再绑定不可变的 `ConnectionScope`）、供材条件（含 `recordId + role + index + credentialRevision` + 完整父链 + 活动请求）；
  - §5 三条威胁模型保证（他方/CLI 不能触发 App 取材或弹窗；复用限同 `ConnectionScope + ReuseDomain`；入站 peer / guest 永不取材、永不借用本机连接池）；
  - §6 `credentialRevision` 与存储版本分离、fix2 OpenSSH `LogLevel=VERBOSE` 密码实证；
  - §7–§8 配置切换与恢复语义（其中「账号切换」触发的作废范围收窄为 `Mesh(MeshPrincipal, OnlineSessionID)` 作用域，不再波及 `Local(LocalHostID)` 直连业务）；
  - D5a 未登录时本机直连 SSH 归 `Local(LocalHostID)` 作用域照常可用。
- **信任别名与回归门**：`mesh/conn/trust_name.go` 的 Mesh 信任别名扩展至 `ServerIdentity + TargetDeviceIdentity` 域；ACC M3 必须把隐私审计 P0-2（OpenSSH `GSSAPIDelegateCredentials=no` 与 `SetEnv` 中和）的真实 `ssh -G` 及 ControlMaster 用例纳入回归门；协议主版本升级见 `P2-11-interface.md` 补丁 G。
