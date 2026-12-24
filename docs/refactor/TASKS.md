# AirTTY 重构 · 全部任务清单（执行顺序）

> **分工（2026-12-08 用户最终调整）**：全部实现（Go + Swift）由 agy 执行，用户在 agy 中统一调度。Claude 只写接口契约卡（P1-00、P2-00、P3-00、P4-01）并审查每张卡，在 agy 中启动 Claude 审查的方法见 [`REVIEW.md`](REVIEW.md)。
>
> **执行 AI 必读**：
> 1. 先读 `AGENTS.md`（Claude）/ `GEMINI.md`（agy）与 `docs/refactor/PLAN.md`。
> 2. 在下方总表中找到**第一个状态为 ⬜ 且依赖全部为 ✅ 的、执行方是你的任务**，只做这一个。
> 3. 若该任务有独立任务卡（`cards/` 下的链接），以任务卡为准；否则以本文件该任务的小节为准。
> 4. 开始时把总表状态改为 🔄，完成后改为 🔍（待审查），写 `docs/refactor/cards/<任务号>.result.md`（格式见 AGENTS.md「完成交付」）。**不要自己改成 ✅**——只有 Claude 审查通过后才改 ✅。
> 5. 不 commit、不 push、不建分支（除非用户另行指示）；按 AGENTS.md「并行执行」用你的子 agent 拆分并行。
> 6. 遇到契约不清：写进结果文件的「质询」小节，按最保守理解继续或停下，不要自行改契约。
>
> **用户流程**：在 agy 中让它读本文件做下一个任务 → 完成后在 agy 里启动 `claude` 审查（见 REVIEW.md）→ Claude 把状态改为 ✅ 或写出退回项 → 再开启下一个。进度看板：`python3 scripts/refactor-board.py --open`。
> 标注「可并行」的任务彼此文件不重叠，可同时开两个 AI。

状态：✅ 审查通过且已提交（说明列写提交哈希）　🔍 已实现、待审查　🔄 已派发、执行中　⬜ 未开始　⛔ 被退回（见对应 review 文件）　⏸ 推迟

规则补充（2026-12-12 全项目审阅后）：每卡最多返工一轮，第二轮仍不过则重新拆卡或修订契约；跨模块大卡统一写 progress 文件（格式见 PLAN §1 第 10 条）；阶段 2 分「托管与恢复」「渲染与性能」两道验收门（PLAN 阶段 2「验收门」）。

---

## 总表

