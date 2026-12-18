# P2-02b-1b-ii-F · F0 共享授权与生命周期

2026-12-18 · 单代理串行 · F0 定向通过，未做整卡验收。

编码前已在 `docs/refactor/cards/P2-02.progress.md` 登记 §4 八项。新增 SSHMonCore/Terminal 下 `TerminalCheckpointAuthority.swift`、`TerminalCheckpointPermits.swift`、`TerminalCheckpointLifecycle.swift` 和 SSHMonCoreTests/Terminal 下 `TerminalCheckpointAuthorityTests.swift`。未删除旧生产符号，未改 Store、调度器、Connection、SwiftTerm 或原有测试。

- 规范化目录共享 Authority，按账号生命周期、完整身份、UUID 槽和文件版本核验一次性操作。越界封闭，旧实例令牌失效。真实换代独立于普通保存。
- 普通删除保留活跃会话再次保存能力。忘记封闭原绑定，失败仅可重试原目标，保留退出码。账号清理失败时隔离该账号，清理确认前拒绝签发新存档访问权。
- A01–A08、A14、A16–A18、A23–A24 覆盖身份、槽位、换代、释放和重放。A09–A13、A21–A22 覆盖删除重试及关闭裁定。A15、A19–A20、A25 覆盖撤权、合并准入、显示保护和清理隔离。以上均为状态机层断言，用同步提交点控制顺序。

在 `Packages/SSHMonKit` 运行 `swift test --filter 'TerminalCheckpointAuthorityTests/<方法>$'` 获取行为 RED，随后将同名断言迁到新授权接口。日志均在本目录，前缀为 `p2-02b1b-ii-fence-F0-`。

| 测试或命令 | 结果 | 日志后缀 |
|---|---|---|
| testA24IssuerAndOrderBoundary | 原协调器接受旧票据、顺序回绕，1 例 2 失败 | red.log |
| testA01A02InvalidTargetCannotAcquireSave | 原协调器向空串和纯空白目标发票，1 例 2 失败 | identity-red.log |
| `swift test --filter 'TerminalCheckpointAuthorityTests/'` | 16 例 0 失败 | green.log |
| `swift test --sanitize=thread --filter 'TerminalCheckpointAuthorityTests/'` | 仅一次，16 例 0 失败 | tsan.log |

其余断言为新增契约覆盖，未声称基线失败。旧生产路径仍待后段迁移，RED 所示缺陷尚未在旧调用链消除。磁盘字节、实际 EACCES、持久隔离与事务恢复由 F1 验证，dirty、分阶段撤权与结算由 F2 验证，渲染封读、实际启动、关闭帧次数和真实进程由 F3/F4 验证。未运行全量门禁。到此停止。
