# P2-05D / P2-06D 会话管理差距盘点

**盘点日期：2026-12-23｜只读源码审查｜未修改仓库**

依据 `PLAN.md`、`TASKS.md:49-50`、`terminal-session-management.md`、`P2-00-interface.md` 及 `BACKLOG.md:154-158`。产品行为以 12-22 审批注为准。

## 一、总体结论

| 范围 | 现状 | 主要缺口 |
|---|---|---|
| 05D Mac 本机管理 | 缺失 | 没有完整托管会话列表，分离后的进程缺少通用找回入口 |
| 06D Mac 对端管理 | 缺失 | 没有按远端节点展示、接回及管理 PTY 的入口 |
| 06D iOS 管理 | 部分 | 06C 已实现两组列表、恢复、历史、结束、忘记，仍缺真实改名、正确撤销共享、权限裁剪及部分状态处理 |
| Core / Go | 大部分已实现 | 本机及对端 list、rename、terminate 均已有真实接口，本机 SSE 已有。对端实时订阅及跨设备撤销共享存在能力边界 |
| BACKLOG 三项 | 均未完成 | Mac 后台列表、注册表与窗口选中拆分、两端移除主机清理存档 |

**最值得注意的现有问题：**

1. iOS「撤销共享」实际执行的是 `terminateRemoteActiveEntry`，只结束一个 PTY。
2. iOS「重命名」实际只修改 `target.title`，没有调用宿主 rename。
3. Mac 现有侧边栏只包含 App 已注册的会话，无法覆盖 netd 中所有后台会话。
4. iOS 通知及深链未严格按账号、宿主、PTY 联合身份匹配，找不到目标时还可能打开新的主机会话。
5. 现有「结束」在部分路径同时删除历史，与设计稿中独立的「忘记」存在语义冲突。

### 文件路径简写

以下表格的 Swift 文件省略 `.swift` 后缀，行号均为本次读取的实际源码行号。

| 简写 | 目录 |
|---|---|
| MA | `App/macOS/App/` |
| MW | `App/macOS/Workbench/` |
| MT | `App/macOS/Terminal/` |
| MM | `App/macOS/Mesh/` |
| IC | `App/iOS/Cockpit/` |
| IT | `App/iOS/Terminal/` |
| IS | `App/iOS/Stores/` |
| CC | `Packages/SSHMonKit/Sources/SSHMonCore/Connection/` |
| CT | `Packages/SSHMonKit/Sources/SSHMonCore/Terminal/` |

「—」表示未发现需要新增的后端能力。估计改动文件仅列涉及范围，不代表设计方案。

---

## 二、设计稿 §2 入口与统一恢复

| 行为 | 平台 | 现状：已实现 / 部分 / 缺失（文件:行） | 缺的后端能力 | 估计改动文件 |
|---|---|---|---|---|
| 静默恢复上次窗口、标签顺序、分屏树 | Mac | 已实现。MA/AppModel+TerminalColdRestore:13-146、281-375，CT/TerminalSplitTree:14 | — | — |
| 前台先出本地存档，立即附着 | Mac | 部分。MT/Session/MacTerminalColdRestoreCoordinator:82-110、298-312 已区分恢复模式，但生成恢复计划前等待本机 list | — | MacTerminalColdRestoreCoordinator、AppModel+TerminalColdRestore |
| 后台标签只显示存档，切入再附着 | Mac | 已实现。MacTerminalColdRestoreCoordinator:305-312，MW/WorkbenchWindowController:125-137，MW/LocalPTYSession:308-310 | — | — |
| 不自动新建重复 Shell，不自动恢复孤儿 PTY | Mac | 已实现。MacTerminalColdRestoreCoordinator:204-247、290-312 | — | — |
| 位置 → 这台 Mac，列出全部本机托管会话 | Mac | 缺失。MW/WorkbenchSidebarView:53-66、122-146 仅展示已有工作台会话 | 本机 list、SSE 均已有 | WorkbenchSidebarView、WorkbenchRootView+Sidebar、WorkbenchSidebarRows、WorkbenchModels |
| 位置 → 远端节点，列出对端托管会话 | Mac | 缺失。WorkbenchSidebarView:141-146 仅有节点行 | 对端 list 已有，实时订阅未提供 | 同上、AppModel+WorkbenchActions |
| 已打开聚焦，未打开接回，访客仅管理 | Mac | 部分。MA/AppModel+WorkbenchActions:284，MT/Session/AppModel+TerminalFeatures:118-160 已能聚焦已打开目标，缺管理列表接回 | 已有 `.observe`、PTY 管理及访客隔离 | AppModel+WorkbenchActions、AppModel+WorkbenchSessions、WorkbenchRootView+Sidebar |
| 对端离线保留只读存档及 PTY ID | Mac | 部分。MacTerminalColdRestoreCoordinator:237-247、298-312 未将对端缺席直接判为退出，无节点离线列表 | — | MacTerminalColdRestoreCoordinator、WorkbenchSidebarRows |
| 复用现有终端 Tab，分正在进行、上次画面 | iOS | 已实现。App/iOS/SSHMonIOSApp:390-391、424-425，IC/CockpitTerminalsView:95-163 | — | — |
| 活会话接回，历史只读打开 | iOS | 已实现。IS/TerminalStore+Recovery:101-216，IT/TerminalRecoveryPolicyModels:272-312 | — | — |
| `+` 明确新建 Shell，不自动复用 | iOS | 已实现。CockpitTerminalsView:211-238，IT/NewSessionSheet:245-261、329-340，IS/TerminalStore:185-193 | — | — |
| 新建终端明确创建新 Shell | Mac | 已实现。MA/ApplicationDelegate+MainMenu:43-54，MW/WorkbenchCommandRouter:171-187，MA/AppModel+WorkbenchSessions:285-340 | — | — |
| 收件箱点按与终端列表共用恢复 | iOS | 部分。IC/CockpitInboxView:319-349 已共用恢复动作，审批及摘要仍走其他标识入口 `:293-294` | 完整恢复目标身份未贯通 | CockpitInboxView、MobileAppModel+Cockpit |
| 通知、工作区深链汇聚到同一恢复入口 | iOS | 部分。IC/MobileAppModel+Cockpit:227、288-338、375-429，按 UUID 或 PTY 单字段匹配，存在按节点新开的回退 | 通知缺完整账号及 PTY 目标字段 | MobileAppModel+Cockpit、CockpitAutopilotModels |
| 通知、审批、深链统一恢复 | Mac | 部分。MT/Session/AppModel+TerminalFeatures:60-64、118-160，MA/ApplicationDelegate:238-247，仅支持现有窗口定位或主机选择 | 通知缺完整托管身份 | AppModel+TerminalFeatures、RuntimeOptions、ApplicationDelegate |
| 身份不符、账号切换、授权撤销时拒显旧档 | 两端 | 部分。MacTerminalColdRestoreCoordinator:77-92、221-235，IS/TerminalStore+ColdRestore:11-31、44-61，已有账号隔离，外部入口校验及统一拒绝提示不完整 | 缺跨入口完整身份信息，现有存档授权机制可用 | 两端恢复及通知相关文件 |
| 实时会话与存档按 `(hostNodeID, ptySessionID)` 去重 | iOS | 已实现主要路径。IT/TerminalRecoveryPolicyModels:197-269，IS/TerminalStore+ColdRestore:292-340 | — | — |
| 同上 | Mac | 缺失。MacTerminalColdRestoreCoordinator:99-102、221-224 现按本机 PTY ID、布局 session UUID 处理，无统一管理列表 | — | MacTerminalColdRestoreCoordinator、WorkbenchModels、列表相关文件 |