| 任务 | 执行方 | 依赖 | 状态 | 说明 |
| --- | --- | --- | --- | --- |
| **阶段 0 · 基线** | | | | |
| P0-01 | Codex | — | ✅ | Go 基线 [卡](cards/P0-01.md) |
| P0-02 | agy | — | ✅ | Swift 基线 [卡](cards/P0-02.md) |
| P0-03 | agy | — | ✅ | 补英文译文 [卡](cards/P0-03.md) |
| **阶段 1 · 连接** | | | | |
| P1-00 | Claude | P0 | ✅ | 连接层接口契约（已冻结）[卡](cards/P1-00-interface.md) |
| P1-01 | Codex | P1-00 | ✅ | 路由模型 + `mesh/conn` 骨架 [卡](cards/P1-01.md) |
| P1-01b | agy（用户指定，例外允许改 `mesh/proto/route.go`、`mesh/conn/**`） | P1-01 | ✅ | 按冻结裁定修订 [卡](cards/P1-01b.md) |
| P1-04 | agy | P1-01b | ✅ | Swift 契约类型 + 契约测试（可与 P1-02 并行）[卡](cards/P1-04.md) · [审查](cards/P1-04.review.md) |
| P1-04b | agy | P1-04, P1-02 契约增量 | ✅ | Swift 契约同步 P1-00 §8（Q1–Q20 裁定）[卡](cards/P1-04b.md) · [结果](cards/P1-04b.result.md) · [审查](cards/P1-04b.review.md) |
| P1-02 | agy | P1-01b | ✅ | Go 连接内核 + 迁移拨号 [卡](cards/P1-02.md) · [交接](cards/P1-02.progress.md) · [结果](cards/P1-02.result.md) · [审查](cards/P1-02.review.md)。复审通过（M1–M4 已核验） |
| P1-03 | Codex（3a–3g 已通过 Claude 审查；Go 侧完成，待与 P1-05 一起合并） | P1-02 | ✅ | netd `/v1/conn/*`、事件流、OpenSSH 托管、cbridge 与 E2E 脚本。[卡](cards/P1-03.md) · [结果](cards/P1-03.result.md) · [进度交接](cards/P1-03.progress.md) |
| P1-05 | Codex（agy 额度未恢复，用户 2026-12-10 改派） | P1-03, P1-04b | ✅ | 5a–5f 全部审查通过并提交（含 5c-t、5e-r、5f-r、5f-r2 返工）。推迟项：MAS 本机终端随「App Store 版 Mac 发布」推迟（用户 2026-12-12 裁定）；跨设备冒烟录屏交 P1-07。[卡](cards/P1-05.md) · [进度](cards/P1-05.progress.md) · [结果](cards/P1-05.result.md) |
| P1-06 | Codex（用户 2026-12-12 改派；含 Go 部分） | P1-05 | ✅ | 统一路由（Q52：Go 对外只出 RouteInfo）+ 路由徽标。阶段一（Go 契约、徽标原型）、阶段二（接线，删除 MobileChannelTransport、FleetNodeConnectionTier、workbenchTier）及阶段二返工均已审查通过并提交。推迟项：`WorkbenchNodeTier`、`WorkspaceNodeTier` 交 P4-00；重连等待计时归零交 P1-07 观察。[卡](cards/P1-06.md) · [派发](dispatch/P1-06-codex.md) · [结果](cards/P1-06.result.md) |
| P1-07a | Codex | P1-06 | ✅ | 查清 `TestOpenSSHInternalDialNativeProxy` 偶发失败的根因并修复：测试的 5 秒期限覆盖了新编译 helper 首次运行的 macOS 安全评估；改为就绪后计时，只改测试 [派发](dispatch/P1-07a-codex.md) · [结果](cards/P1-07a.result.md) |
| P1-07b | Codex | P1-06 | ✅ | netd 仅调试用的「只走中继」开关 `AIRTTY_DEBUG_RELAY_ONLY=1`，只在 magicsock 一处切断直连（含一轮返工），供 P1-07 场景 ④ 使用（用户 2026-12-12 裁定） [派发](dispatch/P1-07b-codex.md) · [返工](dispatch/P1-07b-r-codex.md) · [结果](cards/P1-07b.result.md) |
| P1-07 | Claude + 用户 | P1-03, P1-05, P1-06, P1-07a, P1-07b | ⏸ | 阶段 1 端到端验收：**推迟，整体并入 P2-08**（用户 2026-12-12 裁定：当前页面多为旧壳，录屏证据日后要重录）。场景清单保留在 [卡](cards/P1-07.md) |
| **阶段 2 · 终端** | | | | |
| P2-00 | Claude | P1-06 | 🔄 | 终端层接口契约：核心选择已裁定（三线程、netd 托管全部 PTY、终端存档瞬间恢复、只用 Metal；用户 2026-12-12），待执行方疑问后冻结 [卡](cards/P2-00-interface.md) |
| P2-01 | Codex（用户 2026-12-12 改派） | P2-00 | ✅ a22fe89…6d8c2d7 | netd 托管全部 PTY（本机/OpenSSH/SSHCore）+ `pty-sessions` 列表/续接 + PTY 测试迁入 Go [派发](dispatch/P2-01-codex.md)（返工 1 通过，[审查](cards/P2-01.review.md)） |
| P2-02 | Codex（用户 2026-12-12 改派） | P2-00（2b 还依赖 P2-03） | ✅ | `TerminalSessionCore` 跨平台会话核心（可与 P2-01、P2-03 并行） 2a ✅（[审查](cards/P2-02.review.md)），2b-1a ✅ 8f92bb0…458211c，合并 f7ee8c1；2b-1b-i ✅ c062292…64f0218，合并 1bd457e（Codex 三轮审查；提示指纹与未启动结束反馈两项遗留并入 Q1/Q2 收尾卡）；Q1–Q4 质询收尾 ✅ 合并见 git log（Codex S1–S3 + fix1，双轨 PASS）；2b-2 A 段 ✅ d7b72c9；2b-2 B1 输入 ✅ 1e7058d…8397610，合并 4b1dd2b（Codex 实施，三轮同族缺陷后重设计为单一准入所有者，复审 APPROVE；主线双轨 PASS 20261221-191343-64029 / 20261221-192226-82953）；B2a 进度+搜索 agy×2 执行中；2b-1b-ii ✅ 合并 77eeec3（统一存档授权栅栏重做，Codex 实施 F0–F4 + fix1，复审后余项降 P2 进 BACKLOG；双轨 PASS）；2b 按 Codex 卡片审阅（[审阅](dispatch/cards-review-p2-next-codex.last.md)）与契约增量重排为 2b-1a（连接层有序事件、回放边界 `replayUntil`、分层背压，P2-11 之后，[卡](dispatch/P2-02b1a-agy.md)）→ 2b-1b（Core 本体、存档与冷恢复，不改 Connection，可与 P2-09 并行，[卡](dispatch/P2-02b1b-codex.md)）→ 2b-2（按键、进度、控制权，[卡](dispatch/P2-02b2-codex.md)）（用户 2026-12-12）；2b 卡补全项目审阅 H6（存档偏移与回放缺口：输出带真实偏移、缺口时重置半截解析状态、回放期间限制副作用）与 H7（存档保留规则：离开 / 关标签保留会话 / 结束会话 / 忘记会话四种动作分开，账号与授权归属校验） [2a 派发](dispatch/P2-02a-codex.md)；2b-2 B2a（进度 + 搜索）✅ 合并 12dfe5b，主线 direct 20261221-212715-40868 / mas 20261221-211041-36575 PASS；B2b 引擎配置 ✅ 合入（direct 20261221-224131-57395 / mas 20261221-225019-75289 PASS）；B2c 命令语义 / 完成 / 端口提示 ✅ 合并 e55c828（fix1 同族封签缺陷后重设计为「同代内自身 C..D 标记的当前文本」，fix2b 单点换代，fix2c 门禁挂起回归；worktree direct 20261222-121102-9076 / mas 20261222-121842-24514 PASS）。**P2-02 全部完成** |
| P2-03 | Codex（用户 2026-12-12 改派） | P2-00 | ✅ | SwiftTerm：解析线程 + `TerminalStateGuard` 短锁 + 终端状态存档/恢复 [派发](dispatch/P2-03-codex.md) [审查](cards/P2-03.review.md) |
| P2-04 | agy | P2-03 | ✅ e58b48f…4c7533f（[审查](cards/P2-04.review.md)：返工 1 轮后通过；功能 13/14 通过 + 1 待 P2-08，体验 7/12 通过 + 5 待 P2-08（120 Hz / 真实 App / 实机）） | SwiftTerm 共享渲染内核：`TerminalRowModel` + Metal + 窗口渲染线程（`CAMetalLayer` 按需 `nextDrawable()` + 只给时刻的显示节拍时钟，用户 2026-12-13 裁定）+ 渲染唤醒 + 帧补充数据，独立宿主验收，**不接 App、不删旧路径**（契约 §5.2.1，Codex 讨论后 2026-12-13 调整）[卡](dispatch/P2-04-agy.md) |
| P2-05 | agy | P2-01, P2-02, P2-04（05A/05B 只依赖 2a） | ✅ 05A ✅（合并 dcec6a6）；05B ✅；05C ✅（Wave 1 A/B/C + 05C-D Mac 集成，返工 4 轮后 Codex APPROVE，合入主线；集成修复 7abdbc80、渲染死锁修复 d8aef7f4；主线 direct 20261223-084640-72900 / mas 20261223-085538-92670 PASS）；06C-E 共同删除 ✅；05D：D-0 Core 会话目录 ✅ 423e4edf、05D-1 窗口状态拆分 ✅ 470f0455，05D-2 Mac 会话列表与管理 ✅ c16da7c9（[方案](cards/P2-0506D.plan.md)）；切片 05A 分屏 → 05B 外观 → 05C 整体接入新内核 → 05D 会话管理（[方案](dispatch/P2-0506-plan-codex.last.md)） | 迁移 macOS 本机/远端会话到 `TerminalSessionCore`，接入共享渲染内核，删除 App 内 fork 与 macOS 旧渲染（CG、`MTKView`、旧 scheduler、Metal 开关、旧 renderer）；与 P2-06 后合入者删除 `guardedParser` 及旧引擎兼容分支 |
| P2-06 | agy | P2-02, P2-04（06A/06B 只依赖 2a 与 P2-09 释放文件） | ✅ 06-0 公共基线 ✅ 48e16d9；06A 分屏 + 06B 外观 ✅ 合并返工后合入 65a7b3a（direct 20261221-223427-38082 / mas 20261221-222656-21774 PASS）；06C ✅（Wave 1 + 06C-D iOS 集成，fix2 后 Codex APPROVE，合入 3fede5e0；同上主线双轨 PASS）；06C-E 共同删除 ✅（返工 1 轮，Codex APPROVE，合入 3a29bbd8：Terminal 只由 TerminalStateGuard 构造，删除旧引擎、HeadlessTerminal/LocalProcess/Pty；主线 direct 20261223-094928-46296 / mas 20261223-095834-64664 PASS）；06D 会话管理 ✅ 合入 a949b6e5（返工 1 轮，Codex APPROVE，双轨 PASS） | iOS 终端换共享 Metal 渲染 + 共享分屏/活动状态 + 存档恢复 + 删除旧实现；与 P2-05 后合入者删除 `guardedParser` 及旧引擎兼容分支 |
| P2-07 | Codex（接线）+ Grok（门禁修复） | P2-05, P2-06 | ✅ 合入 478347ef（direct 20261224-120927-72723 / mas 20261224-121737-89416 PASS；接线返工 1 + fix2，门禁修复 3 轮，Codex APPROVE） | 滚动统一 + 「回到最新」三端一致（SwiftUI 原型先审） |
| P2-09 | Codex（用户 2026-12-16 指定；R1+R2 经返工 1 被否后改为契约 v2 按需拉取） | P2-11, P2-02b-1a | ✅ R1+R2 afaf48e…f635043，合入 8897577；R34 收尾（取代旧 R3/R4）见 git log（Codex 复审 APPROVE，双轨 PASS） | 统一认证：netd 管连接（ConnKey 作用域、作废即关闭）、App 管密钥、拨号时定向拉取材料；契约 [P2-09-pull-contract](cards/P2-09-pull-contract.md)、[重设计](cards/P2-09-redesign-pull.md)、[R1+R2 结果](cards/P2-09-R12.result.md)、[R34 结果](cards/P2-09-R34.result.md)。真机验收（硬件 SE、iOS Face ID/锁屏/重启）移交 P2-08；威胁模型升级推迟（用户 2026-12-17） |
| P2-10 | Claude 子代理（Codex 无额度，用户 2026-12-12） | P2-01 | ✅ 6253499（[审查](cards/P2-10.review.md)） | 按 Codex 卡片审阅修订。门禁升级（全项目审阅 M8）：`test-all.sh` 纳入完整 Go vet/test、关键包 `-race`、SwiftTerm 测试，从源码构建 netd 夹具，记录提交哈希、工作区差异、跳过项 [卡（草案）](cards/P2-10.md) |
| P2-08 | Claude + agy | P2-07, P2-09, P2-10, P2-11 | ⬜ | 两道验收门（托管与恢复、渲染与性能）+ 性能复测对比 P0 基线（同设备、同构建模式、同数据集）+ 故障矩阵中阶段 2 相关的行 + 端到端验收（含推迟的 P1-07 连接层 12 个场景） |
| P2-11 | Codex → 返工 agy（用户 2026-12-13） | P2-01 | ✅ 5f0f9dc…0aacec2（[审查](cards/P2-11.review.md)：返工 2 轮后通过，独立 worktree 门禁 PASS） | 协议版本与能力握手（Claude 补充，用户 2026-12-12 同意）：统一复用 `proto.ProtocolHandshake`，`GET /v1/conn/hello`、请求带版本头、`upgradeRequired`、能力列表；对端同样握手；Swift 按能力而非字段存在判断。契约见 [P2-11-interface A 部分](cards/P2-11-interface.md)；一张卡分本机与对端两段；先于 P2-02b-1a 与 P2-09 [卡](cards/P2-11.md) |
| PW-01 | 待定 | P2-01 | ⏸ | **暂不安排（用户 2026-12-12）**：Windows 客户端迁移到 P1/P2 新接口（删除旧 `/v1/bridge/pty` 等调用与 `MeshLinkType` 旧路由模型，共享 IPC、错误码、状态机与 golden）（全项目审阅 M6） |
| **阶段 3 · Agent CLI** | | | | |
| ACC | Claude 方案 → 实现方 | P2-08 | ⬜ | **账号与远程访问专项**（2026-12-24 用户定为独立专项，不属于 P2-08）：本机宿主独占工作、RemoteAccess 为远端唯一入口、账号与设备身份库（每个「服务器+账号」随机身份，仅移除设备时销毁）、在线状态机、MeshRuntime；统一能力表、自己设备三档与授权弹窗、共享细化（只看 / 可操作、局域网、每次确认、单会话共享）、在线名单与断开、访问记录、设备管理与账号安全。草案 [design/mesh-membership.md](design/mesh-membership.md)，里程碑 0–6；开工前 Codex 对抗审查 |
| P3-00a | Claude 方案 → 实现方 | P2-08 | ⬜ | **会话持有进程拆分**（用户 2026-12-23 批准，P3-00 前置）：每个本机 PTY 由一个极小、协议冻结的持有进程持有（PTY 主端、shell、输出环形缓冲、退出码；参考 iTerm2 iTermServer、VS Code ptyHost）；netd 只做组网 / SSH / 仲裁 / API，启动时从 state-dir 重新接管持有进程。效果：netd 升级、崩溃、重启都不中断本机会话、托管会话和系统 ssh 回退会话（Go 内置 SSH 直连仍会断开并重连）。落地后 netd 的 `restartSafe` 恒为 true，删除「会话结束后再重启」的提示与等待逻辑。动工前先做 Codex 对抗审查 |
| P3-00 | Claude | P2-08 | ⬜ | Agent 层接口契约，先定四项前置（PLAN §3.0）：最小领域模型（Workspace/Session/Run 身份，提前自 P4-01）、五引擎能力矩阵（交互 PTY 与结构化进程/RPC 两种执行方式）、审批状态机（唯一 `brokerNodeID`，可重同步不丢事件）、远端三种运行模式分开验收；补充号池 / 运行尝试 / PinnedConstraint / 跨域授权契约与各引擎实测（[方案](design/P3-account-switching.md) §9） |
| P3-01 | agy | P3-00 | ⬜ | Catalog + **首个引擎** Adapter（发现/启动/解析/审批参数/配额），用于纵向闭环；首个引擎为 **Claude Code**（用户 2026-12-12） |
| P3-02 | agy | P3-01 | ⬜ | SessionManager + EventBus（SSE） |
| P3-03 | agy | P3-02 | ⬜ | 远端 Agent：有 netd 远端 + 零安装（ReverseHookTunnel）+ 远端会话托管程序（P2-00 U4） |
| P3-04 | agy | P3-02 | ⬜ | 唯一审批链到手机（netd→服务端→APNs→决定回流）（可与 P3-03 并行）。**验收补充（2026-12-24，Codex 账号边界审查 P0-4）**：转发由 netd 的 Mesh 登录生命周期拥有，登出即关闭；每条转发记录绑定本次登录，A→B→A 不恢复旧授权；服务端在登出时撤销该登录的待处理项、待下发命令与后续投递；Broker 拒绝迟到或来自已关闭登录的决定；撤销远程权限不影响本机审批；验收分开两件事——Mac 上旧决定立即无效（必须保证），已送达旧手机的内容消失（尽力） |
| P3-05a | agy | P3-02 | ⬜ | 多账号：号的登记与官方登录、额度识别与显示、位置页额度摘要（[方案](design/P3-account-switching.md)，用户 2026-12-22 确认）（可与 P3-03/04 并行） |
| P3-05b | agy | P3-05a, P3-04 | ⬜ | 手动一键换号（含号池与整池切换）+ 配额统一 + 续跑真正重启 + 全部执行安全（启动幂等、不重放、审批终止、崩溃恢复）；验收含 3 Workspace 并行整池切换 |
| P3-05c | agy | P3-05b, P3-01b | ⬜ | 自动换号策略（风险确认、资格判断、等待后定时续跑），只增加触发策略 |
| P3-06 | agy | P3-02 | ⬜ | Swift 改为消费 netd：删除 BotCLI*/PATH/配额解析；启动 Agent UI |
| P3-07 | agy | P3-04, P3-06 | ⬜ | 审批卡（招牌组件，含换号确认卡、风险确认页）Mac/iPhone/Watch（SwiftUI 原型先审） |
| P3-01b | agy | P3-03, P3-04 | ⬜ | 首个引擎纵向闭环（本机交互 + headless → 真实审批 + 手机决定 + 断线恢复 → 远端两种模式）验收通过后，扩展其余 4 个引擎 Adapter |
| P3-08 | agy | P3-01b, P3-05..07 | ⬜ | `scripts/agent-smoke.sh` 5 引擎冒烟（含两个真实号换号续跑） + 端到端验收 + 故障矩阵中阶段 3 相关的行 |
| **阶段 4 · Bots/编排 + 操作页面** | | | | |
| P4-01 | Claude | P3-08 | ⬜ | 领域模型接口契约（Location/Project/Workspace/Session/Bot/Automation/Run/Task/TaskAttempt），附能力清单、需保留的测试、数据迁移方案；按三个里程碑组织 |
| P4-00 | Claude + agy | P4-01 | ⬜ | 删除半成品（Go 与 Swift 各一份，可并行）：**在替代契约之后**执行 |
| P4-02 | agy | P4-00 | ⬜ | 里程碑 1：领域模型 + SQLite + 订阅 API |
| P4-03 | agy | P4-02 | ⬜ | 里程碑 1：Workspace/worktree 全功能 |
| P4-04 | agy | P4-07 | ⬜ | 里程碑 2：Bots + Automation（cron/webhook/CI/告警），在里程碑 1 主链路验收后开工；Bot 选号池 + API Key 额度与预算（[方案](design/P3-account-switching.md) §7） |
| P4-05 | agy | P4-04 | ⬜ | 里程碑 3：编排 Run/Task/TaskAttempt + `airtty` CLI + `--on` 跨机 + 竞赛配方 |
| P4-06 | agy | P4-01 | ⬜ | 页面信息架构 SwiftUI 原型（全部页面，先审） |
| P4-07 | agy | P4-03, P4-06 | ⬜ | 里程碑 1：macOS 项目/Workspace + 审查交付（diff 批注→Session、PR、Checks），完成即验收主链路 |
| P4-08 | agy | P4-04, P4-05, P4-06 | ⬜ | 里程碑 2、3：macOS Bots、收件箱、编排 Run 视图 |
| P4-09 | agy | P4-07, P4-08 | ⬜ | iOS/iPad：收件箱、Workspace、只读 diff、决策门 |
| P4-10 | Claude + 用户 | P4-09 | ⬜ | 阶段 4 端到端验收 |
| **阶段 5 · 整体页面** | | | | |
| P5-01 | agy | P4-10 | ⬜ | 设计系统 + 快捷键表 |
| P5-02 | agy | P5-01 | ⬜ | 全 App 一致性打磨 + 全量设计审查 |
| P5-03 | Claude + agy | P5-02 | ⬜ | 品牌 SSHMon → AirTTY + 配置迁移 |
| P5-04 | agy | P5-02 | ⬜ | `AppModel` 拆分 + 删除旧 Workbench 壳（可与 P5-03 的 Claude 部分并行） |
| P5-05 | Claude + 用户 | P5-03, P5-04 | ⬜ | 端到端总验收 |

