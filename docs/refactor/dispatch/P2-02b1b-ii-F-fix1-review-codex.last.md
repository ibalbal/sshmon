# REJECT

原六项中，**5 项闭合，1 项未完全闭合**。另发现 1 项同族 P1。

### 一、六项复审

| 原项 | 闭合 | 证据 |
|---|---|---|
| P0-1 登录代次 | **否** | `TerminalCheckpointStore.swift:43–44` 仍公开按账号字符串签发登录资格，详见下文。 |
| P0-2 展示保护 | 是 | `TerminalCheckpointAuthority.swift:132–138` 同锁建立槽位并登记展示保护，迁移后沿用该机制。 |
| P1-3 周期保存豁免 | 是 | `TerminalCheckpointAuthority.swift:222–235` 周期与显式保存统一进入 `issueSaveLocked`。Controller 双水位仅用于结算。 |
| P1-4 敏感会话忘记 | 是 | `TerminalSessionCheckpointController.swift:182–196` 保留 owner 的删除绑定，写盘策略独立判断。 |
| P1-5 断线清屏 | 是 | `TerminalSessionEventHandler.swift:203–211` 普通断线改用暂停，保留帧及绑定代次。 |
| P1-6 损坏档重试 | 是 | `TerminalCheckpointStore.swift:125–128` 退出时释放对应清理操作的 pending。 |

### 二、阻断项

**P0-1 未完全闭合：可信登录装配边界仍可绕过。**

`TerminalCheckpointStore.swift:43–44`、`TerminalCheckpointAuthority.swift:84–92`、`TerminalCheckpointTypes.swift:23–26`

旧 Context 直接复用已经被阻止。但 `public signIn(account:)` 只凭字符串即可取得当前登录代次或创建新代次，可信装配限制仅写在注释中。

复现：旧任务保留账号、宿主、UUID、PTY → 清户并重新登录 → 调用公开 `store.signIn(account:)` 重建 Context → 构造同目标 Core → `forget(false)` 可删除新档。当前生产调用方未发现主动这样做，但接口仍提供完整旁路。

**P1 新增：非本方绑定可以占用其他归属的展示保护。**

`TerminalCheckpointAuthority.swift:118–138`、`TerminalCheckpointLifecycle.swift:7–10`

`installLocked` 对所有 binding 无条件登记展示保护，没有核实槽位现存文件的完整归属，也不要求展示许可。

复现：容量仅容一份，磁盘已有未展示的 PTY-A → 同 UUID、显式 PTY-B 构造 Core，尚未启动 → 保存另一合法会话 C。A 被 B 错误保护，C 返回容量不足。fix1 将展示保护提前到绑定阶段，引入了跨归属的资格扩大。

**统一性结论：** 周期保存的旧水位豁免已删除，但登录资格签发与展示保护仍未满足统一授权边界。

仅静态复审 fix1 相关片段，未运行 Git、测试或修改文件。