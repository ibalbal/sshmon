**REJECT｜1 个 P1，其余三项通过。**

- **P1** `TerminalStore+Recovery.swift:336–356`、`TerminalRecoveryActionModifiers.swift:193–196`：未打开的存档读取成功，但实际删除因磁盘空间不足失败时，临时 Core 被释放。重试重新查询存档，而 `TerminalCheckpointCatalog.swift:249` 会过滤待删除项，导致误返 `.forgotten`，文件仍在，重启后历史重新出现。应保留原 Core 执行重试。现有测试只覆盖读取失败。