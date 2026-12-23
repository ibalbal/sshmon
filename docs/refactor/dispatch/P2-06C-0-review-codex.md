# 窄审：06C-0 iOS / iPadOS 平台内部边界契约（只读，只报 P0 / P1，≤ 8 行）
目标：06C-A（SwiftTerm iOS 视图、手势、IME）、06C-B（会话控制器接入 TerminalSessionCore）、06C-C（恢复入口与状态界面）三路并行，都按这份契约编码。契约必须足够让三路开工，不能另存第二份状态，不能有空动作；SwiftTerm 包内的文件不能引用 App 或 SSHMonCore 的类型。
工作区 /Users/y/data/ios/sshmon-wt/p2-06c；新文件：Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalHostContracts.swift、App/iOS/Terminal/MobileTerminalSessionContracts.swift；报告 docs/refactor/phase-2-evidence/p2-06c-0.md；方案 docs/refactor/cards/P2-06C.plan.md。
已知、无需再报：DEC 1004 焦点上报（TerminalInput.focus）正由 05C-0 返工加入 Core，06C-A 直接复用。
请检查：1）三路需要的能力有无遗漏，对照方案和现有 MobileTerminalSession / iOS 视图调用面；2）控制器协议里的状态是否都由控制器或 Core 唯一持有，是否有 Core 状态被复制成一份；3）有无空动作；4）包依赖方向是否正确。