---

## 三、设计稿 §3.2 iOS 两组及历史只读

| 行为 | 平台 | 现状：已实现 / 部分 / 缺失（文件:行） | 缺的后端能力 | 估计改动文件 |
|---|---|---|---|---|
| 保留四个顶级 Tab | iOS | 部分。SSHMonIOSApp:385-403、420-434，传统界面四个，iOS 26+ 另有 Search Tab，收件箱名称为「待处理」 | — | SSHMonIOSApp |
| 标准列表行、顶部 `+` | iOS | 已实现。CockpitTerminalsView:125-163、206-219，IT/TerminalRecoveryEntryRows:65-74 | — | — |
| 正在进行仅展示同账号可接回 PTY 和主人可管理访客 | iOS | 部分。IS/TerminalStore+Recovery:44-76，IS/TerminalStore+ColdRestore:358-389 还会列出已打开的 `.inProcess`、`.unknown`，离线存档也进入活动组 | 宿主已有可见性检查，缺明确的列表调用方角色信息 | TerminalStore+Recovery、TerminalStore+ColdRestore、TerminalRecoveryPolicyModels |
| 展示会话名，OSC 独立副标题 | iOS | 部分。TerminalRecoveryEntryRows:53-59、81，TerminalStore+ColdRestore:385、398-405，后台行无 OSC，打开行名称可能优先于宿主名称 | PTYSessionInfo 未提供独立 OSC 标题 | TerminalRecoveryEntryRows、TerminalStore+ColdRestore、TerminalRecoveryPolicyModels |
| 设备名、路由、运行时长 | iOS | 部分。TerminalRecoveryEntryRows:53-59、148-185，TerminalStore+ColdRestore:385-409，已打开行 `startedAt=nil`，访客行隐藏路由 | 已有 route、createdAt、opener | TerminalRecoveryEntryRows、TerminalStore+ColdRestore |
| 控制、旁观、共享到期状态 | iOS | 部分。TerminalRecoveryEntryRows:25-47，TerminalStore+ColdRestore:407-409，后台行未使用 attachments | 已有 attachments、shareExpiresAt，缺稳定设备身份用于精确判断本机 | TerminalRecoveryEntryRows、MobileTerminalSessionContracts、TerminalStore+ColdRestore |
| 点击接回原 PTY，已打开直接聚焦 | iOS | 已实现。TerminalStore+Recovery:101-165，使用 `.observe`，无重复创建 | — | — |
| 左滑、长按按能力显示操作 | iOS | 部分。IT/TerminalRecoveryActionModifiers:277-362，已有结束、忘记、分离、撤销入口，缺改名，部分权限错误 | rename 已有 | TerminalRecoveryActionModifiers、TerminalRecoveryPolicyModels |
| 真正重命名宿主会话 | iOS | 缺失。IT/MobileFullScreenTerminalView:164-166 只赋值本地标题 | `PTYSessionService.rename` 已有 | MobileFullScreenTerminalView、TerminalTabStrip、TerminalStore+Recovery、MobileTerminalSessionContracts |
| 上次画面列出直连 SSH 和已结束托管存档 | iOS | 部分。TerminalStore+ColdRestore:311-348，能区分直连和远端，但在线列表缺席时也进入历史组 | 退出信息回收后不能再查询退出码 | TerminalStore+ColdRestore |
| 历史行名称、时间、来源、存档图标 | iOS | 部分。TerminalRecoveryEntryRows:191-223，已有名称、时间、图标，来源依赖布局提示，缺失时仅显示通用描述 | 存档缺稳定原始 serverID | TerminalRecoveryEntryRows、TerminalStore+ColdRestore |
| 历史只读，不自动连接 | iOS | 已实现。TerminalStore+Recovery:168-216，使用 `InactiveHistoryTerminalTransport` 和 `.historyOnly` | — | — |
| 状态条显示只读及保存时间 | iOS | 部分。IT/TerminalSessionStatePresentation:223-229，IT/TerminalSessionStateControls:31-35，只读状态有，普通历史状态未展示保存时间 | — | TerminalSessionStatePresentation、TerminalSessionStateControls |
| 隐藏键盘输入及申请控制 | iOS | 已实现主要路径。IT/TerminalSessionPage:152、213-220、365，IT/TerminalTabStrip:325-339 | — | — |
| 搜索、复制选区、忘记历史 | iOS | 部分。TerminalSessionPage:213-220，IT/TerminalSessionStateSheets:69-111，TerminalTabStrip:363-369，忘记在菜单中，历史操作栏无直接入口 | — | TerminalSessionStateSheets、TerminalSessionPage |
| 明确提示重连将创建新 Shell，不补发旧输入 | iOS | 已实现。TerminalSessionStateSheets:17-19，TerminalStore+Recovery:219-244，新 Core、`restoring:nil`、`.new` | — | — |
| 离线历史或未知目标不能冒充可重连 | iOS | 部分。TerminalStore+ColdRestore:339-347、429-443，存在依赖布局提示及占位目标的情况 | 缺部分历史目标的稳定主机映射 | TerminalStore+ColdRestore、TerminalStore+Recovery |

