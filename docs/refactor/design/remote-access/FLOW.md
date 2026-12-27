# 账号与远程访问（ACC）· 关键界面流程与操作说明（ACC-00-H 原型）

> 任务卡：`ACC-00-H`（M0 原型与交互定稿）。唯一契约依据：[`docs/refactor/cards/ACC-00-interface.md`](../../cards/ACC-00-interface.md)（§2.1、§2.2、§2.4、§2.7、§2.8、§3.5、§4.1、§4.2、§4.4、§5.3、§6.1）、[`docs/refactor/design/mesh-membership.md`](../mesh-membership.md)（v4 冻结决策 D1–D17）、[`docs/refactor/PLAN.md`](../../PLAN.md)（§5.2 / §5.3）、[`docs/refactor/design/interaction-motion.md`](../interaction-motion.md)。
> 原型代码：`App/macOS/RemoteAccess/Prototypes/*.swift`（统一 `RemoteAccessPrototypeSceneController` 持有单调活时钟 `RemoteAccessPrototypeClockSource`、单终态权威事件总线 `RemoteAccessConfirmationBus` 与模拟回执 `RemoteAccessPrototypeResponder`，视图与测试消费同一事件路径，零未接线生产 hook，零业务副作用）。
> 快照与行为测试：`App/Tests/SSHMonAppTests/RemoteAccessPrototypeTests.swift` + `RemoteAccessPrototypeTests+VisualAudit.swift`，导出本目录 64 张分辨率无关 PNG（8 个场景 × macOS/iPhone［固定 `393 × 852` 真实视口］× 浅色/深色 × 默认/真实 HIG AX2 大字号），并验证英中双语渲染、单调活时钟超时、宿主单终态裁决、按请求键异步回执、真实 `393 × 852` `NSScrollView` AX2 滚动、实测控件渲染布局帧高度/图文间距与全表面对比度。
> 状态：**等待审查与用户审批，审批通过前不接入生产界面或后端状态。**

---

## 0. 用户目标与设计主张（对齐 PLAN §5.2「AirTTY 灵魂」）

用户打开 AirTTY 的首要目标是本地与远端终端工作；远程访问安全界面只在**需要判断授权、确认不可逆影响或查看当前连入者**时出现，用完即退回安静层：

1. **终端是主角**：确认弹窗、移除影响卡片与菜单栏名单均为克制的功能层；后方终端内容层保持实色与零装饰，绝不被动画或半透明效果抢夺注意力。
2. **一种颜色只代表一件事**：AirTTY 保留的「需要你」青绿色（`needsYou`：`#005A55` 浅 / `#6AE3D8` 深）**仅用于正在等待用户裁决的 60 秒远程访问确认弹窗与排队提示**；活跃连接用平静的翠绿色（`safeMint` / 实色 `#0A6B47`）表达「持续态」而非「待审批」；不可逆删除与完整 OS shell 风险用珊瑚红（`destructiveCoral`）+ 明确警示图标双重标识；后台进程健康条（`NetdNoticeCallout`）与待确认/离线未知状态用琥珀色（`warningAmber`）；跨账号仅中继隐私边界用靛蓝色（`privacyIndigo`）+ 盾锁图标。
3. **身份诚实、权限具体**：远程确认以协调服目录认证主体为核心，`displayHintDeviceName` 明确标注「设备自报名称（仅供参考）」防伪装；能力、会话代次、转发端口与局域网 CIDR/端口规则以结构化模型独立呈现（绝不在视图中拼接或伪造本机地址）；凡请求 `terminal.operate` 一律由 `request.requiredPrivacyDisclosures` 派生并在 **Mac 宿主弹窗与 iPhone 客户端等待页两端**强制展示 D10 完整 OS 用户权限披露。
4. **不可逆操作必带快照核验**：移除设备复用 `NetdRestartConfirmationTarget`（`43543ff7`）的不可变目标模式——打开时捕获 `planVersion`、完整 64 位 SHA-256 公钥指纹与结构化 `retainedLocalWorkNote`，标题与影响清单按阶段动态切换时态（预检/409 用将来时，退役后用过去时，取消后区分「未提交」与「409 拒收后取消」），目标离线必须显式勾选确认，影响变化返回 `409 impactChanged` 原地冻结并强制刷新清空旧确认后再核对。
5. **工作归属诚实准确（§2.1 / §2.4 / D7–D9）**：本机已有会话（含单会话外部共享）与自有设备远程创建的独立工作在断开/撤权后**继续运行**（单会话仅摘除访客附着）；**仅外部访客在整机 `terminal.manage` 授权下创建的托管 shell** 在断开或撤权后立即终止。
6. **监控安静伴生、云端默认不上传**：首次 Mac 登录仅温柔询问一次是否开启本机实时状态查看（`metrics.live`，D3），同时用虚线隔离卡片明确告知「上传监控快照到服务器」是完全独立的开关且默认关闭（D15，含云端快照与离线告警需单独开启、「允许一次」也不会开启持续上报）。
7. **渠道正交、绝不混用**：`NetdNoticeCallout` 只负责 `sshmon-netd` 本机守护进程健康；活跃远程访问常驻在 macOS 菜单栏可交互指示器 + 名单浮层（0 连接时完全隐藏指示器，且主窗与菜单命令可达，防止刘海屏隐藏菜单栏图标），两者互不覆盖、互不借道。

