# P2-02b-1b-ii 收尾 1 复审

**裁定：REJECT，暂不可合入。**

7 项原阻断中，**3 项闭合，4 项未闭合**。另发现 1 项由本轮显式保存合并引入的新阻断。Q3 质询成立，建议批准最小契约增补。

全程只读，未修改文件，未重新运行构建或测试。

## 一、逐项裁定

以下生产文件行号相对于 `Packages/SSHMonKit/Sources/SSHMonCore/Terminal/`，测试相对于 `Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/`。

| 编号 | 裁定 | 结论 |
|---|---|---|
| P0-1 | ❌ 未闭合 | 原两个复现场景已修复，显式 PTY 删除授权仍有绕过路径 |
| P0-2 | ❌ 未闭合 | 普通忘记已使公开保存失效，删除失败后重试仍可复活存档 |
| P0-3 | ❌ 未闭合 | Reader 排队期间撤权已修复，同步封读及实际启动边界仍有窗口 |
| P1-1 | ✅ 闭合 | 归属读取失败返回 `.removalFailed`，恢复权限后可重试 |
| P1-2 | ❌ 未闭合 | 普通多项回滚及并发读取已修复，回滚失败与真实中断恢复仍不安全 |
| P1-3 | ✅ 闭合 | 所有 Store 均经过共享初始化屏障 |
| P1-4 | ✅ 闭合 | 回调注册、撤权补偿及挂钩后补发已落实 |
| 非阻断 2 | ✅ 闭合 | stderr 读取、归档错误直接导致测试失败 |
| 非阻断 4 | ❌ 未闭合 | 同状态去重已接通，持续变化时仍无界 |

## 二、阻断项

### P0-1｜删除授权仍可绕过显式 PTY 校验

**位置**

- `TerminalSessionCore.swift:171–201,473–474`
- `TerminalSessionLifecycle.swift:79–84`
- `TerminalCheckpointRemoval.swift:54–62`
- `TerminalSessionRestoration.swift:197–203`

**场景一**

同账号、同宿主、同 UUID，存档属于 PTY-A。构造 Core 时传入显式 `.restore(ptySessionID: "")`，随后不调用 `start()`，直接 `forget(false)`。

构造期将空字符串转换为 `nil`，删除时跳过 PTY 比对，可以删除 A。同一个请求若先启动，恢复校验却会拒绝。

**场景二**

磁盘属于 PTY-A，Core 使用 `restoring: nil` 显式启动 PTY-B。B 成功附着但尚未保存，随后执行忘记。

`.attached` 将 `hasAuthorizedSession` 设为 `true`，删除时不再校验目标 PTY，因此可以删除仍属于 A 的存档。

原有 `remove(sessionID:)` 后重建、过期 Core 误删问题已经闭合。

### P0-2｜删除失败重试后，公开保存仍可复活存档

**位置**

- `TerminalCheckpointRemoval.swift:35–39,59–68`
- `TerminalCheckpointCoordinator.swift:265–278,369–378`
- `TerminalCheckpointCatalog.swift:96–104`

存在确定性交错。

```text
Core 的归属代次为 0
→ 第一次 forget，代次推进到 1，删除因 EACCES 失败
→ 同归属公开 Store.save 取得代次 1，暂停在 beforeCommit
→ 原 Core 重试 forget，通过 activeRemovalOwnerID 豁免
→ 删除成功，返回 .forgotten，但代次仍为 1
→ 放行 Store.save，票据仍有效，存档复活
```

重试豁免解决了合法重试资格，却遗漏了重试成功时对期间新增写入的失效处理。

另有同 UUID、磁盘属于账号 B、在途保存属于账号 A 的情况。A 执行忘记时，`TerminalCheckpointRemoval.swift:55` 直接返回成功，未使 A 的在途票据失效，随后 A 可以覆盖 B。

当前 `TerminalCheckpointClosureGroupATests.swift:154–155` 的其他归属对照使用不同 UUID，未覆盖后一种情况。

### P0-3｜撤权封读与实际启动仍未完全闭合

#### 旧画面仍可读取

- `TerminalSessionCore.swift:62`
- `TerminalSessionRestoration.swift:293–336`
- `TerminalSessionCheckpointController.swift:403–408`
- `TerminalSessionParserDriver.swift:128–137`

原复审场景仍成立。

