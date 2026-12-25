# 交付审查（只读，省额度，≤ 40 行）：MAC-restore-control

## 目标
App 被强退或重启后，用户原本控制着的本机/远端终端恢复后仍可直接输入（不是只读旁观）；冷恢复绝不抢走别的设备的控制权；租约失效时安全降为旁观。

## 材料
- 卡：`.build/grok-tools/MAC-restore-control.md`
- 交付 worktree：`/Users/y/data/ios/sshmon-wt/mac-restore-control`（未提交改动，可在其中运行 `git diff` 查看；只读，不要改文件）
- 结果：`docs/refactor/cards/MAC-restore-control.result.md`（在该 worktree 内）

## Claude 已看到的问题（请核实或反驳，并找同族的其他问题）
1. `AirTTYLocalPTYSessionController.attachToHostedPTY`、`AppModel+SessionManagement.swift`、`TerminalStore+Recovery.swift`、`MacTerminalColdRestoreCoordinator.swift` 都用 `checkpoint?.coldRestoreResume() ?? AirTTYPTYResume(... .observe ...)`：续接参数在调用点各拼一份；而且 `coldRestoreResume()` 用存档里的 ptySessionID / streamOffset，调用方传入的 ptySessionID 被忽略——两者不同时会附着到另一个 PTY。Claude 打算要求改为一个构造器：显式 ptySessionID + 可选存档，存档 PTY 不同时不用其租约与偏移。

## 只问
1. 上面判断是否成立？还有哪些调用点或同族问题（文件:行）？
2. 租约什么时候会被写成过期值或错误值（降为旁观、被别人夺走控制、shell 被替换、会话结束、换账号）？冷恢复会不会因此夺走别人的控制权？
3. 测试是否断言了用户可见行为（重启后可输入；别人持有控制时仍旁观），而不是只断言内部字段？
按 P0 / P1 / P2 分级；P0 只给安全/数据丢失/控制权错给。不运行 git commit，不读 .git 以外的凭据。
