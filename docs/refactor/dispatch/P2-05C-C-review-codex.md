# 窄审：05C-C Mac 输入、输入法、选区、无障碍、命令槽、ReviewPaste（只读，只报 P0 / P1，≤ 8 行）
工作区 /Users/y/data/ios/sshmon-wt/p2-05c-c（git diff + 新文件）；报告 docs/refactor/phase-2-evidence/p2-05c-c.md；契约 App/macOS/Terminal/Host/MacTerminalHostContracts.swift、Packages/SwiftTerm/Sources/SwiftTerm/Mac/MacTerminalHostContracts.swift；方案 docs/refactor/cards/P2-05C.plan.md §1.2–1.6、§3.2 子块 C、§4.4。
本块交付允许 App 整体暂时编译不过，断点已在报告中列出，不必报。
重点检查以下几项（同类的另外两块刚因此被退回：一块删掉了全词搜索和刻度条，一块的身份校验不是 fail-closed）：
1）功能退化：与 git HEAD 的旧 SSHShellView 及其扩展对照，是否删掉或悄悄丢失了用户在用的功能，例如右键菜单项、拖放、粘贴清洗与多行确认、链接点击、语义命令槽、视觉铃、选区复制格式、Option 键行为、IME 预编辑；
2）是否另存了一份 Core 状态，或者调用点自己做检查而不是交给所有者；
3）ReviewPaste 与粘贴投递是否用 driver.deliver 绑定目标，失败时是否如实反馈；
4）鼠标上报：鼠标模式开启时滚轮发给远端，按住 Option 本地滚动；焦点进出使用 TerminalInput.focus。
Claude 未作初判，请给出结论与具体的文件:行。