---

## 四、设计稿 §3.3 Mac 本机与远端列表

| 行为 | 平台 | 现状：已实现 / 部分 / 缺失（文件:行） | 缺的后端能力 | 估计改动文件 |
|---|---|---|---|---|
| 侧边栏位置分组，本机与远端同构，最多两级 | Mac | 缺失。MW/WorkbenchSidebarView:95-146 当前为 Bot、独立终端、节点等区域 | — | WorkbenchSidebarView、WorkbenchRootView+Sidebar |
| 列出本机 Shell、SSHCore、OpenSSH、共享访客 | Mac | 缺失。MacTerminalColdRestoreCoordinator:98 只在冷恢复读取本机列表 | GET 已有，访客元数据已有 | WorkbenchModels、WorkbenchSidebarView、WorkbenchSidebarRows |
| 本机订阅 PTY 变化，不轮询 | Mac | 部分。CC/ConnectionEventStore+Streams:27、74-77、96 已具备状态流，App 列表未消费 | — | 工作台会话状态及列表相关文件 |
| 对端节点列表及操作后刷新 | Mac | 缺失。MW/WorkbenchRootView+Sidebar:59-73 未接对端 `ptySessions.list` | 对端 GET 已有 | WorkbenchRootView+Sidebar、AppModel+WorkbenchActions |
| 用户命名为主，OSC 不覆盖 | Mac | 缺失。MW/WorkbenchModels:251-260 使用工作台标题、命令、目录，未接宿主命名 | 宿主 name 已有，独立 OSC 字段缺失 | WorkbenchModels、WorkbenchSidebarRows、LocalPTYSession、SSHTerminalSession |
| 已打开标签编号、后台运行徽标 | Mac | 缺失。WorkbenchSidebarRows:7-63 只显示工作台会话状态 | — | WorkbenchSidebarRows、WorkbenchModels |
| 运行时长、结束状态、退出码 | Mac | 缺失。WorkbenchSidebarRows:17-23 无完整托管状态 | createdAt、exited、exitCode 已有，回收后无退出码 | WorkbenchSidebarRows、WorkbenchModels |
| 本机控制、其他设备控制、旁观数量、访客到期 | Mac | 缺失。WorkbenchSidebarRows:17-23 | attachments 已有，缺稳定设备标识 | WorkbenchSidebarRows、WorkbenchModels |
| 每条会话 `RouteBadgeView`，可展开详情 | Mac | 部分。WorkbenchSidebarRows:239 是节点徽标，MW/WorkbenchTopBar:119 是当前终端徽标 | route 已有 | WorkbenchSidebarRows |
| 已开标签直接聚焦，含不同窗口和分屏 | Mac | 部分。AppModel+WorkbenchActions:284，AppModel+TerminalFeatures:118-160，缺从托管身份到现有标签的完整匹配 | — | AppModel+WorkbenchActions、AppModel+TerminalFeatures、WorkbenchState |
| 后台 PTY 在新标签 `.observe` 接回 | Mac | 部分。CT/AirTTYLocalPTYSessionController:230-249、377-388，MT/Session/SSHTerminalSession+Connection:136，已有附着能力，无通用列表入口 | — | AppModel+WorkbenchSessions、LocalPTYSession、AppModel+TerminalColdRestore |
| 重命名表单、预填、Return 保存、Esc 取消 | Mac | 缺失。WorkbenchSidebarRows:7-63 未提供，CC/PTYSessionService:104-109 已支持真实改名 | — | WorkbenchSidebarRows、WorkbenchModels、工作台管理相关文件 |
| 结束必确认，说明所有设备断开及未保存工作风险 | Mac | 部分。MT/Session/MacTerminalCloseConfirmation:77-119 已有标签关闭确认，无后台列表结束确认，文案未完全覆盖 | terminate 已有 | MacTerminalCloseConfirmation、WorkbenchSidebarRows |
| 结束按钮破坏性，取消安全，Return 不默认结束 | Mac | 已实现现有确认路径。MacTerminalCloseConfirmation:85-89、107-119 | — | 后台列表确认入口 |
| 拒绝后保留会话与存档，原行提示原因 | Mac | 部分。CT/TerminalSessionLifecycle:326-342，MT/Views/TerminalSessionStatusBanner:179，已有 Core 及终端提示，无列表行提示 | — | WorkbenchSidebarRows、会话管理状态相关文件 |
| 活会话忘记，默认仅删除历史，可同时结束 | Mac | 部分。MacTerminalCloseConfirmation:121-147，MA/AppModel+WorkbenchSessions:212-250，已打开标签支持，未打开列表缺失 | Core 支持两种 forget，未打开目标缺 App 接线 | MacTerminalCloseConfirmation、AppModel+WorkbenchSessions、AppModel+TerminalTabLifecycle |
| 已结束或直连存档忘记，明确不可恢复 | Mac | 部分。MacTerminalCloseConfirmation:137-146，缺独立历史列表及未打开存档操作 | — | 同上、工作台列表相关文件 |
| 删除失败只重试删除，不再次杀进程 | Mac | 部分。CT/TerminalSessionLifecycle:291-305，MA/AppModel+TerminalTabLifecycle:135-155，MW/WorkbenchLocalTerminalPane:218，已有终端级重试 | — | WorkbenchSidebarRows、列表状态相关文件 |
| 访客仅管理，禁止接回及预览 | Mac | 部分。`mesh/ptyhost/caller.go:87-96` 已禁止主人附着，无访客管理行 | — | WorkbenchSidebarRows、WorkbenchModels |
| 访客确认后撤销共享 | Mac | 部分。MM/MeshDaemonController+PeersAndShares:337-347 已有独立共享撤销能力，无会话列表接线 | 对端宿主立即撤销的确认能力未明确 | WorkbenchSidebarRows、MeshDaemonController+PeersAndShares |
| ⌘W 结束进程，分离独立 | Mac | 已实现主要活会话路径。MW/WorkbenchCommandRouter:365-382，MA/AppModel+TerminalTabLifecycle:23-66，AppModel+WorkbenchSessions:142-204 | — | 未附着及历史标签语义待裁定 |

