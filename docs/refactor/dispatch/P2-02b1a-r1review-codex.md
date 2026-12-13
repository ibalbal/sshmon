你是 Codex，**只读审查，不改任何文件**，中文回答。复审 agy 对 **P2-02b-1a 返工 1** 的交付（唯一一轮返工；本轮之后只有阻断才会再改，其余进 BACKLOG）。

代码：worktree `/Users/y/data/ios/sshmon-wt/p2-02b1a`（分支 `refactor/p2-02b1a`，基线 3d456fd，未提交；`git -C ... diff` / `status`）。
依据：你的首轮审查 `docs/refactor/dispatch/P2-02b1a-codereview-codex.last.md`（B1–B8、M1–M8）；契约 `docs/refactor/cards/P2-00-interface.md` §2「2b-1a 派发前补定」与「2b-1a 返工补定」；返工卡 `docs/refactor/dispatch/P2-02b1a-r1-agy.md`；结果 worktree 内 `docs/refactor/cards/P2-02.result.md`「2b-1a 返工 1」；证据 worktree 内 `docs/refactor/phase-2-evidence/p2-02b1a-r1-*`。

请：
1. 对首轮 B1–B8、M1–M8 逐条给「已修好 / 部分 / 未修」，附 `文件:行` 证据。重点核实：
   - B1 重新附着是否真的携带并继承已确认代次（宿主端、bridge 端、Swift `.shellReplaced` + ACK），G1→G2 迁移测试是否真实建立时序；
   - B4 预算是否严格（`peakBufferedBytes ≤ maxBytes` 断言是否恢复、在途是否单独统计、预留可取消）；
   - B5 是否按真实呈现次数断言，屏障是否在响应头之前；
   - B6 旁观者重新附着不升级、关闭由宿主裁定、拒绝必交付；
   - 返工是否引入新的补丁、新旧并存、放宽断言、sleep / 轮询。
2. 本轮新引入的阻断问题（如有）。
3. 最终裁定：**PASS（可合入并冻结 Connection 接口）** 或 **REJECT**。PASS 时把剩余非阻断项列成 BACKLOG 条目（一句话 + 建议归属卡）。
