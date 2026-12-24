1. 磁盘清理只有 `AppModel.revocationPurge` 一个所有者，注销和切号共用入口，串行等待前序任务，无悬空删除任务（`AppModel+TerminalColdRestore.swift:389–404`）。
   远端和本地仍有无人持有的 `detach()` 任务，但吊销后的写入会被存储层拒绝。
2. `shutdown()` 的同步逻辑正确。同一账号不会触发吊销，正常退出仍保存布局（`MacTrustedIdentityProvider.swift:119–132`）。
   更简单的做法是在账号状态变更时同步完成身份转换，消除异步观察窗口，退出只负责保存和等待清理。
3. 未发现新增死锁或无限等待，但仍有 **P0 数据残留风险**。
   `ApplicationDelegate.swift:359–363` 的既有 5 秒超时会绕过 `shutdown()` 的等待，清理耗时超过 5 秒时，正常退出仍可能留下旧检查点和布局。
   退出确认必须等待吊销清理完成，不能由超时直接放行。

**REJECT**