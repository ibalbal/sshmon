# AirTTY 阶段 2 验收报告（含阶段 1 连接层结论）

> **说明**：依用户 2026-12-12 裁定（见 [`TASKS.md`](TASKS.md) P1-07 / P2-08），阶段 1 连接层端到端验收整体并入 P2-08，**不再单独撰写 `phase-1-report.md`**，本报告同时给出阶段 1（连接层）与阶段 2（终端层：门 1 托管与恢复 + 门 2 渲染与性能）的完整结论、双轨验收门禁归档与范围外遗留问题统一汇报。
>
> - **报告基线**：分支 `refactor/p1-03`，`HEAD = c6db4e22`（`c6db4e22deb0ba92e93fcc60cdfb56aa78bd8ad3`），2026-12-26
> - **对比基线**：提交 `338fd383`（`PLAN.md` 计划标签名 `pre-refactor-338fd38`，当前本地仓库无该 Git tag；2026-12-08，P0 性能基线见 [`phase-0-evidence/terminal-baseline.md`](phase-0-evidence/terminal-baseline.md)）
> - **唯一规格**：[`PLAN.md`](PLAN.md)（§1.5 DoD、阶段 1 验证、阶段 2 两道验收门、故障验收矩阵）、[`cards/P1-07.md`](cards/P1-07.md)、[`cards/P2-00-interface.md`](cards/P2-00-interface.md)、[`cards/P2-08.md`](cards/P2-08.md)

---

## 一、总览与当前验收状态（Executive Summary & Acceptance Status）

### 1.1 总体判定

- **工程实现、旧符号清理与双轨自动化门禁（Direct + MAS）**：**VERIFIED PASS**。
  - 阶段 1 已交付实现卡（`P1-01`–`P1-06`、`P1-07a/b`）与阶段 2 已交付实现/门禁/收口卡（`P2-01`–`P2-07`、`P2-09`–`P2-11` 及 `MAC-restore-control`、`TERM-size A+B+C`、`NETD-notice-visibility` 等）均已合入 `refactor/p1-03`。（注：[`TASKS.md`](TASKS.md) 总表尚待最终签收后同步状态，目前仍记为 `P1-07 ⏸`、`P2-00 🔄`、`P2-08 ⬜`。）
  - 最新整仓双轨门禁（`NETD-notice-visibility` 合入前于干净源码提交 `cfc7cd06` 串行实跑，涵盖此前全部阶段 1/2 及 `MAC-restore-control`、`TERM-size A+B+C` 源码，且 `cfc7cd06..c6db4e22` 无非文档源码差异）：**Direct PASS（5,811 通过 / 0 失败，9/9 必跑真实进程用例通过）+ MAS PASS（5,743 通过 / 0 失败，6/6 必跑真实进程用例通过）**，源码一致性均为「一致」，无 `NOT-ACCEPTANCE`/`STALE` 标记。
  - 阶段 1 + 阶段 2 旧符号删除审计在 Go（`mesh/`）、macOS/iOS（`App/`、`Packages/`）全部为 **0 命中**（仅 `windows/` 保留 `P1-07.md` §0.2 豁免的 24 处 `MeshLinkType`）。
- **整阶段最终签收状态**：**[PENDING LIVE USER TESTS & 豁免裁定]**。阶段 1 的 App 录屏与跨设备场景、阶段 2 门 1 的本机+远端强退现场复核及手工补项、阶段 2 门 2 的 120 Hz 刷新率裁定/硬件复测与 iPhone/iPad 真机实测均尚未完成，**当前不构成阶段签收**。

### 1.2 分项验收状态总表

| 验收维度 | 状态 | 关键结论与证据 |
| --- | --- | --- |
| 阶段 1 · 连接层架构与符号删除 | **VERIFIED PASS** | 统一 `mesh/conn` + `ConnectionService` + `RouteInfo`；Go/macOS/iOS 目标旧符号全部 **0** 命中（[`symbol-audit.log`](phase-2-evidence/p2-08/p2-08d/symbol-audit.log)，已在 `c6db4e22` 复核） |
| 阶段 1 · P1-07 场景 ⑥（`ProxyCommand` + OpenSSH 回退） | **VERIFIED PASS** | `./scripts/e2e/selftest.sh` 6/6 与定向 Go 真实进程测试 15/15 全过；`conn-direct.sh` 与 `conn-openssh.sh` 输出满足 `P1-07.md:29` 规定证据（[`local-scenarios.md`](phase-2-evidence/p2-08/p2-08d/local-scenarios.md)） |
| 阶段 1 · P1-07 场景 ⑧⑫（指纹变化、Q47 单次认证） | **PARTIAL PASS · App 录屏待补** | 协议与独立 `netd` 集成已 **PASS**（[`scenario-08-hostkey-change.log`](phase-2-evidence/p2-08/p2-08d/scenario-08-hostkey-change.log)、[`scenario-12-single-auth.log`](phase-2-evidence/p2-08/p2-08d/scenario-12-single-auth.log)）；但 `P1-07.md:31,35` 规定的 App 弹窗与三业务同开录屏尚未录制，列入下表 **L11** |
| 阶段 1 · P1-07 跨设备真机场景（①③④⑦⑨⑩⑪） | **[PENDING LIVE USER TESTS]** | 就绪命令与判定标准已备齐于 [`local-scenarios.md`](phase-2-evidence/p2-08/p2-08d/local-scenarios.md) §3，待用户真机执行并归档录屏/截图（**L4–L8**） |
| 阶段 1 · 推迟场景（② 跳板机、⑤ Clash/Surge TUN、MAS 本机终端） | **DEFERRED** | 无跳板机/TUN 实机环境（本地 3 跳 `sshd` 与 `TestNoOSNetworkMutation` 全树静态门禁已 PASS）；MAS 本机终端按用户 2026-12-12 裁定 B 随 MAS 发布推迟 |
| 阶段 2 · 门 1（托管与恢复） | **PARTIAL PASS / [PENDING LIVE USER TESTS]** | **已通过**：`P2-01`、`P2-02`、`P2-05`、`P2-09`、`MAC-restore-control` (`61ed4eac`)、`NETD-notice-visibility` (`43543ff7`) 落地；故障矩阵第 1、3、4、6 行确定性测试 PASS，第 2 行不误报与第 5 行协议层 PASS（[`fault-matrix.md`](phase-2-evidence/p2-08/fault-matrix.md)）。<br>**已知问题**：第 7 行（切换账号）整体移入专项 **ACC**（[`design/mesh-membership.md`](design/mesh-membership.md)）。<br>**待实机**：L1（`exit-113` 恢复与通知）、L2（**本机 + 远端 SSH** 同时 `kill -9` 重附着与控制权恢复）、L3（物理双屏）、L9（杀 `netd` 远端 `tmux`/`nohup` 存活普查） |
| 阶段 2 · 门 2（渲染与性能） | **PARTIAL PASS / [PENDING LIVE USER TESTS & 120 Hz 裁定]** | **已通过**：`P2-03`、`P2-04`、`P2-06`、`P2-07`、`TERM-size A+B+C` (`d1864808`) 落地；P2-08a 50 MiB `cat` 吞吐（3.58/3.57 ≥ 3.42/3.13 MiB/s）、主线程最大阻塞（18.48 ms vs 13,241 ms）、5 会话峰值 RSS（323.8/720.8 ≤ 384.1/781.8 MiB）及 `local` footprint 均达标；iOS 模拟器 179/179 全绿。<br>**未满足/待定**：① `P2-08.md:17` 要求无 ProMotion 屏时以 120 Hz 显示节拍测试，而 P2-08a 在 60 Hz 屏实测 `measuredCadenceHz ≈ 60`、`targetFPS = 60`（[`comparison.md`](phase-2-evidence/p2-08/bench/comparison.md) 建议推迟 120 Hz 至 ProMotion 设备，需正式豁免裁定或换 120 Hz 设备复测）；② `ssh` footprint 较差一次高 4.7%（当前分析判为单进程测量噪声，未证伪回归，记 P2）；③ L10（iPhone ≥60 fps 滚动录屏、`TASKS.md:137` 真机矩阵、台前调度遮挡、P2-09 真机硬件 SE / Face ID） |
| 双轨全量验收门禁（Direct + MAS） | **VERIFIED PASS** | `P2-08a`、`MAC-restore-control`、`TERM-size A+B+C`、`NETD-notice-visibility` 双轨均 **PASS**，归档摘要齐备于 [`phase-2-evidence/p2-08/gates/`](phase-2-evidence/p2-08/gates/) |

### 1.3 `[PENDING LIVE USER TESTS]` 待用户现场验证占位清单

> 以下项目均需真实签名构建（本地已生成 `.build/HandsOnSignedE/SSH Mon.app`，尚未将构建/签名校验日志归档入库；启动 L1–L3 前建议附存 `codesign --verify --deep --strict` 输出）、第二台 Mac、公网主机或 iPhone/iPad 真机。每项完成后请将 `[ ]` 改为 `[x]`，并填入实测日期、结论与 `docs/refactor/phase-2-evidence/p2-08/` 下的证据路径。

