# 窄审：05C-0 Mac 平台内部边界契约（只读，只报 P0 / P1，≤ 8 行）
目标：05C-A（渲染宿主）、05C-B（本机 netd 托管）、05C-C（SSHShellView 输入 / IME / 选区 / 无障碍）三路并行，都按这份契约编码，05C-D 负责集成。契约必须足够让三路开工，又不能另存一份状态，也不能有空动作。
工作区 /Users/y/data/ios/sshmon-wt/p2-05c；新文件在 App/macOS/Terminal/Host/；报告 docs/refactor/phase-2-evidence/p2-05c-0.md；方案 docs/refactor/cards/P2-05C.plan.md。
Claude 裁定 APPROVE，另附一条：MacTerminalSessionDriver 在 05C-D 中直接写成 extension TerminalSessionCore 的一致性实现（只为 Mac 专有的 updateInteraction 做映射），不另建转发类。
请检查：1）05C-C / 05C-A 需要的 Core 能力是否有遗漏（对照方案中 SSHShellView 现有调用面）；2）有无第二份状态或空动作；3）Demo transport 是否真的走生产链路。
