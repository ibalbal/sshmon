**结论：REJECT，3 项需修订。**
- **P0 · I-1.2** 跨节点列举可以安全实现，但仅校验账号与登录不足。`TerminalCheckpointStore.swift:25–27` 在 Core 复核前即可读取完整正文，不能靠恢复兜底。须由统一 authority 按已提交完整身份逐档签发读许可，保留 fence、slot、版本及 pending 校验（`TerminalCheckpointCatalog.swift:239–255`）。
- **P0 · I-4**「保留原恢复令牌」与现模型冲突。`.publish` 已在发布时消费（`TerminalCheckpointAuthority.swift:270–275`）。应保留由原资格派生的一次性 `.start` 许可，最终由 attachment 在进入 `.opening` 时原子消费（339–357），禁止延迟时重新取权。
- **P1 · I-4** 漏掉无档直启和损坏档回退（`TerminalSessionRestoration.swift:21–31、108–123`），均可能提前启动后台 transport。所有分支须汇入同一启动入口，损坏档仅保留清理事务返回的许可。
- **P1 · I-1.3** 现有撤权实质只依赖 login（`TerminalCheckpointLifecycle.swift:207–227`），应统一下沉为 login 入口，复用原 quarantine、封读及删除事务，禁止另建清理路径。白名单需补 `TerminalCheckpointRemoval.swift`、`TerminalCheckpointLifecycle.swift`、`TerminalCheckpointCatalog.swift`。