| 序号 | 归属 | 现场验证项目 | 预期判定标准 | 状态与证据占位 |
| --- | --- | --- | --- | --- |
| L1 | 门 1 / `NETD-notice-visibility` (`43543ff7`) | **启动 `.build/HandsOnSignedE/SSH Mon.app` 实测 LaunchAgent `exit-113` 自动恢复与登录可见性** | `com.airtty.netd` 缺 job（exit 113）时自动有界重注册并拉起 `HandsOnSignedE` 的 `sshmon-netd`；登录/2FA/Workbench 故障均由 `NetdNoticeCallout` 明确提示，健康态 Workbench 零占位；附存该构建 `codesign --verify --deep --strict` 校验记录 | `[ ] PENDING`（实测时间 / codesign 记录 / `launchctl print` / 截图：_待填_） |
| L2 | 门 1 / `MAC-restore-control` (`61ed4eac`) & `PLAN.md:281` | **`HandsOnSignedE` 本机 + 远端 SSH 同时 `kill -9` App 重附着复测**（补齐签名版 C 仅测本机的缺口并复核控制权恢复） | 同时运行**本机 shell** 与**远端 SSH（`sshcore` 经 `netd` 托管）**两个每秒输出循环；`kill -9` App 后 `launchd` 托管的 `netd` 与两个会话进程均存活；重开 App 后本机与远端离线输出完整连续回放、原进程身份不变，**且两类标签均直接恢复为可输入控制者**（不再停在「正在旁观 · 只读」） | `[ ] PENDING`（实测时间 / 本机与远端 PID 及 tick 连续记录 / 录屏：_待填_） |
| L3 | 门 1 行 5 & 门 2 / `TERM-size A+B+C` (`d1864808`) | **跨 Mac / iPhone 物理双屏旁观、控制权交接与主机权威尺寸缩放/平移复测** | Mac 控制时另一端显示「正在旁观」并点名持有者、输入被拒并展示拒绝反馈、尺寸不被旁观者改写；尺寸失配时展示主机权威缩放/平移与失配横幅（含已接线「接管控制」）；交接控制后双方角色与尺寸权威互换 | `[ ] PENDING`（实测时间 / 双屏截图或录屏：_待填_） |
| L4 | 阶段 1 / P1-07 场景 ① | **公网主机直连**（`conn-direct.sh` + App 终端/SFTP/监控） | `kind=direct, engine=sshcore` 且 `PASS`；终端、SFTP、监控均正常 | `[ ] PENDING`（`conn-direct.sh` 输出 + 录屏：_待填_） |
| L5 | 阶段 1 / P1-07 场景 ③ | **同一 Wi-Fi 下 Mesh 节点**（`conn-lan.sh`） | `kind=lan, engine=netd` 且 `PASS`；路由徽标显示「局域网」 | `[ ] PENDING`（`conn-lan.sh` 输出 + 截图：_待填_） |
| L6 | 阶段 1 / P1-07 场景 ④ | **跨网络 Mesh：手机热点直连（④a `conn-mesh-direct.sh`）+ 强制中继（④b `AIRTTY_DEBUG_RELAY_ONLY=1` `conn-mesh-relay.sh`）与路径切换** | 分别产出 `meshDirect` / `meshRelay` 且 `PASS`；热点↔Wi-Fi 路径切换时终端不断、徽标实时切换；收尾后清理 `AIRTTY_DEBUG_RELAY_ONLY` | `[ ] PENDING`（脚本输出 + 录屏：_待填_） |
| L7 | 阶段 1 / P1-07 场景 ⑦ | **Mac 休眠唤醒、切换 Wi-Fi 自动恢复** | 终端不丢；重连期间展示「正在重新连接…」、等待时长与「立即重连」（Q42）；续接原 shell 时期间按键按序写出，换新 shell 时丢弃并提示（Q40）；记录 BACKLOG 中「快照重放后等待计时归零」体感 | `[ ] PENDING`（录屏 + 计时观察备注：_待填_） |
| L8 | 阶段 1 / P1-07 场景 ⑨⑩⑪ | **iPhone 真机连接同批主机（⑨）、前后台切换恢复（⑩）、Mesh 对端中途撤权（⑪）** | ⑨ 徽标与 macOS 一致；⑩ 切后台 15–30s 返回自动恢复且不二次认证；⑪ 立即进入 `failed(policyDenied)` 并展示撤销原因，**不进入重连循环**（Q35） | `[ ] PENDING`（截图/录屏：_待填_） |
| L9 | 门 1 行 2 / P2-08b 手工项 | **杀 `netd`（`kill -9`）后远端忽略 SIGHUP 进程（`tmux`/`nohup`）存活普查**（步骤见 [`cards/P2-08b.result.md`](cards/P2-08b.result.md)） | 中断期不误报「已恢复会话」，重建后提示「已建立新终端，断线期间输入未发送」且中断期按键不入新 shell；另一条 SSH 核实远端 `tmux`/`nohup` PID 仍在而随 PTY 挂断的 shell 已退出 | `[ ] PENDING`（截图 + 远端 `ps` 输出：_待填_） |
| L10 | 门 2 / `PLAN.md:280` & `TASKS.md:52,137` & `P2-09` & `RENDER-freeze` | **iPhone / iPad 真机终端矩阵、硬件凭据与 Mac 台前调度遮挡验证** | ① **iPhone 真机 10 万行滚动 ≥ 60 fps 录屏**（`PLAN.md:280`）；② **`TASKS.md:137` 全项**：滚动惯性中切标签、选择期间大量输出、中文 IME 弹出/收起键盘、iPad 分屏尺寸连续变化、外接键盘与软键盘切换、捏合改字号、横竖屏、后台恢复后键盘与阅读位置、低电量模式、外接显示器、动态字体最大辅助字号不裁字；③ **P2-09 真机**（`TASKS.md:52`）：硬件 Secure Enclave / Face ID / 锁屏 / **iOS 重启后恢复**按静默读语义不弹阻塞框；④ **Mac 台前调度遮挡**（`BACKLOG.md:184`）：遮挡时跑 `seq 1 200000`，切回前台显示末行、后续输入刷新正常，**且遮挡期间渲染线程不出现连续 1 秒阻塞** | `[ ] PENDING`（真机录屏、iOS 重启恢复与台前调度遮挡渲染阻塞检查记录：_待填_） |
| L11 | 阶段 1 / P1-07 场景 ⑧⑫ App 录屏补齐 | **App 端主机指纹变化弹窗（⑧）与同主机终端+SFTP+监控三开单次认证（⑫）录屏** | ⑧ App 弹出指纹变化确认弹窗（取消拒连、信任后重连成功）；⑫ App 对同一主机同时打开终端、SFTP 和监控全过程仅提示认证一次（补齐 `P1-07.md:31,35` 录屏证据） | `[ ] PENDING`（App 录屏：_待填_） |

---

## 二、阶段 1（连接层）完成与验收结论

### 2.1 架构落地、调用方迁移与旧实现删除

阶段 1 将原有分散在 Mac 进程内 Go、netd IPC、系统 `ssh` 以及 iOS/Swift 多处的连接梯子、信任库、认证提示、重连退避与路由枚举收敛为**唯一 Go 连接内核（`mesh/conn` + `mesh/connsvc` + `mesh/sshcore`）与唯一 Swift 契约（`ConnectionService`）**，macOS 直装版经 `netd` Unix socket、iOS 与 MAS 经进程内 `cbridge` 共用同一份 Go 实现。

| 卡号 | 提交哈希（`refactor/p1-03`） | 做了什么与迁移范围 | 删除了什么 |
| --- | --- | --- | --- |
| P1-00 / P1-01 / P1-01b | 契约演进：`eb78c6d7`（P1-02 Go 契约与 68 份 golden），后续增补见 `e8f34a2e`（Q27–Q38）、`677b5eb4`（Q51）、`052a4782`（Q52） | 确立统一路由模型 `RouteKind`/`Engine`/`RouteInfo`、跨语言 golden、错误码、SSE 快照与事件契约（Q1–Q52 逐卡冻结演进） | — |
| P1-02 | `eb78c6d7`、`7babe746`、`36397ef7`、`566123a1` | 新建 `mesh/conn`（`Planner`、`Dialer`、`bypass`、`sockopt`、`TrustStore`、`PromptBroker`、`Lifecycle`）；`sshcore`、`mobile`、`netd` 全部迁至 `mesh/conn`；新增全树 `TestNoOSNetworkMutation` 不变量测试 | 旧 `netd/sockopt_*`、`sshcore/sockopt_*`、旧 `tun_bypass`（含死代码 `parseNetstat*` 与全局钩子 `darwinSandboxCheckFn`）、旧 `knownhosts`/prompt queue/`hostkeys` |
| P1-03 | `6c7ab4e4`..`4d3a7e84`（`e8f34a2e`） | 落地 `netd` `/v1/conn/*` 路由、SSE `epoch` 与快照边界（Q38）、OpenSSH 托管回退、cbridge 统一流式接口、E2E 验收脚本 `scripts/e2e/conn-*.sh` | 旧 `direct-dial --target`、旧独立 SFTP/monitor 控制分支、`ssh_client.go` `dialTCPForLane` |
| P1-04 / P1-04b | `0f0bc81a`、`9286466f`、`6e295a53` | Swift `ConnectionService` 契约类型、`FakeConnectionService` 与 68 份 golden 契约测试 | — |
| P1-05（5a–5f-r2） | `e02c4e7f`..`8b0948a6` | 单一 `ConnectionClient` + `AirTTYTerminalAttachment` + `AirTTYInProcessRuntime`；macOS/iOS 终端、监控、SFTP、端口转发、维护/部署、信任、认证提示（共享 presenter + 正式 UI）、`daemonStatus` SSE（Q51）与 `trust.remove`（Q50）全部迁移 | `NativeSSH/`、`InProcessSSH/`、`MacInProcessCoreBridge`、`InProcessSSHPromptBridge`、`NativeSSHPromptBridge`、`SSHArguments`/`SSHJumpTransport`、三套引擎梯子与 `SSHSFTPClient`/Monitor runner 变体、8 处 `bootstrapDirectClientSSHIfNeeded` 与 `resolvesToBypass`、设置页 3s `pollTask`、旧 Swift `ReconnectPolicy` 与唤醒探活 |
| P1-06 | `26c2d6ed`、`46717889`、`1964b4ff`、`4576ca87` | Q52 对外统一输出 `RouteInfo`，LAN 判定唯一归 Go `classifyPeerRoute`；macOS/iOS 共用 `RouteBadgeView`（通过 apple-design 5 维审查 Critical/High=0） | `MobileChannelTransport`、`FleetNodeConnectionTier`、`FleetNodeTierPill`、`isLANRemoteAddress`、`workbenchTier`、`.local` 后缀猜测 |
| P1-07a / P1-07b | `4aa39f3c`、`d3e6c513` | 1-07a 修复 `TestOpenSSHInternalDialNativeProxy` 首次安全评估计时缺陷；1-07b 在 MagicSock 单点新增调试环境变量 `AIRTTY_DEBUG_RELAY_ONLY=1` | — |

### 2.2 阶段 1 + 阶段 2 旧符号删除审计

依据 `PLAN.md` 阶段 1 & 阶段 2「验证」与 `P1-07.md` §0.2，审计日志归档于 [`phase-2-evidence/p2-08/p2-08d/symbol-audit.log`](phase-2-evidence/p2-08/p2-08d/symbol-audit.log)（`5f6962a8`），并在当前报告基线 `HEAD c6db4e22` 复核确认：