---

## 阶段 1 · 连接

全部任务有独立任务卡，见总表链接。阶段完成标准见 PLAN.md 阶段 1「验证」与 `cards/P1-07.md`。

---

## 阶段 2 · 终端（规格：PLAN.md 阶段 2）

**阶段硬指标（来自 P0 基线，见 `phase-0-evidence/terminal-baseline.md`）**：本机 `cat` 50 MiB 最大主线程阻塞 ≤ 100 ms（基线 13,241 ms）；吞吐 ≥ 基线；10 万行滚动无漂移；5 会话内存 ≤ 基线；App 强退重启后会话全部可重附着。**P2-00 增补（§9）**：按键到上屏本机 P95 ≤ 1 帧（`cat` 进行中同样）；冷启动 ≤ 300 ms 显示上次画面与 scrollback；空闲时暂停刷新。各卡以 [P2-00 契约](cards/P2-00-interface.md) 为准，与下文冲突时以契约为准。

### P2-00 · 终端层接口契约（Claude）
产出 `cards/P2-00-interface.md`：`PTYTransport`（基于 `ConnectionService.openPTY`/`PTYHandle`）、`TerminalSessionCore` 公共 API 与插件协议（ActivityDetector/TitleResolver/DirectoryTracker/ApprovalHint/QuotaHint）、`TerminalSplitTree`、`TerminalAppearanceStore`、视口快照类型、netd 本机 PTY 列表/重附着路由。

