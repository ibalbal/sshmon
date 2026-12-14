# P2-02b-1b-ii 返工 1 复审

**裁定：REJECT，暂不可合入。**

B1–B9 中，**B2、B3、B5、B6、B9 闭合，B1、B4、B7、B8 未完全闭合**。另发现本轮引入的删除失效遗漏、目录初始化竞态和撤权回调注册竞态。

正常存档与冷恢复主链路仍然成立。现有补丁应保留，按唯一返工上限拆出最小收尾卡。

## 一、审查基线

| 项目 | 核验结果 |
|---|---|
| Worktree | `/Users/y/data/ios/sshmon-wt/p2-02b1b-ii` |
| HEAD | `e2bf104985b9ab2e23ae531403aa7408953b66a0` |
| 当前源码 | 50 个变更文件，含 19 个未跟踪源码文件 |
| direct 门禁 | `.build/test-all/20261214-185425-72281/` |
| 源码一致性 | 当前重新计算的源码快照与门禁 `source-end.txt` SHA-256 完全一致 |
| 归档一致性 | `summary.txt` 与归档逐字节一致 |

全程只读，未修改文件，未重新执行构建或测试。首轮补丁没有独立提交，本次依据首轮审查记录、返工卡、当前源码及两轮门禁快照限定复审范围。

以下生产文件行号相对于 `Packages/SSHMonKit/Sources/SSHMonCore/Terminal/`，测试相对于 `Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/`。

## 二、B1–B9 逐项裁定

| 编号 | 裁定 | 复审结论 |
|---|---|---|
| B1 | ❌ 未闭合 | 跨账号、跨宿主及已拒绝恢复后的误删已修复。未启动时仍能绕过显式 PTY 校验，过期会话代次未参与删除判断 |
| B2 | ✅ 闭合 | 初始化绑定账号代次，注销使旧控制器永久失效。周期、显式、重附着及最终保存均受约束 |
| B3 | ✅ 闭合 | `TerminalCheckpointCoordinator.swift:167–199,339–352` 与 `TerminalCheckpointCatalog.swift:61–170` 共享目录锁，降权、PTY 替换、释放与最终提交具备串行顺序 |
| B4 | ❌ 未闭合 | MainActor 恢复快照复核及损坏档清理后的复核已实现。撤权后的画面读取与实际 transport 启动仍有窗口 |
| B5 | ✅ 闭合 | 构造期输入门、历史本地 resize、弱引用恢复流程及 Reader 取消检查均已落实 |
| B6 | ✅ 闭合 | `TerminalSessionCheckpointController.swift:293–340` 分离成功提交与最新尝试水位，原先成功失败逆序结算问题已修复 |
| B7 | ❌ 未闭合 | 宿主退出事实、终态保存状态和历史关闭说明已修复。新增归属检查将部分文件读取失败误报为删除成功 |
| B8 | ❌ 未闭合 | 单个淘汰失败可回滚目标，重建 Store 可收敛普通超限目录。多项淘汰失败仍可丢失旧档，未完成提交对读取方可见 |
| B9 | ✅ 闭合 | 合成段中途存档携带恢复重置标记，冷恢复清理解析续态，真实偏移、输出代次及活会话解析连续性保持 |

## 三、仍阻断合入的问题

### P0-1｜B1：删除资格没有完整绑定会话身份与失效代次

**位置**

- `TerminalSessionLifecycle.swift:79–94`
- `TerminalSessionRestoration.swift:40–54,197–212`
- `TerminalCheckpointTypes.swift:110–116`
- `TerminalCheckpointCatalog.swift:186–207`

`removeOwnedCheckpointIfAuthorized()` 依赖 `restoreRejected` 和 `accountBinding`。前者在 `start()` 后才进行验证，后者只有账号失效代次。

**场景一**

同账号、同宿主、同 UUID，存档属于 PTY-A，Core 明确请求 PTY-B。构造后尚未 `start()` 即调用 `forget(false)`，此时 `restoreRejected == false`，可以删除 PTY-A 的存档。

`TerminalCheckpointReworkGroupATests.swift:79–87` 中，`wrongExplicitPTY` 仅覆盖了先启动再关闭。

**场景二**