- **Go (`mesh/`)、macOS & iOS (`App/`、`Packages/`) 代码范围均为 `0` 命中**：
  - 阶段 1（8 项）：`MeshLinkType`（0）、`SSHEngineMode`（0）、`MobileChannelTransport`（0）、`resolvesToBypass`（0）、`bootstrapDirectClientSSHIfNeeded`（0）、`NativeSSHPromptBridge`（0）、`dialTCPForLane`（0）、`parseNetstat` 及前缀 `parseNetstat*`（0）。
  - 阶段 2（5 项）：`LocalPTYMasterIO`（0）、`LocalPTYProcessTransport`（0）、`MobileTerminalRowShaper`（0）、`PersistentPTYSessionStore`（0）、`App/`（及 `Packages/SSHMonKit/`）中的 SwiftTerm `LocalProcess` 引用（0）。
- **唯一已登记豁免**：`windows/` 下 24 处 `MeshLinkType`（C# Windows 客户端），已按 `P1-07.md` §0.2 豁免，归入推迟的 `PW-01`（不阻塞阶段 1/2）。
- **系统网络零修改不变量**：`mesh/conn/bypass/no_os_mutation_test.go` 全树扫描 `mesh/` 非测试代码 **PASS**（不出现 `route add/delete`、`networksetup -set`、`pfctl`、`netsh … set`、`CreateIpForwardEntry` 或写 `/etc/resolv.conf`）。

### 2.3 P1-07 连接层 12 场景验收结论

详细命令与本地验证日志见 [`phase-2-evidence/p2-08/p2-08d/local-scenarios.md`](phase-2-evidence/p2-08/p2-08d/local-scenarios.md)。先决全套件 `./scripts/e2e/selftest.sh` 6/6 子套件 **PASS**（1.751s，[`selftest.log`](phase-2-evidence/p2-08/p2-08d/selftest.log)），定向 Go 真实进程测试 15/15 **PASS**（[`go-realprocess-tests.log`](phase-2-evidence/p2-08/p2-08d/go-realprocess-tests.log)）。

| # | 场景 | 状态 | 实测结论与证据路径 |
| --- | --- | --- | --- |
| ① | 公网主机直连 | **[PENDING LIVE USER TESTS]** | 待用户实机跑 `conn-direct.sh` + 终端/SFTP/监控录屏（清单见 L4） |
| ② | 单跳与两跳跳板 | **DEFERRED（无跳板机）** | 推迟真机验收。注：本地 3 跳真实 `/usr/sbin/sshd` `ProxyJump` + CA 证书已在 `TestP209R34ProxyJumpCertificate` 通过（[`go-realprocess-tests.log`](phase-2-evidence/p2-08/p2-08d/go-realprocess-tests.log)），`conn-jump.sh` 线协议在 `selftest.sh` 通过 |
| ③ | 同一 Wi-Fi 下 Mesh 节点 | **[PENDING LIVE USER TESTS]** | 待用户两台 Mac 同 Wi-Fi 跑 `conn-lan.sh` + 截图（清单见 L5） |
| ④ | 跨网络 Mesh：热点直连 + 强制中继与路径切换 | **[PENDING LIVE USER TESTS]** | 待用户热点跑 `conn-mesh-direct.sh` 与 `AIRTTY_DEBUG_RELAY_ONLY=1` `conn-mesh-relay.sh` + 录屏（清单见 L6） |
| ⑤ | 开启 Clash/Surge TUN 时直连绕过 | **DEFERRED（无 TUN 环境）** | 推迟真机验收。注：`mesh/conn/bypass` 单 socket `IP_BOUND_IF`/`IPV6_BOUND_IF` 与全树 `TestNoOSNetworkMutation` 静态门禁均 PASS（另见第 6 节隐私审计 `P0-5`） |
| ⑥ | Q28 `ProxyCommand` + 真实 OpenSSH 回退 | **VERIFIED PASS** | 原生 `ProxyCommand` 经 `engine=sshcore, kind=direct` 执行并产出 wrapper 落地日志（`conn-direct.sh` PASS）；`GSSAPIAuthentication` 实连本地 `sshd` 走 `engine=openssh`（`conn-openssh.sh` PASS，`openssh fallback: gssapi`）；`fido2`、`pkcs11`、`proxyJump` 均返回 `engine=openssh` 与明确 `reason`（符合 `P1-07.md:29` 规定证据）。证据：[`scenario-06-proxy-and-openssh.log`](phase-2-evidence/p2-08/p2-08d/scenario-06-proxy-and-openssh.log)、[`selftest.log`](phase-2-evidence/p2-08/p2-08d/selftest.log) |
| ⑦ | Mac 休眠唤醒、切换 Wi-Fi 自动恢复 | **[PENDING LIVE USER TESTS]** | 待用户实机休眠唤醒 + 换网录屏（清单见 L7，含 Q40/Q42 与 `reconnectingSince` 观察） |
| ⑧ | 主机指纹变化 | **协议及本地集成 PASS · App 录屏待补（L11）** | 同一 `127.0.0.1:<port>` 实时轮换 `sshd` 密钥 A→B：独立 `netd` 发出 `hostKeyChanged` SSE 提示（含新旧指纹）；取消拒连且保持 A 固定；`replace=false` 返 HTTP `409 hostKeyChanged`；信任后替换信任库为 B 并按 K5-4 推进 trust revision，随后免提示重连成功。证据：[`scenario-08-hostkey-change.log`](phase-2-evidence/p2-08/p2-08d/scenario-08-hostkey-change.log)。`P1-07.md:31` 规定的 App 弹窗录屏留 **L11** |
| ⑨ | iPhone 真机连接同批主机 | **[PENDING LIVE USER TESTS]** | 待用户 iPhone 真机对比 macOS 路由徽标截图（清单见 L8） |
| ⑩ | iPhone 真机前后台切换 | **[PENDING LIVE USER TESTS]** | 待用户 iPhone 真机前后台恢复录屏（清单见 L8） |
| ⑪ | Mesh 对端中途撤销授权 | **[PENDING LIVE USER TESTS]** | 待用户跨设备撤权录屏，核对立即 `failed(policyDenied)` 不重连（清单见 L8；协议层与 Go 撤权终态已在故障矩阵第 6 行 PASS） |
| ⑫ | Q47 同主机同时打开终端、SFTP 和监控 | **协议及本地集成 PASS · App 录屏待补（L11）** | 独立 `netd` + 本地 `sshd` 上以 `Barrier(3)` 并发拉起 PTY + SFTP + Monitor（`inlineIdentity` 经 SSE 拉取）：三路并发收发均通过，`sshd` TCP accept = **1**、`Accepted publickey` = **1**、SSE `credential` 提示 = **1**（3 个 `requestIds` 聚合于同一 `flightId`）；另 `selftest.sh` `shared-password-transport` 证明 5 业务并发同样 `1/1/1`。证据：[`scenario-12-single-auth.log`](phase-2-evidence/p2-08/p2-08d/scenario-12-single-auth.log)、[`selftest.log`](phase-2-evidence/p2-08/p2-08d/selftest.log)。`P1-07.md:35` 规定的 App 三业务同开录屏留 **L11** |

**其他阶段 1 推迟项**：MAS 本机终端按用户 2026-12-12 裁定（选 B：另装沙盒外本机终端组件，因 App Sandbox 禁止 PTY 从设备 `TIOCSCTTY`/`TIOCGPGRP`/`TIOCSPGRP`）随「App Store 版 Mac 发布」推迟，未排期。

---

## 三、阶段 2 · 门 1（托管与恢复）验收结论

### 3.1 落地架构与核心交付