---

## 五、设计稿 §4 托管能力矩阵

以下按生产代码实际可达能力判定。表中「部分」包含已有底层能力但页面未接通的情况。

| 行为 | 平台 | 现状：已实现 / 部分 / 缺失（文件:行） | 缺的后端能力 | 估计改动文件 |
|---|---|---|---|---|
| `.localDaemon` 跨重启续接、存档真实 PTY ID | Mac | 已实现。MT/Session/MacTrustedIdentityProvider:23-38，CT/TerminalSessionCheckpointController:189，MacTerminalColdRestoreCoordinator:298-312 | — | — |
| `.localDaemon` 接回、聚焦、归档后查看画面 | Mac | 部分。AppModel+TerminalColdRestore:179-227，缺未打开列表入口 | — | 工作台列表、AppModel+WorkbenchSessions |
| `.localDaemon` 仅已结束时允许新 Shell | Mac | 部分。SSHTerminalSession+Connection:72-90，`.failed` 也允许 `.start`，未严格等同于确认退出 | — | SSHTerminalSession+Connection、WorkbenchLocalTerminalPane |
| `.localDaemon` 改名、结束、忘记，隐藏撤销共享 | Mac | 部分。AppModel+WorkbenchSessions:142-250，已打开支持结束和忘记，缺托管改名及后台管理 | — | 工作台管理相关文件 |
| `.peerDaemon` 真实 PTY ID、跨重启续接 | 两端 | 已实现。MacTrustedIdentityProvider:23-26，IT/MobileTerminalTrustAndHosting:132-157，TerminalStore+ColdRestore:155-166 | — | — |
| `.peerDaemon` 接回、聚焦、查看历史 | 两端 | 部分。iOS TerminalStore+Recovery:101-216 已有，Mac 缺列表 | — | Mac 工作台相关文件 |
| `.peerDaemon` 仅已结束允许重连新 Shell | 两端 | 部分。TerminalStore+ColdRestore:329-339 以成功列举且无活会话判断可重连，Mac 也存在失败状态允许新建 | 退出回收后缺独立退出证明 | 两端恢复及重连相关文件 |
| `.peerDaemon` 改名 | 两端 | 缺失。CC/PTYSessionService:104 已有实现，两端无真实生产调用 | — | 两端行操作、标签及 Store |
| `.peerDaemon` 结束、忘记，隐藏撤销共享 | 两端 | 部分。TerminalRecoveryPolicyModels:145-159，TerminalStore+Recovery:279-323，Mac 缺后台列表 | — | 两端列表相关文件 |
| 共享访客禁止接回、聚焦、查看、重连、忘记 | 两端 | 部分。iOS TerminalRecoveryPolicyModels:126-138 已裁剪，Mac 缺行；Go 已禁止主人附着 | — | Mac 列表、iOS 角色判定 |
| 共享访客隐藏重命名 | 两端 | 部分。iOS 列表无改名，Go 实际允许主人管理时改名，Mac 未接入 | 契约与审批矩阵冲突 | 两端能力判定文件 |
| 共享访客允许确认结束 | 两端 | 缺失。iOS TerminalRecoveryPolicyModels:132 明确 `canTerminate:false`，Mac 无入口 | terminate 已可用 | TerminalRecoveryPolicyModels、TerminalRecoveryActionModifiers、Mac 列表 |
| 共享访客允许确认撤销共享 | 两端 | 部分。iOS TerminalRecoveryActionModifiers:173-179 错接 terminate，Mac 仅共享设置有真实撤销 | iOS 缺真实撤销调用能力及 shareID 传递 | 两端列表、MobileTerminalSessionContracts、TerminalStore+Recovery |
| `.inProcess` 不承诺续接，存档 PTY ID 为 nil | 两端 | 已实现。CT/TerminalSessionCheckpointScheduler:54-58，MacTrustedIdentityProvider:28-38，MobileTerminalTrustAndHosting:151-157 | — | — |
| `.inProcess` 只读历史、显式新建、确认忘记 | 两端 | 部分。iOS TerminalStore+Recovery:168-244，Mac WorkbenchLocalTerminalPane:195-198、SSHTerminalSession+Connection:72-111，历史入口覆盖不完整 | — | 两端历史入口相关文件 |
| `.inProcess` 隐藏接回、改名、结束、撤销 | 两端 | 部分。TerminalRecoveryPolicyModels:145-149 已打开仍可聚焦和选择运行中忘记；IT/TerminalSessionTabItem:96-99 无条件显示改名；Mac 部分菜单按连接状态判断 | — | TerminalRecoveryPolicyModels、TerminalSessionTabItem、TerminalAppearanceMenuButton、TerminalTabChip |
| `.unknown` 禁止续接和新建存档 | 两端 | 已实现核心限制。CT/TerminalCheckpointPermits:38-53 | — | — |
| `.unknown` 或未登录不展示旧档，仅显示合法新建 | 两端 | 部分。TerminalStore+Recovery:16-26 无信任仍构造已打开活动行，TerminalRecoveryPolicyModels:145-149 按 isOpen 放行部分能力 | — | TerminalStore+Recovery、TerminalRecoveryPolicyModels、Mac 菜单相关文件 |
| 所有入口隐藏不支持操作，不以置灰替代 | 两端 | 部分。iOS 有集中能力判定但标签菜单遗漏，Mac MT/Views/TerminalAppearanceMenuButton:51-100、TerminalTabChip:217-228 仍主要按状态判断 | — | 两端行操作、标签菜单、命令入口 |

