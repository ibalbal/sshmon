# P2-09 方向调整：netd 管连接、App 管密钥、按需拉取（草案，Claude 2026-12-16）

状态：**草案，待 Codex 讨论 → 用户批准**。批准后取代 P2-11 B.11–B.21 中的授权协议部分（Offer/Handle/AuthGrant 跨进程协议），保留其中与本方案不冲突的条款（见 §6）。

## 1. 为什么调整

返工 1 复审 REJECT（`dispatch/P2-09-R12-rework1-rereview-codex.last.md`）：16 项中 7 项闭合，9 项未闭合，另有 11 个新阻断。剩余问题大多是同一类：**授权状态同时存在于 netd 授权表与 App 手中**（Offer / Handle / Lease / 退役窗口），每个异步环节（签票、开 channel、跳板拨号、恢复提交、交付、实际 socket 写入）都可能出现两份状态不一致的瞬间，逐窗口补检查永远补不完。

而 netd 是同一用户的本机进程（iOS / MAS 下就在 App 进程内），App 与 netd 之间不存在需要能力票据防护的信任边界。跨进程授权协议的成本没有对应的安全收益。

## 2. 产品行为（用户 2026-12-16 认可）

- 同一主机、同一认证身份：连接存活期间只认证一次；终端、SFTP、监控、转发、测试连接、部署公钥共用（不变，见 memory ux-no-repeated-auth）。
- ServerID 隔离：不同服务器记录即使地址相同也不共享连接（不变）。
- **改配置**：已打开的会话按旧配置继续运行至结束，新开的会话用新配置（常见 SSH 客户端行为）。不再要求进行中的操作在改配置瞬间被强制作废。
- **用户主动「断开」「忘记主机」、主机密钥被替换、账号切换**：立即关闭相关连接，其上所有业务随之结束。
- QuickConnect 一次性材料：只用于本次动作，不落盘，动作结束即丢。
- 记住密码：只有服务器实际接受了用户输入的那个密码、用户勾选记住时才保存（K7 语义不变）。

## 3. 模型

### 3.1 连接键（唯一复用判据）
`ConnKey = (ServerID 或 QuickConnect 动作 ID, 规范化端点与认证声明（AuthDeclaration，含完整跳板链）, 各端点 credentialRevision, 各端点信任修订, 账号域)`。
- 连接池（`sshcore.Pool`）只按 ConnKey 复用；键不同就是不同连接。跨服务器、改过的配置、换过的主机密钥在结构上不可能共用连接。
- 跳板前缀共享：前缀 ConnKey 相同即可共用跳板连接（复用现有前缀声明构造）。

### 3.2 按需拉取材料（pull）
- 业务请求（ticket / test / deploy-key / forwards.sync）只携带目标与修订，**不携带任何凭据或授权证明**。删除 Instance / Offer / Handle 头与请求内 `credentials`。
- netd 仅在**实际要本机拨号认证**时，经现有提示通道（SSE `events.prompt` + `POST /v1/conn/prompts`，已有 password / passphrase / externalSign）发出新提示种类 `credential`：`{promptId, sessionId, serverId, endpoint, credentialRevision, need: [password|privateKey|passphrase]}`。
- App 的统一凭据提供者按 `(serverId, credentialRevision)` 读取**该修订**的材料（iOS 修订存储不可变；macOS 同样改为按修订读取），修订不再是当前有效值时拒绝（返回 `stale`，netd 以 `authRequired(configChanged)` 结束本次）。后台无交互权限时按现有交互策略：有平台静默材料则直接应答，否则进入「等待授权」。
- 材料只存在于本次握手；握手结束（成功或失败）立即清除调度器、候选及回调对材料的全部引用（复审 P0-C）。
- 走 peer 的请求 netd 不发 `credential` 提示 → 零取材，无需 409 探测流程。

### 3.3 单飞（只认证一次）
同一 ConnKey 的并发请求由池内 flight 合并：一次拨号、一次 `credential` 提示、其余等待。App 侧不再有 leader / waiter 协调器。