| 模块 / 卡片 | 合入提交 | 核心实现与删改摘要 |
| --- | --- | --- |
| **P2-01** netd 全引擎 PTY 托管 | `a22fe89e`..`6d8c2d76` | `mesh/ptyhost` 统一托管本机、OpenSSH 与 SSHCore 全部 PTY（删除 `sshPTYBridge`）；新增 `GET/DELETE /v1/conn/pty-sessions`、`replayFrom`、`shellGeneration`、`inputDropped`、`shellReplaced`；将 `testForkPTY…` 语义迁入 Go `ptyhost` |
| **P2-02** `TerminalSessionCore` | `702b0c81`（2a）、`f7ee8c18`（2b-1a）、`1bd457e3`（2b-1b-i）、`4872a3d0`（Q1–Q4）、`77eeec38`（2b-1b-ii）、`4b1dd2b6`（B1）、`12dfe5b8`（B2a）、`73d2ccdf`（B2b）、`34d15d51`（B2c） | 唯一有界 `TerminalOutputCoalescer`、有序事件与 `replayUntil` 边界、单一 `TerminalCheckpointAuthority` 存档授权栅栏与目录事务、单一输入准入与显式写入令牌、跨平台 `TerminalSplitTree` / `TerminalAppearanceStore` / `TerminalActivityStateMachine`、进度/搜索/引擎配置/语义命令完成与端口提示 |
| **P2-05** macOS 会话迁移 | `dcec6a6c`（05A）、`230d7e29`（05B）、`1067eaa6`（05C-D）、`423e4edf`（0506D-0）、`470f0455`（05D-1）、`c16da7c9`（05D-2） | macOS 本机与远端终端全量迁至 `TerminalSessionCore` 与 `netd` 托管 PTY；彻底删除 App 进程内 `forkpty`（`LocalPTYProcessTransport`/`LocalPTYMasterIO`）、SwiftTerm `LocalProcess` 与重复外观逻辑；拆分 App/窗口工作台状态并落地 `TerminalSessionDirectory` 会话列表与管理 |
| **P2-09** 按需拉取统一认证（契约 v2） | `88975777`（R1+R2）、`100f78f6`/`02a7a600`/`4bdf69ab`/`6424a2f8`（R34） | `ConnectionTarget` 与认证材料分离：`netd` 按 `ConnKey` 管连接作用域（作废即关闭），App 独占密钥并在拨号时按需通过定向认证应答交付当次材料；Go 侧 `EndpointCredentials`（`mesh/conn/credentials.go:168-180`）禁止序列化至响应、日志与事件，OpenSSH 临时身份即用即删；真实 3 跳 OpenSSH + CA 证书纳入双轨必跑 |
| **P2-10 / P2-11** 门禁与协议握手 | `6253499b`（P2-10）、`5f0f9dc1`..`0aacec24`（P2-11）、`592ccf23`/`0b8401f0`（D–F.3） | `test-all.sh` 成为双轨全量可追溯门禁（源码一致校验、现编 `netd-fixture`、必跑真进程用例）；`GET /v1/conn/hello` 协议版本与能力协商上线，客户端严格按能力决策 |
| **基础设施与宿主收口** | `0ce4315e`（`NETD-single-instance`）、`a11f2339`（`DATA-isolation`）、`8c2c24d4`（`GATE-determinism`）、`c6d49f63`（`DAEMON-handoff-timing` + `NETD-signal-early`）、`49fc3758`（`LAUNCH-agent-register`）、`a701c7ad`（`MAC-host-binding`） | `launchd` 单实例托管 + state-dir 锁 + 自升级 exit 76；单一数据根注入与静态隔离检查；事件驱动确定性测试基础设施；App/netd 交接与早阶段 `SIGTERM` 干净退出；统一 macOS 本机/SSH 宿主接线修复多行粘贴 |
| **`MAC-restore-control`** | **`61ed4eac`**（Codex R3 + verifier APPROVE） | 存档升级至格式 v3（`controlLease`），`AirTTYPTYControlState.resume` 成为唯一续接参数构造点（冷恢复带有效已落盘租约自动恢复控制、零 `claim_control` 帧）；`TerminalCheckpointAuthority` 升级三态 `WriteState` 与原子 `issueFinalSave`/`finishFinalSave` 单一终态提交边界，消除 iOS 06D 重附着竞态。详述见 [`cards/MAC-restore-control.result.md`](cards/MAC-restore-control.result.md) |
| **`NETD-notice-visibility`** | **`43543ff7`**（Codex R7/R9/R10 + verifier APPROVE；Apple HIG 5 维 Critical/High=0） | 删除旧合并横幅 API（`BannerSource`/`bannerMessage`/`setBanner`/`clearBanner`、`restartNetd(confirmed notice:)`、`DaemonLaunchAgentController.lastError`/`start()`/`restart()`），拆分为正交 `operationBanner` 与 `daemonLifecycleFeedback`；新增实时本地化 `NetdDiagnosticDetail`（+39 双语词条，0/2,643 缺失 `'en'`）、正态进程身份绑定 `NetdRestartConfirmationTarget`、有界 LaunchAgent `exit-113` 自动恢复、Direct+MAS 控制通道错误溯源，以及统一 `NetdNoticeCallout` 覆盖 Workbench 顶栏（健康态零占位）、设置、登录与 2FA 弹窗。详述见 [`cards/NETD-notice-visibility.result.md`](cards/NETD-notice-visibility.result.md) |

**零假按钮门禁**：最新 `NETD-notice-visibility` 双轨门禁中 `scripts/check-unwired-hooks.sh` **PASS**（扫描 151 个钩子，139 个已接线，12 个均为 [`scripts/unwired-allowlist.txt`](../../scripts/unwired-allowlist.txt) 登记的阶段 3/4 待重构 Autopilot/Worktree/Quota/Bots 既有条目，阶段 1/2 零新增未接线按钮）。

### 3.2 故障验收矩阵（阶段 2 门 1：7 行核验）

完整测试断言与代码行定位见 [`phase-2-evidence/p2-08/fault-matrix.md`](phase-2-evidence/p2-08/fault-matrix.md) 与 [`cards/P2-08b.result.md`](cards/P2-08b.result.md)。

| # | 故障场景 | 必须证明 | 状态 | 确定性测试与核验依据 |
| --- | --- | --- | --- | --- |
| 1 | **杀 App，netd 存活** | 原进程身份保持，输出正确续接 | **自动化 VERIFIED PASS · 本机+远端实机待 L2** | `TerminalCheckpointNetdIntegrationTests.testRealNetdTwoColdRestoresKeepSameHostedPTY`（`clean_detach` 路径）与 `testRealNetdObserverOverflowCrashAndColdRestore`（真实 `netd` + `SIGKILL` 客户端，验证同宿主 PID 存活与输出连续）；`TerminalCheckpointControlLeaseNetdTests`（5/5 真实 `netd` 验证冷恢复控制权保持且 `claimControlFrames == 0`）；`mesh/ptyhost/attach.go:433-444` 客户端 EOF 等价 `detach` 不杀进程 |
| 2 | **杀 netd** | 明确哪些进程仍存活，不误报恢复成功 | **部分 PASS · 手工普查待 L9** | **不误报恢复成功 PASS**：`AirTTYNetdKillTests.testRealDaemonKillRecoversLocalAndDirectSSHTerminalsWhenRequested`（真实 `SIGKILL` 隔离 `netd`，验证 `.daemonRestarting`、新 PID/epoch/PTY、`shellReplacedNotice == true`、停机期按键不入新 shell）、`AirTTYTerminalAttachmentTests` 缺失会话不伪造恢复、`TerminalSessionDirectory` 不可达分类 `.unknownOffline`。<br>**手工补项**：远端忽略 SIGHUP 的 `tmux`/`nohup` 存活普查留 **L9** |
| 3 | **远端 shell 被替换** | 旧输入绝不进入新进程 | **VERIFIED PASS** | `mesh/ptyhost/input_safety_test.go`（`TestPTYInputSafetyRequiresAckShellGeneration`、`TestPTYReattachHonorsAckedShellGeneration`）、`input_race_test.go`（背压与并发写入代次屏障）、`AirTTYTerminalAttachmentTests.testSamePTYWithNewShellReportsDiscardBeforeReplacementAttachment`、`mesh/connsvc/stream_pty_ssh_open.go` 重连经 `CommitReplacedShell` 走同一 ack 门 |
| 4 | **回放缓冲溢出后再强退** | 偏移正确，明确提示缺口 | **VERIFIED PASS** | `TerminalCheckpointNetdIntegrationTests`（`testRealNetdDetachedReplayGapResumesAtAdvertisedOffset` 验证 `replayFrom` 对齐与 `state.restoreGap == true`、`testRealNetdObserverOverflowCrashAndColdRestore` 验证已写存档后 `SIGKILL` 偏移不变且不重复提示）、`mesh/ptyhost/session_test.go` UTF-8 边界对齐、`mesh/connsvc` 绝对偏移与广告起点测试、Mac/iOS 提示文案直绑 `state.restoreGap` |
| 5 | **两台设备同时附着** | 控制权明确，拒绝操作有反馈 | **协议层 PASS · 物理双屏待 L3** | `mesh/ptyhost/arbitration_test.go`（`TestMultiAttachObserverInputDeniedAndResizeIgnored`、`TestMultiAttachClaimControlHandoffAndResizeAdoption`）、`input_safety_test.go` / `close_feedback_test.go`、`TerminalSessionB1aTests.testR3PermissionMatrixAndNotices`、`TERM-size-A/B/C` 全套旁观尺寸保护与接管测试。<br>**手工补项**：物理双屏画面与实操留 **L3** |
| 6 | **共享到期、撤销、离线** | 在规定时限内停止访问和托管 | **VERIFIED PASS** | `mesh/ptyhost/detach_test.go`（未知截止最后附着即关、拒绝无人创建、6 组合取最早截止、所有者 365 天不过期、旧计时器不杀复用 ID）、`info_test.go`（启动期撤销）、`mesh/netd/security_netd_test.go`（在途流先收 `DenyRevoked` 再 EOF 与进程结束） |
| 7 | **切换账号** | 旧账号设备立即失权，本机工作连续可用，不展示旧账号存档 | **KNOWN ISSUE → 移入 `ACC`** | 同步封存会话与渲染、异步删除存档与布局已有确定性测试（`MacColdRestoreAndLifecycleTests+RevocationAndWiring.swift`，见 `fault-matrix.md:127-130`）；但发现更深层的账号边界根因（`AllowHostPTY` 关闭杀本机终端、登出后旧手机流仍有效、本机标签随切号清空、同服换号 403、Mac 审批归属）。经用户 2026-12-24 裁定**移入独立专项 `ACC`**（见 [`design/mesh-membership.md`](design/mesh-membership.md) §1 及 [`dispatch/ACC-v3-design-codex.last.md`](dispatch/ACC-v3-design-codex.last.md)），本阶段列为已知问题 |

### 3.3 P2-08c Mac 端到端实测摘要

详见 [`phase-2-evidence/p2-08/e2e-mac.md`](phase-2-evidence/p2-08/e2e-mac.md)（2026-12-24，hands-on 构建 + 签名版 C 复测）：

- **12 项全量交互 PASS**：新建终端 400 行无等待输出、滚屏阅读新输出停留 +「↓ 31 行新输出」回底、向右分屏独立焦点与输入、会话列表与运行态标题、⌘F 搜索与 Esc（用户亲测）、`vim`（方向键/插入/Esc/`:wq`/备用屏干净恢复）、Kitty 键盘协议（`CSI > 1 u` 查询 `?1u`、Esc `CSI 27u`、Ctrl+D `CSI 100;5u`、Shift+Tab `CSI 9;2u`、弹出恢复）、多行粘贴确认（首测 P1 已由 `MAC-host-binding` `a701c7ad` 修复并在签名版 C 复测 PASS）、`htop`、`tmux`（`⌃B %` 分屏与退出恢复）、中文输入法（「你好 我觉得你可以的」上屏正确）、`claude` 交互与 `/exit` 恢复。
- **App 强退（`kill -9`）重附着**：签名版 C（`launchd` 托管 `netd`）实测证实 `kill -9` App 后 `netd` 与**本机 shell PID 74879** 存活、重开后离线 tick 20–27 完整无缺回放（本机进程与输出连续 **PASS**；该次实测未同时覆盖远端 SSH 会话）。当时暴露的「恢复后只读」P1 在有效租约已落盘路径上已由 **`MAC-restore-control` (`61ed4eac`)** 修复并经真实 `netd` 自动测试与双轨门禁验证（换发租约后 2–30 秒落盘窗口及首次冷恢复失败重试降旁观两项边缘窗口记入第 6 节 P2），待 **`HandsOnSignedE` L2** 同时验证**本机 + 远端 SSH** 现场闭环。

---

