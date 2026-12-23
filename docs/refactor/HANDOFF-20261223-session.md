# 会话交接 · 2026-12-23 约 11:00（用户要重开 iTerm2，当前会话会断）

## 主线
- 分支 `refactor/p1-03`，HEAD 是 ACTIVE / BACKLOG 的最新文档提交。
- 最近一次双轨门禁 PASS：direct `20261223-094928-46296` / mas `20261223-095834-64664`（代码提交 `3a29bbd8`，06C-E 已合入）。

## 进行中的 worktree（改动都在磁盘上，没有丢）
| worktree | 卡 | 状态 | 续跑方式 |
|---|---|---|---|
| `sshmon-wt/p2-05d-1` | P2-05D-1：Workbench 状态拆成 App 级 / 窗口级（修 P1：副窗口改写主窗口选中） | Codex 额度用完时停下，已改 25 个文件（+311 / −494），接近收尾 | 等 Codex 有额度后续跑：`codex exec ... resume <SID>`，SID 在 `.build/codex-resume-sids.txt`；卡在 `docs/refactor/dispatch/P2-05D-1-codex.md` |
| `sshmon-wt/p2-0506d-0` | P2-0506D-0：Core `TerminalSessionDirectory` + 存档 `serverID` | Codex 只写了 RED 测试就停了 | 同上；卡在 `docs/refactor/dispatch/P2-0506D-0-codex.md`，规格见 `docs/refactor/cards/P2-0506D.plan.md` §3–§5 |
| `sshmon-wt/netd-single-instance` | P1：netd 没有单实例锁，新旧 netd 同时运行、互相顶掉；退出时误删别人的 `c.sock` | Claude 子代理在做，iTerm2 一重开它就会断 | 新会话开一个子代理，读这个 worktree 里已有的改动，以及 `docs/refactor/BACKLOG.md` 末尾那条 P1，接着做；交付文件是 `docs/refactor/cards/NETD-single-instance.result.md` |

## 用户体验现场
- 用户正在用 `.build/HandsOnDerivedData/Build/Products/Debug/SSH Mon.app`（09:06 的构建）。
- 已经人工停掉了多余的 netd，现在只剩一个 App + 一个 netd。
- 用户想让 Claude 用 computer-use 演示：新建终端 → 高速输出 + 切换标签 → 分屏 → ⌘W 确认。需要先给 Claude 开屏幕录制权限，所以要重开 iTerm2。

## 下一步
1. 续跑 netd 单实例修复：读 diff → Codex 只读复审（等额度）→ 双轨门禁 → 重新打体验包。
2. Codex 有额度后续跑 05D-1、D-0 → 复审 → 门禁 → 合入 → 05D-2 ‖ 06D 并行。
3. 之后依次是 P2-07 → P2-08 → `HANDOFF-stage3.md`。