---

## 六、设计稿 §5 空、加载、离线及错误

| 行为 | 平台 | 现状：已实现 / 部分 / 缺失（文件:行） | 缺的后端能力 | 估计改动文件 |
|---|---|---|---|---|
| 空列表图标、标题、说明、新建按钮 | Mac | 缺失。WorkbenchSidebarView:122-146 无托管管理空态 | — | WorkbenchSidebarView、WorkbenchSidebarRows |
| 同上 | iOS | 部分。CockpitTerminalsView:190-204 已有标准空态，但只有最近目标、节点、主机也为空才显示 | — | CockpitTerminalsView |
| 加载时保留框架，顶部进度及说明 | Mac | 缺失。WorkbenchSidebarView:122-146 | — | 工作台列表相关文件 |
| 同上 | iOS | 已实现。CockpitTerminalsView:95-97，TerminalRecoveryEntryRows:315-329 | — | — |
| 已校验存档优先出现，不等待全部远端请求 | iOS | 部分。TerminalStore+Recovery:29-98 先读存档，再逐节点请求，最后整体发布 snapshot | — | TerminalStore+Recovery |
| 已校验存档优先出现，加载不阻断新建 | Mac | 部分。MacTerminalColdRestoreCoordinator:82-110，已有本地读取，无管理列表加载态 | — | MacTerminalColdRestoreCoordinator、工作台列表 |
| 离线非阻断横幅、重试 | iOS | 已实现。CockpitTerminalsView:98-103，TerminalRecoveryEntryRows:255-313 | — | — |
| 离线保留 PTY ID，提供只读画面，不判退出 | iOS | 已实现主要路径。TerminalStore+Recovery:72-86，TerminalStore+ColdRestore:314-327，TerminalRecoveryPolicyModels:286-312 | — | 离线分组归属待裁定 |
| 离线横幅、重试、存档入口、本机仍可新建 | Mac | 缺失管理页状态。MacTerminalColdRestoreCoordinator:298-312 已有部分保守恢复逻辑 | — | WorkbenchSidebarView、WorkbenchSidebarRows |
| `.denied` 保留会话和存档，原行解释原因 | iOS | 部分。TerminalRecoveryActionModifiers:209-220、229-268，错误显示在统一反馈区，未绑定原行 | — | TerminalRecoveryActionModifiers、TerminalRecoveryEntryRows |
| 同上 | Mac | 部分。TerminalSessionStatusBanner:179，WorkbenchLocalTerminalPane:203，已有终端内反馈，无管理行 | — | WorkbenchSidebarRows |
| `.removalFailed` 区分进程已结束与未确认 | iOS | 部分。TerminalRecoveryActionModifiers:21-42、187-220，已有结果区分，未确认分支仅显示「删除失败」 | — | TerminalRecoveryActionModifiers |
| 删除失败保留状态，重试仅删目标存档 | iOS | 部分。TerminalRecoveryActionModifiers:187-205，TerminalStore+Recovery:331-385，已有安全重试，但页面仅持有单个 pendingRemovalRetry，未按行保留 | — | TerminalRecoveryActionModifiers、TerminalRecoveryEntryRows |
| 同上 | Mac | 部分。AppModel+TerminalTabLifecycle:135-155，TerminalSessionStatusBanner:189，WorkbenchLocalTerminalPane:218，缺管理列表级状态 | — | 工作台列表及管理状态相关文件 |
| 「需要你」只用于外部请求 | 两端 | 已实现现有终端状态路径。TerminalSessionStatePresentation:59、81、365，TerminalSessionStatusBanner:12，WorkbenchLocalTerminalPane:11 | — | 新管理列表仍需遵守 |