### 3.4 作废 = 关闭（唯一撤权机制）
- 作废触发：用户断开 / 忘记主机 / 删除记录、信任修订推进（替换 / 删除 / 重置主机密钥）、账号切换、netd epoch 变化。
- netd 维护「已作废 ConnKey 集合 + 每键代次」。作废时在池锁内标记并关闭该键下的全部传输（SSH 连接关闭即终止其上 channel、转发、监控）。
- **唯一检查点**：传输发布（首次认证提交、恢复提交）在池锁内核对键未作废且代次未变；否则关闭新传输、本次以失效结束。迟到的 channel 打开、恢复、跳板拨号都依赖已关闭的传输，自然失败，无需逐窗口检查。
- 改配置不触发作废（§2）；旧键连接在其上业务全部结束且空闲超时后由池回收。

### 3.5 记住密码
netd 在认证成功后经同一提示会话回送 `credentialResult {promptId, passwordAccepted, hopPasswordAccepted[]}`（K7 调度器给出的归属结果）；App 据此与用户选择决定是否保存，按原修订写入新修订。

### 3.6 恢复
断线恢复由 netd 对同一 ConnKey 重新拨号：可静默的因子（agent、密钥文件、已授权的平台静默材料）直接用；需要用户输入的发 `credential` 提示，App 不在前台则等待。恢复提交走 §3.4 唯一检查点。主机密钥被替换 → 键已作废 → 恢复失败并结束（与返工 1 裁定一致）。

### 3.7 OpenSSH 引擎
ControlMaster 的 ControlPath 由 ConnKey 派生；askpass 走同一 `credential` 提示。无法证明身份的 OpenSSH 仍按既有例外每次认证。

## 4. 复审问题对照

| 复审组 | 新方案下 |
|---|---|
| ① ticket / 迟到 channel / 跳板转运 / 恢复提交撤权 | 撤权 = 关闭传输 + 发布点唯一检查；ticket 不再携带授权，作废键上的 ticket 消费时找不到传输即失败 |
| ② 材料释放、显式密码强制、因子归属 | 仍需修：握手结束清空全部引用；`authMethod:password` 时握手成功必须有被接受的密码因子；候选级归属不按密码文本去重 |
| ③ macOS 跳板串凭据、外部证书变化 | 按修订读取材料 → 不可能读到其他修订；外部证书变化进入声明（指纹）→ 键不同 |
| ④ Swift 写入 / 交付 / epoch 等待者 | App 侧无授权状态，问题消失 |
| ⑤ iOS 清单可信性、旧 PEM、密码覆盖跨端 | 仍需修：可信判定含悬空跳板与 Keychain 字段存在性；旧 PEM 迁移路径；覆盖请求只改声明（authMethod）不带 inline 私钥 |
| ⑥ 维护结果 / 取消 / 刷新失败 / 转发恢复权 | 维护响应只表达业务结果；取消即业务取消；无「发布点授权」；转发随传输关闭 |

## 5. 删除（相对当前工作区）
Go：`connsvc` 授权注册表（AuthGrant 状态机、预撤销摘要、容量 503、Recovery 权限分组）、Instance/Offer/Handle 头解析、`authOutcome` 各承载位（PTY session 字段、exec 帧 5、monitor auth 行、SFTP 事件、维护 JSON）、409 `needsSSHAuthorization`、请求内 `credentials`。Swift：`AirTTYAuthGrant` / Lease / 退役窗口 / leader 协调器 / K2 路由转换 / K4 结果消费 / K6 原因矩阵大部分 / `AirTTYPasswordSaveTransaction` 的跨请求部分。WIRE.md 与 golden 相应删除。

## 6. 保留
K1 `credentialRevision`（进入 ConnKey）；K7 唯一认证调度器与因子归属、证书三处检查；K8 传输代次与原子提交（检查改为 ConnKey 作废）；唯一 `DeclareAuth`；Planner 零原始材料与 FIDO2 判定（判定移到实际拨号时）；iOS 清单状态机（按复审补严）；信任修订统一提交点（改为触发键作废）；真实 sshd / e2e / 门禁设施与已闭合项的测试。