```text
恢复画面已安装
→ parserQueue 停在 beforePublishRestore
→ removeAll(accountID:) 返回
→ 保持解析队列暂停
→ 已取得的 renderSource.copyFrame 仍可读取旧画面
```

撤权回调仍异步进入解析队列。Q3 见第四节。

#### 实际 transport 启动仍有跨 actor 窗口

- `TerminalSessionStreamReader.swift:14–23`
- `TerminalSessionRestoration.swift:230–252`
- `Connection/AirTTYTerminalAttachment.swift:4,72–80`

新增 Reader 授权复核有效，四条恢复分支均已接入。

但复核通过后，`await transport.start(openingIntent)` 仍需进入 transport actor。若在授权检查完成后、actor 实际执行前发生 `removeAll`，启动函数内部没有原授权凭据复核，仍可进入 `.opening`。

当前 `TerminalCheckpointClosureGroupBTests.swift:210–230` 的屏障位于授权复核**之前**，不能证明这一窗口已关闭。

建议将该边界一并提交契约裁定。

### P1-2｜回滚失败仍可丢失旧档，重建测试未覆盖真实中断

**位置**

- `TerminalCheckpointCatalog.swift:20–34,199–223,338–377`
- `TerminalCheckpointStore.swift:74–75`

普通第二项淘汰失败回滚、并发 `load/all` 隔离均已修复。

仍存在以下路径。

```text
写入 D，需要淘汰 A、B
→ 删除 A 成功
→ 删除 B 失败
→ 恢复 A 的 rename 再次失败
→ 移除 A 备份的 active 标记，返回 .ioFailed
→ 新建同目录 Store
→ cleanupOrphanStagingFiles 删除 A 唯一备份
```

A 永久丢失。

若目标回滚自身失败，`TerminalCheckpointCatalog.swift:368–377` 还会将本次已报告失败的新档写入目录账本，随后读取方可以看到它。

**中断证据也不足。**

`TerminalCheckpointClosureGroupCTests.swift:254–271` 实际执行的是正常保存四个档案、手工创建两个两字节假备份、缩小容量后重建 Store。

没有模拟已发生目标替换、部分淘汰、回滚中断及唯一备份待恢复的目录状态。当前清理逻辑也没有足够的信息区分应恢复的备份与可删除的临时文件。

### 新增 P1-5｜显式保存合并会吞掉有效的新保存请求

**位置**

- `TerminalSessionCheckpointController.swift:67–72`
- `TerminalSessionCheckpointScheduler.swift:138–142,213–231,421–427`
- `TerminalCheckpointRemoval.swift:14–21`

本轮新增的 `InFlightExplicitSave` 只记录 `dirtySequence`、`epoch` 和结算对象，未记录在途票据的失效资格。

```text
显式保存 A 暂停在 beforeCommit
→ Store.remove(sessionID:) 使 A 的票据失效
→ 无新增输出，再次显式保存 B，取得新代次有效票据
→ dirtySequence 和 epoch 未变，B 加入 A
→ 放行 A，A 被判 stale
→ B 随之返回，磁盘仍无存档
```

最终 `detach` 保存也经过同一合并路径。

还有一个无需删除操作的反例。`TerminalSessionEventHandler.swift:160–168` 处理 `.shellReplaced` 时，`TitleResolver.swift:92–95` 与 `DirectoryTracker.swift:29–33` 清空标题和目录，却未推进 `dirtySequence`。此时新保存可能加入替换前的旧快照，导致旧标题、目录落盘。

**合并条件必须覆盖在途票据有效性和完整快照变化。** 这是本轮新增的正确性阻断，独立于原非阻断 4 的性能问题。

## 三、修复前失败日志核验

证据目录为 `docs/refactor/phase-2-evidence/`，下表省略 `p2-02b1b-ii-c1-` 前缀。

