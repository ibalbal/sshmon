# P2-09 契约 v2 实施 · 正式复审（Codex，只读）

你参与了方向调整（`dispatch/P2-09-redesign-pull-codex.last.md`），实施已由 Codex 分 D1–D5 完成。请对工作区 `/Users/y/data/ios/sshmon-wt/p2-09` 做正式复审。只读：不修改文件、不运行 git、不读 `.git`。

**省额度（用户要求，务必遵守）**：先读契约与各段报告的「实现 / 留项」，再用 `rg -n` 定位、按行号读片段；不通读大文件；不重复读；如需运行测试只跑定向 `go test -run` / `swift test --filter`，不跑全量（主代理已跑：direct `.build/test-all/20261217-185248-96105`、mas `20261217-185941-13094` 均无标记 PASS）。报告约 2 页。

依据：契约 `/Users/y/data/ios/sshmon/docs/refactor/cards/P2-09-pull-contract.md`（含末尾裁定）；各段报告 worktree `docs/refactor/phase-2-evidence/p2-09-pull-*.md`；主代理汇总 `/Users/y/data/ios/sshmon/docs/refactor/cards/P2-09-R12.result.md` 末节。

请回答：
1. 契约 §2–§10 逐节：已实现 / 有缺口（文件:行 + 可触发场景）。重点 §3 两个提交边界是否真的覆盖所有迟到成功、§4 定向 provider 与供材条件、§5 三条威胁模型保证、§6 存储版本 vs 认证修订、§7 配置切换。
2. 你在返工 1 复审中列出、并在方向调整评审中判定「仍需单独修」的项（P0-C、P0-D、P0-E、P0-F、P1-1、P1-5/P1-E、P1-7、P1-8）是否闭合。
3. 新引入的 P0 / P1 缺陷；是否残留「新旧并存」或假按钮。
4. 实施中裁定（契约末尾 7 条）有无不同意。
5. 结论：APPROVE（可进入 R3/R4）或 REJECT（列必须修复项；P2 及以下标为可入 BACKLOG）。用中文，结论在前。
