# 复审 4：05C-D fix4（只读；只报 P0 / P1，≤ 4 行，节省额度）
卡：/Users/y/data/ios/sshmon/docs/refactor/dispatch/P2-05C-D-fix4-agy.md；报告：p2-05c-d.md 末尾「fix4」一节（§R4）。
只核对两件事：
1. 你上轮报的 2 条 P1 是否已修好：sendToTerminal 已删、点击时同步绑定目标；命令路由只复用独立会话。
2. 是否引入新的 P0 / P1。
Claude 初判：APPROVE。WorkbenchBotStore.onDeliverInstruction 已无生产调用点，归 06C-E 删除，本轮不必报。