旧 Core X 存活，执行 `remove(sessionID: X)`，随后同账号、同宿主重新建立 X 并保存新档。旧 Core 再调用 `forget(false)`，账号代次仍然匹配，可以删除新档。

**最小修复**

删除授权绑定构造时的会话失效代次及必要的恢复目标身份，在目录锁内共同校验。补测以上两种场景，并保留合法删除失败后的重试能力。

### P0-2｜新增：成功忘记后，公开 Store 保存仍可复活存档

**位置**

- `TerminalCheckpointStore.swift:80–86`
- `TerminalCheckpointCoordinator.swift:226–236,326–336`
- `TerminalCheckpointCatalog.swift:186–207`

本轮将 `forget` 改为递增 `ownedSessionInvalidationGen`，但公开 `save(_:)` 仍使用 `hostNodeID == nil` 的 ticket，最终判断会跳过该代次。

存在确定的交错。

```text
Store.save(A) 已完成 staging，停在 beforeCommit
→ 同归属 Core.forget(false)
→ 删除成功，返回 .forgotten
→ 放行 Store.save(A)
→ ticket 未失效，旧档重新落盘
```

违反 P2-00 §6.2 与派发卡 §9.2 的迟到写入失效要求。

**最小修复**

公开保存与 Core 保存统一绑定账号、宿主、会话失效凭据。增加公开 `save` 在 `beforeCommit` 暂停、成功忘记后放行的测试，同时证明其他归属的任务不被误伤。

### P0-3｜B4：撤权后仍有旧画面读取及迟到连接窗口

**位置**

- `TerminalSessionRestoration.swift:135–160,166–193,215–227,266–309`
- `TerminalSessionCore.swift:62,427–455`
- `TerminalSessionParserDriver.swift:121–130`
- `TerminalSessionStreamReader.swift:12–14`

有两条独立路径。

**旧画面可读取。** `restoreState()` 已将画面安装到公开 `renderSource` 使用的同一个 guard。账号撤销回调只异步排入解析队列。

现有 B4 测试可直接延伸复现。

```text
解析停在 beforePublishRestore
→ removeAll(accountID:) 返回
→ 保持解析队列暂停
→ 使用 core.renderSource.copyFrame 读取
→ 仍可取得旧账号画面
```

当前测试 `TerminalCheckpointReworkGroupBTests.swift:105–140` 在解除屏障、进入拒绝终态后才检查文本，遗漏了撤权生效到实际清屏之间的窗口。

**迟到连接。** 最后一次授权检查发生在 MainActor，实际 `transport.start` 位于随后调度的 detached Reader 中。Reader 只检查任务取消，`removeAll` 没有取消该 Reader，也没有在实际启动处复核授权。无存档且显式 `.restore` 的分支在 `TerminalSessionRestoration.swift:21–37` 同样缺少这项保护。

**最小修复**

- 让撤权同步封闭恢复内容的可读取资格，覆盖已取得的渲染入口。
- 原授权凭据贯穿实际启动边界，统一处理正常恢复、损坏档回退及显式恢复。
- 增加撤权返回后、清屏前读帧，以及 Reader 已排队但尚未启动时撤权的确定性测试。
- 若冻结渲染接口无法表达该保证，提交契约质询。

### P1-1｜B7：无法确认文件归属时可能虚报 `.forgotten`

**位置**

- `TerminalCheckpointCatalog.swift:186–196,347–361`
- `TerminalSessionLifecycle.swift:94–105,128–132`

`.foreignOrUnreadable` 同时代表文件不可读、元数据解析失败及无法确认归属。`removeOwned` 对其直接返回 `true`。

例如，Store 初始扫描因文件读取失败未建立目录项，后续合法用户明确忘记该存档，归属检查仍然读取失败。文件继续存在，Core 却返回 `.forgotten`，平台据此移除标签。

违反 §13.8.2 的删除失败裁定。

**最小修复**

区分已确认其他归属、文件不存在和归属检查 I/O 失败。无法确认时禁止删除，并对读取失败返回 `.removalFailed(hostExitConfirmed:)`。补测归属读取失败及恢复读取能力后的重试。

### P1-2｜B8：容量提交仍可能损坏已有存档

**位置**

- `TerminalCheckpointCatalog.swift:105–170,364–385`
- `TerminalCheckpointStore.swift:101–119,365–384`

**多项淘汰的失败回滚不完整。**

