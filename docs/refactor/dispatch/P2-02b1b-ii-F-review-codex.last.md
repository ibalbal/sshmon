# REJECT

存在 **2 项 P0、4 项 P1**。统一授权尚未闭合，仍有局部资格豁免和独立状态判断。

### P0 · 阻断

**1. 旧账号上下文可以重新取得授权。**  
`TerminalSessionScope.swift:24–38,65–73`、`TerminalCheckpointAuthority.swift:84–93`、`TerminalCheckpointTypes.swift:22–35`

`TerminalCheckpointContext` 不携带登录代次。没有读取对象时，Core 根据账号字符串调用 `login`，可以取得当前登录资格，甚至创建新登录代次。

复现：旧异步任务持有账号 A 的 context → `removeAll(A)` 完成 → A 重新登录并保存同一会话 → 旧任务使用原 context、UUID、显式 PTY 构造 Core，未启动即 `forget(false)`。旧任务可取得新槽位的删除资格。违反 §13.9.1 第 6 条及 §13.10 第 3、7 条。

**2. 正在展示的新存档可以被容量淘汰。**  
`TerminalCheckpointAuthority.swift:125–126`、`TerminalSessionCheckpointController.swift:205–215`、`TerminalCheckpointLifecycle.swift:44–53`

首次绑定读取字典默认值，没有实际建立槽位。随后 `authorityDisplay` 用可选链登记展示保护，槽位不存在时静默失效。首次保存创建的槽位因此没有展示保护。另外，PTY 迁移提交直接清空 `displayed`。

复现：新建并持续展示 A → 首次保存 → 保存 B，使容量仅够保留一份 → A 被当作可淘汰项删除。此时 App 被杀，A 的恢复存档丢失。违反 §6.2 展示保护要求。

### P1 · 阻断

**3. 周期保存仍有独立的旧资格豁免。**  
`TerminalSessionCheckpointScheduler.swift:24–40`、`TerminalSessionCheckpointController.swift:301–307`

周期截止时重新签发 permit，槽位版本不相等时通过 `isOwnCommit(after:)` 放行。该函数依据 Controller 自维护的成功水位判断资格，甚至没有使用传入的 `origin`。

复现：保存 A 在途 → 新输出产生 dirty permit → A 提交并推进槽位版本 → 周期截止。原许可已经失效，Controller 仍能借自己的提交记录取得新许可。即使此次保存内容正确，该路径仍构成用户指定的统一性阻断，违反 §13.10 第 14 条。

**4. 敏感会话明确忘记后，旧档仍然存在。**  
`TerminalSessionCheckpointController.swift:176–185`、`TerminalSessionLifecycle.swift:79–94,126–143`

附着时根据 `allowsPersistence` 清除整个 binding，将写盘资格与删除资格混在一起。随后没有 binding 的删除被当成成功。

复现：已有合法托管存档 → 以 `.doNotPersist(.sensitive)` 恢复 → owner 附着成功 → `forget(false)` 返回 `.forgotten` → 重新读取仍得到原存档。违反 §13.8.2。

**5. 普通断线会清空终端画面。**  
`TerminalSessionEventHandler.swift:206–214,238–252`、`TerminalRenderSource.swift:127–131,410–412`、`TerminalSurfaceRenderAccess.swift:39–51`

复现：终端已有输出 → 收到 `.reconnecting` → 渲染暂停，已有帧被清空，Surface 同步解绑 → 重连持续失败时画面持续为空。正常换代也经过相同的解绑路径。违反接口卡第 554 行的恢复连续性及 F 卡 C15。现有 C15 测试仅覆盖解析器重置和回放，没有经过真实断线事件。

**6. 损坏档清理失败后无法再次冷恢复。**  
`TerminalCheckpointStore.swift:158–164`、`TerminalCheckpointLifecycle.swift:103–110,139–145`、`TerminalCheckpointCatalog.swift:241–246`、`TerminalSessionRestoration.swift:123–126`

复现：合法归属、内层损坏的存档 → 清理遇到 EACCES → 恢复文件权限 → 同进程重新打开。失败操作仍占据 `pending`，读取许可被拒绝，而损坏档分支没有保留可供重试的删除操作。合法恢复及回退启动均无法继续。

### P2 · 非阻断

R4.1–R4.5、R4.8–R4.10 恢复旧集合，R4.6–R4.7 保留新集合，方向符合规格。R4.1、R4.7 的 `.airtty-work-*` 残留仅占用物理磁盘空间，不进入已提交集合及容量账本。依据 `TerminalCheckpointTransaction.swift:169–226`、`TerminalCheckpointCatalog.swift:109–129` 和 F4 `final.log:540–590`。

本次为只读静态审查，复现场景由代码路径推导。未运行 Git、测试或修改文件。