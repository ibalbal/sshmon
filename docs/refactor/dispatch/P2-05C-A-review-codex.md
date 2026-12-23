# 窄审：05C-A SwiftTerm Mac 渲染宿主与旧 Metal / CG 删除（含返工 1）（只读，只报 P0 / P1，≤ 8 行）
工作区 /Users/y/data/ios/sshmon-wt/p2-05c-a（git diff + 新文件）；报告 docs/refactor/phase-2-evidence/p2-05c-a.md；方案 docs/refactor/cards/P2-05C.plan.md §2.2(1)、§3.2 子块 A、§4.2。
本块交付允许 App 整体暂时编译不过，不必报。
重点检查：
1）功能退化：与 HEAD 的旧 MacTerminalView、AppleTerminalView、Metal 视图对照，例如连字、光标样式和闪烁、选区高亮、链接悬停、搜索高亮与刻度（返工已恢复全词和刻度）、视觉铃、图片 / Kitty、字号缩放、无障碍、跨窗口迁移；
2）渲染隔离：跨会话或跨窗口时是否会显示旧会话的画面；
3）有无另存一份状态、为测试开的特例、吞错。
Claude 初判：结构正确。请给出结论与具体的文件:行。