| 编号 | RED 日志及行号 | 核验 |
|---|---|---|
| P0-1 | `red-group-a.log:43–50` | 对应。过期 Core、未启动错误 PTY 均有失败断言 |
| P0-2 | `red-group-a.log:51–54` | 对应。公开保存未失效且重新落盘 |
| P0-3 | `red-group-b.log:36–39` | 部分对应。仅证明无存档显式恢复在启动前撤权仍会连接 |
| P1-1 | `red-group-a.log:55–57` | 对应。实际返回 `.forgotten`，预期为 `.removalFailed` |
| P1-2 | `red-group-c.log:79–91` | 部分对应。并发读取、第二项失败丢档真实成立。中断用例只证明遗漏清理假备份 |
| P1-3 | `red-group-c.log:92–95` | 对应。实际 41 个文件，36572 字节超过 35712 字节 |
| P1-4 | `red-group-b.log:40–46` | 对应。5 次确定性构造交错均丢失撤权通知，无修复前 TSan 竞态报告 |
| 非阻断 2 | 无 | 未提供读取或归档故障注入 RED |
| 非阻断 4 | `red-group-b.log:33–35` | 对应。未变化状态实际提交 2 次，预期 1 次 |

**日志可信，未发现伪造迹象。** 三组共 11 个失败用例、24 处失败断言，均为实际 XCTest 断言失败。

`green-closure.log:37–72` 共 12 个用例全部通过。新增的 Reader 四分支测试仅有 GREEN，没有对应 RED。Q3 同步读帧也没有 RED。

由于未保留独立的收尾前源码提交或逐文件快照，无法进一步证明所有 RED 均运行于完全相同的修复前源码版本。

## 四、Q3 质询建议裁定

**建议批准 Q3，增补 SwiftTerm 最小渲染撤权契约，继续保留 P0-3 合入阻断。**

质询的技术依据成立。

- `TerminalRenderSource.swift:348–405` 的值类型直接持有同一个 `TerminalStateGuard`，已取得的入口无法由 Core 后续替换或收回。
- `Checkpoint/TerminalCheckpoint.swift:232–240` 直接安装恢复缓冲。
- `TerminalStateGuard.swift:155–166` 跨队列强制清屏确实可能触发解析操作重叠的前置条件。

建议契约明确以下保证。

1. 同一个 guard 的全部既有渲染入口共享撤权状态。
2. `removeAll` 返回前完成封读，不依赖解析队列清屏。
3. 撤权与读帧具有明确的串行顺序，覆盖已经开始但尚未完成的帧复制。
4. 撤权后使旧帧和缓存场景失效，重新取得资格必须经过新的授权。
5. 补测解析队列暂停期间读取既有 `renderSource`，以及撤权与读帧并发。

**不建议直接采用结果文件第 921 行提出的“清空 frame 并返回 false”。** `TerminalRenderSurface.swift:368–374` 仅在 `changed == true` 时记录内容变化，直接返回 `false` 可能让渲染侧继续保留旧场景。应明确表达撤权失效或强制空帧更新。

## 五、验收证据

| 项目 | 核验结果 |
|---|---|
| HEAD | `e2bf104985b9ab2e23ae531403aa7408953b66a0` |
| 当前源码与门禁 | 重新计算的完整源码快照与 `source-end.txt` SHA-256 一致 |
| direct 摘要 | 归档与原始 `summary.txt` 逐字节一致 |
| 收尾定向测试 | 12/12 PASS |
| SSHMonKit | 839 passed，2 skipped |
| SwiftTerm | 198 passed，7 skipped |
| 定向 TSan | 240 executed，239 passed，1 skipped，未发现竞态告警 |
| 真实 netd R1–R3 | 3/3 PASS，两份子进程 stderr 均为 0 字节 |
| Release Bench | 编译通过 |
| 未接线检查 | PASS |
| direct | **PASS，12/12 步骤，6/6 必跑真实进程用例** |

门禁目录为 `.build/test-all/20261214-193731-33687/`。门禁结果可信，未覆盖上述阻断交错。

## 六、非阻断项（BACKLOG）

1. **显式保存仍缺完整有界合并。** `TerminalSessionCheckpointScheduler.swift:148–177,226–231,248–272` 每次请求仍创建后台任务。持续输出改变 `dirtySequence` 时会不断覆盖在途记录，慢磁盘情况下仍可能积压任意数量的快照。

2. **stderr 证据描述与实现略有偏差。** `TerminalCheckpointNetdIntegrationTests.swift:439–443` 已正确传播错误，但实际写入未指定 `.atomic`，与 `P2-02.result.md:910` 的描述不一致。未提供对应故障注入 RED。

---

**最终裁定：REJECT。**

合入前须闭合 P0-1、P0-2、P0-3、P1-2 及新增 P1-5。Q3 建议批准并通过接口卡解决。P1-1、P1-3、P1-4 和 stderr 错误传播修复可以保留。