### P2-01 · netd 托管 PTY（Codex）
- 范围：`mesh/ptyhost/**`、`mesh/connsvc/**`、`mesh/netd/` 中 PTY 相关。按 P2-00 §8：**SSHCore 远端 PTY 也由 `ptyhost` 托管**（删除 `sshPTYBridge`），新增 `GET/DELETE /v1/conn/pty-sessions`（删除 `/v1/agent/local-pty` 的 GET/DELETE），ticket `labels`，`session` 控制帧 `replayFrom`，续接后让全屏程序重画，`shellReplaced` 控制帧。
- 本机 shell/命令经 `/v1/conn/ticket kind=pty target=local` 打开（与阶段 1 统一），支持多端附着、仲裁、`detach`、按 sessionId 列表与重附着、回放缓冲（续连偏移）。
- App 退出不影响会话；netd 重启时会话结束并发出 `closed` 事件。
- 将 `testForkPTY…` 的语义迁为 Go 测试：控制终端、Ctrl-C→SIGINT→退出码 130、无僵尸、子进程回收。
- DoD：`go test -race ./netd/...` 通过（非沙箱运行）。

### P2-02 · TerminalSessionCore（agy）
- 范围：`Packages/SSHMonKit/Sources/SSHMonCore/Terminal/**`。
- 管线：`TerminalPTYTransport`（即 `AirTTYTerminalAttachment`）→ 唯一 `TerminalOutputCoalescer`（带背压）→ 解析线程 → `TerminalStateGuard`；插件化活动/标题/目录/审批提示/配额提示；`TerminalCheckpointStore`（P2-00 §6.2）。
- `TerminalActivityStateMachine` 下沉此处；`TerminalAppearanceStore`（字体/主题/scrollback 默认 10,000 上限 100,000）；`TerminalSplitTree` 跨平台模型。
- 只建新实现 + 单测（coalescer 背压、分屏树、活动迟滞），本任务不迁移调用方。

