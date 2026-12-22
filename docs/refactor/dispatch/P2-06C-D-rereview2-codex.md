# 复审 2：06C-D 收尾小修 fix2（只读；只报 P0 / P1，≤ 5 行，节省额度）
卡：/Users/y/data/ios/sshmon/docs/refactor/dispatch/P2-06C-D-fix2-agy.md；报告在 p2-06c-d.md 末尾「收尾小修 fix2」一节。
只核对两件事：
1. 你上一轮的 P1 是否已修好。重点看 TerminalStore+Recovery.swift:331 起的 forgetUnopenedCheckpoint，以及 pendingUnopenedRemovalCores（TerminalStore.swift:60、:315）。
2. 删除 performClose、Keychain 帮助方法和可选 writeTarget 之后，有没有引入新的 P0 / P1。
Claude 初判：APPROVE。