## 7. 请 Codex 重点挑战的问题
1. 威胁模型：netd 可凭 `credential` 提示请求任意 ServerID 的材料——在「同用户本机进程 / iOS 进程内」前提下是否可接受；mesh peer 发来的请求如何保证不会触发向本机 App 拉取材料。
2. 多客户端：同一 netd 服务多个 App 实例 / CLI 时，`credential` 提示应路由到哪个调用方（按发起请求的 Caller；被合并进他人 flight 的请求如何处理）。
3. 改配置不作废进行中会话，是否会让「旧配置连接」被新请求复用（不会：键含修订）；旧键连接何时回收。
4. 恢复：App 不在运行时的密码类主机；恢复与新请求同键并发时的单飞。
5. §3.4 唯一检查点是否真的覆盖全部迟到成功（channel 打开、转发入站、SFTP 子系统、OpenSSH master）。
6. 与 P2-11 能力握手的版本关系：删除 Offer/Handle 等于协议破坏性变更，无已发布用户（memory no-released-users），是否直接替换。
7. 与 R3（服务端 / 对端）、R4（macOS 凭据修订）的边界如何重划。
8. 任何本方案会重新引入、而当前方案已经解决的问题。

---

## 8. Codex 讨论后修订（2026-12-16，原文 `dispatch/P2-09-redesign-pull-codex.last.md`）

Codex 结论：**同意方向，废弃 AuthGrant 跨进程协议，不再对其做第二轮返工**；§3.1、§3.4、§3.6 需先修正以下四点再冻结。Claude 全部采纳，并按「设计与审查纪律」核对：修正项均为 netd 单一所有者内部的结构，不重新引入跨进程状态。

### 8.1 连接键 ≠ 实际身份（修正 §3.1）
- ConnKey = 账号域+账号代次、复用域、ServerID/QuickConnect 动作 ID、实际引擎与影响隔离的路由策略、按外到内排列的完整端点声明（角色、记录 ID、规范化 host/port/user、认证策略、来源修订、密钥与证书指纹、外部密钥引用、agent 策略、信任修订）。RTT、终端尺寸、locale、命令、tmux 参数不入键。
- ConnKey 只用于定位与合并拨号；传输仍保留内部 AuthIdentity（实际因子、不可证明标记）与 TransportGen，恢复必须证明实际身份与原身份一致（保留 `pool_ops.go` 现有精确比较）。
- 跳板前缀共享要求同一跳板记录、完整父链、transit 角色一致；断开目标只释放其对跳板的引用，作废跳板才级联终止。

### 8.2 一个生命周期所有者、两个提交边界（修正 §3.4）
- 作废：池锁内推进作用域代次、摘除索引、封闭新增资源；**锁外**取消 context、关闭、等待清理（`pool.go` 已要求锁外关闭）。
- **传输提交**：核对作用域代次、实际信任修订、实际身份、仍有有效需求者。
- **业务提交**：新建的 channel / listener / 进程 / 会话登记到仍存活的业务所有者；登记失败立即关闭，不对外发布成功。
- 其余过程靠统一 context 与资源所有权传播取消，调用点不再各写授权检查。ticket 只是业务所有者的入口，作废的作用域上消费 ticket 直接失败；转发断开后不自行重拨已作废作用域；OpenSSH master 进程与 ControlPath 归同一所有者管理。

### 8.3 定向凭据提供者（修正 §3.2、§3.3）
- 不用广播：App 实例登记本机 provider（绑定 netd epoch、账号域、实例生命周期）；netd 每次实际认证选一个有资格的 provider，提示与结果只定向投递、只接受该 provider 的应答，绑定 `flightID+attemptID+endpointID+promptID`；不进公共历史重放。
- App 只为**自己发起或参与的业务**提供材料（核对账号、记录、完整父链、端点、修订、材料种类），不凭 `serverId+revision` 就给。
- 入站 peer 请求、guest 附着、纯 netd 卸载不得取材；本机发起、经 mesh 传输、在本机完成 SSH 握手的仍需取材。
- 应答结构化：available / missing / stale / cancelled / unavailable；`need` 补 certificatePEM、externalKeyCertificates；外部签名仍走 externalSign。
- flight 由 netd 持独立 context：普通等待者退出只减参与者；provider 未供材即退出可重选；已用其一次性材料后不得换来源续认证；用户明确取消结束本轮，其他等待者不立即接力弹窗；最后参与者退出即取消拨号、禁止提交。
- 超时：静默取材短预算；交互沿用 120 s；全部受本轮剩余期限约束；无 provider 直接 authRequired，不挂住等待。