### 统一时钟、模拟回执与跨平台原型目录归属

- **为什么原型统一放在 `App/macOS/RemoteAccess/Prototypes/`**：`SSHMon.xcodeproj` 使用 Xcode 16 Buildable Folders（`PBXFileSystemSynchronizedRootGroup`）：`App/macOS` 同步编译至 `SSHMonApp`（并由 `SSHMonAppTests` 通过 `@testable import SSHMonApp` 直接测试），`App/iOS` 独立同步编译至 `SSHMonIOS`（无 `SSHMonIOSTests` 测试目标）。将 macOS 与 iPhone 两套平台样式（`RemoteAccessPlatformStyle.macOS` / `.iPhone`）的单一真相原型放在 `App/macOS/RemoteAccess/Prototypes/` 中，避免在 `App/iOS` 维护未经测试覆盖的漂移副本。正式接线（`ACC-01-H` / M4 / M5）时，跨平台共享视图按模块归属提升至共享层。
- **统一运行态架构**：`RemoteAccessPrototypeSceneController` 一次性将不可变请求创建时间、租约截止时间与连接起始时间锚定到初始时钟；快照渲染注入 `.fixed()` 保持字节级确定性，交互式 `#Preview` 注入由 `ContinuousClock` 驱动真实经过时间的 `.live()`，`.task` 仅负责刷新界面，裁决与同步均通过 `clock.sampleNow()` 重采真实经过时间（即使主线程暂停也不漂移）；`RemoteAccessPrototypeResponder` 以异步回执驱动手动重试与非乐观断开（含失败保留与重试成功），同步驱动移除设备 409 影响变化。

---

## 1. 六大核心界面入口与主路径

### 界面 1 · 60 秒远程访问确认弹窗（`confirmation-own` / `confirmation-guest`）

- **契约依据**：`ACC-00-interface.md §2.1, §2.2, §2.4, §2.7, §4.4 (#1, #4)`；决策 D2、D5、D6、D7、D8、D9、D10、D17。
- **宿主单终态权威与客户端单请求等待态**：
  - **macOS 宿主单模态队列（`RemoteAccessConfirmationQueueState`）**：仅由目标 Mac 宿主持有并独占终态裁决权；`syncClock()` 与 `submitDecision()` 均通过 `clock.sampleNow()` 重采单调经过时间，超时自动进入 `.expired`（`confirmationExpired`）并推进队列，迟到裁决一律拒收；收到 `RemoteAccessConfirmationBus` 投递的客户端取消意图 `handleClientCancel(for: requestID)` 时，宿主先执行一次 `syncClock()` 决定唯一终态（未超时则 `.canceledByClient`，跨过截止时间则 `.expired`）并回传给客户端，同时保留其余排队项。
  - **iPhone 客户端单请求等待态（`RemoteAccessClientPendingRequestState`）**：仅观测自身 `requestID` 的倒计时与终态（`.waiting` / `.allowed` / `.denied` / `.expired` / `.canceled`），绝不复用或感知宿主队列中的其他设备请求；当连接 `eventBus` 时，点击「取消请求」向宿主提交取消意图并严格按宿主唯一回执更新终态，杜绝取消与超时双终态分叉。
