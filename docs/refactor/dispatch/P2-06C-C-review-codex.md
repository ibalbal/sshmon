# 窄审：06C-C iOS 恢复入口、状态界面、删除 PersistentPTYSessionStore（只读，只报 P0 / P1，≤ 8 行）
工作区 /Users/y/data/ios/sshmon-wt/p2-06c-c（git diff + 新文件）；报告 docs/refactor/phase-2-evidence/p2-06c-c.md；截图在 docs/refactor/phase-2-evidence/p2-06c-c/；方案 docs/refactor/cards/P2-06C.plan.md §2.3、§3.3 06C-C；契约 App/iOS/Terminal/MobileTerminalSessionContracts.swift。
本块交付允许 App 整体暂时编译不过，不必报。
重点检查（同轮其他块刚因此被退回：迁移时丢功能、不是 fail-closed、确认与投递目标没有绑定）：
1）功能退化：与 HEAD 的 TerminalSessionPage、TerminalTabStrip、TerminalWorkspaceView、MobileFullScreenTerminalView、Cockpit 终端列表、Live Activity、生命周期协调器对照，例如菜单项、锁定滚屏、搜索、快照、指令库、分享协作、Live Activity 内容、后台保活、恢复入口；
2）关闭 / 分离 / 忘记 / 申请控制等确认流程：按 §13.8.2 和用户裁定 D，⌘W 先确认再结束进程，「分离」单独入口，「忘记」默认按钮不能是破坏性操作；未确认时保留标签；
3）只读历史、存档失败、对端离线时用户能做什么，有无死路（例如离线行没有入口，但提示语说可以只读查看）；
4）界面里有无另存 Core 状态、空按钮。
Claude 未作初判，请给出结论与具体的文件:行。