### 8.4 稳定修订（R4 相关部分前移）
- macOS、iOS 的来源修订必须跨进程、跨重启稳定，且与不可变材料一一对应（当前 `AirTTYCredentialBinding.swift` 冷加载会重生成 sourceRevision，必须修）。
- 记住密码区分**认证修订**与**存储版本**：首次持久化本次被服务器接受的同一候选只推进存储版本，不改认证修订（否则刚认证的连接立即变旧键）；真正替换材料才推进认证修订。确认绑定具体轮次、端点、候选、provider；恢复、借用、不可证明的 OpenSSH 不产生确认。

### 8.5 配置切换的线性化点（修正 §2 的实现）
- 新业务入口必须取当前配置快照再进入连接获取，禁止长期持有旧目标创建新业务。
- 旧键连接只服务已有业务，最后引用释放后立即回收；普通配置 60 s 空闲回收；QuickConnect 动作结束即回收。
- 迁移现存行为：编辑主机 / 跳板不再 `discardTerminal + shutdown`；转发已建立的流跑完，新入站用新配置；`sessionNotFound` 自动重建不得把主动终止或旧配置失效变成旧目标新 shell。

### 8.6 仍需单独修的复审项（新方案不自动消除）
P0-C 材料引用释放、P0-D 显式密码必须被接受与候选级归属、P0-E 以不可变修订+配置原子发布解决、P0-F iOS 清单可信判定（悬空引用、字段缺失、并发发布与 GC）、P1-E 手输覆盖与 iOS 私钥目标一次性密码跨端、P1-1/P1-8 外部证书同路径变化、P1-7 旧 PEM 迁移。

### 8.7 删除清单补充 / 不得误删
补删：ticket 一次性材料容器、全链预读、请求内 `DialCredentials`、OpenSSH MasterKey 依赖原始材料的摘要、编辑主动关终端、仅服务旧协议的 configVersion 与授权错误映射 / 重试分支。不得删：AuthIdentity 与因子证明、TransportGen、epoch / 账号代次、`AirTTY-Instance`、SFTP 就绪等待、PTY 控制租约与 shellGeneration、禁止重放、Swift 短期密码保存事务、OpenSSH helper 访问控制与清理、仍适用的错误分类与取消语义、wire 白名单、材料扫描、真实 sshd 测试。

### 8.8 协议
直接替换：删除 `conn.authGrant`、`conn.authOutcome`，新增并强制 `conn.credentialPrompt`，保留 `conn.credentialSplit`；提升本机控制协议最低版本，旧端在任何取材 / 副作用前 `upgradeRequired`。peer 原生协议不变。

### 8.9 实施拆分（Codex 建议，待契约冻结后出卡）
Go：G1 连接池与单飞、G2 认证与材料、G3 提示与信任、G4 业务编排与恢复、G5 转发、G6 OpenSSH。Swift：S1 共享客户端、S2 macOS、S3 iOS。三道验收门：状态机门（确定性屏障复现原复审竞态）、产品门（真实 sshd 并发只认证一次、改配置旧 PTY 连续、杀 App 后恢复、主动断开后零重拨）、安全回归门（golden、金丝雀扫描、race、真实 OpenSSH、真实 cbridge、direct+MAS 无标记 PASS）。

### 8.10 待用户决定
- **威胁模型**：同用户下的恶意本机进程是否在防护范围内（见 §9 建议）。

## 9. 威胁模型建议（Claude）
同用户恶意本机进程**不在防护范围**，与 OpenSSH 一致：同用户进程本就能使用 ssh-agent socket、ControlMaster socket 复用已有连接、读取 `~/.ssh`。在此前提下仍保证：
- App 只为自己发起或参与的业务供材（§8.3），其他本机调用方（CLI、脚本、其他实例）不能让 App 静默交出材料，也不会凭空弹出 App 的密码框；
- 已有连接的复用限于同账号域 + 同复用域（同一 App 的业务，或用户明确授权共享的 CLI）；
- 入站 peer 永不取材、永不借用本机连接。
不做本机进程身份认证（代码签名校验 / 审计令牌）——若将来需要，作为独立增强卡。

**用户裁定（2026-12-16）**：按 §9 写入新契约并实施——同用户恶意本机进程不在防护范围；§9 三条保证必须实现与测试。**收尾时再讨论是否升级**（本机调用方身份认证：代码签名 / 审计令牌校验等），已登记 BACKLOG。
