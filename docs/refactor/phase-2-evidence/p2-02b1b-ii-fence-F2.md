# P2-02b-1b-ii-F · F2 快照版本、保存调度与结算

2026-12-18 · 单代理 · macOS 定向 48/48，段末同组 TSan 一次 48/48，无竞争报告。未跑整卡门禁。

**变更**　Packages/SSHMonKit 的 SSHMonCore/Terminal 下修改 TerminalSessionCheckpointController、TerminalSessionCheckpointScheduler、TerminalSessionParserDriver、TerminalSessionEventHandler，新增 TerminalSessionCheckpointBatches。SSHMonCoreTests/Terminal 新增 TerminalCheckpointBoundedTests，修改 TerminalCheckpointClosureGroupBTests 的 NB4，用准入屏障替代 yield。以上均为 .swift，最长 494 行。

- 保留 F1 注册记录，传可信附着信息给 F0 bind / attached，存档目标取自许可。移除本段对布尔附着、旧票据及重新领票的依赖，删除 ResolvedArchiveTarget、ExplicitCaptureBox、ExplicitCaptureResult、ExplicitSaveSettlementBox、InFlightExplicitSave 和周期独立提交路径。未改 F0/F1 文件。
- 解析队列推进内容版本，覆盖元数据单独变化、续态、尺寸、偏移、身份及三类 shell 换代。周期、显式和排空后的最终保存共用两在途、一待捕获。F0 join 内核验原许可和版本，同绑定新版就绪或占据待处理位时，在授权锁内作废较早未提交许可，防止旧写推进槽版本。成功与尝试分别结算，MainActor 发布后释放批次。

**证据**　日志在本目录，前缀 `p2-02b1b-ii-fence-F2-`。执行目录 `Packages/SSHMonKit`。

- `red.log` 用 `swift test --filter 'TerminalCheckpointBoundedTests/testE'`，改生产代码前 4 例 8 处失败。删除后重存无档，直接及同 PTY 换代误合并、目录残留，慢盘捕获 8 份且最终偏移 1/8。其余属新增或既有回归。
- `green.log` 与 `tsan.log` 分别运行下列两条命令。E09 连续 64 段输出、1,024 次请求，两次实测峰值均为捕获 1、快照 2、后台提交 2、待处理 1、MainActor 完成 1。E10 暂停 MainActor 时 256 次请求，完成回调峰值 2。

```sh
F='TerminalCheckpoint(Bounded|Driver|PolicyAndScheduling|ReworkGroupC)Tests/test|TerminalCheckpointLifecycleTests/test(DetachDrainsThenCommitsFinalCheckpoint|ConcurrentDetachAwaitsOneFinalSave)$|TerminalCheckpointClosureGroupBTests/test(NB4ConcurrentExplicitSavesOnUnchangedStateCoalesceIntoSingleCommit|P14ConcurrentCoreInitAndAccountLogoutNeverLosesRevocationOrRaces)$'
swift test --filter "$F"
swift test --sanitize=thread --filter "$F"
```

**对应与边界**　BoundedTests 覆盖 E01–10、E12、E16、E18–20。E12 在 rename 返回 EIO 后断言 .failed(.io) 再阻塞结算。E06、E19 另有 NB4 和并发 detach。ReworkGroupC 覆盖 E11、E13、E17，PolicyAndScheduling 覆盖 E14–15，Driver 覆盖片间捕获、代次和恢复。普通删除通过原许可失效阻止迟写，已进入 Store 的工作在返回后释放在途位。旧 Core 对显式空目标的区分、启动与恢复授权及 F1 旧适配清理由 F4 收口。未进入 F3/F4。
