# 窄审：P2-0506-confirm-target 内核接口（只读，只报 P0 / P1，≤ 6 行）
工作区 /Users/y/data/ios/sshmon-wt/p2-confirm-target（git diff + TerminalConfirmTargetTests.swift）；卡：docs/refactor/cards/P2-0506-confirm-target.md（含两段追加）；报告：docs/refactor/phase-2-evidence/p2-confirm-target.md。
目标：用户确认类的结束进程动作在 Core 层绑定确认时的附着身份，身份变化时拒绝执行（返回 .targetChanged，不发终止帧，不删存档）；不带身份的 terminating 入口必须删除；旁观者也能取得身份；首次附着前连接失败的会话可以被忘记；deliver(.paste) 遵守输入跟随。
请检查：身份比较是否覆盖 PTY 替换、同名重附着、代次变化；有无绕过 expecting 的路径；pendingForget 与重试（failedRemoval）是否会在不同 mode 之间串用。Claude 初判 APPROVE。
