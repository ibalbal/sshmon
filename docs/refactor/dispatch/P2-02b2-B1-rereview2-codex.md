# B1 复审 2（续接你的审查会话）
你上轮的 P1（shared 交接丢弃已准入输入）已由 fix3 修复；fix3 引入 `.waiting` 后的唤醒缺口由 fix3b 修复：门的所有状态变更经 `update` 统一比较快照并通知写队列 `reevaluatePending`。报告：worktree `docs/refactor/phase-2-evidence/p2-02b2-B1b.md` 末尾 fix3 / fix3b 两节。只回答：1) P1 是否闭合；2) fix3/fix3b 是否引入新的 P0/P1（例如通知重入、锁顺序、漏通知的变更路径、`.waiting` 永不转出），理论竞态列 P2；3) 是否有为单一场景加的分支或旁路。APPROVE 或 REJECT。只读、不运行 git、只读改动片段、半页内、中文。
