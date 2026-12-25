**结论：REJECT。P1-1、原 P2 已解决，P1-2/3 仍有遗漏。未发现新增 P0。**

- **P1-1 ✅** 续接构造统一，错配存档同时排除画面与租约，Core 尊重显式目标。`AirTTYPTYCloseTracker.swift:157-194`、`TerminalSessionRestoration.swift:451-463`。
- **P1-2 ❌** 已确认控制者断开后可恢复，但冷恢复首次附着失败、尚未收到控制事件时，重试仍跳过有效存档，只能旁观。`AppModel+SessionManagement.swift:196-204,252-253`、`AirTTYLocalPTYSessionController.swift:383-387`。
- **P1-3 ❌** 若盘上租约为 nil，含新租约的保存正在执行，此时宿主退出，期望值仍为 nil，不推进版本。最终保存可能合并进旧批次，旧租约落盘后因已结束无法再调度清除。`TerminalSessionCheckpointScheduler.swift:166-172`、`TerminalSessionCheckpointBatches.swift:153-162`、`TerminalSessionCheckpointController.swift:228,282-290`。
- **原 P2 ✅** 冷恢复确认旁观后与已提交租约比较，无输出也会调度清除。`TerminalSessionEventHandler.swift:166,228-231`、`TerminalSessionCheckpointController.swift:149`。
- **结束写回安全**：忘记、切号、历史只读均有授权失效保护，未发现存档复活。`TerminalSessionScope.swift:97-102`、`TerminalCheckpointAuthority.swift:147-150,207-212,239-247`。
- **旁表未发现错配**：串行捕获、按唯一 grant order 取回，乱序提交有水位保护。`TerminalSessionCheckpointBatches.swift:200-210`、`TerminalSessionCheckpointController.swift:270-283`。维持已接受的 P2。

只读静态复审，未运行测试。