- **主路径与核心信息结构**：
  1. **「需要你确认」状态胶囊 + 60 秒倒计时**：由 `deadline - clock.now` 实时计算等宽剩余秒数与确定性进度条；超时 fail-closed 自动拒绝。
  2. **权威目录主体 vs 设备自报名称**：主体由结构化 `(authoritativePrincipalName, principalRole)` 经双语文案层格式化（如 `Lin Yuan（我的账号）` / `Lin Yuan (My Account)`），下方降级展示 `设备自报名称（仅供参考）：iPhone 17 Pro`。
  3. **结构化权限与规范化目标（含 AX2 自适应图标列宽）**：由 `RemoteAccessResourceScope` 唯一驱动；能力图标列宽通过 `RemoteAccessTypographySpec.iconColumnWidth` 随 Dynamic Type 等比扩展（`ceil(pt * 1.75)`，iOS AX2 30pt `.subheadline` 下为 `53pt`，对最宽 `47pt` 的 `eye` 图标仍有 `6pt` 余量，零图文碰撞）。
     - 整机范围（`.hostAccess`）：分别列出可选会话与代次（`mpty-ep7-4b1c（第 3 代 · zsh）`）、转发端口列表（`5432, 8080`）以及独立 `RemoteAccessLANRule`（`网段 10.20.0.0/24 · 端口 443（已排除本机接口）`）。
     - 单会话范围（`.singleSession`）：列出单会话目标与代次，明确单会话仅可见当前屏幕起输出（不含 scrollback）且**断开仅摘除访客附着，原宿主会话继续运行**（§2.4 / D8 / D9）。
  4. **统一能力派生披露栈（`RemoteAccessConfirmationDisclosuresStack`）**：由 `request.requiredPrivacyDisclosures` 驱动，在 **Mac 宿主弹窗与 iPhone 客户端等待页两端一致呈现**：包含 `terminal.operate` 时强制渲染珊瑚红 D10 完整 OS 用户权限卡（§4.4 #4），跨账号共享时渲染靛蓝 Relay-Only 隐私边界卡（§4.4 #1）。
  5. **裁决动作与队列边界**：`允许一次`（`⌘↩`）/ `始终允许此设备`（**仅当 `isOwnApprovedDevice && !requireConfirmEachTime` 展示**，D5）/ `拒绝`（`Esc`）；**当 `queuedCount == 0` 时彻底隐藏底部队列提示条**。

### 界面 2 · 无可用确认界面即时拒绝页与设备列表（`interaction-unavailable`）

- **契约依据**：`ACC-00-interface.md §2.7, §3.5 (#12 interactionUnavailable)`；决策 D2、D5、D6。
- **状态机**：`RemoteAccessInteractionUnavailableState`（持有动态 `selectedDevice` 与请求令牌 `requestToken`，支持 `.rejected(attempt)` ↔ `.retrying(attempt, requestToken)` → `.connected(ConnectionPath)` / `.devicesList`）。
- **核心信息结构**：
  1. 琥珀色锁屏 Mac 图标 + `已立即拒绝 · 未等待 60 秒` 胶囊 + `errorCode: interactionUnavailable`，说明对方锁屏/无 GUI 已立即拒绝、无自动重试。
  2. 两步可执行指引卡（D6 + D2）：解锁目标 Mac 后在确认框选「始终允许此设备」，或在 Mac 本机「设置 → 远程访问」配置信任；不提供假的远程解锁/改权限按钮。
  3. **真实闭环交互与过期回执防串扰**：点击 `解锁后重试` 分配新 `requestToken` 并通过异步 `responder.performRetry` 回执；离开至设备列表或切换设备时立即取消旧任务并丢弃陈旧令牌回执；点击 `返回设备列表` 进入真实可交互的 **「我的设备」列表原型**，选择任意设备均动态更新目标设备名并按连接路径（手动解锁重连 / 始终允许 / 局域网直连 RTT）渲染对应的已连入说明。

