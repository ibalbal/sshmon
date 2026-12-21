# B1 准入 · 停止补丁、重新设计（只读讨论，续接你的审查会话）

同一族问题已连续三轮出现：fix3（交接丢弃已准入输入）→ fix3b（`.waiting` 不唤醒）→ 复审 2（交接期新输入被放行；已准入写出却不跟随）。根因都在「delivered / parsed 两个游标短暂不同步」被做成判定里的暂态，再由 `.waiting` 兼任两种语义。按规则停止打补丁，回到前提。

## Claude 提案（请对抗审查）

产品行为：用户按自己**看到的**状态输入；之后服务端真实发生的失权 / 换代 / 换附着让该输入作废；仅角色变化但未失权不影响。

1. **一处捕获，一处校验，零暂态。**
   - 捕获（提交时，MainActor）：读 **parsed** 游标（用户所见）。parsed 不可写 → 立即拒绝（用户看到只读就该被拒，显示一致）；否则取印章（attach / handle / session / generation / revocationEpoch）。
   - 校验（任何写出、清理、投递结算时）：只比较印章与 **delivered** 游标（服务端真实）是否一致 + delivered 可写；`reply/delivery` 另加在线与 connectionEpoch。不再要求 `delivered.role == parsed.role`、`parsed.writable`，不再有「synchronized」条件。
   - 结果只剩 `ready / rejected(reason)`；`.waiting` 删除。启动前 `unbound` 与断线期 Q40 排队属于传输层是否在线的问题（writer 自身阻塞等待在线），不是准入判定的第三态。
2. **跟随在准入成功那一刻触发一次**（用户裁定 2：按 Core 准入接受的输入意图），由捕获点直接发出；删除写出时再判一次 `.ready` 的跟随路径（`TerminalSessionInputs.swift:44` 一类）。
3. 删除：`.waiting`、`synchronized`、`delivered.role == parsed.role` 比较、fix3 的注释分支；fix3b 的 `update` 统一通知保留（清理仍需在失权时触发），但不再承担「waiting→ready」唤醒职责。

## 请回答（中文，1 页内，只读，不运行 git）
1. 这个前提是否成立？「捕获看 parsed、校验看 delivered」是否覆盖 Q1–Q4 的 P0（旧输入不得到达新 PTY，含同代次重连）与 B1 R3/R4/R8/R9；哪一条会**漏**或**重新引入**？
2. 你复审 2 的两项 P1 在新设计下是整类消失，还是仍需单独修？
3. 若有更简单的统一设计，直接给出。最后给结论：采纳 / 修改后采纳 / 否决。
