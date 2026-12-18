# P2-02b-1b-ii-F · F1 目录事务与 Store

2026-12-18 · 单代理 · macOS 定向 44/44，TSan 同组一次 44/44。未跑全量门禁。

**变更**　SSHMonKit 的 SSHMonCore/Terminal 下修改 TerminalCheckpoint、Store、Coordinator、Catalog、Removal，新增 TerminalCheckpointTransaction.swift。公开保存、单删、账号清理、读取和列举使用 F0 许可或访问范围。撤下无凭据公开写删、旧代次字典、旧备份回滚及按文件名删除不明备份的逻辑。未修改 F0 文件。目录排他锁覆盖初始化、恢复、容量收敛和读写。完整意图、旧副本及摘要持久化后应用，F0 复核后原子切换 prepared → committed。失败恢复可重入，无法确认则封闭目录。账号清理失败保留隔离标记和原目标版本。

**证据**　同目录前缀 `p2-02b1b-ii-fence-F1-`，执行目录 `Packages/SSHMonKit`。

- `red.log` 用 `swift test --filter 'TerminalCheckpointTransactionTests/test(D01SilentShortWrite|A04ForeignPTYCannotReplace|D15PreserveUnknownBackup)$'`，旧实现 3 例 5 个失败，复现静默短写、异 PTY 覆盖和旧备份丢失。其他断言为新增覆盖或回归。
- `green.log` 与 `tsan.log` 分别用 `swift test --filter "$F"` 和 `swift test --sanitize=thread --filter "$F"`，各 44 例 0 失败。筛选值如下。

```sh
F='(TerminalCheckpointTransactionTests|TerminalCheckpointStoreTests|TerminalCheckpointStoreConcurrencyTests|TerminalCheckpointClosureGroupCTests)/test|TerminalCheckpointReworkGroupATests/testB8EvictionFailureDoesNotReportCommittedAndRecreatedStoreConvergesOverCapacity$'
```

**用例对应**　SSHMonCoreTests/Terminal 新增 TerminalCheckpointTransactionTests 和测试装配 TerminalCheckpointStoreAssembly。新测试按编号覆盖 D01–15、D18–20、D22–26 和 A01–15、A17–18、A25 的 Store 边界。D16、D17、D21 及净增长、路径别名由 StoreConcurrencyTests、ClosureGroupCTests、StoreTests 和既有 B8 补足。修改这三个测试文件，将旧备份断言改为保留原字节，不同归属的 v2 向量间显式释放槽位，精确损坏档清理使用许可。真实 v2 目录核验集合、摘要、读取及容量。D18 使用独立进程探测排他与释放，D26 注入标记切换后异常。

**边界**　旧 Core 布尔附着接口无法证明未指定或已替换的 PTY，过渡适配在这些情况下拒签，须由 F2/F4 传入可信绑定。旧控制器投影、独立客户端包内读取和旧 Core 删除调用尚待迁移。未验证 Core 端到端、iOS 运行时文件保护、真实 SIGKILL 接管及系统调用自身返回不明确的故障。未进入后续段。