### 界面 3 · 共享撤销两态反馈与跨账号 Relay-Only 披露（`share-revocation`）

- **契约依据**：`ACC-00-interface.md §2.8 (#1, #4), §4.1, §4.4 (#1, #2, #5)`；决策 D1、D11、D16、D17。
- **两个严格正交的维度**：
  1. **撤销范围（`RemoteAccessRevocationScope`）**：`singleRecipient`（单人撤销 · 主人可恢复）与 `wholeShare`（整份撤销 · 不可恢复 `shareRevoked`）。
  2. **设备回执状态（`RemoteAccessRevocationReceipt`）**：
     - `submittedAwaitingDevice(leaseExpiresAt)`：锚定不可变 `leaseExpiresAt`，展示 `撤销已提交，等待设备确认`，剩余秒数随 `clock.now` 真实递减；**当 120s 租约到期而尚未收到设备回执时，提示「120 秒授权租约已到期（尚未收到设备回执，不能标记为设备已确认）」，绝不伪装成已确认断开**。
     - `confirmedDisconnected(confirmedAt, closedAccessCount, terminatedGuestShellCount)`：展示 `设备已确认断开` 与回执时间；仅当 `terminatedGuestShellCount > 0`（整机访客托管 shell）时报告终止访客托管会话，否则明确说明原宿主会话保持运行。
- **D17 跨账号仅中继徽标与隐私边界**：呈现 `跨账号共享 · 仅中继（Relay-Only）` 及 §4.4 披露 #1、#2、#5。

### 界面 4 · 移除设备不可变影响确认（`device-removal` / `device-removal-changed`）

- **契约依据**：`ACC-00-interface.md §1.5, §2.8 (#5), §3.5 (#15 impactChanged), §4.4 (#3, #5), §5.3`；决策 D12、D16；对齐 `NetdRestartConfirmationTarget`。
- **状态机**：`RemoteAccessDeviceRemovalState`（`.preflight` → `.submitting(planVersion)` → `.impactChanged(stalePlanVersion)` / `.removed(retiredPlanVersion)` / `.canceled(afterImpactChange: Bool)`）。
- **核心信息结构**：
  1. **阶段驱动的标题与时态**：预检/提交/409 显示「永久移除设备？」及将来时影响清单（「将失效的共享」/「受影响的活跃访问与会话」）；退役成功后切换为「设备已永久移除」及过去时影响清单（「已失效的共享」/「已断开的活跃访问与会话」）；取消后切换为「已取消移除设备」，隐藏待执行影响清单并按 `afterImpactChange` 明确区分「未提交移除请求」与「先前提交因 409 impactChanged 已被服务端拒绝，已取消后续移除」。
  2. **设备身份与完整指纹**：展示设备名、`nodeId`、**完整未截断 64 位 SHA-256 公钥指纹**与不可变 `planVersion` 标签。
  3. **结构化本机保留说明**：由 `target.retainedLocalWorkNote` 直接驱动绿色安心卡正文，并附 §4.4 披露 #3、#5。
  4. **离线勾选与完整 409 刷新闭环**：`unknownRealtimeFlag == true` 时未勾选默认禁用的复选框前，「永久移除设备」保持禁用；勾选后正常点击提交经由 `responder` 命中 `409 impactChanged` 原地冻结并展示 `刷新影响清单`（`⌘R`）；点击刷新载入新 `RemoteAccessRemovalPlanTarget` 并**强制清空先前离线勾选**，重新核对后提交成功。
  5. **防误触纪律**：破坏性按钮「永久移除设备」绝不绑定 Return 默认回车键。