## 四、阶段 2 · 门 2（渲染与性能）验收结论

### 4.1 落地架构与核心交付

| 模块 / 卡片 | 合入提交 | 核心实现与删改摘要 |
| --- | --- | --- |
| **P2-03** SwiftTerm 解析离主线程 | `4e207a4c` | 每会话串行解析线程按预算分片执行 `Terminal.feed`（单片预算 `≤ 2 ms / 64 KiB`）；`TerminalStateGuard` 短锁 + 视口让位；`TerminalRenderSource.copyFrame` 按 `contentGeneration` 仅拷脏行；DEC 2026 门控移至拷贝端；`serializeState/restoreState` 存档；删除旧 committed-viewport 机制。Release 单测：50 MiB 分片解析 **43.8–45.0 MiB/s**，单片持锁 P99 **1.62–1.75 ms**（偶发峰值 2.26 ms，因每 256 B 查时钟且不可抢占 OS 调度），120 Hz 拷贝持锁 P99 **0.076–0.080 ms**（≤ 0.5 ms），10 万行序列化/恢复 **37 / 27–28 ms**（[`cards/P2-03.review.md`](cards/P2-03.review.md)） |
| **P2-04** 共享 Metal 渲染内核 | `e58b48fa`、`806c96af`、`163bdb9c`、`4c7533f5`、`365852f8` | 平台无关 `TerminalRowModel` + 单份 `.process` `Shaders.metal` + 窗口渲染线程（`CAMetalLayer` 按需 `nextDrawable()` + 只给时刻的显示节拍时钟）；真实 Metal 100× 跨会话迁移 **0 错像素**；锁预算 `max ≤ 0.5 ms`（实测最大 `0.27 ms`）；前台 Release 对齐补跑：冷启动首帧 P95 **56.70 ms**（探针上限 96.31 ms）、预热新窗格 P95 **33.23 ms**、恢复可见 P95 **32.58 ms**，`timeout = 0/1000`（[`cards/P2-04.review.md`](cards/P2-04.review.md)） |
| **P2-06** iOS 终端换新内核 + 共同删除 | `65a7b3a9`（06A+B）、`3fede5e0`（06C-D）、`3a29bbd8`（06C-E）、`a949b6e5`（06D） | iOS `MobileTerminalView` 切换共享渲染线程 + Metal，`MobileTerminalSessionController` 迁至 `TerminalSessionCore` + `TerminalSplitTree` + `TerminalAppearanceStore` + `TerminalSessionDirectory`；**06C-E 共同删除** 旧 CG 渲染、`MTKView`、旧 scheduler/Metal 开关、`MobileTerminalRowShaper`、`MobileProceduralGlyphRenderer`、`PersistentPTYSessionStore`、`guardedParser` 双模式、`HeadlessTerminal`/`LocalProcess`/`Pty`、iOS 硬编码 5,000 scrollback 与 `yDisp` 漂移补丁 |
| **P2-07** 滚动统一与「回到最新」 | `478347ef`（+ `cfc7cd06` 跨缩放快照修复） | 原型经 apple-design 审定（Critical/High=0）；三端唯一滚屏与「回到最新」组件（离底箭头 + 250 ms 合并新行计数封顶 `999+`、备用屏不提示、满缓冲不漂移）；统一 `TerminalAppearanceStore.scrollToBottomOnInput`（默认开）；Mac `⌘End` 与菜单接入 |
| **渲染可靠性加固** | `d8aef7f4`（ABBA 死锁）、`000916d3`（`RENDER-freeze`）、`6f050116`（`RENDER-cadence`）、`473238cf`（`RENDER-idle`）、`322de66b`（`RENDER-rebind-sync`）、`89c0db2b`（`MAC-parity` + `SESSION-list` + `BOT-sync` + `TAB-identity`） | 修复渲染授权 ABBA 死锁与冻结；单所有者 `pendingPresentation` + 有界唤醒 + GPU 完成起算 watchdog + 同步输出重绑必呈现；补齐 Mac 本机分屏、搜索高亮与定位、类型化 `TerminalTabID`/`TerminalPaneID` |
| **`TERM-size A+B+C`** | **`d1864808`**（A `b79f3165` + B `4eb30fc9` + C `90cc14b3`；三段 Codex R3–R5/R6/R6 + 独立 verifier 全部 APPROVE） | **A（Go）**：唯一 `Session.CommitSize` 与有序 `outputSize` 控制帧 + `pty.outputSize` 能力协商，杜绝 ioctl 吞错与离线假提交。<br>**B（Core/SwiftTerm/macOS）**：第 20 份 golden 与 `WIRE.md`；主机权威 `outputSize` 驱动网格与 DECCOLM 守卫；32B Metal `TerminalGPURowTransform` + GPU `MTLScissorRect` 实现等比缩放/2D 平移零 `shapeRow` 重排；Mac 旁观失配横幅（含「接管控制」）与 TUI 鼠标/平移路由。<br>**C（iOS）**：9pt 自动/5pt 手动缩放、单源 `MultitouchViewportOwner`（消除双指平移/捏合冲突与质心滑移）、缩放泪滴手柄 + `>=44×44pt` HIG 触控区、`TabView(.page)` 翻页解耦、跨布局连贯光标揭示与 Mac/iOS 一致横幅（apple-design 5 维 Critical/High=0） |

### 4.2 P2-08a 性能复测 vs P0 基线对比表

测试环境严格对齐 P0 基线（`Mac14,6` Apple M2 Max 12 核 / 64 GiB / macOS 26.6 / Debug 构建 / 1920×1080 @ 60.00 Hz 外接屏 / 临时回环 `sshd` / 隔离 `/tmp/airtty-app.*` 数据根，且测量顺序恢复为与阶段 0 完全一致的 `cat → 5 会话 → 10 万行滚动`）。下表摘自 [`phase-2-evidence/p2-08/bench/comparison.md`](phase-2-evidence/p2-08/bench/comparison.md) 与原始数据 [`run-a.json`](phase-2-evidence/p2-08/bench/run-a.json) / [`run-b.json`](phase-2-evidence/p2-08/bench/run-b.json)，阶段 2 列取两次实测中较差的一次：

| 指标 | 阶段 0 基线（`338fd383`） | 阶段 2（P2-08a 较差一次） | `run-a` / `run-b` 明细 | 门 2 判定 |
| --- | ---: | ---: | --- | --- |
| `local` 50 MiB `cat` 吞吐 | 3.42 MiB/s | **3.58 MiB/s** | 3.68 / 3.58 MiB/s | ✅ 达标（≥ 基线） |
| `ssh` 50 MiB `cat` 吞吐 | 3.13 MiB/s | **3.57 MiB/s** | 3.57 / 3.62 MiB/s | ✅ 达标（≥ 基线） |
| `local` 主线程最大阻塞（硬指标 ≤ 100 ms） | 13,241.21 ms（掉帧 99.8%） | **18.48 ms**（主线程 0 掉帧） | 18.44 / 18.48 ms | ✅ 达标（降幅 **99.86%**） |
| `ssh` 主线程最大阻塞 | 102.60 ms（掉帧 88.7%） | **18.39 ms**（主线程 0 掉帧） | 18.39 / 18.03 ms | ✅ 达标（降幅 **82.1%**） |
| `local` 10 万行滚动上屏（平均 / 最差 1s） | —（旧 118.4 fps 为 `draw()` 调用次数，非上屏帧） | **56.5 / 52.4 fps** | 56.5/53.3 vs 57.6/52.4 fps（`measuredCadenceHz ≈ 60.0`，`targetFPS = 60`，P99 16.75–16.76 ms） | 60 Hz 屏接近显示上限；**120 Hz 未满足（见下注）** |
| `ssh` 10 万行滚动上屏（平均 / 最差 1s） | —（同上） | **59.4 / 55.8 fps** | 59.6/57.2 vs 59.4/55.8 fps（`measuredCadenceHz ≈ 60.0`，`targetFPS = 60`，P99 16.76–16.97 ms） | 60 Hz 屏到达显示上限；**120 Hz 未满足（见下注）** |
| `local` 5 会话峰值 RSS | 384.1 MiB | **323.8 MiB** | 298.5 / 323.8 MiB | ✅ 达标（−15.7%） |
| `ssh` 5 会话峰值 RSS | 781.8 MiB | **720.8 MiB** | 348.1 / 720.8 MiB | ✅ 达标（−7.8%） |
| `local` 5 会话峰值 `phys_footprint` | 234.1 MiB | **204.4 MiB** | 204.4 / 187.0 MiB | ✅ 达标（−12.7%） |
| `ssh` 5 会话峰值 `phys_footprint` | 252.8 MiB | **264.8 MiB** | 264.8 / 165.5 MiB | ⚠ 较差一次高 4.7%；两次波动 ~100 MiB 远大于 12 MiB 差值，当前分析判为单进程测量噪声，但尚不能排除真实回归（记 P2：后续分进程复测） |
| 附加观测（P2-08 要求评估）：滚动时标签 chip 作废 | 未测 | **601–602 次 / 10 s**（≈60 次/秒） | `local` 601/601，`ssh` 602/602；`statePublishDelta` 0–1 | 已量化实测，归 P2 后续拆分细粒度观察投影 |

**门 2 缺口与补充说明**：
- **120 Hz 刷新率口径缺口**：`cards/P2-08.md:17` 原要求「无物理 ProMotion 屏时，用显示节拍 120 Hz 并注明」；但本机外接屏为 60 Hz，实际基准虽请求 `requestedCadenceHz = 120`，活显示链 `screenMaximumFramesPerSecond = 60`、`measuredCadenceHz ≈ 60.0`、`targetFPS = 60`（未人工造 120 Hz 时钟或关闭垂直同步）。[`comparison.md:24,28`](phase-2-evidence/p2-08/bench/comparison.md) 与 [`HANDOFF-20261224-evening.md:30`](HANDOFF-20261224-evening.md) 已提议将 120 Hz ProMotion 滚动推迟至有对应硬件时验收，**阶段签收前须明确是补测 120 Hz 设备还是正式批准豁免**。
- **iPhone / iPad 真机缺口**：`PLAN.md:280` 要求的 iPhone ≥ 60 fps 实机滚动及 `TASKS.md:137` 的 11 项真机体验用例目前仅有模拟器验证（179/179 PASS），真机闭环归 **L10**。
- **CPU 记录**：5 会话进程 CPU 约 116%–126%（基线约 61%–65%），源于阶段 0 主线程阻塞几乎不出帧（`local cat` 仅画 7 帧），而阶段 2 渲染线程按显示节拍持续出帧（710–753 帧）。CPU 非门 2 门限，仅作记录。

