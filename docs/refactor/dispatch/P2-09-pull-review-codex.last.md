# P2-09 契约 v2 正式复审

**结论：REJECT。暂不进入 R3/R4。**

按需拉取的总体方向成立，旧授权协议已基本删除，SSHCore 的传输提交边界也有实质改善。但仍有 **P0 级材料隔离及生命周期缺陷**，以及多项跨端恢复、配置切换问题。尤其是返工 1 的 P0-E，原触发路径仍然存在。

已核实 direct、mas 两份指定摘要均为无标记 PASS，`unwired-hooks` 均通过。本次为只读静态复审，未修改文件、运行 git 或访问 `.git`，未重复运行测试。以下竞态结论依据代码路径，未做动态复现。

## 一、契约逐节结论

| 契约 | 判定 | 复审结果 |
|---|---|---|
| §2 连接键与实际身份 | 基本实现 | `sshcore/pool_scope.go:23–34`、`pool_ops.go:18–39`、`pool_transit.go:30–54`。声明、作用域、实际身份、跳板前缀与恢复核验已接通。旧快照退役仍有缺口。 |
| §3 生命周期与提交边界 | **有缺口 P0/P1** | SSHCore 池内提交、ticket、channel 登记已实现。OpenSSH 进程启动、账号切换、资源释放仍有遗漏，见下文。 |
| §4 定向 provider | **有缺口 P1** | 定向投递、错实例拒绝、重选、供材后锁源基本正确。macOS 实际读取仍比较解析后的地址，长期业务的恢复请求缺少有效供材登记。 |
| §5 威胁模型 | **部分实现** | ① 活动请求校验及定向投递成立。② 复用域与账号生命周期存在缺口。③ peer、guest、纯卸载隔离已实现，本机经 mesh 握手路径保留。 |
| §6 修订与记住密码 | **有缺口 P0/P1** | 存储版本分离已有实现，SSHCore 候选级归属已改善。跳板发布、参与者退出后的确认、OpenSSH 密码策略仍有缺口。 |
| §7 配置切换 | **有缺口 P1** | 编辑不杀终端、同引擎转发排空已有实现。旧键退役未接通、跨引擎及失败切换、自动重建仍不满足。 |
| §8 恢复 | **有缺口 P1** | 存活 PTY 重附着与 SSHCore 实际身份核验成立。需要重新供材时，Swift 与 netd 生命周期不匹配。 |
| §9 错误 | 基本实现 | `connsvc/business.go:215–230`、`maintenance.go:187–199`、`http_maint.go:137–143` 已统一主要错误与维护操作非 2xx。恢复缺陷仍影响实际错误结果。 |
| §10 协议版本 | 已实现 | `proto/control_protocol.go:12–21,97–104`、`connsvc/control_protocol.go:42–81`、`AirTTYControlProtocol.swift:10–16`。本机 2.0、peer 1.0、两项必需能力及旧协议删除符合要求。 |

## 二、必须修复的阻断项

### P0-1　macOS 手动跳板仍可能向 A 提供 B 的密码

**返工 1 的 P0-E 未闭合。**

- `SSHJumpChannelEditorSheet.swift:236–246` 先保存材料，再保存跳板。
- `AppModel+Identities.swift:235–267` 按原 UUID 删除并覆写材料。
- `AppModel+CredentialRevisions.swift:84–85,109–114` 给仍描述 A 的记录推进修订并持久化。
- `AppModel+ServerManagement.swift:393–417` 在后续 `Task` 才发布 B，且存在提前退出分支。

同 UUID 从 A 改为 B 时，在两个操作之间创建 A 的新快照，或者材料落盘后进程退出，仍可能获得 B 的密码。新修订本身无法消除这个窗口。

**必须将材料与对应配置作为同一不可变版本发布，并覆盖中途失败、重启及并发读取。**

### P0-2　OpenSSH 外部进程未覆盖迟到启动

