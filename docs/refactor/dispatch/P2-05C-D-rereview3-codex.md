# 复审 3：05C-D fix3 舞台解析单一来源（只读；只报 P0 / P1，≤ 6 行，节省额度）
卡（含你上轮对抗审查后补充的第 5 节）：/Users/y/data/ios/sshmon/docs/refactor/dispatch/P2-05C-D-fix3-agy.md
报告：p2-05c-d.md 末尾「fix3 舞台解析单一来源」一节，含 resolve 调用方清单。
重点文件：
- WorkbenchStageResolution.swift
- WorkbenchM3Wiring.swift:323 起（captureActiveWorkbenchWriteTarget(in:window:) 与 isTerminalViewMountedAndVisible）
- WorkbenchRootView+Stage.swift / +BotStage.swift
- 广播屏障迁到 SSHTerminalSession 后的实现
请只核对：
1. 你上轮提出、Claude 采纳的各点是否已落实；
2. 舞台渲染与投递是否只剩一个来源；
3. 是否引入新的 P0 / P1。
Claude 初判：APPROVE。
