第三轮（检查点 0b 接口审查，只读，中文）。按你第二轮建议，我已：
1. 在主仓库 `docs/refactor/cards/P2-11-interface.md` 末尾写了 **B.21（K1–K10 接口增量草案）**，总则表直接用了你的冻结句，正文是字段、状态、错误矩阵和归属表。B.20-1/2/3 标为被取代。
2. 重写返工卡 `docs/refactor/dispatch/P2-09-R12-rework1.md`：P0/P1 → 规格 → 检查点对照表，检查点 1–4 的分工与通过条件。
3. 检查点 0a 已完成：worktree 已升级 Go 1.25.14 + x/crypto v0.55.0（`ClientAuthCallback` 已在缓存源码核实），统一工具链脚本 `scripts/lib/go-toolchain.sh`；升级暴露 `sshcore/agent_unix.go` 的 `deadlineAgentConn` 内嵌 Close → agent 客户端进入流水线、空闲 30 s 后失效，已改为只实现 Read/Write（串行模式）并有 RED/GREEN 测试；direct 门禁 PASS。补测还发现 e2e 自测与 MAS 测试编译两个既有缺口，已列入返工卡。

我在你建议之外自行做的取舍，请重点审：
a. K4：结果对象统一为 `authOutcome{grant, passwordAccepted?, hopPasswordAccepted?}`；exec 用新帧 type 5、monitor 用新行 `kind:"auth"`（而非塞进 RouteInfo / route 行）；SFTP 在该会话**每条** `state` 事件（含终态）携带不可变 `authOutcome`；以及「已提交 Active 但操作在交付结果前结束 → netd 在返回失败前原子撤销该授权」作为统一收敛规则（HTTP 维护类失败时不在 APIError 中返回结果）。
b. K5：未登记证明的 revoke 改为 204 + 预撤销摘要（原 WIRE 为 403）；容量错误新码 `authCapacityExceeded`（503）；预撤销摘要无法登记时封闭该主体新 Offer 入口并仍返回 204；容量恢复只靠 netd 重启。
c. K6：借用遇 Suspended 且已有合法 Recover 时，netd 在请求期限内**服务端等待**恢复结果（不新增事件），超期才返回 `transportRecovering`；自动重认证只对 `transportUnavailable`、`credentialsRequired` 且三条件满足。
d. K7：keyboard-interactive 一轮只含一个被识别为密码的回显关闭提示且成功 → 视为可证明；多回答轮 → passwordAccepted=false。
e. K10：新能力 `conn.authOutcome`，客户端要求本机 netd 具备，否则 upgradeRequired，不保留旧端分支。
f. 返工卡检查点 1 让 R2-W 先单独完成 P0-4 并验收；检查点 3 才做 K2/K4 跨端接线。

请输出：逐条（K1–K10、a–f、返工卡）「同意 / 修改（给具体替换文字）/ 反对（理由 + 替代）」；有无遗漏你首次审查的 P0/P1 或第一、二轮意见；能否据此冻结并派发。不要重复已同意的内容，聚焦需要改的地方。