`connsvc/openssh/process.go:30–57,75–79` 在 `cmd.Start()` 前检查 context，启动后才挂接取消。`remote_process_maintenance.go:120–138` 随即开始收发，`openssh_runtime.go:141–152` 有同类路径。

托管 PTY 更明确，`stream_pty_openssh.go:69–80,89–108` 先创建外部进程，随后检查作用域。

若在检查通过后、启动前作废，仍可启动进程。借用尚未完成清理的 master 时，存在命令已进入执行路径的窗口。事后终止不能保证没有副作用。

SSHCore 对照路径 `pool_ops.go:78–108`、`pool_lease.go:135–194`、`tickets.go:118–125` 已具备有效提交检查。**不能据此认定两种引擎均已闭合。**

### P0-3　账号切换依赖下一次请求才作废

`connsvc/business.go:30–55` 仅在调用 `requestAccount()` 时发现账号变化并执行 `DisconnectAccount`。`netd/daemon.go:2763–2796` 的 logout 清理没有直接推进该连接池的账号代次，`1345–1353` 清理的是 peer 连接。

场景为已有直连 SSH 终端，账号退出后没有新的 provider 登记或 SSH 请求。旧作用域仍可能继续工作。若账号经历 A→B→A 而中间未被观察，代次变化也可能被遗漏。

必须由实际账号生命周期事件主动驱动作废，并验证无后续请求时的行为。

### P0-4　OpenSSH 显式密码策略仍缺少接受证明

`connsvc/openssh/identity.go:18–20` 只关闭公钥并选择 `password,keyboard-interactive`。`openssh_runtime.go:190–201` 依据 master 的认证结果返回成功，没有核验实际接受的密码因子。

服务端允许零问题 keyboard-interactive 成功时，仍可能绕过 `authMethod=password`。SSHCore 已在 `auth_candidate.go:350–373` 补上检查。

契约允许不可证明的 OpenSSH 不产生记住密码确认，但 §6 并未豁免显式密码策略。无法证明时应拒绝该策略的成功提交，或另行取得明确契约裁定。

### P1　其余必须修复项

| 编号 | 触发场景与证据 |
|---|---|
| P1-A 恢复无法重新供材 | `ConnectionClient+Provider.swift:73–81,106`、`AirTTYProviderEvents.swift:161–172` 在打开成功后移除活动请求。`ConnectionClient.swift:100–108` 对 resume 禁用登记。`stream_pty_ssh_open.go:159–165,209` 恢复却继续使用附着请求 ID，`conn/prompt_events.go:98` 拒绝空 ID。密码主机传输失效，原 App 仍在或重连回来，也没有有效请求可供材。监控、转发同样需要验证。 |
| P1-B 单飞接手丢失记住密码确认 | `sshcore/pool_flight.go:180,203–235` 仅给 leader 返回认证结果，`connsvc/business.go:208–210` 据此发送 `authResult`。A 发起、B 加入、A 退出、B 接手供密并成功时，B 收不到确认。确认应归实际供材者且只发送一次。 |
| P1-C macOS 别名裁定未落到底层 | Core 已移除地址比较，但 `AirTTYConnectionCredentials.swift:229–242,321–329` 仍比较 host、port、username。别名解析后变址时，目标和跳板静默取材仍会失败。`AirTTYCredentialSource.swift:103–107` 还可能把这种拒读记录为密码缺失，影响首次持久化判断。 |
| P1-D 旧配置及外部证书仍可复用 | `pool_scope.go:203–213` 定义了 `Retire`，生产调用方检索为零。`AirTTYCredentialBinding.swift:74–83` 登记新快照，`+Snapshots.swift:21–26,123–133` 仍可认可同路径旧声明。C1→C2 后，持有 C1 的新业务可能直接借用旧传输，跳过实际供证时的指纹检查。 |
| P1-E 转发切换不完整 | `maintenance_forwards.go:173–186` 新规划失败直接返回，旧监听仍可接收新流。跨引擎切换走 `clear`、`CloseServer`，见 `:93–100,252`、`sshcore/portforward.go:54–58,369–382`，会取消已有流。OpenSSH `maintenance_managed_forwards.go:144–154` 也有旧入口保留窗口。 |
| P1-F 主动终止后可能重建 shell | `AirTTYTerminalAttachment.swift:172,441–447` 只凭曾经附着及 `sessionNotFound` 自动新建。`stream_pty_hosted.go:199–207` 对会话不存在和目标不匹配均返回该错误。另一端主动终止、当前端恰好重附着时，缺少区分终止原因的依据。 |
| P1-G 复用域分类不足 | `business.go:124–132` 将所有已登记 provider 的调用方归为 `"app"`。`scripts/e2e/lib/conn_auth.py:92` 证明脚本也可以正常登记。非 App provider 与 App 使用同账号、同声明时，存在跨调用方复用路径。需要独立于“能否供材”的复用域判定。 |
| P1-H 长生命周期资源累积 | `pool_scope.go:134–158` 只追加资源，owner 关闭时统一释放。`pool_lease.go:164–194` 每次 Dial/Accept 都登记。长期转发大量短连接后，已关闭资源仍被 owner 强引用。需在资源结束时解除登记。 |