---

## 五、双轨全量验收门禁归档（Direct + MAS Acceptance Gate Archive）

下表归档 P2-08 验收周期内所有关键里程碑的串行双轨全量 `./scripts/test-all.sh`（默认 `--track direct` 与 `--track mas`）记录。所有 **PASS** 门禁均满足：
1. 从当前源码全新构建 `netd-fixture`（未设置外部 `TEST_RUNNER_AIRTTY_NETD_KILL_FIXTURE_DIR`）；
2. `源码一致性: 一致`，`标记: 无`（无 `PARTIAL` / `STALE` / `NOT-ACCEPTANCE`）；
3. 全套 14 步（`apple-standards`、`data-isolation`、`unwired-hooks`、`go-file-size`、`go-vet`、`go-test`、`go-race`、`swift-sshmonkit`、`swift-swiftterm`、`netd-fixture`、`macos-app`、`ios-build`、`ios-tests`、`required-tests`）**全部 PASS**，且 Direct 轨道 **9/9**、MAS 轨道 **6/6** 必跑真实进程用例全部通过。

| 里程碑 / 卡片 | 合入提交（门禁被测提交） | 轨道 | 结论（耗时） | 核心测试计数（通过/失败） | 归档 `summary.txt` 路径 |
| --- | --- | --- | --- | --- | --- |
| **P2-08a 性能复测** | `dbf19973`（`37658074`） | Direct | **PASS**（10m18s） | Go 2132/0 · Race 1230/0 · Kit 1224/0 · Term 300/0 · Mac 601/0 · iOS 169/0（合计 5,656/0，9/9 必跑） | [`08a-20261224-193229-74929.summary.txt`](phase-2-evidence/p2-08/gates/08a-20261224-193229-74929.summary.txt) |
| **P2-08a 性能复测** | `dbf19973`（`37658074`） | MAS | 首跑 **FAIL**（8m41s）→ 重跑 **PASS**（7m50s） | 首跑合计 **5,617/2**（2 个无关 App 偶发用例，单跑均 3/3 过，已记 BACKLOG）；重跑 Go 2132/0 · Race 1230/0 · Kit 1224/0 · Term 300/0 · Mac 564/0 · iOS 169/0（合计 5,619/0，6/6 必跑） | 首跑 [`08a-20261224-194247-96426.summary.txt`](phase-2-evidence/p2-08/gates/08a-20261224-194247-96426.summary.txt)<br>重跑 [`08a-20261224-195330-29099.summary.txt`](phase-2-evidence/p2-08/gates/08a-20261224-195330-29099.summary.txt) |
| **`MAC-restore-control`** | **`61ed4eac`**（独立 worktree 基线 `a9bed9f7` + 22 源码文件一致状态） | Direct | **PASS**（9m24s） | Go 2132/0 · Race 1230/0 · Kit 1242/0 · Term 300/0 · Mac 617/0 · iOS 169/0（合计 **5,690/0**，9/9 必跑） | [`mac-restore-direct-20261225-193017-73046.summary.txt`](phase-2-evidence/p2-08/gates/mac-restore-direct-20261225-193017-73046.summary.txt) |
| **`MAC-restore-control`** | **`61ed4eac`**（同上） | MAS | **PASS**（8m21s） | Go 2132/0 · Race 1230/0 · Kit 1242/0 · Term 300/0 · Mac 575/0 · iOS 169/0（合计 **5,648/0**，6/6 必跑） | [`mac-restore-mas-20261225-194028-15137.summary.txt`](phase-2-evidence/p2-08/gates/mac-restore-mas-20261225-194028-15137.summary.txt) |
| **`TERM-size A+B+C`** | **`d1864808`**（A `b79f3165` + B `4eb30fc9` + C `90cc14b3`；干净树 `90cc14b3`） | Direct | **PASS**（8m43s） | Go 2156/0 · Race 1253/0 · Kit 1256/0 · Term 312/0 · Mac 623/0 · iOS 179/0（合计 **5,779/0**，9/9 必跑） | [`term-size-direct-20261226-080644-88944.summary.txt`](phase-2-evidence/p2-08/gates/term-size-direct-20261226-080644-88944.summary.txt) |
| **`TERM-size A+B+C`** | **`d1864808`**（同上） | MAS | **PASS**（9m05s） | Go 2156/0 · Race 1253/0 · Kit 1256/0 · Term 312/0 · Mac 581/0 · iOS 179/0（合计 **5,737/0**，6/6 必跑） | [`term-size-mas-20261226-081601-8015.summary.txt`](phase-2-evidence/p2-08/gates/term-size-mas-20261226-081601-8015.summary.txt) |
| **`NETD-notice-visibility`**（最新整仓全量超集） | **`43543ff7`**（干净源码 `cfc7cd06`，文档 `fb3086c6` → 主干归档 `c6db4e22`） | Direct | **PASS**（8m54s） | Go 2156/0 · Race 1253/0 · Kit 1256/0 · Term 312/0 · Mac 655/0 · iOS 179/0（合计 **5,811/0**，9/9 必跑） | [`netd-notice-direct-20261226-143641-5633.summary.txt`](phase-2-evidence/p2-08/gates/netd-notice-direct-20261226-143641-5633.summary.txt) |
| **`NETD-notice-visibility`**（最新整仓全量超集） | **`43543ff7`**（同上） | MAS | **PASS**（7m44s） | Go 2156/0 · Race 1253/0 · Kit 1256/0 · Term 312/0 · Mac 587/0 · iOS 179/0（合计 **5,743/0**，6/6 必跑） | [`netd-notice-mas-20261226-145607-39064.summary.txt`](phase-2-evidence/p2-08/gates/netd-notice-mas-20261226-145607-39064.summary.txt) |

> **注**：表内跳过的用例均为固定既有项——Go 无测试包 4 个、环境跳过 2 项（`TestConnScripts` 走 `selftest.sh`、`SSHMonAskpass` 签名夹具）、默认关闭基准 8 项、单实例子进程辅助函数 `TestChildDaemonProcess` 1 项（Go/Race 各计 1）。最新 `cfc7cd06` 严格包含 `MAC-restore-control` 与 `TERM-size A+B+C` 的全部源码并增加 32 个 Mac App 确定性测试与 P2-07 跨缩放快照修复，且 `cfc7cd06..c6db4e22` 无非文档源码改动。

---

## 六、阶段 2 范围外遗留问题统一汇报（Consolidated Out-of-Scope BACKLOG Report）

> 依 `AGENTS.md` / `GEMINI.md` 高质量工程铁律 #3（「本阶段零技术债累积，超范围统一登记汇报」），以下整合 [`BACKLOG.md`](BACKLOG.md) 与 [`design/isolation-privacy-audit-20261225.md`](design/isolation-privacy-audit-20261225.md) 中截至 `HEAD c6db4e22` 的**全部开放 P0 / P1 条目及各轨道主要开放 P2 条目**（完整逐条原始索引仍以两份源文件为准），映射至对应目标轨道。

### 6.1 轨道一：账号与远程访问专项（`ACC`，前置设计见 [`design/mesh-membership.md`](design/mesh-membership.md) & [`ACC-v3-design-codex.last.md`](dispatch/ACC-v3-design-codex.last.md)）

| 级别 | 条目与来源 | 摘要与结构性方向 |
| --- | --- | --- |
| **P0** | 关闭「允许远程打开终端」误杀全部本机终端（`BACKLOG.md`、`netd/daemon.go:555`） | `AllowHostPTY` 关闭时 `terminateDisallowedBackends` 调用 `ptyManager.CloseAll()` 误杀本机终端。`ACC` M1 改为 `RemoteAccess` 仅撤销远端并删除网络层 `CloseAll` |
| **P0** | 登出后旧账号设备已附着的流仍可读写（`BACKLOG.md`、故障矩阵行 7） | 同步覆盖 `mesh-membership.md:9-32` 总结的 **17 个问题、3 个根因**（含本机标签被切号清空、同服务器换号 403、未登录空 `hostUserID` 通配等）。依 Codex `REVISE_BEFORE_SPLIT` 结论，先在 `ACC` M0 冻结 `LocalHostID` / `OnlineSessionID` / `AccessID` |
| **P0-1** | 未登录 / 仅直连 SSH 时仍触发局域网路由端口映射与后台探测（[`isolation-privacy-audit-20261225.md`](design/isolation-privacy-audit-20261225.md)） | `EnablePortMap`/`EnablePublicSTUN` 默认 `true` 且不检查登录状态，启动即发 PCP/NAT-PMP/UPnP、`SMLD` 组播与公共 STUN。`EnablePortMap` 改为默认 `false`，且三者严格绑定至 `MeshRuntime`（离线/未登录永不启动；ACC 复审建议整体放入 M2） |
| **P0-4**（身份与授权部分） | Mesh 控制面与 B 本地 `c.sock` 暴露 A 的硬件派生节点 ID 及默认 `AllowHostMetrics`（隔离审计） | 随 `ACC` 废弃硬件派生确定性 `NodeID`、改为按 `(server, account)` 随机设备身份，取消默认 `AllowHostMetrics: true` 改为显式能力同意（中继隐私部分归属待 M0 裁定，见 6.2） |
| **P2** | P2-09 账号代次（B.18-3）与 iOS `accountScope`（B.19-3） | 账号层落地后接入真实账号代次与 iOS `accountScope`（`ACC` M3 转为本机/Mesh 双作用域） |
| **P2** | 启动时幂等清扫旧账号吊销残留 + 身份切换同步化（`GATE-determinism` 复审遗留） | 防止 5s 退出超时/崩溃中断吊销清理；在 `ACC` M4 本机数据去账号键时一并收敛 |
| **P2** | Mesh 协调服与中继旧协议分支复核（`policy_updated` HOST_SSH 缺省、UDP 非扩展 PMTU） | 统一协调服务版本时复核清理 |
| **P2** | Mesh 限定目录文件共享（只读/路径校验，避免开放全账户 SFTP） | 归 `ACC` M5 共享细化或后期专项 |

