# P2-02b-1b-ii-F · fix1 定向复验

6 项均先 RED 后 GREEN。下表行号分别对应 [red.log](fix1/red.log) 与 [green.log](fix1/green.log)。使用事件需求屏障、提交闸门、手动时钟与 EACCES 注入。

| 项 | RED → GREEN | 修复与验证 |
|---|---|---|
| P0-1 | 52 → 197 | 登录装配通过 Store.signIn 取得 CheckpointLogin，Context 持有代次，磁盘标签单独解析。旧 Context 在清户重登后无 access，未启动 forget 失败，新档仍在。 |
| P0-2 | 44 → 193 | Authority.installLocked 同锁落槽并登记展示，附着迁移转交新绑定，提交保留保护。首次保存和更换 PTY 后均验证单份容量下 B 失败、A 留存。 |
| P1-3 | 47 → 195 | 脏周期只记绑定与 fence，到期由 Authority 签发当前许可。成功水位仅用于状态结算。在途新增输出跨提交保留计时起点，到期存到偏移 3。 |
| P1-4 | 55 → 199 | 敏感 owner 禁写且保留删除绑定，旧档未被改写，明确忘记后消失。无绑定返回 removalFailed，已同步修正旧测试的成功预期。 |
| P1-5 | 65 → 365 | 真实 reconnecting 与 reconnectFailed 保留帧和代次。暂停拦截读取与提交，换 PTY 才执行附着重置。另验 Surface 绑定、呈现快照、暂停与撤权交错，见 [render.log 第 50 行](fix1/render.log)。 |
| P1-6 | 39 → 191 | 损坏档清理退出时按同一许可释放 pending。EACCES 后恢复权限，同进程重读、清档并从原 PTY 偏移 0 启动。 |

**删除验证**　[rg 完整命令与退出码](fix1/deleted.log) 为 1，零命中。覆盖 login(account:)、旧字符串 Context 构造、authorityDisplay、可选链展示登记、默认槽位读取、displayed.removeAll、dirtyOrigin、isOwnCommit、策略清绑定与无许可成功路径。

**定向测试**　swift test --disable-sandbox --package-path Packages/<包> --scratch-path .build/p2-02b1b-ii-fence-<后缀> --filter '<过滤器>'。段末各包同过滤器加 --sanitize thread 一次。

- SSHMonKit（spm / tsan）常规与 [TSan](fix1/tsan.log) 各 129/129，过滤器为 `TerminalCheckpoint(FenceFix|Authority|Lifecycle|PolicyAndScheduling|Bounded|ClosureGroup[AB]|ReworkGroup[ABC]|Driver|StartRevocation)Tests|TerminalCheckpointTransactionTests.test(A|D19|D25)|TerminalCheckpointStoreTests.test(Displayed|Protected)|TerminalColdRestore(Authorization)?Tests|TerminalSessionAddendumTests.testAddendum(1|3|7)|TerminalSessionRework1ExtraTests.testStructural2`。
- SwiftTerm（swiftterm-regular / swiftterm-tsan）过滤 TerminalRenderAccessTests，常规与 [TSan](fix1/render-tsan.log) 各 17/17。两包均无竞态告警。

按派工单未跑全量门禁，未处理 P2 残留目录，未提交。

### fix1 复审 · P1 展示保护归属

仅修展示保护。installLocked 只在槽位无文件或完整身份相同时登记。提交时只保留匹配新档身份的保护，已验证的 PTY 迁移在新档归属生效后接续保护。signIn 未改。

- [RED](fix1/ownership-red.log) 第 38 行，testUnstartedForeignPTYCannotProtectExistingFile 复现单份容量下未启动的同 UUID、PTY-B 错保 PTY-A，保存 C 抛出 capacityExceeded。[GREEN](fix1/ownership-green.log) 第 190 行，B 保持存活，C 保存成功且磁盘只剩 C。首次保存和 PTY 迁移保护用例也通过。
- 沿用上文过滤器，SSHMonKit [常规](fix1/ownership-green.log) 和 [TSan](fix1/ownership-tsan.log) 各 130/130，SwiftTerm [常规](fix1/ownership-render.log) 和 [TSan](fix1/ownership-render-tsan.log) 各 17/17。每包 TSan 一次，无竞态告警。
