**结论：REJECT。Claude 的判断基本成立，另有两处租约持久化遗漏。未发现旧租约抢走其他设备控制权的 P0。**

### P1 · 需要返工

1. **续接参数没有真正统一。** `AirTTYLocalPTYSessionController.swift:383`、`AppModel+SessionManagement.swift:219-223`、`TerminalStore+Recovery.swift:54-56`、`MacTerminalColdRestoreCoordinator.swift:305-310` 仍各自构造旁观兜底。
   - `TerminalCheckpoint.swift:345-351` 确实完全采用存档 PTY。尤其本机入口 `AirTTYLocalPTYSessionController.swift:245,383` 会造成记录的目标与实际附着目标不一致。
   - 但 Mac 目录 `AppModel+SessionManagement.swift:249-260`、iOS `TerminalStore+ColdRestore.swift:237-246` 已校验存档身份，不能断言这些路径实际会串 PTY。
   - Mac 冷恢复 `MacTerminalColdRestoreCoordinator.swift:222-235,290` 本身优先采用存档 PTY，布局 ID 只是兜底，需明确两者冲突时谁权威。
   - **只改构造器不够。** `TerminalSessionRestoration.swift:367-373,181-186` 会重新从存档派生启动参数。目标不匹配时应同时排除该存档，否则 Core 仍可能拒绝启动或使用错误目标。`TerminalSessionScope.swift:27-44`、`TerminalCheckpointPermits.swift:45` 已有身份校验。
2. **已有标签重新附着漏用租约。** `AppModel+SessionManagement.swift:192-202,250` 对失败或断开的已开标签跳过读档，远端硬编码旁观、本机不传存档。即使有有效租约也只能旁观。
3. **宿主退出没有保证清盘。** `TerminalSessionEventHandler.swift:296-302,448-450,474-481` 清内存后取消定时器，未提交最终存档。`TerminalSessionLifecycle.swift:63,109-110` 仅主动分离才提交，已结束直接返回。测试 `TerminalCheckpointControlLeaseTests.swift:171` 手动保存掩盖了遗漏。

### P2 · 状态一致性与边界

- **冷恢复降为旁观可能残留旧租约。** `TerminalSessionEventHandler.swift:340-341,227-235,410` 先重置为旁观，再比较 `nil → nil`，同代无输出不会触发保存；`TerminalSessionCheckpointController.swift:166` 也未覆盖首次同代恢复。运行中正常被夺权则会触发保存。
- `TerminalSessionEventHandler.swift:280-288` 的 daemon 重启同样清内存但未调度保存。换发租约后立即强退也有既定 2–30 秒落盘窗口，见 `TerminalSessionCheckpointController.swift:11-12`。
- 同 PTY 换 shell 保留租约合理，Go `route.go:42-46` 只推进代次。换 PTY 时重新确认角色。活分离保留租约合理。换账号沿用删除机制，见 `AppModel+TerminalColdRestore.swift:379-387`、`TerminalStore+ColdRestore.swift:55`。
- **旧租约不能夺权。** `mesh/ptyhost/arbitration.go:223-231` 接管即换租约；`attach_leg.go:79-96` 仅当前租约且身份匹配才恢复控制，否则旁观。身份校验见 `close_verdict.go:66-89,215-219`。
- `TerminalSessionRestoration.swift:151-153` 还有损坏存档的零偏移旁观兜底，符合契约 §6.3，建议纳入统一构造器并保留该语义。

### 测试评价

- **有真实行为断言。** `TerminalCheckpointControlLeaseNetdTests.swift:37-39,192-194` 验证同 PID 输入回显；`:85-97,138-148` 验证旁观与现控制者仍可输入。
- **仍缺负向验证。** 旁观判断可能命中初始默认角色，应等明确控制事件并验证排他旁观输入被拒。`TerminalCheckpointNetdFixture.swift:129-131` 统计的是方法调用，未直接断言线上的帧。
- `MacSessionDirectoryTests.swift:376-382` 只验证请求参数。真实 netd 用例均为本机，未覆盖真实远端、实际强退重启、存档错配及无输出降级后的自动清盘。

本次仅静态只读审查，未运行测试、修改文件或提交。