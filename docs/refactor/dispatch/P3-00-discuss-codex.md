你是 Codex，这次**只做讨论与审阅，不改任何文件**（只读）。请用中文回答。

背景：AirTTY 分层重构。规格 `docs/refactor/PLAN.md`（先读 §0.1 分层职责、§1 执行总则、**阶段 3 全部（含 §3.0 契约前置）**、阶段 4 §4.00/§4.1、文末故障验收矩阵），任务表 `docs/refactor/TASKS.md` 的 P3、P4 行，你之前的全项目审阅 `docs/refactor/dispatch/project-arch-review-codex.last.md`（M1、M2、M4、H8 等与 Agent 相关的部分）。用户已定：阶段 3 先用 **Claude Code** 一个引擎做完整纵向闭环（本机交互 + headless → 真实审批 + 手机决定 + 断线恢复 → 远端两种模式），再扩展其余 4 个引擎。

Claude 要提前起草 **P3-00 Agent 层接口契约**的四项前置。请对照**当前代码**（`mesh/agent/**`、`mesh/netd/agent_*`、`mesh/proto/agent_protocol.go`、`mesh/server/` 审批与 inbox 相关、`Packages/SSHMonKit/Sources/SSHMonCore/Agent/**`、`Ecosystem/**`、`App/macOS/Workbench/**` 中与 Agent/审批/Broker 有关的部分）给出具体建议：

1. **最小领域模型**：Workspace / Session / Run（以及阶段 4 的 Task / TaskAttempt 预留）的身份、归属（账号、主机节点）、生命周期与持久化位置（哪台 netd、服务端是否保存）；与现有代码中已有的同类概念（逐一列出 文件:行）如何合并，哪些删掉。
2. **五引擎能力矩阵**：五个引擎各自的启动方式（交互 PTY / headless 结构化进程 / RPC 或 app-server）、事件来源（hooks、JSONL、stdout 协议）、审批拦截点、会话恢复、配额信息来源。哪些是代码里已有的适配（文件:行），哪些需要新做。重点写清 **Claude Code** 的完整闭环所需的最小集合。
3. **审批状态机**：唯一 `brokerNodeID` 裁定；状态、事件、超时、撤销、重同步；手机与 Mac 同时决定时的竞态；缓冲满或断线后不丢事件的机制；与现有 server inbox/WS 补发（BACKLOG 中的时钟来源问题）如何统一。
4. **远端三种运行模式**：在本机运行、在远端主机由 netd 托管运行、（若有第三种请说明）——各自的进程归属、审批路由、断线行为、需要分开验收的场景。
5. **执行顺序**：P3-00 契约之后，P3-01 起每张卡的最小切法（一卡一目标），以及哪些可以并行。
6. 风险、你认为现有计划里不对或缺的地方、需要用户拍板的问题（给出你的推荐）。

输出：每项给出建议的契约要点（可直接写进契约的条目）、代码证据（文件:行）、与现有实现的差距和删除清单。