---

## 七、BACKLOG 三项

| 行为 | 平台 | 现状：已实现 / 部分 / 缺失（文件:行） | 缺的后端能力 | 估计改动文件 |
|---|---|---|---|---|
| 分离后从后台会话列表重新接回 | Mac | **缺失**。BACKLOG:157，AppModel+WorkbenchSessions:200-209，AppModel+TerminalTabLifecycle:63-69，SSHTerminalSession+Lifecycle:126-127 已提示检查后台列表，但列表不存在 | list、SSE、attachExisting 已有 | WorkbenchSidebarView、WorkbenchSidebarRows、WorkbenchModels、AppModel+WorkbenchSessions |
| WorkbenchState 注册表与窗口选中拆分，副窗口新建不影响主窗口 | Mac | **缺失，P1**。BACKLOG:158，MW/WorkbenchState:138-139、174-181 同时持有选中与注册表，AppModel+WorkbenchSessions:48、285-299 存在共享选中写入 | — | WorkbenchState、AppModel+WorkbenchSessions、AppModel+WorkbenchActions、AppModel+TerminalColdRestore、WorkbenchWindowController、WorkbenchRootView |
| 移除主机一并忘记存档 | Mac | **缺失**。MA/AppModel+ServerManagement:289-311，MA/AppModel+WorkspaceSessions:423-438 只清理当前会话等状态；冷恢复 `MacTerminalColdRestoreCoordinator:221` 跳过未知主机，磁盘存档仍在 | Core 无按 serverID 删除存档的现成能力 | AppModel+ServerManagement、AppModel+WorkspaceSessions、AppModel+TerminalColdRestore、MacWorkspaceLayoutStore、TerminalCheckpointStore |
| 移除主机一并忘记存档 | iOS | **缺失**。App/iOS/MobileAppModel:370-377，IS/FleetStore:397-400，TerminalStore+ColdRestore:155-168、413-426，移除后仍可按节点构造恢复目标 | 同上，存档与主机关联不完整 | MobileAppModel、FleetStore、TerminalStore+ColdRestore、TerminalStore+Recovery、TerminalWorkspaceLayoutStore、TerminalCheckpointStore |

共同限制：`CT/TerminalCheckpoint:4-18` 的存档元数据包含 `sessionID`、`accountID`、`hostNodeID`、`ptySessionID`，没有原始 `serverID`。`CT/TerminalCheckpointStore:123-135` 已提供受许可的单条删除和账号级全部删除。

---

## 八、现有旧入口及删除范围

### 8.1 明确需要移除的旧行为

| 平台 | 旧入口 / 行为 | 文件:行 | 删除范围 |
|---|---|---|---|
| Mac | 侧边栏现有独立终端列表承担全部会话管理 | MW/WorkbenchSidebarView:53-66、122-130，WorkbenchRootView+Sidebar:59-67，WorkbenchSidebarRows:7-63 | 被审批后托管列表取代的旧管理展示及操作逻辑 |
| Mac | 共享注册表同时写入主窗口选中 | MA/AppModel+WorkbenchSessions:48、285-299 | 注册会话时附带改写主窗口选中的行为 |
| iOS | 只修改本地标题的重命名 | IT/MobileFullScreenTerminalView:164-166，TerminalTabStrip:168-176，TerminalSessionTabItem:96-99 | 本地赋值冒充托管改名的路径，以及不支持类型的改名入口 |
| iOS | 撤销共享实际结束单个 PTY | IT/TerminalRecoveryActionModifiers:173-179，IS/TerminalStore+Recovery:306-323 | `.confirmRevokeShare` 与 terminate 共用执行路径 |
| iOS | 深链按单字段找会话，失败后按节点打开终端 | IC/MobileAppModel+Cockpit:375-429 | 会话恢复请求中的不完整匹配及新开回退 |
| iOS | 搜索页直接枚举当前进程 sessions 并赋值选中 | App/iOS/Fleet/List/FleetSearchTabView:18-19、52-53 | 绕过统一恢复和能力判定的会话选择路径 |
| 两端 | 按连接状态或 isOpen 直接放行管理操作 | MT/Views/TerminalAppearanceMenuButton:51-100、TerminalTabChip:217-228，IT/TerminalRecoveryPolicyModels:145-149 | 与托管矩阵冲突的操作分支 |

### 8.2 存在重复或旧代码，但删除范围需要确认

