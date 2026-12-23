**APPROVE，无 P0 / P1。**
- 锁序为 `b.mu → ringMu`、`transcriptMu → ringMu`，未发现反向加锁或死锁。
- 四类事件发出路径均经过 `publish`，双环同步写入，满环仅淘汰最旧记录。
- Broker 异步订阅机制及 Go、Swift 的 `droppedEventsTotal` 均已清除。
- 仅做只读静态审查，未复跑测试。