### 界面 5 · 首次登录实时监控静默引导（`metrics-onboarding`）

- **契约依据**：`ACC-00-interface.md §2.2, §4.2`；决策 D3、D15；`PLAN.md §5.2 (#5)`。
- **状态机**：`RemoteAccessMetricsOnboardingState`（`.undecided` → `.enabledLiveOnly` | `.keptOff`）。
- **核心信息结构**：
  1. **实时状态与监控（`metrics.live` · 默认关闭）**与**上传监控快照到服务器（独立默认关闭，虚线隔离卡）**严格分离，中英文（含 Mac 与 iPhone 两端）均明示「开启实时查看不会上传数据到服务器、云端快照与离线告警需单独开启、共享默认不可读快照、允许一次也不会开启持续上报」。
  2. **不可矛盾的终态收口**：点击「开启实时状态查看」或「暂不开启」后进入终态，隐藏另一互斥按钮并展示设置完成提示。
  3. **iPhone 伴生未开启页**：查看未开启 `metrics.live` 的自有 Mac 时展示中性说明卡（提示在 Mac 本机开启，无远程提权按钮，遵守 D2）。

### 界面 6 · 菜单栏活跃远程访问常驻指示与在线名单浮层（`menubar-roster`）

- **契约依据**：`ACC-00-interface.md §2.1, §2.4, §2.6, §2.8, §4.1, §4.4 (#1), §5.3`；决策 D7、D17。
- **状态机**：`RemoteAccessMenuBarRosterState`（持有唯一 `entries`、`isPopoverOpen`、`disconnectingIDs`、`failedDisconnectIDs`、`activeDrawer`、结构化 `auditLogEntries` / `localPolicyEntries` 与 `clock` / `responder`）。
- **核心信息结构**：
  1. **可交互常驻指示器与零态隐藏**：仅当 `!entries.isEmpty` 时在 macOS 菜单栏显示可点击实色翠绿胶囊按钮（`#0A6B47` + 白色图标与等宽计数，对比度 `6.54:1`），点击切换右侧浮层展开/收起；**活跃连接归零时指示器完全消失，绝不显示绿色 `0`**。
  2. **非乐观断开与失败保留**：每行展示目录主体、设备名、连接方式徽标（`局域网直连 · 4 ms` vs `仅中继 · Relay-Only`）、随 `clock.now` 真实推进的等宽连接时长、能力与按 `workOwnership + scope` 派生的断开后果；点击「断开」先进入 `正在断开…` 禁用态，经由 `responder` 异步回执——成功才移除行，失败则保留行并展示红色重试提示（默认交互配置模拟访客首次断开失败以便真实验证失败保留与重试闭环，符合 `interaction-motion.md §3`）。
  3. **真实结构化抽屉（零占位说明卡）**：底栏 `访问记录…` 展开结构化本机访问记录列表（时间戳、主体、能力与裁决结果）；`远程访问设置…` 展开结构化本机能力三档策略列表（`允许` / `每次询问` / `禁止`，仅本机生效，遵守 D2），均支持收起。
  4. **与 `NetdNoticeCallout` 的严格正交性**：右侧在线名单浮层与左侧静态示意桌面背景中的 `NetdNoticeCallout` 守护进程健康条完全独立，互不混用语义与状态通道。

---

## 2. 空态 / 加载态 / 错误态 / 离线态 / 降级态全矩阵