### 6.2 轨道二：OpenSSH 与网络/终端隔离加固（源自 [`design/isolation-privacy-audit-20261225.md`](design/isolation-privacy-audit-20261225.md)）

> 审计已确认：全部 4 种连接模式下 **B 上 AI 仅走 B 自身出站网络与环境，A/B 宿主 OS 网络配置未被修改**。以下 5 项为对照「仅 A↔B TUN 绕过与零暴露」严格目标的结构性加固项。**轨道归属说明**：原隔离审计（`isolation-privacy-audit-20261225.md` §5）将 `P0-2`/`P0-3`/`P0-4(中继)`/`P0-5`/`P1-1` 均列为独立加固卡；随后 `ACC` v3 对抗审查（[`ACC-v3-design-codex.last.md:1076-1081,1103`](dispatch/ACC-v3-design-codex.last.md)）建议将 `P0-3` 纳入 `ACC` M1、将 Relay-Only 设为 `ACC` M2-R。两者分流与最终实施顺序**待 `ACC` M0 契约裁定**。

| 级别 | 条目 | 结构性修复方向 |
| --- | --- | --- |
| **P0-2** | OpenSSH 回退 `~/.ssh/config` 凭据委派与 `SetEnv` 泄露（`mesh/connsvc/openssh/argv.go`） | `endpointArguments` 默认传 `-o GSSAPIDelegateCredentials=no`；在 `Script`/`Command`/`SFTP`（含跳板）全路径中和继承的 `SetEnv`（不再仅限 `PTY`） |
| **P0-3** | 远端 `PEER_PTY` `req.Env` 缺白名单且继承守护进程指纹（`mesh/ptyhost/env.go`） | 远端 `req.Env` 由黑名单改为严格类型化白名单（仅 `COLORTERM` + 校验后 UTF-8 `LANG`/`LC_*`，拦截代理环境变量与 `SSH_AUTH_SOCK`），并剥离 `QUIC_GO_DISABLE_RECEIVE_BUFFER_WARNING`（独立加固卡或并入 `ACC` M1，待 M0 裁定） |
| **P0-4**（中继隐私部分） | Mesh 中继模式下信令仍下发 A 的 `Endpoints`/`LANSubnets`/`Hostname`（`magicsock.go`、`server.go`、`signal.go`） | 新增真正保护隐私的 **Relay-Only 模式**：抑制 `punch_request`/`punch_start` 且不上报 `Endpoints`/`LANSubnets`（独立加固卡或 `ACC` M2-R，待 M0 裁定） |
| **P0-5** | TUN 绕过范围宽于 A↔B、桌面默认开启且 fail-open 回落（`mesh/conn/bypass`、`preferences.go`） | 解耦单主机 SSH 绕过与全局 Mesh 绕过；公共 DNS 兜底（`223.5.5.5`/`119.29.29.29`/`1.1.1.1`/`8.8.8.8`）与公共 STUN 改为显式开启与披露；区分 best-effort 与 strict egress |
| **P1-1** | 远端终端自动查询应答与 OSC 52 写入默认放行（`TerminalAppearanceStore.swift:88`、`TerminalSessionEventHandler.swift:91-96`） | 远端默认 `osc52Policy` 由 `.allow` 改为 `.confirmToast`/`.block`；集中收口 `XTVERSION`/`DA1-2`/`OSC 4,10-12`/`XTWINOPS` 等查询应答策略 |

### 6.3 轨道三：阶段 2 收尾清理 / 门禁确定性与测试卫生（Stage-2 Cleanup）

| 级别 | 条目 | 说明与处理方向 |
| --- | --- | --- |
| **P1**（2 次偶发） | `ObservationAndActivitySnapshotTests.testSidebarRowHoverPreviewsAndAllowsMovingIntoMonitoring`（`sidebar-flake-fix`） | 在 P2-08a MAS（`20261224-194247-96426`，固定 `Task.sleep(420ms)`）与 `TERM-size` Direct（`20261226-075335-68909`，AppKit `[NSCGS]` CA-commit 告警 + 30s 超时）出现 2 次，达到「二次即开卡」标准，需从根因消除定时依赖与潜在 CA 事务重入 |
| **P1**（同族满载 2 次） | SSHMonKit FIFO 交接高负载偶发（同族两例）：`ConnectionPTYSessionsTests.testHandoffBarrierPreservesFIFOWithL2FullAndConcurrentWrites`（`ConnectionPTYSessionsTests.swift:318`，`20261223-223220-10323`）与 `AirTTYTerminalAttachmentControlTests.testRealSocketHandoffUnderFullL2PreservesStrictFIFOForConcurrentWrites`（`AirTTYTerminalAttachmentControlTests.swift:343`，`20261224-085426-5065`） | 两次均发生在多代理并行加压期间；继续观察，下次空闲复现即开卡 |
| **历史影响待用户决定** | 真实用户数据目录历史测试写入残余（`BACKLOG.md:221-223`、`HANDOFF-20261224-evening.md:39`） | 2026-12-08 至 12-23 间 App 测试曾写入真实 `~/Library/Application Support/AirTTY/`。544 个测试 Bot 已清理并备份；但 `history.sqlite3`、`workspace.sqlite`、`Snapshots` 的历史写入无法逐条区分，**代码根因已由 `DATA-isolation` (`a11f2339`) 修复，历史残余数据待用户决定是否清空** |
| **P2** | `testRealMetal100CrossSessionMigrationsAndWindowMovesZeroWrongSessionPixels` 高负载超时 + `$TMPDIR` 临时目录未回收（`GATE-determinism` 补项） | 核查极端负载下呈现等待诊断；在所属任务退出（含异常路径）回收 `airtty-cp-test` 与 `TemporaryDirectory` |
| **P2** | 单次偶发门禁观察项 | `mesh/conn TestProxyCommandStderrSanitizedBounded`（stdout EOF 早于 stderr 收集）；`MacSingleAuthMultiplexingTests.testSingleAuthMultiplexingOverOpenSSHFallbackEngine`（runner 提前退出）；`AgentDiscoveryTests.testDetectAllRunsParallel...` 偶发空版本号；`TestReplacedExecutableExitsWithBinaryReplaced` / `TestPTYCtrlGrantMaxSessionsAndExpiryAndRingCap`（作废运行内 1 次） |
| **P2** | `MAC-restore-control` 小清理项 | `TerminalSessionScope.stopSaving` 栅栏守卫补齐 `if pending[binding.identity] == nil` 与 `endLocked` 对齐；清理未使用的 `TerminalSessionCore.protocolErrorFlag` 与 `MacTerminalColdRestoreCoordinator.swift:310` 过期注释；以提交返回值替代 `capturedLeaseByOrder` 旁表 |
| **P2** | 门禁脚本、测试夹具与契约卫生 | `waitForOutput(in:)` 不适用于偏移重定位场景（`BACKLOG.md:259`，跨越重定位的测试改用明确状态等待）；`scripts/check-apple-standards.sh` 第 6 项避开历史文档误命中；`scripts/e2e/lib/conn.sh` 协议版本收敛为单一 `airtty version --json`；`DAEMON-handoff-timing` `AirTTYSocketPublicationHold` 改非阻塞 FIFO 并补应答控制；`MobileIOSFeatureVerificationSuite` `FleetStore()` 注入隔离目录与 Keychain；iOS `UserDefaults` 测试域 `defer` 清理；Xcode test plan 自动配置 `TEST_RUNNER_AIRTTY_DATA_ROOT`；8 个连接层测试补 `#if DEBUG` 以支持全包 Release 测试；`TerminalRowModelReworkTests:284` 两侧 `XCTUnwrap`；P2-02b-1a 测试等待器/拆用例/结果名校正/`replayBoundary` 精度；P2-09 4 个 Go 测试文件 `gofmt`；并行 worktree 门禁文件集比对；P2-08a 基准各模式分进程复测以确认 ssh footprint 是否存在真实回归 |

### 6.4 轨道四：会话持有进程拆分（`P3-00a`，用户 2026-12-23 批准）

| 级别 | 条目 | 说明与处理方向 |
| --- | --- | --- |
| **P2** | `netd` 恢复决策双来源（`DAEMON-handoff-timing` Codex 审查） | 连接断开与子进程退出各自调 `scheduleDaemonRecovery`，在 `P3-00a` 重做重启语义时合并为单一串行生命周期协调器 |
| **P2** | `launchd` 接管旧 socket 采样过晚 + 真 `netd` 残留/关闭中 socket 拒绝连接 | 探测前采样旧 socket 身份以过滤残留，随 `P3-00a` 生命周期协调器一并处理 |
| **P2** | `netd` 进程卫生（`NETD-single-instance` / `05D-2` / `DATA-isolation` 复审遗留） | `--exit-with-parent` 管道与 CLOEXEC 原子创建；所有写状态 goroutine 纳入 `wg` 等待后才释放 state-dir 锁；不同 `--state-dir` 派生独立 socket；覆盖根下 `netd` 子进程隔离 `HOME`；可执行文件移走再移回同 inode 检测 |
| **P2** | `LocalPTYSession.revokeRenderAccessAndUnbind` 异步解绑期间重绑旧 core（`MAC-host-binding` 复审） | 撤销后由 controller 放弃 core 或进入终态，随 `P3-00a` 会话生命周期统一处理 |

### 6.5 轨道五：阶段 3 · Agent CLI（`P3-00`–`P3-08`）

| 级别 | 条目 | 目标卡与方向 |
| --- | --- | --- |
| **P1** | `BOT-sync` 命令输出读取过期即丢（`AppModel+WorkbenchBotIO.swift`） | 同步后移至主线程调用 `commandOutput` 易因后续输出抛 `.stale` 静默丢弃；由 `TerminalCommandCompletion` 契约在解析队列同 revision 直接携带输出（一并消除 `TAB-identity` 异步窗口内 Bot 改绑 P2） |
| **P1-2** | 阶段 3 零安装 `ReverseHookTunnel` 隔离约束（隔离审计） | `P3-03`/`P3-04` 启用 `ReverseHookTunnel` 时强制 per-attempt 令牌、严格回环校验与 UI 显式披露 B→A 信道，保持 `peerNetd` 为零跨宿主隧道默认基线 |
| **P2** | `mesh/server/signal.go` WS 重连补发时钟与 HTTP 不一致 | `P3-04` 统一使用服务端注入时钟源 |
| **P2** | `brokerNodeID` 与审批决定目标节点冲突（`PLAN.md:311,324,328`） | `P3-00` 审批状态机统一：决定一律发往实际 `brokerNodeID` |
| **P2** | `mesh/netd` 内部三独立生命周期隔离（连接与信任 / 进程与回放 / Agent·调度·工作树） | `P3-00` 契约定边界，P4 前落实 |
| **P2** | 审批卡五问体验标准 + 后台会话 `foregroundCommand` 字段 | 审批卡归 `P3-07`；Go PTY 列表增 `foregroundCommand` 供无标签后台会话展示前台命令 |

