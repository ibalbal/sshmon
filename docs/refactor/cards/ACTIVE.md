# 正在执行的任务卡与文件占用（Claude 维护）

| 卡 | 执行方 | 占用范围 | 状态 |
| --- | --- | --- | --- |
| P1-05 5c-t-r2（叠在未提交的 5c-t、5c-t-r 上：netd 先监听再发布 socket、删除 AirTTYDispatchDeadline、就绪立即判定、async shutdown、测试支持目标接入工程） | Codex | `mesh/netd/control_unix.go` 及测试、`App/macOS/**`、`App/Tests/**`、`Packages/SSHMonKit/**`、`SSHMon.xcodeproj/project.pbxproj`、`docs/refactor/cards/P1-05.progress.md`、`docs/refactor/phase-1-evidence/p1-05ctr2-*` | 执行中（2026-12-11） |

已完成：P0-01/02/03、P1-00、P1-01、P1-01b、P1-04、P1-04b、P1-02（审查通过，待提交）。下一张：P1-03（依赖 P1-02 ✅，可领取）。