### P2-03 · 解析移出主线程（agy，SwiftTerm 分叉）
- 范围：`Packages/SwiftTerm/**`。按 P2-00 §5.1、§5.3、§6.1：每会话解析线程分片执行 `Terminal.feed`（每片 ≤ 2 ms 或 64 KiB）；`TerminalStateGuard` 短锁；`TerminalRenderSource.copyFrame` 只拷贝脏行（`BufferLine.contentGeneration`）；DEC 2026 门控在拷贝端；`Terminal.serializeState/restoreState`；删除 committed-viewport 机制。
- 单测：并发 feed 与渲染拷贝一致性、持锁时长上限、DEC 2026 门控、存档往返（主屏/备用屏/模式/scrollback）。更新 `Packages/SwiftTerm/UPSTREAM.md` 记录分叉改动。

### P2-04 · 共享行模型 + Metal（agy）
- 见 [执行卡](dispatch/P2-04-agy.md) 与契约 §5.2.1：只建共享渲染内核并在独立宿主验收；macOS 接线与 CG/Metal 开关删除移到 P2-05，iOS 移到 P2-06（Codex 讨论后 2026-12-13 调整：Core 尚未存在时旧视图无法安全改用 guard）。

### P2-05 · macOS 会话迁移（agy）
- `SSHTerminalSession`、`LocalPTYSession` 改建在 `TerminalSessionCore` 上；本机会话经 netd（P2-01）。
- 删除：`LocalPTYProcessTransport.swift`、`LocalPTYMasterIO.swift`、`LocalPTYSession` 中 fork/exec/读写、SwiftTerm `LocalProcess` 在 App 中的使用、`SSHTerminalSession+Appearance.swift` 与 `LocalPTYSession.swift:148-275` 的重复外观逻辑、上述被删测试（已迁 Go）。
- App 启动时按 P2-00 §6.3 恢复：先显示存档画面，再列出 netd 存活会话按偏移续接（UI 入口在现有工作台，无新页面）。
- 体验（契约 §5.2.1「体验语义」，Codex 体验审查 2026-12-13）：切换标签、拖标签到新窗口、拆分合并窗格无错误会话首帧；窗口在 120 Hz Retina 与 60 Hz 外接屏间拖动时字号稳定、栅格清晰；`NSTextInputClient` 改用共享输入几何，删除对旧 `caretView` 的定位依赖；拖选、双击选词、三击选行、链接命中只用 `TerminalPresentedSnapshot`；VoiceOver、失焦、最小化、遮挡接入 Surface 策略；存档恢复与新建空终端明确分开。
- DoD：`git grep -w` 为 0：`LocalPTYMasterIO`、`LocalPTYProcessTransport`；`test-all.sh` 全绿。

