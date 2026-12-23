# 窄审：netd 事件环丢新缺陷修复（只读，只报 P0 / P1，≤ 5 行）
工作区 /Users/y/data/ios/sshmon-wt/p2-flake-ring（git diff；卡与报告见 FLAKE-CARD.md，含 Claude 裁定）。
目标：Agent 事件在 Broker 发出时同步写进 netd 的事件环和审计环，突发写入时零丢失，只淘汰最旧的；删除整套异步订阅机制以及 droppedEventsTotal 字段（Go 与 Swift 两侧）。
请检查：OnEvent 在持 b.mu 时同步回调，是否存在死锁或锁序反转（rt.ringMu、transcriptMu 以及 m5 路径）；Broker 的每个发出路径（IngestEvent / WaitApproval / Resolve / 过期）是否都会经过 publish；是否残留订阅机制。Claude 初判 APPROVE。
