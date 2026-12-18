# P2-09 · P0-4 跳板密码证明核对（Codex，只读）

你上次核对（`dispatch/P2-09-pull-fix2-review-codex.last.md`）：8 项中 7 项闭合，唯一未闭合 P0-4（OpenSSH 显式密码跳板无证明）。修复已完成，报告 worktree `docs/refactor/phase-2-evidence/p2-09-pull-fix2.md` 末尾「跳板密码证明」一节。最终代码门禁：direct `.build/test-all/20261217-223825-25882`、mas `20261217-224454-39721` 均无标记 PASS。

只核对：(1) P0-4 是否闭合（文件:行）；(2) 本次改动是否引入新的 P0/P1（按契约末尾审查分级，理论竞态只列 P2）。结论 APPROVE（P2-09 R1+R2 完成）或 REJECT（只列必修项）。只读、不运行 git、不读 `.git`；省额度：只读该节报告与相关片段（`mesh/connsvc/openssh/argv.go` 等），不跑全量测试；半页，中文，结论在前。
