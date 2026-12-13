你是 Codex，**只读，不改任何文件**，中文输出。你的最终回答就是一份完整的 Markdown 文档，Claude 会审阅后保存为 `docs/refactor/cards/P3-00-interface.md`。

任务：起草 **P3-00 Agent 层接口契约**。依据：
- `docs/refactor/PLAN.md` 阶段 3（含 §3.0 四项前置）、§0.1 职责表；`docs/refactor/TASKS.md` 阶段 3 各卡。
- 你上一轮的审阅 `docs/refactor/dispatch/P3-00-discuss-codex.last.md`（六个前置问题、能力矩阵、审批状态机、事件日志与游标、四种运行模式、拆卡建议）。
- 已冻结契约的写法与粒度：`docs/refactor/cards/P2-00-interface.md`、`docs/refactor/cards/P2-11-interface.md`（握手与能力：P3 的新路由必须走 P2-11 的握手与 `upgradeRequired`，能力名登记进同一张表）。
- 当前代码：`mesh/agent/**`（Catalog、5 个 Adapter、transport 解析器、Broker、PolicyEngine、resume_scheduler、hook bridge）、`mesh/server/**`（inbox、APNs outbox、签名）、`mesh/connsvc`、`mesh/netd` 路由、Swift `Packages/SSHMonKit` 中 Bot/Agent 相关代码。

要求：
1. 结构参照 P2-00：0 裁定（列出需用户拍板的选项，每项给推荐与理由，标「待用户裁定」）；1 最小领域模型（Workspace / Session / Run / ExecutionAttempt 等身份、归属、持久化位置、ID 规则，与 P4-01 的边界）；2 五引擎能力矩阵（按维度声明：交互 PTY、headless/RPC、hooks、阻塞审批、结构化事件、恢复引用、配额来源；已验证版本区间与能力探测；不满足时的降级）；3 `Adapter` Go 接口；4 `SessionManager` API（create/list/attach/stop/resume，交互与 headless，幂等启动）；5 `AgentEvent` 统一事件与 EventBus（持久化事件日志、快照、游标、溢出与实例变化后的重同步、SSE schema、版本与能力登记）；6 审批状态机（唯一 `brokerNodeID`、状态与转移表、wire 字段、签名、服务端 inbox 与可靠重投、两端同时决定只生效一次、离线、过期、撤销、隐私脱敏）；7 远端运行模式（本机 + 有 netd 远端 + 零安装 SSH + 远端托管程序，各自断线、Mac 睡眠、审批等待、重新接管的保证）；8 配额与续跑（只在 Go 计算、`SessionManager.Resume` 真正重启、调度器崩溃不重复启动）；9 Swift 消费面（SSHMonKit 客户端、删除清单）；10 golden 规则；11 删除清单（`git grep` 为 0 的符号）；12 卡与契约对应（给出建议的拆卡与依赖，但控制数量：用户担心卡片膨胀，「一张卡一个目标」，尽量合并为不超过 10 张实现卡，说明理由）；13 冻结条件。
2. 每条约束写清「由谁实现、由哪张卡验收」；涉及现有代码给 `文件:行` 证据；不要发明与现有实现冲突的第二套机制，优先复用并写明复用点。
3. 用户体验要求写进契约（审批卡出现与消失的时延、手机锁屏审批的可靠性、不重复认证、断线时用户看到什么），量化可测。
4. 不得包含修改系统网络配置的方案；不上传云端以外的新服务（服务端只用现有 `mesh/server`）。
5. 文末附「本草案相对 PLAN 的偏离与理由」与「需 Claude 复核的不确定点」。