### 6.6 轨道六：阶段 4 · Bots / 编排与工作台（`P4-00`–`P4-10`）

| 级别 | 条目 | 目标卡与方向 |
| --- | --- | --- |
| **P1** | 同一主机的 SFTP 会话跨工作台窗口共享浏览位置与编辑草稿（`P2-05D-1` 审查） | 单独开卡拆分所有权：底层连接按主机共享，浏览目录与编辑草稿归窗口/面板独占 |
| **P2** | 删除 `WorkbenchNodeTier`、`WorkspaceNodeTier` 及 SQLite 列，清空 `scripts/unwired-allowlist.txt` 剩余 12 条 | `P4-00` 随 Autopilot/Worktree 等半成品模块一并删除（Quota/Bots 项按 `P3-06`/`P4` 收口） |
| **P2** | 阶段 4 首版范围聚焦与首页四高频入口架构 | 首版优先闭环「Mac 发起 → 服务器运行 → iPhone 接管 → 回 Mac 审查交付」；首页原型见 `P4-06` / `P5` |

### 6.7 轨道七：阶段 5 · 页面与体验打磨 / 终端细项 / 推迟与长期方向

- **终端体验、渲染与会话管理主要 P2 细项**（归 P5 或按需独立小卡）：
  - **观察与渲染**：粗粒度 `core.state` 观察导致滚动重算标签 chip（拆细粒度可观察投影）；`RENDER-cadence` 30 Hz 期限计时沿用 120 Hz 与 GPU 退避上限；`RENDER-freeze` 同步重入 `bind` / 迟到真实上屏旧快照 / `TerminalRenderSurfaceTypes.update` 锁内闭包迁移与台前调度遮挡实机复核（见 L10）；`RENDER-idle` 锁屏或 order-out 期间空闲重试；`RENDER-rebind-sync` GPU 设备换代消耗 `.content`；05C-A 同会话重绑清屏标志极窄窗口；`TerminalGuardImageRelayout` 多图片持锁耗时基准；关闭大 scrollback 后 malloc 页面滞留与 32 MiB 存档解码内存上限；本机终端首次右侧提示符列位置偏差。
  - **交互与文案**：标签标题被 TUI 文本污染（仅取 OSC 133 B→C）；右键「上/下一个提示符」无目标未禁用；Mac 隐式长 URL 跨可见快照截断；Mac/iOS 粘贴清洗策略合入 Core；P2-07 `JumpToLatestHint` 封顶数/`capped` 去重与 Kitty reportEvents 失焦松键丢失；崩溃后「上次画面」缺尾段 ~15s 输出与缺口提示；换发租约 2–30s 内强退回退旧租约及冷恢复首附着失败后重试降旁观；`MobilePortForwardSheet` 预填后视觉标签；`ConnectionEventStore.reconnectingSince` 重放归零（待 L7 观察）。
  - **会话目录、存档与协议细项**：`P2-0506D-0` / `05D-2` / `06D` 遗留（删除主机迟到绑定、访客结束权限对齐、未验证节点 `pendingRemovals` 入口、`callerRole` 硬编码 `.owner`、移除主机切号跳过清理、已结束会话默认折叠、会话列表英文本地化与全 App 图标按钮 AX 普查、删除主分屏丢选中项、历史横幅「新建 Shell」原位替换、布局清单升 schema v3）；`P2-02b-1b-ii` 事务中断 `.airtty-work-*` 启动清扫、`signIn(account:)` 可信装配复核、OSC 颜色来源跨冷恢复保留；`P2-02b-1a`/`confirm-target` 遗留（同 epoch >256 提示去重、`pty.closeRequest` 携带 `expectShellGeneration`、不同 forget mode 并发重试、关闭路径等终态）；`05C-D` 无 OSC 7 时 SFTP 目录启发式、`06C-0` `hostedPTYSessionID` 切进程内清零、存档失败持续反馈接口；同 `CFBundleVersion` 多副本并存的 `SMAppService` 跨路径重绑评估；`P2-09` 非阻断项（N1 注册表注入、N2 观察者取消令牌、N3 有界撤销集合、N5 `wireEndpoint` 比较、多问题挑战/编辑页基线过期 UX、`ProbeReport.AvailableAuthMethods` 展示核查、agent 来源口径、跳板悬空引用编辑提示、离线冷启动历史与同用户威胁模型升级）。
- **明确推迟 / 独立规划方向**：
  - **`PW-01` Windows 客户端迁移**（暂不安排，含 24 处 `MeshLinkType` 与旧 `/v1/bridge/pty`、`direct-dial --target`、`stream-metrics`）；
  - **MAS 本机终端组件**（随 App Store 版 Mac 发布推迟，届时一并统一 MAS 面板 `.policyDenied`/`.daemonUnavailable` 提示与 MAS 沙箱下 `netd` 构建身份判定）；
  - **120 Hz ProMotion 滚动验收**（待具备 120 Hz 物理屏设备复测或正式豁免）；
  - **高延迟 mosh 风格预测回显**（阶段 3 之后单独立卡）；
  - **连接偏好 `conn_preferences.json` iCloud 同步**（后期与用户确认冲突边界）；
  - **AirTTY 副驾与插件协议**（讨论稿见 [`design/copilot/PROPOSAL.md`](design/copilot/PROPOSAL.md)，最早于阶段 3 EventBus 后立卡）；
  - **`Packages/SwiftTerm` 分叉长期维护**（持续更新 `UPSTREAM.md` 与保持业务解耦）。

### 6.8 `BACKLOG.md` 历史条目现状核对（按类别区分，不笼统销项）

| 分类 | 具体条目与依据 |
| --- | --- |
| **① 代码根因已修（待阶段收尾核对销项）** | `TestAgentBrokerEventsRingPaginationTruncationAndControlTokenAuth`（`8fbd5e4c`）；`TerminalRenderIntegrationHost` 定时器 SIGTRAP（`ef5d915c`）；`MacOSOptimizationRegressionTests.testDaemonStderrWritesOver64KB...` MAS 失败（已加 `#if !SSHMON_MAS`）；`LocalProcess.swift` TSan 竞态与 `LocalPTYMasterIO.swift` 写缓冲截断（两文件均已删除）；`testMetalRendererPreferenceToggle...`（已随旧 Metal 开关删除）；`fallbackMenuHostID()`（`P2-05D-2` `c16da7c9` 删除）；`MAC-parity` H2/H3、`SESSION-list` H5/H7 与 `BOT-sync` 安装点（`89c0db2b`）；`RENDER-cadence` H1 冻结（`6f050116`）；`NETD-single-instance` 与 `P2-08c` 通知可见性（`43543ff7`） |
| **② 代码根因已修，但历史影响仍保留** | `DATA-isolation`（`a11f2339`）：新测试已隔离数据根，但 2026-12-08 至 12-23 对真实 `history.sqlite3`、`workspace.sqlite`、`Snapshots` 的历史写入仍保留未清理（已在 6.3 单独列出待用户决定） |
| **③ 继续观察 / 尚未关闭** | SSHMonKit FIFO 交接同族满载偶发（`ConnectionPTYSessionsTests.swift:318`、`AirTTYTerminalAttachmentControlTests.swift:343`，已在 6.3 登记）；2026-12-24 起登记的单次偶发用例（已在 6.3 登记）；`sidebar-flake-fix` 2 次偶发（已在 6.3 登记） |
| **④ 已作废不合入** | `ACCOUNT-seal-approvals`（`55cf9444`，前提错误，见 `ACC`）；`PERF-memory`（`29ea4558`，由 P2-08a 初版基准顺序颠倒引发的假象，分支仅留作 malloc 页面滞留参考） |

---

## 七、收尾与下一阶段入口

1. **阶段 2 正式签收前提（两项均须满足）**：
   - 完成第 1.3 节 **L1–L11** 全部现场真机验证，并将录屏、截图与日志写入 `docs/refactor/phase-2-evidence/p2-08/`；
   - 对尚未完成正式豁免的规格推迟项完成裁定：120 Hz ProMotion 滚动（补测 120 Hz 设备或正式豁免 `P2-08.md:17`）与 P1-07 场景 ②⑤ 推迟确认（注：故障矩阵第 7 行移入 `ACC` 及 MAS 本机终端推迟均已由用户分别于 2026-12-24 / 2026-12-12 正式裁定，无需重复裁定；第 6.3 节真实用户目录 `history.sqlite3`/`workspace.sqlite`/`Snapshots` 历史污染处置属独立用户决定项，不作为阶段规格签收前置）。
   - 上述完成后，再回填本报告第 1.3 节勾选栏、同步更新 `TASKS.md`（关闭 `P1-07`/`P2-08` 与冻结 `P2-00` 状态），并按**本报告第 6.8 节**分类①，逐条核对并清理 `BACKLOG.md` 中的对应条目。
2. **后续推进轨道（最终顺序与隔离项归属待 `ACC` M0 契约裁定）**：
   - **账号与远程访问专项 `ACC`**（先按 [`dispatch/ACC-v3-design-codex.last.md`](dispatch/ACC-v3-design-codex.last.md) 完成 M0 契约修订与冻结，并裁定 `P0-3` / `P0-4` Relay-Only 是并入 `ACC` M1/M2-R 还是走独立加固卡）；
   - **OpenSSH 与网络/终端隔离加固**（`P0-2`、`P0-5`、`P1-1` 及经 M0 裁定留作独立卡的条目）；
   - **阶段 3 前置 `P3-00a`（会话持有进程拆分）与 `P3-00`（Agent CLI 契约）**。