| 类别 / 场景 | 触发条件（契约码） | 界面表现与文案原则 | 恢复动作 |
| --- | --- | --- | --- |
| **空态（活跃名单）** | `activeAccessCount == 0` | 菜单栏活跃指示器完全隐藏；打开名单面板显示平静空态「当前无活跃远程访问」 | 打开「远程访问设置…」 |
| **空态（监控关闭）** | `metrics.live == deny`（D3） | iPhone 设备详情监控区显示「这台 Mac 尚未开启实时状态查看」，不伪造 0% 读数 | 说明在 Mac 本机开启路径（D2） |
| **加载态** | `removal-plan` 查询 / 断开等待 | 按钮进入禁用加载态（如「正在断开…」），**绝不做乐观删除**（`interaction-motion.md §3`） | 失败保留原行并内联错误提示 |
| **加载态（60s 等待）** | `ACCESS_REQUEST` `status: "pending"` | 客户端仅观测自身请求并展示时钟驱动 60s 确定性进度条；网络抖动按原 `requestId` 走 `action: "wait"` 续订（不延计时） | `取消请求`（`action: "cancel"`，仅取消自身） |
| **离线态（本机离线）** | `offline` / `onlineSessionClosed` | 账号状态投影显示「已离线（本机工作不受影响）」；远程名单与确认队列清空 | 重新上线生成新 `OnlineSessionID` |
| **离线态（目标离线移除）** | `RemovalPlan.unknownRealtimeFlag == true` | 预检将来时警告 + 默认未勾选复选框，确认移除按钮保持禁用 | 显式勾选后方可提交 |
| **降级态（协调服断联）** | `authorizationUnavailable` / `authorizationStale`（D1） | 提示暂停新远程访问、既有连接 ≤120s 租约到期自动关闸；撤销等待项租约到期仍不伪装为设备确认 | 有界重连并重拉整份 `AuthSnapshot` |
| **降级态（仅中继模式）** | `privacyMode == relayOnly` / 跨账号共享（D14/D17） | 显示 `仅中继 · Relay-Only` 徽标与 §4.4 #1 披露；直连冲突报 `privacyModeConflict`，禁降级直连 | 保持合规中继通道 |
| **错误态 · 拒绝/超时** | `accessDenied` / `confirmationExpired` / `interactionUnavailable` | 直接、无指责说明原因与下一步；**严禁自动重试或二次弹窗** | 仅允许用户手动再次发起或返回设备列表 |
| **错误态 · 配额/越界/撤销** | `accessLimitReached` / `resourceScopeMismatch` / `accessRevoked` / `grantExpired` / `resumeUnavailable` | 清晰说明具体原因；`resumeUnavailable` 绝不隐式新建替代后端 | 断开闲置连接或申请新共享 |
| **错误态 · 影响变化** | `impactChanged`（HTTP 409） | 保留弹窗原地冻结旧快照、禁用删除按钮，内联展示「未执行移除」与刷新按钮；若此时取消则明确说明先前提交被 409 拒收 | `刷新影响清单`（清空旧勾选再核对） |
| **错误态 · 审批/移除/2FA/版本** | `devicePendingApproval` / `deviceRemoved` / `totpRequired` / `twoFactorRequired` / `upgradeRequired` | 仅 `totpRequired` 弹 2FA 框；`devicePendingApproval` 落待批准投影；`deviceRemoved` 清理本地身份；`upgradeRequired` 按 `upgrade.target` 提示对应端升级 | 按目标组件升级或走 D13 恢复码流程 |

---

## 3. 键盘快捷键、手势与无障碍规范（区分原型已验证 vs 接线实现）