```text
已有 A、B、C
→ 写入 D，需要淘汰 A 和 B
→ D rename 成功
→ 删除 A 成功
→ 删除 B 返回 EACCES
→ 回滚 D，返回 .ioFailed
→ A 已永久丢失
```

当前实现仅备份替换目标。已经删除的淘汰项无法恢复。若目标回滚 rename 本身失败，第 373 行还会尝试清理唯一备份。

**未完成提交对读者可见。** `load` 和 `all` 直接读取目录，没有经过提交协调锁。另一个 Store 可以在目标 rename 完成、淘汰失败回滚之前加载最终被判定失败的新档。

现有 `TerminalCheckpointReworkGroupATests.swift:357–426` 只注入首个淘汰项失败，重建场景使用较大容量正常写入三份文件后缩小容量，未覆盖真实提交中断状态。

**最小修复**

将目标替换、全部淘汰项及读取可见性纳入同一可恢复提交过程。至少补测第二个淘汰项失败、回滚期间并发读取，以及实际提交中断状态下重建 Store。

### P1-3｜新增：共享协调器可能在初始扫描完成前被使用

**位置**

- `TerminalCheckpointCoordinator.swift:15–29,114–120`
- `TerminalCheckpointStore.swift:66–75`

注册表先登记新协调器，释放注册表锁后，仅创建者调用 `ensureInitialScanCompleted()`。

若创建者在释放锁后被抢占，第二个同目录 Store 可以直接取得尚未扫描的协调器，使用空目录账本执行容量核算和提交。

这会导致原有有效文件未计入容量，甚至提前返回提交成功。

**最小修复**

所有取得共享协调器的调用方都必须经过同一个一次性初始化完成屏障。保留注册表锁外扫描。补测两个 Store 并发首次创建，第二个 Store 不得提前执行容量提交。

### P1-4｜新增：账号撤权回调注册存在跨队列数据竞争

**位置**

- `TerminalSessionCheckpointController.swift:106,140–147,167–169,354–358`
- `TerminalSessionParserDriver.swift:91–102,121–131`

控制器构造期间已向协调器注册撤权回调，Driver 随后才安装 `onAccountInvalidatedOnParserQueue`。

并发 `removeAll` 能够在安装完成前触发解析队列读取该普通可变闭包属性。安装写入和解析队列读取之间缺少同步，存在数据竞争及撤权通知丢失的可能。

当前 TSan 绿色记录没有覆盖该初始化交错。

**最小修复**

先完成回调安装，再向协调器开放注册，或将安装、读取及撤权状态补偿统一串行化。增加构造与 `removeAll` 并发屏障测试。

## 四、修复前失败日志核验

证据目录为 `docs/refactor/phase-2-evidence/`，下表文件名省略 `p2-02b1b-ii-r1-` 前缀。

| 编号 | RED 日志及行号 | 核验 |
|---|---|---|
| B1 | `red-group-a.log:40–56` | 对应。误删和错误失效 ticket 均有失败断言 |
| B2 | `red-group-a.log:58–63` | 部分对应。注销后资格、显式保存、重附着及最终保存失败。首次静默定时器断言没有失败记录 |
| B3 | `red-group-a.log:65–69` | 对应释放后提交和降权并发。没有实际 PTY 替换交错 |
| B4 | `red-group-b.log:39–44` | 部分对应。损坏档回退失败，正常恢复发布用例在 RED 日志中已经通过 |
| B5 | `red-group-b.log:46–52` | 对应。释放失败、迟到启动、启动前写入及 resize 均有记录 |
| B6 | `red-group-c.log:33–37` | 部分对应。旧成功晚于新失败确实失败，提交后降权用例已经通过 |
| B7 | `red-group-b.log:53–58` | 对应。退出事实丢失和终态保存告警残留均有记录 |
| B8 | `red-group-a.log:71–76` | 对应。淘汰失败虚报成功、替换目标损坏及重建超限均有记录 |
| B9 | `red-group-c.log:38–40` | 对应。跨段 CSI 恢复后真实文本断言失败 |

三组 RED 日志共 13 个用例，**11 个失败、2 个通过，40 处失败断言**。最终同名 13 个用例全部通过。

