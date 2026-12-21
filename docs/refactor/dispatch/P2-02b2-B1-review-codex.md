# P2-02b-2 B1 输入 · 审查（Codex，只读）

工作区 `/Users/y/data/ios/sshmon-wt/p2-02b2` 未提交改动（B1a + B1b；A 段与主线合并已提交）。规格：主仓库 `docs/refactor/cards/P2-02b2-B.md`（裁定 1–4 优先）、`docs/refactor/dispatch/P2-02b2-B1-codex.md`、原卡 `P2-02b2-agy.md` 相关小节、`docs/refactor/cards/P2-00-interface.md` §13.1、§13.6.2、§13.7。报告：worktree `docs/refactor/phase-2-evidence/p2-02b2-B1a.md`、`-B1b.md`，汇总 `docs/refactor/cards/P2-02.result.md`「2b-2 B1 输入」。

只回答：
1. R1 按键、R3 写权限、R4 申请控制、R8 指定投递、R9 输入跟随是否各自闭合（是 / 否 + 一处文件:行）。重点：写入资格是否只经显式令牌与 Core 准入一条路径（无旁路、无第二份状态）；投递结果是否不会二次结算或误报成功；跟随是否按裁定 2 只由准入的用户输入意图触发。
2. 是否有 P0（输入送错会话 / 数据丢失 / 安全）或 P1（用户可见：按键错发、输入丢失或重复、控制权卡死、该跟随不跟随或乱跟随）。理论竞态与范围外一律 P2 末尾，不阻断。
结论 APPROVE 或 REJECT（只列 P0/P1，文件:行 + 复现场景）。

只读；不运行 git、不读 `.git`、不改文件、不跑测试。省额度：`rg -n` 定位后读片段；1 页内，中文。