| 能力 | 状态 | 详细说明 |
| --- | :---: | --- |
| `Esc` / `⌘.` 取消移除或拒绝确认 | **原型已实现** | `RemoteAccessConfirmationModalView` 与 `RemoteAccessDeviceRemovalView` 已绑定 `.keyboardShortcut(.cancelAction)`；破坏性按钮「永久移除设备」明确不设 `.defaultAction` |
| `⌘↩` 允许一次 / `⌘R` 刷新影响 | **原型已实现** | 分别绑定于确认弹窗「允许一次」与移除弹窗「刷新影响清单」 |
| macOS ≥28pt / iPhone ≥44pt 命中区 | **原型已验证（布局帧）** | `RemoteAccessPlatformStyle.minControlTarget` 约束为 macOS `28pt` / iPhone `44pt` 并配合 `.contentShape(Rectangle())`；单测除断言常量外，通过 `RemoteAccessLayoutFramesPreferenceKey` 实测渲染后的菜单栏药丸按钮布局帧高度 `>= 28pt` 与 iPhone 取消按钮布局帧高度 `>= 44pt`（真实指针/触摸命中测试待真机与正式接线验证） |
| 真实 HIG iOS AX2（33pt Body / 30pt Subheadline / 27pt Footnote）+ 等比图标列宽 + 固定 `393 × 852` 滚动 | **原型已验证** | `RemoteAccessTypographySpec` 采用 Apple `typography.md › Specifications` 精确字号表，`iconColumnWidth` 在 iOS AX2 扩展至 `53pt`（单测逐一实测全部 9 个能力 SF Symbol 宽度余量 `>= 4pt`，并实测渲染后 `terminal.operate` 图标与标题间距 `>= 7.5pt` 且不超 `393pt`）；单测在真实 `393 × 852` `NSScrollView` 中验证底部「取消请求」按钮初始完全位于视口外（`minY >= 852pt`），滚动后完整落入可见视口（`visibleViewportRect.contains(postScrollCancel)`，可见高度 `>= 44pt`） |
| 直接与多层合成 WCAG 2.1 AA 对比度（≥ 4.5:1） | **原型已验证** | `testFullWCAGAAContrastHitTargetsAndAX2IconClearance` 自动校验 `card`、`insetWell`、`menuBar`、`terminalCanvas`、7 组语义色直接落底（含结构化抽屉）及叠底、以及 `primaryInk`/`secondaryInk` 跨组合对比度 |
| VoiceOver 标签与特性 | **原型已实现** | 图标装饰标 `.accessibilityHidden(true)`；复选框标 `.isToggle` 与已勾选/未勾选值；断开按钮与可交互菜单栏胶囊带主体/计数/展开态 `accessibilityLabel`/`accessibilityValue` |
| 全局菜单栏 `远程访问 → 活跃连接…`（`⇧⌘R`）与 `⌘,` 设置入口 | **接线阶段实现（M4）** | 防刘海屏隐藏 MenuBarExtra 的必选 App 内入口 |
| 60s 倒计时 VoiceOver 分阶段播报（打开 / 剩余 15s / 超时） | **接线阶段实现（ACC-01-H）** | 避免每秒打断屏幕阅读器 |
| 原生 AppKit 悬停高亮与焦点环 | **接线阶段实现（ACC-01-H/M4）** | 接线时采用原生控件样式并保留验证通过的尺寸与对比度 |

---

## 4. 中英文核心文案对照表（`zh-Hans` / `en`）

| 位置 | 中文（`zh-Hans`） | 英文（`en`） |
| --- | --- | --- |
| 确认弹窗徽标 / 标题 | 需要你确认 / 远程访问请求 | Confirmation Needed / Remote Access Request |
| 目录主体 / 自报提示 | 目录认证主体 / 设备自报名称（仅供参考）： | Verified Directory Principal / Device-reported name (hint only): |
| 确认动作三选一 | 允许一次 / 始终允许此设备 / 拒绝 | Allow Once / Always Allow This Device / Deny |
| 锁屏拒绝标题 / 徽标 | 无法在对方 Mac 上确认 / 已立即拒绝 · 未等待 60 秒 | Cannot Confirm on Host Mac / Declined Immediately · No 60s Wait |
| 撤销范围两类 | 单人撤销 · 主人可恢复 / 整份撤销 · 不可恢复 | Recipient Revoked · Owner Can Reinstate / Share Revoked · Irreversible |
| 撤销回执两态 | 撤销已提交，等待设备确认 / 设备已确认断开 | Revocation Submitted — Awaiting Device Confirmation / Device Confirmed Disconnected |
| 跨账号中继徽标 | 跨账号共享 · 仅中继（Relay-Only） | Cross-Account · Relay-Only |
| 移除设备标题（三态） | 永久移除设备？ / 设备已永久移除 / 已取消移除设备 | Remove Device Permanently? / Device Permanently Removed / Device Removal Canceled |
| 409 提示 / 刷新 / 移除 | 移除影响已变化，未执行移除 / 刷新影响清单 / 永久移除设备 | Removal Impact Changed — Not Removed / Refresh Impact Plan / Remove Device Permanently |
| 监控引导标题 / 主按钮 | 在手机上安静查看这台 Mac 的状态？ / 开启实时状态查看 | View This Mac’s Status Quietly from Your Devices? / Enable Live Status Viewing |
| 云端上传隔离标签 | 上传监控快照到服务器（独立开关）· 独立默认关闭 | Upload Metrics Snapshots to Server (Separate) · Separate · Off by Default |
| 菜单栏名单标题 / 断开 | 正在远程访问这台 Mac / 断开 / 正在断开… / 全部断开 | Active Remote Access / Disconnect / Disconnecting… / Disconnect All |