### P2-06 · iOS 终端（agy）
- 新 `MobileTerminalView` 基于共享渲染线程 + RowModel；重开 App 按 P2-00 §6.3 恢复；`MobileTerminalSessionController` 建在 `TerminalSessionCore` 上；分屏用 `TerminalSplitTree`；活动状态用共享状态机。
- 删除：`MobileTerminalRowShaper`、`MobileProceduralGlyphRenderer`、CoreGraphics `draw(_:)` 路径、`TerminalSplitWorkspaceView` 独立模型、`+BridgeAndPreview.swift:243-350` 重复迟滞、`PersistentPTYSessionStore`、`MobileTerminalView.feed` 的 `yDisp` 保存/恢复、硬编码 5,000 scrollback。
- 保留并接入：`MobileTerminalView+ScrollPhysics.swift` 手势物理。手势物理改为不直接写 `terminal.buffer.yDisp` / `userScrolling`，只经 Core 视口接口；手势时钟与渲染时钟不得各自驱动重绘。
- 体验：IME（`firstRect` / `caretRect` 当前分别按 Swift 字符与 UTF-16 计数）改用共享输入几何；核对构建产物 `CADisableMinimumFrameDurationOnPhone`。真机用例：滚动惯性中切标签、选择时大量输出、输入中文时弹出收起键盘、iPad 分屏尺寸连续变化、外接键盘与软件键盘切换、捏合改字号、横竖屏、后台恢复后键盘与阅读位置、低电量、外接显示器、动态字体最大辅助字号不裁字。Simulator 不能替代真机。

### P2-07 · 滚动与「回到最新」（agy）
- 先做 SwiftUI 原型：新输出提示 + 「回到最新」按钮（macOS/iPhone × 浅/深 × 默认/大字号），快照 PNG 到 `docs/refactor/design/jump-to-latest/`，apple-design-skill 审查 Critical/High=0，**停下等审批**，再接线。
- 阅读历史时不被拉回底部只依赖引擎 `userScrolling` 与满缓冲平移；三端一致；满缓冲滚动不漂移单测（含 iOS）。
- 「打字时回到底部」开关（`TerminalAppearanceStore.scrollToBottomOnInput`，默认开，用户 2026-12-13）：在现有终端设置页加一个系统 Toggle，三端读同一个值，开与关两种行为都要有测试；原型阶段一并出图。
- 行为按契约 §5.3「输入跟随」逐条验收（可打印输入回底、修饰键与选择不回底、回到最新取消惯性并清零子行偏移、备用屏不提示、锚点被裁停在最近历史、计数节流）。

### P2-09 · 连接计划与凭据拆分（Codex，草案见 [卡](cards/P2-09.md)）
- 全项目审阅 H4：`Target` 带密码、私钥 PEM、口令，`RoutePlan` 保留完整 Target，plan/ticket 响应直接返回，托管 SSHCore 长期持有。拆成 `ConnectionTarget`（连接描述与身份引用）、`DialCredentials`（仅当次认证）、`RoutePlan`（可安全返回与记录）。

### P2-10 · 门禁升级（Codex，草案见 [卡](cards/P2-10.md)）
- 全项目审阅 M8：`test-all.sh` 成为真正的全项目门禁；真实 netd 测试始终用当前源码构建的二进制。

### P2-08 · 阶段 2 验收（Claude + agy）
- 按两道验收门分别验收（PLAN 阶段 2「验收门」）；性能对比固定同设备、同构建模式、同数据集（全项目审阅 M7）；执行故障矩阵（PLAN「故障验收矩阵」）中杀 App、杀 netd、shell 被替换、缓冲溢出后强退、两台设备同时附着、共享到期/撤销/离线、切换账号七行。
- agy 在桌面会话复跑 `scripts/bench/terminal-bench.sh`（尽量物理 ProMotion 屏 + 真实 SSH 主机），输出对比表到 `phase-2-evidence/`。
- 端到端：vim/htop/tmux/claude 交互、中文输入法、粘贴确认、Kitty 键盘协议；App 强退后重启，本机与远端会话全部可重附着且输出连续；iPhone 实机滚动录屏。
- **并入 P1-07（用户 2026-12-12 裁定）**：阶段 1 的 12 个连接场景（[P1-07 卡](cards/P1-07.md)）在新终端页面上一起验收，脚本判定与录屏都在此完成。
- Claude 写 `phase-2-report.md`，同时覆盖阶段 1 的连接层结论（不再单独写 `phase-1-report.md`）。

---

## 阶段 3 · Agent CLI（规格：PLAN.md 阶段 3）

CLI 实测参数见 `phase-0-evidence/cli-help/`（agy 1.5.26、opencode 1.18.15、claude 2.1.337、codex 0.169.0、gemini 0.68.0）。