日志能够支持每个编号至少一个原始缺陷出现过，但不能支持结果文件中所有子场景均已取得修复前失败证据的表述。特别是 B4、B6 后来新增确定性屏障后的原始失败日志没有归档。

## 五、第三节既有实现回归检查

| 首轮已成立项目 | 本轮结论 |
|---|---|
| v2 外层格式、UInt64 精度及旧版本处理 | 保持，新增可选私有元数据 |
| 单文件短写及 rename 失败保护 | 保持，容量事务问题见 B8 |
| 唯一解析队列片间快照 | 保持 |
| 正常冷恢复发布顺序 | 保持 |
| 真实 PTY、`.observe`、空控制租约 | 保持 |
| 缺口偏移及解析续态重置 | 保持 |
| 已解析代次与可写代次分离 | 保持 |
| 历史只读及本地交互 | 保持，构造期防护增强 |
| 托管资格正常矩阵 | 保持 |
| 不可变关闭结果及拒绝后继续保存 | 保持 |
| 唯一消费者、guard、解析器及重连路径 | 保持 |

未发现扩大到 Connection、SwiftTerm 或 App 生产迁移的改动。

## 六、验收证据

| 门禁 | 核验结果 |
|---|---|
| 返工定向测试 | 13/13 通过 |
| 更新后的测试矩阵 | 84 个唯一方法均在 SPM、TSan 日志中找到通过记录 |
| SSHMonKit | 829 executed，827 passed，2 skipped |
| SwiftTerm | 205 executed，198 passed，7 skipped |
| TSan | 228 executed，227 passed，1 skipped，主日志无竞态告警 |
| Release Bench | 编译通过 |
| 未接线检查 | PASS |
| direct | **PASS，12/12 步骤，6/6 必跑真实进程用例** |

真实 netd R1–R3 的主体证据可信。

- **R1** 同一 PTY 与 PID，两次恢复偏移 335、904，最终 1473。
- **R2** 请求 386，缺口恢复至 755852，下一次从 1804625 无缺口续接。
- **R3** 实际暂停、L2 容量等待、19 字节合成输出、独立进程 SIGKILL、磁盘重载偏移 4250713、最终偏移 4250964 均有记录。

R3 证明已提交存档后的强退恢复。提交与淘汰中途强退的一致性仍需由 B8 收尾验证。

## 七、非阻断项

1. **R3 合成偏移仍属于记录器推导。** `Tests/Fixtures/TerminalCheckpointClient/main.swift:189–210` 将前后值都取自未变化的 `lastKnownOffset`。尚未独立观测 Core 实际解析前后游标。B9 的独立行为测试有效。

2. **TSan 子进程 stderr 检查存在假阴性。** `TerminalCheckpointNetdIntegrationTests.swift:439–441` 读取失败退化为空字符串，归档写入失败也被忽略。两份归档确实存在且为零字节，建议读取或归档失败直接使测试失败。

3. **部分测试覆盖表述过强。** Group A `266–353` 的 B3 用例没有实际替换 PTY。Group C `102–156` 的旧失败晚到场景会先被 Store 判断为 `.stale`，没有真正执行旧 rename 失败结算。

4. **显式保存仍缺有界合并。** `TerminalSessionCheckpointController.swift:104` 的 `inFlightExplicitSave` 未使用，Scheduler 每次请求仍独立创建捕获及后台任务。

5. **iOS 文件保护**仍只有编译证据，结果文件已正确披露。

## 八、最小收尾清单

按 PLAN §1 第 9 条，建议重新拆为以下三张收尾卡，不再整体返工。

| 收尾卡 | 范围 | 必须取得的验收 |
|---|---|---|
| **A．删除与身份失效** | P0-1、P0-2、P1-1 | 未启动错误 PTY、同归属旧代次、公开 Store 保存与忘记交错、归属读取失败及重试 |
| **B．恢复撤权与初始化** | P0-3、P1-4 | 撤权后立即读取公开帧、Reader 启动前撤权、构造与注销并发、定向 TSan |
| **C．容量提交一致性** | P1-2、P1-3 | 多项淘汰失败、并发读取、中断重建、同目录并发首次初始化 |

每张收尾卡保留对应确定性 RED/GREEN 证据，合并前重新执行本轮要求的完整门禁。

**最终裁定：REJECT。保留现有主链路及五项已闭合修复，完成上述三张最小收尾卡后再合入。**