---

## 5. 五条冻结隐私边界诚实披露与精确落位（`ACC-00-interface.md §4.4`）

以下落位表与代码中的 `RemoteAccessPrototypeScene.displayedPrivacyDisclosures` 及 `RemoteAccessConfirmationRequest.requiredPrivacyDisclosures` 1:1 同源（两端平台一致渲染并由单测保证全部 5 条均被覆盖且双语零串字）：

| # | 中文披露 | 英文披露 | 原型实际渲染落位（macOS + iPhone 一致） |
| :---: | --- | --- | --- |
| **1** | 仅中继（Relay-Only）或跨账号共享下，对端看不到本机局域网 / 公网候选地址与未授权主机指纹。 | Under Relay-Only or cross-account sharing, the peer cannot see your LAN/WAN candidate addresses or unauthorized host fingerprints. | `confirmation-guest`、`share-revocation`、`menubar-roster` |
| **2** | 中继服务器与协调服务器仍可见连接的来源 IP。 | Relay and coordination servers can still see the connection source IP. | `share-revocation` |
| **3** | 持久设备身份意味着同账号内的设备记录可被关联；仅移除设备会销毁本地身份与密钥。 | Persistent device identity means devices within the same account remain linkable; only removing the device destroys its local identity and keys. | `device-removal`、`device-removal-changed` |
| **4** | 授予已有交互 shell 可操作权限（`terminal.operate`）等同于提供当前系统用户的完整权限，不承诺关闭文件传输即实现系统用户内的文件隔离。 | Granting interactive terminal control (`terminal.operate`) provides full permissions of the local OS user; disabling file transfer does not isolate files within the shell. | `confirmation-own`、`confirmation-guest`（Mac 宿主弹窗与 iPhone 客户端等待页凡请求 `terminal.operate` 均强制显示） |
| **5** | 已送达对端或已执行的命令无法追溯擦除；在这台主机上登录账号即信任该主机持有账号令牌。 | Commands already delivered or executed cannot be retroactively erased; signing in on a host trusts that host to hold account tokens. | `share-revocation`、`device-removal`、`device-removal-changed` |

---

## 6. 原型与正式接线边界（`ACC-01-H` / M4 / M5）

- 本卡交付的全部视图均由纯内存原型控制器驱动，**零未接线可选闭包属性**，零生产控制面调用。
- `ACC-01-H` 接线时用 `SSHMonCore/RemoteAccess/Contract` 真实 wire 模型替换夹具，消费 `GET /v1/acc/confirmations`、`POST /v1/acc/confirmations/{requestId}` 与结构化错误码；M4/M5 接入 `GET /v1/acc/active-access`、`POST /v1/acc/active-access/{accessId}/disconnect`、`POST /api/v1/nodes/{nodeId}/removal-plan`、`DELETE /api/v1/nodes/{nodeId}` 及 `PUT /v1/acc/policies/account`。
- 接线时绝不修改 `NetdNotice` 或 `NetdNoticeCallout` 去混装远程访问/账号状态；两者在顶层舞台保持永久正交。
- 本目录共归档 **64 张快照**：`{macos,iphone}-{confirmation-own,confirmation-guest,interaction-unavailable,share-revocation,device-removal,device-removal-changed,metrics-onboarding,menubar-roster}-{light-default,dark-default,light-large,dark-large}.png`。
