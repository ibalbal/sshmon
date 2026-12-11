# 正在执行的任务卡与文件占用（Claude 维护）

| 卡 | 执行方 | 占用范围 | 状态 |
| --- | --- | --- | --- |
| P1-05 5d（iOS 与 MAS 改用同一个 ConnectionClient；共享进程内运行时；iOS 提示轮询删除，提示界面等 5e） | Codex | `App/iOS/**`、`App/macOS/**`（仅 MAS 装配与 `MacInProcessCoreBridge.swift`）、`App/Shared/**`、`App/Tests/**`、`Packages/SSHMonKit/**`、`SSHMon.xcodeproj/project.pbxproj`、`scripts/build-ios.sh`、`scripts/build-xcode.sh`、`scripts/unwired-allowlist.txt`、`docs/refactor/cards/P1-05.progress.md`、`docs/refactor/phase-1-evidence/p1-05d-*` | 执行中（2026-12-11） |

已完成：P0-01/02/03、P1-00、P1-01、P1-01b、P1-04、P1-04b、P1-02（审查通过，待提交）。下一张：P1-03（依赖 P1-02 ✅，可领取）。