### P3-00 · Agent 层接口契约（Claude）
**前置四项（PLAN §3.0）**：最小领域模型（Workspace/Session/Run 身份）、五引擎能力矩阵、审批状态机、远端三种运行模式。之后产出 `cards/P3-00-interface.md`：`Adapter` 接口、`AgentEvent` 统一事件、`SessionManager` API（create/list/attach/stop/resume，交互式与 headless）、EventBus SSE schema、审批事件与决定的 wire 格式（含服务端 inbox）、配额事件、golden 文件规则（沿用阶段 1 做法）。

### P3-01 · Catalog + 5 Adapter（Claude）
- 范围：`mesh/agent/**`。唯一 Catalog；每引擎 Adapter：Discover（路径/版本/登录状态，PATH 只用 `path_resolver`）、LaunchInteractive（临时 hooks 配置，不改用户全局/仓库配置）、LaunchHeadless（claude `-p --output-format stream-json`、codex `exec --json`、gemini `--output-format stream-json`、agy `-p --output-format stream-json`、opencode `run --format json`）、ParseStream（复用 `transport` 解析器）、ApprovalModeArgs、ReadQuota；能力探测（`--help` 关键参数），不满足时降级为纯终端会话。
- golden：每引擎 stream 样例 → AgentEvent。

### P3-02 · SessionManager + EventBus（Claude）
- 会话 = 在某 Location 的 PTY（阶段 1/2 的 `/v1/conn` 与 netd PTY）中按 Adapter 启动；headless 输出经 Adapter 解析为 AgentEvent。EventBus 以 SSE 推送会话事件、审批、配额（替代轮询）。`PrepareSession`/`SelectTier` 实际被调用，否则删除。

### P3-03 · 远端 Agent（Claude）
- **远端会话托管程序（P2-00 U4，用户 2026-12-12 裁定并入本卡）**：远端 shell 挂在远端托管程序上，SSH 断线、Mac 睡眠、iPhone App 被杀都不丢会话；作为 `ptyhost.Handle` 的一种接入（P2-00 §8.3），按主机可关闭。
- 有 netd 的远端：经 Mesh 调远端 SessionManager。零安装远端：sshcore 远端 PTY 启动 + `ReverseHookTunnel`（`-R`）把 hooks 回到本机 Broker。端到端测试（Docker sshd 即可）。

### P3-04 · 唯一审批链到手机（Claude）
- hook-bridge → Broker → PolicyEngine →（自动 | 挂起）→ EventBus；netd 脱敏 POST `/api/v1/events/ingest` → inbox → APNs；任一端决定 → 服务端 WS → 目标为运行 Agent 的节点 → `Broker.Resolve`，并广播「已处理」。
- 修复 BACKLOG：重连补发与 HTTP 统一使用服务端时钟源。
- 删除：iOS 对不存在的 `/api/v1/autopilot/runs` 的服务端依赖（Swift 侧由 P3-06/P4 处理）。
- 测试：两端同时决定只生效一次、过期拒绝、离线补发。

### P3-05a / b / c · 配额、续跑与多账号换号（规格 [`design/P3-account-switching.md`](design/P3-account-switching.md)，用户 2026-12-22 确认）
- 配额只在 Go 计算（终端文本、JSONL、headless 流三来源），经 EventBus 推送；`resume_scheduler` 触发 `SessionManager.Resume` 真正重启/续跑，删除 `resume_control.go:155` 合成事件做法（P3-05b）。
- 05a：号的登记（官方 CLI 登录、独立配置目录、重复登记拒绝）、额度识别与显示、位置页额度摘要。
- 05b：号池 `(执行节点, 引擎, 工作域)` 与当前号、手动一键换号与整池切换、交接视图 + PinnedConstraint、启动幂等、输入交付后不重放、审批随 Attempt 终止、崩溃恢复；验收规格 §8 全部（自动触发除外）。
- 05c：自动换号策略（风险确认、资格判断、等待后定时续跑加随机延迟），只增加触发策略。
- P3-07 审批卡同批出换号确认卡、风险确认页与号管理页原型（SwiftUI 原型先审）。API Key 额度并入 P4-04。

### P3-06 · Swift 消费 netd（agy）
- 删除：`BotCLIInvocationBuilder`、`BotCLIStreamParser(+Adapters/+FieldHelpers)`、`BotCLIRunner`、`LocalAgentDiscovery`/`RemoteAgentDiscovery` 的 PATH 拼装（4 份）、`AgentQuotaTextParser`、`LocalCodexQuotaReader`、`mergedPATHPrefix`、Swift `AgentCLICatalog`、Mac 对 `/v1/agent/approvals/pending` 的轮询、`TerminalApprovalRegistry`。
- 新增：订阅 EventBus；「启动 Agent」（引擎选择 + Location）走 SessionManager；配额只显示。
- allowlist 中 `onCopyClaudeSetupCommand`、`onOpenAutonomySettings`×2、`onCustomTurnStream` 接通或删除。

### P3-07 · 审批卡（agy，招牌组件）
- 按 PLAN §5.2 第 3 条：命令原文等宽、风险等级、目录、所属 Workspace、超时倒计时；允许 / 拒绝 / 本工作区总是允许；Mac 内联 + 菜单栏快速审批、iPhone（通知直达 + 锁屏动作）、Watch 同一结构；处理后其余端同步消失 + 轻确认动效（尊重减弱动效）。
- 先 SwiftUI 原型 + 快照 + 设计审查，**停下等审批**，再接线。

### P3-08 · 阶段 3 验收
- Claude 写 `scripts/agent-smoke.sh`：5 引擎 × {交互启动、headless 一轮、需审批命令、拒绝、配额读取}。
- 端到端：Mac 发起→手机锁屏审批→Agent 继续；手机离线时 Mac 审批；两端同时点只生效一次；零安装远端 claude 审批回到 Mac；额度用尽暂停→重置后自动续跑。

---

## 阶段 4 · Bots/编排 + 操作页面（规格：PLAN.md 阶段 4，对标 Orca）

