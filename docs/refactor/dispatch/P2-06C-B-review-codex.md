# 窄审：06C-B iOS 会话控制器接入 TerminalSessionCore（只读，只报 P0 / P1，≤ 8 行）
工作区 /Users/y/data/ios/sshmon-wt/p2-06c-b（git diff，加上新文件 App/iOS/Terminal/MobileTerminalSessionCoreBridge.swift、MobileTerminalTrustAndHosting.swift、App/iOS/Testing/MobileTerminalSessionControllerTests*.swift）。报告：docs/refactor/phase-2-evidence/p2-06c-b.md。契约：App/iOS/Terminal/MobileTerminalSessionContracts.swift。方案：docs/refactor/cards/P2-06C.plan.md §2.2、§3.3。
本块交付允许 App 整体暂时编译不过（06C-A / 06C-C / 06C-D 的断点已在报告中列出），这一点不必报。
请重点检查：1）是否复制了 Core 的状态（控制器里的 lastObservedLink / hasEverAttachedConnection / reconnectingStartedAt 等，是否只是边沿检测，还是另起了一份真相）；2）可信身份、hosting、存档上下文的构造是否 fail-closed（未登录或无法验证时不得给出存档上下文）；3）是否有吞错、为测试开的特例、新旧并存；4）断线、重连、控制权、关闭 / 分离 / 忘记流程是否按 §13.8.2 与用户裁定 D 实现。
Claude 初判：结构正确。请给出结论与具体的文件:行。
