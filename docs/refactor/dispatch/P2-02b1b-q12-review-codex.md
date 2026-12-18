# P2-02b-1b-i 质询收尾（Q1–Q4 + §13.1① + §13.2②）· 审查（Codex，只读）

工作区 `/Users/y/data/ios/sshmon-wt/p2-02b1b-q12` 未提交改动（基线主线 97a1935）。规格：主仓库 `docs/refactor/dispatch/P2-02b1b-q12-agy.md` 与 `docs/refactor/cards/P2-00-interface.md`「2b-1b-i 质询裁定」「13.1」「13.2」。报告：worktree `docs/refactor/phase-2-evidence/p2-02b1b-q12-s1.md`、`-s2.md`、`-s3.md`，汇总 `docs/refactor/cards/P2-02.result.md`「2b-1b-i 质询收尾」。

只回答：
1. Q1、Q2、Q3、Q4、§13.1①、§13.2② 是否各自闭合（是 / 否 + 一处文件:行）。重点：旧代次输入是否在 Connection 层**结构性**被拒（不是调用点各自检查）、旧签名是否全部删除；控制申请是否只在宿主确认后才可写；选区锚点失效是否由代次结构判定。
2. 是否引入新的 P0（数据丢失 / 输入送错会话 / 安全）或 P1（用户可见：输入丢失或重复、复制内容错误、审批提示漏报或重复报、控制权卡死）。理论竞态与范围外问题一律 P2 末尾列出，不阻断。
结论：APPROVE 或 REJECT（只列 P0/P1，每项给文件:行与复现场景）。

只读；不运行 git、不读 `.git`、不改文件、不跑测试。省额度：`rg -n` 定位后读片段，不通读大文件；1 页内，中文。
