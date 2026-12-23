# 窄审：05C-B Mac 本机终端改由 netd 托管、删除 forkpty（只读，只报 P0 / P1，≤ 8 行）
工作区 /Users/y/data/ios/sshmon-wt/p2-05c-b（git diff + 新文件）；报告 docs/refactor/phase-2-evidence/p2-05c-b.md；方案 docs/refactor/cards/P2-05C.plan.md §2.2(3)、§3.2 子块 B、§4.3；规格 docs/refactor/cards/P2-00*.md §13.5（本机托管）、§13.8.2（关闭 / 分离）。
本块交付允许 App 整体暂时编译不过（05C-D 的断点已在报告中列出），不必报。
重点检查：
1）行为退化：与 HEAD 的 LocalPTYSession、LocalPTYProcessTransport、WorkbenchLocalTerminalPane 对照，例如工作目录、环境变量、shell 选择、标题与 cwd 追踪、退出码展示、Bot / Agent 窗格、重开、尺寸；
2）就绪信号是否真实：没有收到 netd 的 201 和会话信息，就不能显示为已连接；创建结果不确定时，是否会造成重复创建；
3）netd 不可用、权限被拒、结果未知时，用户能看到什么，是否 fail-closed；
4）有无另存 Core 状态、吞错，或者为测试开的特例。
Claude 未作初判，请给出结论与具体的文件:行。