| 入口 | 文件:行 | 盘点结论 |
|---|---|---|
| 另一套 iOS 终端工作区列表 `MobileTerminalWorkspaceView` | IT/TerminalWorkspaceView:4、73-178 | 本次生产调用搜索只发现预览引用，正式 Tab 使用 CockpitTerminalsView，属于重复页面候选 |
| iOS 最近终端入口 | IC/CockpitInboxView:319-349 | 已使用统一恢复动作，属于设计要求保留的入口 |
| Mac 标签菜单、右键、菜单栏、命令面板 | MT/Views/TerminalTabChip:217-228、TerminalAppearanceMenuButton:73-99、MT/TerminalView/SSHShellView+ContextMenu:177-180、MA/ApplicationDelegate+MainMenuBuilder:71-72、MT/CommandPalette/TerminalCommandPaletteController+Items:389-409 | 入口本身仍符合快捷操作要求，需要清理的是不一致的能力判断 |
| Mac 共享设置撤销入口 | MM/Views/MeshNetworkView+SharesAndPolicy:284 | 已真实调用共享撤销，不能当作旧假按钮删除 |
| 旧 `PersistentPTYSessionStore`、`PersistentPTYSessionRecord` | `docs/refactor/dispatch/P2-0506-plan-codex.last.md:202` | 本次生产源码搜索未发现残留实现 |
| `/v1/agent/local-pty` | `mesh/netd/agent_broker_control.go:505`，`MeshIPCClient+LocalPTY.swift:83` | 当前 POST 仍负责真实本机进程创建，不属于待删除管理接口 |

---

## 九、Go / 协议侧接口盘点

### 9.1 已有真实接口

| 能力 | 路由 / 契约 | JSON 字段 | 实现证据 |
|---|---|---|---|
| 本机、对端会话列表 | `GET /v1/conn/pty-sessions?peerNodeId=...` | 响应 `{sessions:[PTYSessionInfo]}` | `mesh/connsvc/http_routes.go:19`、`http_pty_sessions.go:19-41、67-71、99-145` |
| 本机、对端重命名 | `PATCH /v1/conn/pty-sessions/{id}?peerNodeId=...` | 请求 `{name}`，响应完整 PTYSessionInfo | `http_pty_sessions.go:42-54、72-77`，`mesh/ptyhost/info.go:118-142` |
| 本机、对端结束 | `DELETE /v1/conn/pty-sessions/{id}?peerNodeId=...` | 无 body，成功 204，失败含错误码及拒绝原因 | `http_pty_sessions.go:40-41、78-95`，`mesh/ptyhost/ctrl.go:93-111` |
| 本机实时订阅 | `GET /v1/conn/events` | `ptySession` 完整信息，`ptySessionRemoved` 为 `{ptySessionId}` | `mesh/connsvc/events.go:62-67`、`service.go:147-149`，CC/ConnectionEventStore+Streams:74-77、96 |
| 对端管理转发 | `PEER_PTY_CTRL` | `list_info`、`rename_session`、`terminate_session` | `mesh/connsvc/http_pty_sessions.go:121-145`，`mesh/proto/pty_info.go:40-45` |
| 共享访客列表 | 与普通 PTY 列表共用 | `opener.kind`、`deviceName`、`shareId`、`shareLabel`、`shareExpiresAt` | `mesh/proto/pty_info.go:30-35`，`mesh/ptyhost/info.go:95-115` |
| 访客隔离 | 宿主授权判定 | 主人可查看管理信息，不能附着访客终端 | `mesh/ptyhost/caller.go:67-96` |
| 本机 netd 撤销共享 | `POST /v1/shares/revoke` | 请求 `{shareId}`，响应 `{ok:true}` | `mesh/netd/control.go:413-434` |
| 服务端撤销共享 | `POST /api/v1/shares/{id}/revoke` | 请求 `{}`，响应 `{ok:true}` | `mesh/server/server.go:518`、`handlers_shares.go:447-464` |
| 撤销单份授权 | `POST /v1/grants/revoke` | 请求 `{grantId}` | `mesh/netd/control.go:437-449` |
| Swift 会话管理服务 | `PTYSessionService` | `list(peerNodeID:)`、`rename(...)`、`terminate(...)` | CC/PTYSessionService:3-21、89-115 |

**现有 PTYSessionInfo 字段**，见 `mesh/proto/pty_info.go:5-35`、`CC/PTYSessionService.swift:23-70`。

```text
ptySessionId
shellGeneration
name
nameIsDefault
opener {
    kind, deviceName, shareId, shareLabel, shareExpiresAt
}
route
serverId
labels
attachments[] {
    deviceName, isController
}
cols, rows
baseOffset, currentOffset
exited, exitCode
createdAt, lastActivityAt, detachedAt
```

因此，**本机列表、对端列表、重命名、结束、共享访客元数据均无需重新定义 Go 路由。**

### 9.2 缺失或存在边界的契约能力

仅列缺口，未拟定新路由或 JSON 契约。

