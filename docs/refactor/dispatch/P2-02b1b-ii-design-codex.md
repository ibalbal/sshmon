你是 Codex，**只读，不改任何文件**，中文回答。P2-02b-1b-ii（存档与冷恢复，worktree `/Users/y/data/ios/sshmon-wt/p2-02b1b-ii`）经首轮、返工 1、收尾 1 三次审查（`dispatch/P2-02b1b-ii-review-codex.last.md`、`P2-02b1b-ii-r1review-codex.last.md`、`P2-02b1b-ii-c1review-codex.last.md`），每轮都在「删除 / 忘记 / 撤权 / 保存票据 / 淘汰回滚」的交错上出现新阻断。Claude 判断问题在设计层面：写入资格分散在归属代次、activeRemovalOwnerID 豁免、票据、hasAuthorizedSession、InFlightExplicitSave 合并、Reader 授权复核等多处，每补一处就开新洞（类似 P2-09 的教训）。

请给出**一个统一设计**，要求：
1. **唯一写入栅栏（fencing）**：对每个（账号、会话 UUID、宿主 PTY 身份）定义单调栅栏；所有保存、删除、淘汰、恢复发布、transport 启动只凭当次栅栏令牌执行，提交点原子复核；忘记 / 撤权 / 删除失败重试 / 账号切换如何推进栅栏；如何用一个机制同时闭合 P0-1、P0-2、P0-3 启动边界、P1-5，删除现有分散的豁免与合并规则。
2. **目录事务**：替代当前「淘汰 + 回滚 + 孤儿清理」的方案（例如写前日志 / 意图记录 + 启动恢复），保证任何中断点重启后：不丢旧档、未完成提交对读取方不可见、可确定区分应恢复的备份与可删除临时文件（P1-2）。
3. **渲染撤权（Q3）**：给出 SwiftTerm 最小契约增补原文（同一 guard 的全部渲染入口共享撤权状态；`removeAll` 返回前同步封读；撤权与读帧串行；旧帧与缓存场景失效并强制空帧 / 失效更新，而非返回 false），并说明 Core 侧如何接入同一栅栏。
4. **显式保存合并**：合并条件覆盖票据有效性与完整快照变化（含 `.shellReplaced` 清空标题 / 目录须推进 dirty），并给出有界实现。
5. 输出：①设计说明；②P2-00 契约补丁原文（含 SwiftTerm Q3 增补）；③与当前 worktree 的差距、保留清单、必须删除 / 重写的符号清单；④一张可直接派发的实施卡全文（RED-first 测试取自三轮审查全部未闭合项与本设计的不变量；验收：SSHMonKit、SwiftTerm、定向 TSan、真实 netd R1–R3 及新增中断点用例、Release Bench 编译、unwired hooks、`./scripts/test-all.sh` direct PASS；≤3 子 agent 文件归属；约束：不 commit、不读 `.git`、禁止切换模型）。