### P4-00 · 删除半成品（Claude 与 agy 各一份，可并行；在 P4-01 契约之后）
- 前提：P4-01 已给出替代契约、能力清单、需保留的测试与数据迁移方案。
- Claude：`mesh/autopilot`、`mesh/dispatch`、`mesh/aiops`、`mesh/connectors`、`mesh/sandbox`（若 P3 未用）、`netd/orchestration_control.go`、`netd/m5_control.go`、`netd/workspace_control.go` 的 autopilot 部分、`cmd/airtty` 的 autopilot/orchestration/ecosystem 子命令、服务端与 Web 的 M5（团队治理、审计链、多区域中继、协作共享、HA 运维包）。保留 `mesh/worktree`、`mesh/diff`。
- agy：`App/macOS/Workbench/{Autopilot,Orchestration,Ecosystem,Worktree}/`、`WorkbenchM3Wiring.swift` 对应 store、`App/iOS/Cockpit` 编排/AIOps 部分、`SSHMonCore` M4/M5 模型、`MeshIPCClient+M4Orchestration/+M5Ecosystem` 与对应模型、`WorkbenchBotPersistence`。保留 Diff、SourceControl。清空 `scripts/unwired-allowlist.txt` 中已删功能条目。
- 另需删除（P1-06 转来，用户 2026-12-12 裁定）：`WorkbenchNodeTier`、`WorkspaceNodeTier` 及其 SQLite 列，与所在模块一并删除。
- DoD：全部测试绿；被删目录 `git grep` 无引用。

### P4-01 · 领域模型契约（Claude）
按三个里程碑组织（PLAN §4.00）。产出 `cards/P4-01-interface.md`：PLAN §4.1 十个实体（含 TaskAttempt）的字段、状态机、SQLite schema、netd 路由与订阅流、`airtty` CLI 命令面；「发给 Agent」统一以 Session ID 为目标。

### P4-02 · 领域模型实现（Claude）
- netd 持有，SQLite；CRUD + 订阅流；迁移 `SSHMonPersistence` 中闲置的 `WorkspaceProjectRecord` 等（对齐或删除，与 agy 协调由 Claude 派需求卡）。

### P4-03 · Workspace / worktree（Claude）
- 从分支/提交/远程分支/PR/Issue 创建（后台、进度、可取消）；`.worktreeinclude`；APFS 克隆共享目录；休眠/唤醒/归档/删除（脏目录与未合并分支保护、强制删除确认）；发现外部 `git worktree add`；多仓库项目组。全部真实 git 操作 + 集成测试（临时仓库）。

### P4-04 · Bots + Automation（Claude）
- Bot（名字、Location、默认引擎、`SOUL.md`/`MEMORY.md`、技能、权限策略）；每次运行在 worker worktree 并生成 Run；触发器 cron/RRULE、GitHub webhook、CI 失败、监控告警（只读排查 + 修复需审批）、手动；可钉在服务器 24h 运行；「需要你」进收件箱。

### P4-05 · 编排 + `airtty` CLI（Claude）
- `task create|ready|dispatch|complete|fail|block`、`message send|ask|check --wait`、`worker start`（心跳默认 5 分钟）、`gate ask|resolve`、`--on <location>` 经 Mesh 跨机；**dispatch 必须经 SessionManager 真正启动 Agent**；同题竞赛 = 一个 Task 派 N 引擎 + diff 对比选一。

### P4-06 · 页面原型（agy）
- 按 PLAN §5.4 信息架构，为全部阶段 4 页面写 SwiftUI 原型（假数据）：macOS 三栏主窗口、Workspace 详情各标签、Bot 列表/主页、编排 Run 视图、收件箱；iOS 收件箱、Workspace、只读 diff、决策门；iPad 三栏。每页先写流程说明（入口、主路径、空/加载/错误/离线、键盘与手势、文案）。
- 快照 PNG 到 `docs/refactor/design/<页面>/`（浅/深 × 默认/大字号），apple-design-skill 报告 Critical/High=0，对照 PLAN §5.2 灵魂自查。**整批停下等 Claude 与用户审批。**

### P4-07 / P4-08 / P4-09 · 页面接线（agy）
- 把已审批原型接上 netd 订阅流（禁止页面本地伪造状态）；P4-07 macOS 项目/Workspace + 审查交付；P4-08 macOS Bots、编排、收件箱；P4-09 iOS/iPad。每个任务实现后截图与原型并排入证据目录并再审一次。

### P4-10 · 阶段 4 验收
PLAN 阶段 4「验证」①–⑥，`check-unwired-hooks.sh` 在空 allowlist 下通过。

---

## 阶段 5 · 整体页面（规格：PLAN.md 阶段 5）

### P5-01 · 设计系统 + 快捷键（agy）
统一 `AirTTYPalette`、字号、间距、状态色（图标+文字，不只靠颜色）、对比度 WCAG AA；快捷键表重定（⌘K 归命令面板，Bot 指令栏另配）写入 `docs/refactor/shortcuts.md` 并同步测试；像素精灵评估保留为可选装饰或移除。

### P5-02 · 全 App 打磨（agy）
全部页面过 apple-design-skill（Critical/High=0）+ §5.2 逐条核对；与 P0 基线报告对比；截图（macOS/iPhone/iPad × 浅/深）入库；VoiceOver 主流程走查。

### P5-03 · 品牌统一（Claude + agy）
SSHMon → AirTTY：Bundle ID、target、目录、文案、Go 常量与守护进程名；迁移用户配置与钥匙串条目 + 迁移测试（旧配置 → 新配置）。

### P5-04 · AppModel 拆分（agy）
`WorkbenchCoordinator` 独立；`AppModel` 只留应用生命周期与依赖装配；删除被新页面取代的旧 Workbench 壳视图。

### P5-05 · 总验收
PLAN「端到端总验收」全部场景（Mac + iPhone + 公网 Linux + NAT 后 Linux）。