| 能力 | 涉及现有路由 | 缺失或不足的字段 / 语义 | 判定 |
|---|---|---|---|
| 对端 PTY 实时订阅 | `/v1/conn/events` | 无对端订阅参数、无事件所属 `hostNodeId`，删除事件只有 `ptySessionId` | 缺失，但现有接口卡只要求对端打开和操作后拉取 |
| 对端宿主立即撤销共享并确认 | `/v1/shares/revoke`、`/api/v1/shares/{id}/revoke` | 本地撤销请求只有 `shareId`，无目标 `peerNodeId` 或对端已停止访问的确认结果 | 部分，需要区分服务端撤销和对端实际生效 |
| iOS 真实撤销共享 | `/v1/shares/revoke` | Swift `PTYSessionService` 无 revokeShare，活动行未保留 `shareId` | Swift 接口及接线缺口，现有 Go 共享路由已存在 |
| 后台会话 OSC 副标题 | `/v1/conn/pty-sessions` | 无独立 OSC 标题字段 | 缺失 |
| 精确识别本机控制者 | 同上 | `attachments` 只有 `deviceName`、`isController`，无稳定设备身份或当前调用方标记 | 部分 |
| 主人管理视角与实际访客视角 | 同上 | `opener.kind=share` 只说明谁开启，未明确当前列表调用方身份及管理权限 | 部分 |
| 区分撤销整份共享与单个访客授权 | 同上、`/v1/grants/revoke` | PTY opener 提供 `shareId`，未提供 `grantId` | 若要求单访客撤权则缺失 |
| 已回收会话的退出信息 | `/v1/conn/pty-sessions` | PTY 回收后不再列举，存档没有 `exitCode`、明确退出结果 | 部分 |
| 通知及深链恢复身份 | App 通知载荷及相关服务端事件 | 现有通知主要是 `sessionID`、`nodeID`，缺完整 `accountID`、`hostNodeID`、`ptySessionID` 联合身份 | 缺失完整贯通 |
| 按主机清理历史存档 | Core 本地存档契约 | `TerminalCheckpoint` 无原始 `serverID`，当前主要依赖布局提示 | Core 契约能力不足，无需 Go 路由 |

另有一项实际风险：`mesh/netd/control.go:425-434` 在本地执行撤销后，仅当取得有效服务端访问条件时尝试服务端撤销，现有 `{ok:true}` 无法单独证明对端已完成撤权。

---

## 十、需要 Claude 裁定的规格冲突

| 编号 | 设计要求 | 现有架构 / 契约 | 需要裁定的内容 |
|---|---|---|---|
| C1 | Mac 远端节点管理标注 06D | `dispatch/P2-0506-plan-codex.last.md:141、193` 将 05D 定为 Mac，06D 定为 iOS | Mac 远端列表的任务归属 |
| C2 | 远端与本机同构，避免轮询 | `P2-00-interface.md:827` 明确本机 SSE、对端打开及操作后拉取 | 是否要求新增对端实时订阅 |
| C3 | 主人管理共享访客时隐藏改名 | `P2-00-interface.md:823` 明确主人可以改名，Go `ctrl.go:93-106` 同样允许 | 以审批矩阵隐藏，还是调整既有权限规格 |
| C4 | 共享访客可结束、撤销共享 | 当前 iOS 隐藏结束，将撤销映射为结束 PTY | 撤销对象是整份共享码、单个 grant，还是单个会话 |
| C5 | 结束与忘记是独立动作 | Mac `AppModel+TerminalTabLifecycle:44-53` 和 iOS `TerminalRecoveryActionModifiers:125-143` 部分结束路径使用 terminating forget | 单独结束后是否必须保留历史 |
| C6 | ⌘W 结束进程，忘记必须确认 | `SSHTerminalSession+Lifecycle:91-105` 历史或已退出标签关闭可能直接忘记存档 | 历史标签的 ⌘W 是否仅关闭展示 |
| C7 | 旁观者结束可能被拒 | `mesh/ptyhost/caller.go:84-85` 管理权限独立于控制权，`attach_input.go:174-183` 流内关闭则要求控制者 | 列表管理结束与终端内关闭是否允许不同权限 |
| C8 | 正在进行仅列可接回托管会话 | iOS `TerminalStore+ColdRestore:316-327、358-389` 同时列出离线存档、打开的直连及未知宿主 | 离线未知存活状态、当前直连会话的分组和可用动作 |
| C9 | `.inProcess` 隐藏接回、聚焦、结束 | 实际仍存在当前进程内活跃 SSH 标签，需要切换和关闭 | 矩阵仅约束管理列表，还是同样约束活跃标签菜单 |
| C10 | iOS 保持四个 Tab | `SSHMonIOSApp:385-403` 在 iOS 26+ 存在第五个 Search Tab | 是否保留现有系统搜索 Tab |
| C11 | 删除失败使用「需要你」 | 设计稿 §5、§3.3 与顶部 12-22 审批注冲突 | 本次按顶部注判定，仅外部请求使用「需要你」 |
| C12 | 已结束显示退出码，仅结束后允许新建 | `P2-00-interface.md:825` 已退出 PTY 五分钟回收，存档无退出码 | 回收后缺少退出证明及退出码时的展示和重连资格 |
| C13 | 移除主机清理所属全部存档 | 存档 `hostNodeID` 代表宿主，多个直连 SSH 可能共用同一个本机节点身份 | 删除对象的准确归属，特别是布局记录已经丢失的历史存档 |
| C14 | 严格区分同账号所有者与共享访客 | `AuthStore:62-77` 的远端节点集合包含共享节点，活动行仅依据 opener.kind 判断访客 | 主人管理视角和本人作为访客时的列表行为 |
| C15 | 仅删除历史，保留进程 | CT/TerminalSessionLifecycle:306-324 在 historyOnly forget 后会分离当前连接，进程内直连不具备后台托管保证 | 直连活会话是否允许出现「仅删除历史，进程继续运行」 |

---

## 十一、盘点边界

- 本次仅做静态源码与契约对照，未运行构建、测试、真机验证或门禁。
- 未读取 `.git`，未运行 git，未读取凭据，未修改任务状态、代码、契约或仓库文件。
- 未指定独立输出文件路径，因此完整报告通过本次最终输出提供，供调用方 `-o` 收取。
- 「已实现」表示发现真实生产调用路径，不代表已经通过 05D / 06D 验收。