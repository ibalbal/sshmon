# P2-09 契约 v2 · fix2 核对（Codex，只读）

上次复审（`dispatch/P2-09-pull-fix1-review-codex.last.md`）未闭合 8 项：P0-4、P1-A、P1-D、P1-E、P1-F、P1-G、新 P0（pin 阻塞作废）、新 P1（退役乱序）。修复卡 `dispatch/P2-09-pull-fix2-codex.md`，报告 worktree `docs/refactor/phase-2-evidence/p2-09-pull-fix2.md`。最终代码门禁：direct `.build/test-all/20261217-221525-90076`、mas `20261217-222236-4611` 均无标记 PASS。

**本次只做核对，不做全面挑错**（用户确认的审查分级，见契约末尾）：
1. 上述 8 项逐项：已闭合 / 未闭合（文件:行 + 触发场景）。
2. 本轮改动是否引入**新的** P0（安全 / 数据丢失 / 材料错给）或 P1（用户可见功能失败）。理论竞态、极窄窗口、威胁模型外问题只列为 P2（进 BACKLOG，不阻断）。
3. 结论：APPROVE（P2-09 R1+R2 完成）或 REJECT（只列 P0/P1 必修项）。

只读：不修改文件、不运行 git、不读 `.git`。省额度（用户要求）：先读修复卡与报告，再 `rg -n` 定位、按行号读片段，不通读大文件、不重复读、不跑全量测试。报告 1 页，中文，结论在前。