## 三、返工 1 遗留项核销

| 原项 | 复审结论 |
|---|---|
| P0-C 原始材料释放 | **闭合。** `auth_candidate.go:105–113,305`、`auth_session.go:327–358`，结合 D2a 的成功、失败、取消三路弱引用证据。 |
| P0-D 密码及因子归属 | **部分闭合。** SSHCore 已检查实际接受、未知挑战及候选归属。OpenSSH 仍有 P0-4。 |
| P0-E 跳板材料隔离 | **未闭合。** 见 P0-1。 |
| P0-F iOS 清单可信性 | **闭合。** `FleetConfigurationManifest.swift:97`、`FleetCredentialVault.swift:103–111,180–190,227–228,278,303–305`，结合 D5b 重启与 GC 证据。 |
| P1-1 跳板实际证书 | **闭合。** `pool_flight.go:134`、`pool_transit.go:30–54` 已核对实际证书。 |
| P1-5 / P1-E 手输覆盖 | **原覆盖场景闭合。** `ConnectionController.swift:77–88` 及 D5b 真实 cbridge 证据。普通别名静默读取另有 P1-C。 |
| P1-7 旧 PEM | **闭合。** `FleetStore+Targets.swift:191–200`、`FleetCredentialEditor.swift:57` 已提供迁移和重新导入路径。 |
| P1-8 同路径证书变化 | **未闭合。** 新供证有校验，旧快照退役仍缺失，见 P1-D。 |

## 四、删除审计与实施裁定

**删除审计通过。** 抽查生产 Go、Swift、WIRE，未发现旧 AuthGrant、authOutcome、DialCredentials、409 授权重试及 Offer/Handle 授权头残留。OpenSSH helper 的内部访问令牌有独立用途。未发现新旧授权协议并存或假按钮。

**实施裁定原则上全部同意。** 冻结契约末尾实际列出 6 个项目符号，未登录行为的条件裁定及最终确认分别列出。按主代理所称七条理解，未发现需要推翻的裁定。

尤其同意未登录使用 `local`、已投递提示限原期限补收，以及按记录身份匹配解析后的别名。最后一项尚未完整落实到 macOS 实际读取层。

同用户恶意本机进程的进一步防护、硬件 SE 与真机补充证据，可按既定范围进入 BACKLOG 或后续专项。上述 P0/P1 不应随之推迟。

---

**最终判定：REJECT。** 下一轮应针对上述阻断项补确定性屏障及跨端业务测试，优先验证跳板原子发布、OpenSSH 启动中作废、账号切换、真实 Swift provider 恢复、单飞接手确认及旧配置退役。现有双轨 PASS 可保留为回归基线，尚不足以证明契约 v2 完整闭合。