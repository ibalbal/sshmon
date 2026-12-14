# P2-02b-1b-ii 统一设计裁定建议

**建议停止在收尾 1 上继续逐项补洞，修订 P2-00 契约，重新派发一张「存档事务与授权栅栏」实施卡。**

保留现有存档格式、解析快照、冷恢复、关闭裁定和真实 netd 验收链路。重写决定操作是否有权生效的部分，以及目录提交算法。

本次只读检查了主工作区的三轮审查、最新 P2-00 契约、派发卡，以及指定 worktree 的实际 Swift 实现。未修改文件、未读取 `.git`、未运行构建或测试。

以下分四部分给出完整方案。

---

# 一、统一设计说明

## 1. 为什么三轮都没有收口

三轮审查的结果可以归纳为以下演变。

| 问题 | 首轮 | 返工 1 | 收尾 1 |
|---|---|---|---|
| 删除授权 | B1 跨账号误删 | P0-1 过期 Core、未启动绕过 | 显式空 PTY、附着后绕过 |
| 保存失效 | B2、B3 注销复活、降权竞态 | P0-2 公开保存绕过 | 删除失败重试、异归属同 UUID |
| 恢复撤权 | B4 发布和回退窗口 | P0-3 旧画面与迟到启动 | 已取得渲染入口、跨 actor 启动 |
| 目录提交 | B8 淘汰失败虚报成功 | P1-2 多项回滚、读取泄漏 | 回滚本身失败、真实中断丢档 |
| 保存合并 | 非阻断，无界 | 非阻断，仍未接通 | P1-5 吞掉合法保存 |

当前实现已经拥有共享协调器和目录锁，但写入资格仍分布在以下位置。

- `TerminalCheckpointAccountBinding`
- `TerminalCheckpointSaveTicket`
- `TerminalCheckpointRestoreToken`
- `ControllerSlot.epoch`
- `globalSessionInvalidationGen`
- `ownedSessionInvalidationGen`
- `accountInvalidationGen`
- `activeRemovalOwnerID`
- `hasAuthorizedSession`
- `restoreRejected`
- `InFlightExplicitSave`
- Reader 的 `authorizeStart`

每一个判断都有局部合理性。问题在于它们没有共同定义一个操作何时取得资格、何时永久失效、何时已经提交。

**本次重构应只保留一个授权状态机、一种操作令牌、一条提交规则。**

目录事务、SwiftTerm 渲染和 transport 启动分别在自己的实际生效位置消费这份授权。

---

## 2. 总体架构

```text
              已验证账号生命周期
                       │
              已验证宿主与会话身份
                       │
                       ▼
        AirTTYCheckpointAuthority
        每个规范化目录唯一实例
        ┌────────────────────────┐
        │ 当前账号生命周期       │
        │ 当前会话与 PTY 归属    │
        │ 单调 fence             │
        │ 操作权限与操作顺序     │
        │ 删除状态               │
        │ 已提交存档目录         │
        └───────────┬────────────┘
                    │
            不可变操作令牌
                    │
       ┌────────────┼───────────────┐
       ▼            ▼               ▼
  保存与目录事务   恢复与状态发布    transport 启动
       │            │               │
  事务提交点       MainActor        attachment actor
                    │
                    ▼
            SwiftTerm 共享读门
                    │
              Surface / GPU
```

`AirTTYCheckpointAuthority` 是建议的新内部类型，可以由当前 `TerminalCheckpointCoordinator` 重构而来。

保留共享目录注册表。移除当前 Controller、Store、Reader 各自解释授权资格的能力。

### 五条不可破坏的不变量

1. **身份不扩大**。任何操作只能作用于签发时确定的身份，不能通过后续附着、缺失字段或重试扩大身份范围。
2. **旧令牌不复活**。失效后，旧令牌永远不能重新获得有效性，即使账号、PTY、权限、画面后来恢复成原值。
3. **检查与生效不可分割**。最后一次授权检查必须与实际不可逆操作构成一个可串行化的提交点。
4. **目录只有完整版本可见**。读取方只能看到完整旧集合或完整新集合。
5. **合并不降低请求保证**。新请求只有在确定能由已有操作满足时才能加入，否则必须保留新的保存机会。

---

## 3. 唯一写入栅栏

### 3.1 身份必须完整

建议定义以下内部模型。

```swift
struct AirTTYCheckpointKey: Hashable, Sendable {
    let accountID: String
    let sessionID: UUID
    let hostNodeID: String
    let target: Target

    enum Target: Hashable, Sendable {
        case managed(ptySessionID: String)
        case inProcess
    }
}
```

其中：

- `accountID` 包含服务端身份域和账号身份。
- `sessionID` 是 Core 的 UUID。
- `hostNodeID` 是经过验证的宿主。
- `.managed` 必须包含合法、非空的真实 PTY ID。
- `.inProcess` 表示经过验证的进程内托管能力，外层存档继续写入两个 `nil`。
- `.unknown` 不构成合法存档身份。

`shellGeneration` 继续记录在快照中。它不属于 PTY 归属键，shell 换代后仍可保留同一 PTY 的历史画面。

#### 显式恢复目标必须保留三态

```swift
enum AirTTYRequestedTarget: Sendable, Equatable {
    case unspecified
    case managed(String)
    case invalid
}
```

对应规则：

| 打开请求 | 处理 |
|---|---|
| `.new`，尚未附着 | `unspecified` |
| `.restore("pty-A")` | `managed("pty-A")` |
| `.restore("")` 或纯空白 | `invalid` |
| 已验证的 inProcess | 明确的 `.inProcess` 身份 |
| 无法验证托管方式 | 无资格 |

显式空 PTY 永远不能折叠成未指定目标。

这直接修复当前 `TerminalSessionCore.swift:171–201` 的身份信息丢失。

### 3.2 必须同时处理 UUID 文件槽位

这是当前设计中容易再次遗漏的一层。

当前磁盘布局是：

```text
<sessionUUID>.checkpoint
```

逻辑身份包含账号、宿主和 PTY，但物理目标只有 UUID。

因此，仅使用完整身份键维护独立 fence，仍可能发生：

```text
A 的保存持有有效 fence
B 已占用同一 UUID 的磁盘文件
A 的 fence 未变化
A 最终 rename 覆盖 B
```

建议保留现有文件布局，在唯一授权状态机中同时维护：

```swift
struct AirTTYCheckpointSlot {
    var revision: UInt64
    var committedOwner: AirTTYCheckpointKey?
    var committedVersion: UInt64?
}
```

其中 `revision` 表示该 UUID 槽位的归属版本。

任何写入和删除均须同时满足：

- 操作令牌对应的完整身份仍有效。
- UUID 槽位仍属于令牌预期的归属版本。
- 磁盘当前归属与本次操作相容。
- 目标文件没有被其他合法事务替换。

槽位发生归属迁移时，旧槽位令牌全部失效。

**不同账号、不同宿主或不同 PTY 不得通过普通保存相互覆盖。**

唯一允许跨 PTY 替换旧档的场景，是可信的 `attached.replacedSession == true` 所产生的正式身份迁移。该迁移必须由 Authority 原子裁定，并绑定原归属及新归属。

仅仅成功附着到 PTY-B，不能获得 PTY-A 的删除权限或覆盖权限。

---

## 4. 一种令牌覆盖全部操作

建议删除现有三种不同口径的凭据，统一为：

```swift
struct AirTTYCheckpointPermit: Sendable, Equatable {
    let authorityID: UUID
    let lifecycleID: UUID
    let key: AirTTYCheckpointKey
    let fence: UInt64
    let slotRevision: UInt64
    let operationID: UInt64
    let operation: Operation
    let expectedVersion: UInt64?

    enum Operation: Sendable, Equatable {
        case save
        case remove
        case forget
        case eviction
        case discardCorrupt
        case restore
        case publish
        case start
    }
}
```

这里展示的是逻辑字段。实际实现可将同一生命周期共享的字段封装进不可变内部对象。

令牌不允许公开构造，也不能通过磁盘元数据自行签发。

### 4.1 单调性

每个目录 Authority 使用单调递增的序列分配器。

```text
fence 100  owner 可保存
fence 101  owner → guest
fence 102  guest → owner
fence 103  remove
fence 104  新的合法保存资格
fence 105  forget 开始
fence 106  删除失败
fence 107  重试开始
fence 108  删除完成
```

规则：

- 所有失效、身份迁移、权属变化及重新授权均分配更大的值。
- 禁止使用会回绕的 `&+=` 实现授权序列。
- 计数器耗尽时停止签发，进入明确失败状态。
- Authority 重建使用新的 `authorityID`，旧令牌不能跨实例使用。
- 持久化目录事务另有单调事务序号，启动恢复必须先完成，之后才能签发新令牌。

`operationID` 表示操作先后顺序，不提供授权能力。

允许同一 fence 下多个正常保存请求并存，以兼容现有保存结算规则。

### 4.2 唯一提交判定

所有路径最终都经过同一个入口。

```swift
authority.commit(permit, operation: operation) {
    // 同步完成实际生效操作
}
```

其逻辑为：

```text
验证签发者
验证生命周期仍有效
验证完整身份相等
验证当前 fence 相等
验证槽位版本相等
验证当前状态允许该操作
验证目标版本或保存顺序
执行实际提交
记录提交事实
```

任何一项失败，操作明确失效。

实际生产代码应优先采用类型化提交方法，避免提供可执行任意代码的通用公开闭包。

锁内要求：

- 不允许 `await`。
- 不允许调用任意观察者、插件或平台回调。
- 不执行压缩、完整文件扫描或长时间磁盘同步。
- 不等待解析队列、MainActor 或 GPU。
- 目录事务只将最终提交标记的原子切换放入栅栏临界区。

### 4.3 签发时间

| 操作 | 必须绑定资格的时间 |
|---|---|
| 静默 / 周期保存 | 第一次 dirty 排队 |
| 显式保存 | 请求被接纳时，在跨队列之前 |
| 最终保存 | 有序排空完成后的最终保存准入点 |
| 公开 Store 保存 | 调用方首次提交请求时，在进入异步 Store 之前 |
| 冷恢复 | 确认恢复目标及可信身份时 |
| 删除 | 删除请求被接纳时 |
| 淘汰 | 生成完整淘汰计划时 |
| transport 启动 | 确定打开意图时 |

禁止等待完成后由旧操作重新取得当前最新令牌。

现有 Scheduler 中的 `rebound` 逻辑必须删除。

首次附着尚未发生的合法保存请求，可以由状态机保留一个有界待处理请求，在首次可信附着后转化为操作。期间发生删除、注销、释放或身份变化就失效。不能直接重新签发给原有异步任务。

---

## 5. 生命周期状态机

### 5.1 状态

建议由 Authority 维护以下状态。

```text
unresolved
    │
    ├── verified ──► active
    │                 │
    │                 ├──► readOnly
    │                 ├──► suspended
    │                 ├──► removing
    │                 │        │
    │                 │        ├──► removalFailed
    │                 │        │          │
    │                 │        │          └──► removing
    │                 │        │
    │                 │        └──► forgotten
    │                 │
    │                 └──► revoked
    │
    └── rejected
```

这些状态可按照实际需要拆成账号状态、会话状态和操作权限集合，但只有 Authority 有权转换它们。

Controller 只消费状态结果。

### 5.2 各种操作如何推进 fence

| 事件 | 栅栏行为 | 后续能力 |
|---|---|---|
| 首次可信 owner 附着 | 建立新身份并推进 | 可保存 |
| owner → guest / unknown | 推进 | 禁止原资格保存 |
| guest → owner | 再次推进 | 仅新请求可保存 |
| 可信 PTY 替换 | 推进旧身份，创建新身份和迁移凭据 | 旧保存全部失效 |
| `.shellReplaced` | 同 PTY 不改变归属，推进快照版本 | 新画面可保存 |
| `remove(sessionID:)` | 推进对应槽位和相关保存 fence | 原排队任务失效，合法活跃 Core 可产生新保存 |
| `forget(false)` | 立即推进，进入 removing | 永久禁止原 Core 再保存 |
| `forget(true)` 被拒绝 | 不推进删除 fence | 保持原附着与保存能力 |
| `forget(true)` 已确认退出 | 推进，进入 removing | 只允许删除 |
| 删除失败 | 再推进，进入 removalFailed | 仅允许精确重试 |
| 删除重试 | 每次重新推进 | 仅允许本次删除 |
| 删除完成 | 再推进，进入 forgotten | 原生命周期永久失效 |
| `removeAll` / 退出账号 | 撤销账号生命周期及其全部绑定 | 旧 Core 永久失效 |
| 同账号重新登录 | 创建新生命周期 | 旧令牌继续无效 |
| Core 释放 | 撤销该 Core 签发的能力 | 迟到任务全部失效 |
| 淘汰成功 | 推进被淘汰槽位和相关存档 fence | 旧写入不能复活被淘汰档案 |

### 5.3 `remove` 与 `forget` 必须保留区别

这是 P1-5 的关键。

`remove(sessionID:)` 是删除存档操作，仍然活跃且拥有合法资格的会话可以再次保存。

`forget` 是结束原 Core 对该存档的持久化生命周期。

例如：

```text
保存 A 已在途，fence = 10
remove 成功，fence = 11
同一个活跃 Core 明确请求保存 B
Authority 接纳新请求，fence = 11
```

结果必须为：

```text
A = stale
B = committed
```

不允许旧 Core 因为保留了一个历史 `accountBinding` 就继续享有删除新档的权利。

为此，当前活跃 Core 的后续保存能力必须由 Authority 在 `remove` 时明确保留或重新绑定。旧删除资格不能自动升级。

---

## 6. 删除重试的统一模型

### 6.1 删除失败不再使用身份豁免

删除：

```swift
activeRemovalOwnerID[key] == binding.coreInstanceID
```

用一个明确的删除操作记录替代。

```swift
struct AirTTYRemovalOperation: Sendable {
    let id: UUID
    let key: AirTTYCheckpointKey
    let lifecycleID: UUID
    let expectedVersion: UInt64?
    let hostExitConfirmed: Bool
}
```

该记录由 Authority 持有。

它只证明存在一项待完成的删除操作，不提供任何保存权限。

### 6.2 正常删除

```text
验证完整归属
→ 推进 fence
→ 进入 removing
→ 失效旧保存、恢复和发布操作
→ 执行目录删除事务
→ 推进 fence
→ forgotten
```

### 6.3 删除失败与重试

```text
验证完整归属
→ 推进 fence，进入 removing
→ 删除失败
→ 推进 fence，进入 removalFailed
→ 保留原删除操作及不可变宿主结局
```

用户重试：

```text
验证 removalOperation 仍为当前待删除操作
→ 验证预期归属与文件版本
→ 推进 fence
→ 签发新的 remove-only permit
→ 再次执行删除事务
→ 推进 fence
→ forgotten 或 removalFailed
```

`removalFailed` 期间，同归属公开保存和 Core 保存均禁止签发。

即使存在一个未被预期的旧保存任务，重试和成功完成时推进的 fence 仍会将它挡住。

**重试永远不能凭旧 permit 继续执行，也不能越过新的文件归属。**

### 6.4 删除归属判定表

| 当前磁盘情况 | 行为 |
|---|---|
| 精确匹配 | 删除，并使原资格失效 |
| 文件不存在 | 完成本归属失效，幂等成功 |
| 确认属于其他账号、宿主或 PTY | 保留其他归属，撤销本次有权撤销的本方操作 |
| 已被新生命周期替换 | 不影响新生命周期 |
| 无可信身份、错误显式 PTY、恢复已拒绝 | 仅结束本地无效 Core |
| 无法确认归属、读取错误 | 不删除，返回 `.removalFailed` |
| 目标在等待期间被替换 | 当前删除失效，禁止删除替换后的文件 |

对于尚未 `start()`、未指定恢复目标的 Core，允许依据其已验证上下文和当前绑定的精确存档记录或唯一待保存身份确定删除目标。

存在多个候选、没有可信关联或归属有歧义时，不得把 UUID 当作删除授权。

### 6.5 账号切换

账号切换应按以下顺序进行：

```text
关闭旧账号的新操作准入
→ 在 Authority 中一次性撤销所有旧生命周期
→ 同步关闭渲染读取、发布与启动能力
→ 清除可观察的旧账号内容及平台绑定
→ 删除旧账号存档
→ 完成清理或记录待清理失败
→ 建立新账号生命周期
```

需要覆盖尚无文件的会话、解析中的恢复、尚未进入 Store 的公开保存以及尚未执行的 transport 启动。

同一账号重新登录也要使用新的 `lifecycleID`。

如果磁盘清理失败，旧账号授权仍然保持撤销。相关存档必须隔离，不能因为重新登录就重新显示；清理状态持久化失败时不能报告清理完成。

---

## 7. transport 的实际启动边界

当前有以下确定窗口。

`TerminalSessionStreamReader.swift:14–23`：

```swift
if let authorizeStart, !authorizeStart() {
    await onStartRevoked?()
    return
}

await transport.start(openingIntent)
```

生产实现 `AirTTYTerminalAttachment.swift:72–80`：

```swift
guard case .idle = phase else { return }
phase = .opening
task = Task {
    await run(initialIntent: intent)
    ...
}
```

两个操作之间存在 actor 调度点。

### 7.1 建议批准最小 Connection 解冻

将 Core 使用的协议改为：

```swift
@discardableResult
func start(
    _ intent: AirTTYTerminalOpenIntent,
    permit: AirTTYTerminalStartPermit
) async -> AirTTYTerminalStartResult
```

其中：

```swift
public enum AirTTYTerminalStartResult: Sendable, Equatable {
    case started
    case alreadyStarted
    case revoked
}
```

`AirTTYTerminalStartPermit` 是 Authority 操作令牌的只限启动投影，不能提供保存或删除能力。

其同步消费方法应支持：

```swift
permit.commitStart {
    // 必须在 transport actor 隔离内同步执行
    phase = .opening
    task = Task { ... }
}
```

具体实现须符合 Swift 6 的 actor isolation 规则，闭包为同步、非逃逸操作，不移交 actor 隔离状态。

### 7.2 正确的线性化点

```text
Attachment actor 实际开始执行 start
→ 确认 idle
→ Authority 原子检查并消费启动令牌
→ 同一临界区内 idle → opening、登记启动任务
→ 返回 started
```

如果撤权先提交：

```text
返回 revoked
phase 保持 idle
不创建启动任务
不发起 openPTY
```

如果启动先提交：

```text
撤权负责终止该生命周期已登记的打开任务
丢弃迟到 handle
不得安装，不得继续重连，不得发布
```

`run(initialIntent:)`、首次 `openHandle`、重建尝试和 handle 安装还必须接受同一个生命周期的取消与失效约束。

不能只给 `phase = .opening` 加锁，然后允许被撤销的后台任务继续打开连接。

对于已经提交到外部服务的网络请求，客户端不能保证物理撤回。可以保证撤权后不再接纳新启动、不安装旧 handle、不恢复旧会话显示，并释放已经取得的资源。

### 7.3 迁移范围

需要同步迁移：

- `TerminalPTYTransport`
- `AirTTYTerminalAttachment`
- `FakeTerminalPTYTransport`
- `BenchTransport`
- `ReleaseBenchmarkTransport`
- `BlockingWriteTransport`
- `HookedTransport`
- `TransportSpy`
- `RecordingAttachmentTransport`
- `GatingRecordingTransport`

当前 App 另有两个直接调用具体 attachment 的旧入口：

- `App/macOS/Terminal/Session/TerminalConnectionDriver.swift:62`
- `App/iOS/MobileTerminalSessionController.swift:209`

建议本卡保持 App 不动。现有具体 attachment 的 P1 直接调用入口仅负责未绑定 Core 的独立连接生命周期，并委托给同一个启动提交实现。绑定到 Core 的 attachment 必须拒绝任何未携带该 Core 启动令牌的调用。

不能给 Core 协议保留无条件放行的默认参数或默认实现。

---

## 8. 目录事务设计

### 8.1 选择

建议采用 **同目录写前意图记录、完整旧档硬链备份、单一原子提交标记、启动恢复**。

选择这一方案的理由：

- 保留现有 `<UUID>.checkpoint` 布局。
- 保留 v2 文件格式。
- 复用现有同目录 staging、rename、硬链、短写注入能力。
- 保留现有按实际文件字节计算容量的契约。
- 保留淘汰项删除失败时整个保存失败的既有要求。
- 不引入数据库依赖。

关键变化是所有备份都有明确的事务身份和恢复方向。

### 8.2 事务文件

示例：

```text
terminal-checkpoints/
    A.checkpoint
    B.checkpoint
    C.checkpoint

    .airtty-txn/
        <transactionID>/
            intent
            prepared
            committed
            new
            old-target
            old-victim-0
            old-victim-1
```

`prepared` 与 `committed` 是同一事务标记的两种互斥状态，通过同目录原子 rename 切换。

事务目录权限 `0700`，全部文件 `0600`，适用现有备份排除和 iOS 文件保护要求。

事务记录至少保存：

```text
格式版本
事务 ID、事务序号
操作种类
目标 UUID
预期旧目标身份及文件版本
新目标身份及文件版本
目标原先是否存在
全部淘汰项身份、版本、文件长度、写入次序
每一份旧档对应的备份位置
新文件长度与完整性摘要
恢复所需旧文件摘要
事务记录校验值
```

不得写入终端正文、标题、工作目录、凭据或控制租约。

身份信息仅保留恢复所需的最小内容，日志不输出这些信息。

### 8.3 提交过程

#### 阶段 A：准备

1. 后台完成 v2 封装并写入 `new`。
2. 检查完整长度和文件保护。
3. 同步新文件。
4. 取得目录独占事务权。
5. 再次取得并验证当前完整目录版本。
6. 一次算出目标替换和全部淘汰方案。
7. 为目标及每个淘汰项取得精确操作令牌。
8. 创建全部必要的旧档硬链备份。
9. 持久化完整 `intent` 及 `prepared` 标记。
10. 同步必要的目录项。

在 `prepared` 可靠建立之前，禁止修改任何原有有效路径。

如果准备失败，只清理本事务没有用于恢复的文件。

#### 阶段 B：应用

```text
原子替换目标
→ 移除第一个淘汰项
→ 移除第二个淘汰项
→ …
→ 同步已修改目录
```

此时新集合仍未提交。

所有 Store 读取均受目录事务隔离，不能直接扫描并返回这些路径。

#### 阶段 C：提交

进入 Authority 提交临界区：

```text
验证目标 permit
验证每个 victim permit
验证文件槽位和目录版本
验证最新显示保护及容量条件
验证保存顺序
原子 rename prepared → committed
登记已提交目录版本
更新相关 fence 与操作水位
```

`prepared → committed` 是唯一逻辑提交点。

该区间不能插入另一个撤权、忘记、删除、显示保护变更或目录提交。

标记落盘确认完成后才能向调用者返回保存成功。

如果提交标记切换成功后发生同步错误，事务结果必须按磁盘标记恢复并确认；无法确认时进入待恢复状态。禁止直接报告 `.io` 后继续提供新档读取。

#### 阶段 D：清理

提交已确认后：

- 删除旧目标备份。
- 删除淘汰项备份。
- 删除已提交事务记录。
- 同步必要目录项。

提交后的备份清理失败，不得反转已提交事务。保留明确的已提交记录供下次启动继续清理。

有效档案容量与事务临时占用分开统计。准备阶段空间不足时，保存失败并保留全部旧档。

### 8.4 失败与恢复

| 磁盘状态 | 唯一恢复方向 |
|---|---|
| 只有 staging，没有完成 prepared | 保留原有文件，清理可证明未应用的 staging |
| prepared，尚未替换目标 | 恢复旧集合 |
| prepared，目标已替换 | 恢复旧目标 |
| prepared，已删除部分或全部 victim | 恢复全部旧目标及 victim |
| prepared，回滚自身被中断 | 继续恢复旧集合 |
| committed，尚未清理 | 保留新集合，完成清理 |
| committed，清理中断 | 继续清理，不恢复旧档 |
| 意图记录损坏、缺少必要备份、状态冲突 | 隔离并报错，不猜测、不删除唯一副本 |

恢复必须幂等。

恢复旧档时，先从备份建立独立恢复链接，再对正式路径执行原子替换。不能通过消耗唯一备份的 rename 来进行尚未完成的恢复。

所有旧路径恢复、校验并同步完成后，才允许删除旧备份及事务记录。

### 8.5 回滚本身失败

这是 P1-2 最关键的一条。

```text
A、B、C 存在
写入 D
删除 A 成功
删除 B 失败
恢复 A 再次失败
```

此时：

- 事务必须保持 `prepared`。
- A 的备份必须始终存在。
- D 不能被登记为已提交存档。
- 当前目录进入 `recoveryRequired`。
- 当前 Store 与新建 Store 均不得绕过恢复读取 D。
- 恢复成功前禁止任何新的目录修改。

可继续提供经过旧版本映射验证的完整旧集合。若无法保证完整一致性，则读取明确失败。

恢复能力恢复后，重新执行同一事务恢复，直到旧集合完整。

### 8.6 初始化顺序

```text
取得规范化目录的共享 Authority
→ 取得目录事务排他权
→ 恢复未完成事务
→ 扫描已提交档案元数据
→ 执行必要的事务性容量收敛
→ 清理可证明安全的临时文件
→ 发布 ready
```

所有同目录 Store 都必须经过同一个完成屏障。

不得在恢复前先运行当前的 `cleanupOrphanStagingFiles()`。

同一目录跨进程打开时，事务和恢复还必须使用目录级排他文件锁。其他进程不得清理仍由活动事务持有的临时文件。若允许多个进程交替写入，必须在取得文件锁后重新读取已提交版本并验证令牌的目录版本。

项目当前也可以明确限定一个目录同一时间只由一个进程拥有写入资格，其他写者明确失败。进程退出或被杀后，下一进程接管并先恢复。

### 8.7 旧实现遗留备份

当前：

```text
.commit-bak.<UUID>.tmp
.evict-bak.<UUID>.tmp
```

没有足够的事务信息判断其恢复方向。

**不能承诺从现有无日志备份中完美还原所有历史中断现场。**

对这些旧文件：

- 保留可确认是唯一有效副本的文件。
- 可证明与已提交文件逐字节一致的冗余副本允许清理。
- 无法判定的备份隔离保留。
- 禁止仅按文件名删除。

因此当前 `testP12InterruptedMidCommitOrphanBackupsAndOverCapacityConvergeOnRestart` 需要重写。手工写两个两字节假备份只能验证文件识别，无法验证事务恢复。

---

## 9. Q3 渲染撤权

### 9.1 为什么必须进入 SwiftTerm

实际代码中：

- `TerminalRenderSource` 是值类型，持有同一个 `TerminalStateGuard`。
- `restoreState` 会把恢复画面安装到该 guard。
- 已经交给调用方的 `renderSource` 无法由 Core 收回。
- `TerminalRenderSource.swift:391–403` 在 `withViewportLock` 结束后还会执行 `materializePendingLines`。
- `TerminalRenderSurface.swift:368–374` 只有 `changed == true` 才会记录新的内容快照。

因此，以下方法都无法完成撤权保证：

- Core 替换自己的 `renderSource` 属性。
- 异步派发一次 parser 清屏。
- 在 `copyFrame` 入口读取一个 Bool。
- 清空 `frame` 后返回 `false`。
- 仅依靠 GPU 完成回调拒绝旧结果。

### 9.2 建议的最小公开增补

```swift
public extension TerminalStateGuard {
    func suspendRenderAccess()
    func authorizeRenderAccess()
    func revokeRenderAccess()
}
```

对应内部状态：

```swift
enum RenderAccessState {
    case suspended
    case authorized
    case revoked
}
```

规则：

- 普通独立 SwiftTerm 使用默认 `authorized`。
- Core 冷恢复目标在公开任何渲染入口前进入 `suspended`。
- 仅在合法恢复发布时转为 `authorized`。
- `revoked` 是该 guard 的永久终态。
- 已撤销 guard 不允许简单调用 `authorizeRenderAccess()` 重新打开。
- 撤权后重新接入使用新授权建立的新 Core 和 guard。

普通断线、同会话回放及 shell 换代不触发永久撤权。

### 9.3 同步封读

建议 guard 内部维护独立的渲染访问状态，包含：

```text
当前访问状态
单调 renderGeneration
正在复制的读取数量
已注册 Surface 的失效订阅
```

所有 `TerminalRenderSource` 实例、所有 `copyFrame` 重载共享。

读帧：

```text
取得当前读取许可
→ 拷贝视口数据
→ materializePendingLines
→ 在读门内完成最终帧交付判定
→ 结束读取
```

撤权：

```text
阻止新读取
→ 推进 renderGeneration
→ 使旧世代帧失效
→ 收敛已经开始的复制
→ 通知并隔离所有绑定 Surface
→ 返回
```

实现可以采用读者登记加排空，或者独立短锁与最终代次复核。

不得扩大现有终端内容锁到完整帧物化和 GPU 操作。

不得调用解析写锁强制清屏。

`removeAll` 返回前，必须完成同步封读。即使解析队列永久停在 `beforePublishRestore`，旧入口也只能取得空内容。

### 9.4 空帧语义

建议 `TerminalRenderFrame` 增加访问代次和撤权标志。

```swift
public private(set) var renderGeneration: UInt64
public private(set) var isAccessRevoked: Bool
```

撤权后的第一次 `copyFrame(into:)`：

- 清空全部文字和字形引用。
- 清空图片、光标、选择、搜索、链接、语义标记和历史映射。
- 清空输入锚点及旧帧相关内容。
- 更新帧的访问代次。
- 返回 `true`。

同一个已经清空的帧，在同一撤权代次下再次复制可以返回 `false`。

另一个仍持有旧内容的帧仍必须执行清空，并返回 `true`。

上述行为优先于 DEC 2026 门控、无脏行优化和帧复用。

### 9.5 Surface 与 GPU

复用现有能力：

- `TerminalSurfaceSessionGate`
- `TerminalCrossSessionLayerIsolator`
- `TerminalSurfaceMailbox`
- `TerminalBoundFrameCapture`
- `TerminalSurfaceSubmitter`

将撤权作为强制绑定失效处理。

必须覆盖：

| 资源 | 撤权结果 |
|---|---|
| 已取得的 `renderSource` | 只能返回空帧 |
| `rt.frame` | 失效 |
| `latestScene` | 不得复用 |
| `prePrepareCache` | 失效 |
| DEC 保留画面、清屏合并旧场景 | 失效 |
| 行缓存与图片缓存 | 不再可达或不可复用 |
| `latestPresentedSnapshot` | 立即不可读取 |
| 离屏截图 | 拒绝旧场景及迟到结果 |
| 已准备、未提交的 GPU 工作 | 不得提交 |
| 已提交的旧 GPU 工作 | 隔离旧 layer，回调仅释放资源 |

当前 Metal 的 `isSubmissionAllowed` 检查与 `commandBuffer.commit()` 仍存在代码间隔。应将最终 `present` / `commit` 纳入可撤销提交门，并用现有 layer 隔离处理先于撤权提交的命令。

不能从已提交 GPU 队列中收回命令。保证依赖撤销旧 layer 的展示资格，避免旧内容重新出现在当前绑定上。

### 9.6 Core 如何接入同一 fence

Authority 为每个有展示能力的生命周期登记一个 SwiftTerm 渲染访问对象。

SwiftTerm 不知道账号、PTY、Store 或 SSHMonCore 类型。

```text
Authority 撤销会话授权
→ 同步关闭其对应 guard 的访问门
→ 锁外完成 Surface 隔离和通知
→ 等待必要的封读结算
→ 异步进行 parser 数据清理
```

Authority 临界区只关闭新准入及推进代次，不能持有 Authority 锁等待正在复制帧的线程。

同时必须覆盖 Core 的：

- `screenText`
- 搜索和选择异步结果
- MainActor 的状态快照
- 标题、目录、历史状态及反馈
- 已排队的恢复发布和后续普通发布
- 当前输入准入与迟到自动应答

当前 `applyParserSnapshot` 主要检查携带 `restoreToken` 的快照。新的实现必须让所有涉及该生命周期内容的发布遵守相同权限。

MainActor 发布使用短同步提交门更新受保护的发布数据，在锁外触发观察通知，避免观察者重入 Authority。

需要明确物理能力边界：已经返回给调用者的独立字符串或值类型帧，程序无法强制擦除调用者私有副本。契约应保证其展示资格失效、后续读取被封闭、受控缓存与呈现链路不再使用它。

---

## 10. 显式保存的正确有界合并

### 10.1 当前问题

`TerminalSessionCheckpointScheduler.swift:226–231` 使用：

```swift
existing.dirtySequence == dirtySequence
    && existing.epoch == epoch
```

这个条件无法证明：

- 原保存票据仍有效。
- 当前 UUID 文件槽位没有变化。
- 原请求没有被删除失效。
- 快照的全部持久化内容一致。
- 原请求仍然能够完成本次保存的保证。

同时，每次请求仍创建独立捕获任务及 `Task.detached`。

### 10.2 统一快照版本

建议使用 `snapshotRevision` 替代当前零散推进的 `dirtySequence`。

```swift
struct AirTTYCheckpointSnapshotIdentity: Equatable, Sendable {
    let key: AirTTYCheckpointKey
    let fence: UInt64
    let slotRevision: UInt64
    let snapshotRevision: UInt64
}
```

下列变化必须推进 `snapshotRevision`。

| 变化 | 原因 |
|---|---|
| 真实输出 | 终端内容、解析状态、偏移、代次可能变化 |
| synthetic 输出 | 终端状态及 `resetParserOnRestore` 可能变化 |
| `streamGap` | 解析续态和恢复偏移变化 |
| resize | 尺寸及重排变化 |
| 标题变化 | 持久化元数据变化 |
| 工作目录变化 | 持久化元数据变化 |
| `.shellReplaced` | 插件清空标题、目录 |
| 首次恢复附着发现换代 | 同上 |
| 同 PTY 重附着发现换代 | 同上 |
| PTY 替换 | 存档身份及恢复基线变化 |
| SwiftTerm 其他可序列化状态变化 | 不透明状态可能改变 |

`savedAt` 是本次捕获时间，不作为判断内容变化的依据。

仅接受输入但终端尚未产生可持久化变化，也不应自动推进快照版本。

对于 `.shellReplaced`，持久化的 `shellGeneration` 继续取已解析真实输出的代次。不得为了推进 dirty 而伪造新的输出代次。

当前 `TerminalSessionEventHandler.swift:160–168` 和 `handleAttached` 内另外两处 `.link(.shellReplaced)` 都要覆盖。

### 10.3 合并条件

同一个原子准入操作中同时验证：

```text
原操作仍处于可加入状态
原操作 permit 当前有效
新请求 permit 当前有效
两者生命周期一致
完整身份一致
fence 一致
槽位版本一致
snapshotRevision 一致
原提交仍满足新请求的顺序保证
```

满足后，新请求共享原提交结果和结算对象。

不能先进行独立的 `isTicketValid` 检查，释放锁后再加入。

也不能让新请求先取得一张新票据，然后无条件丢弃它并等待一张可能已经失效的旧票据。

### 10.4 有界执行模型

建议每个 Core 最多：

```text
2 个在途保存批次
1 个尚未捕获的待处理批次
1 个周期定时器
```

选择两个在途批次是为了保留现有 B6 测试的真实交错：

```text
旧保存 A 暂停
新保存 B 编码失败或先成功
旧保存 A 后续结算
```

如果简单改成一个完全串行的保存任务，现有 B6 交错就会消失，部分测试还可能互相等待。

运行规则：

1. 同一快照可加入有效在途批次。
2. 不同快照在有空位时立即安排捕获。
3. 两个在途位置均占用时，只保留一个待捕获的最新请求。
4. 待处理批次仅保留身份、请求水位和结算句柄，不保留额外的 32 MiB 快照。
5. 同一有效生命周期中，尚未捕获的较新快照可以覆盖较旧待处理请求，并继承相应等待保证。
6. 发生删除、撤权、PTY 替换时，原批次明确失效，不能继承到新生命周期。
7. 最终 detach 保存具有排空后的最终屏障，必须等到对应快照完成实际结算。
8. 每次结算释放资源后再启动待处理批次。

调度器不为每位调用者创建独立后台任务、独立快照或 MainActor 完成回调。

等待者直接等待共享批次的完成任务或共享异步结果。调用者自身的等待开销不可避免，但内部保存工作量和重对象数量必须有固定上界。

同目录跨 Core 的封装写盘还应使用固定并发预算和背压，不能通过每个 Core 独立创建无限后台任务绕过限制。

### 10.5 状态结算继续保留双水位

现有 B6 修复是正确的，保留：

```text
latestCommittedOrder
latestAttemptOrder
```

- `lastSavedAt` 取实际上已经提交的最新有效快照时间。
- 最新失败由最新有效尝试决定。
- 旧成功晚到可以更新实际成功时间，不能清除较新失败。
- 旧失败晚到不能覆盖新成功。
- `.stale` 不产生失败。
- 已撤权、已忘记的结果不得重新发布旧数据。

不要通过压制全部逆序结算来使测试通过。

---

## 11. 五项阻断如何由同一设计闭合

| 阻断 | 统一机制 |
|---|---|
| P0-1 | 完整身份键、显式目标三态、UUID 槽位归属、精确删除令牌 |
| P0-2 | 删除每次尝试及完成均推进 fence，失败状态仅允许删除重试 |
| P0-3 启动 | 启动令牌由实际 attachment actor 在 `.opening` 提交点消费 |
| P0-3 渲染 | 同一授权生命周期同步关闭 guard 读门及 Surface 展示资格 |
| P1-2 | 有意图记录、旧档备份、单一提交点、幂等恢复的目录事务 |
| P1-5 | 有效 permit 与完整快照版本共同决定是否合并 |

其中 P1-2 属于另一种一致性问题，需要目录事务配合栅栏。单靠 fence 无法恢复已经发生一半的文件系统修改。

---

# 二、P2-00 契约补丁原文

以下内容建议由 Claude 直接纳入主工作区 `docs/refactor/cards/P2-00-interface.md`，作为本卡实施前的正式裁定。

建议新增 §13.10，并同步修订 §2、§5.1、§5.2.1、§6.2、§13.8、§13.9 和 §14。

---

## 【补丁开始】

### §2 增补 · transport 启动授权

将 `TerminalPTYTransport` 中：

```swift
func start(_ intent: AirTTYTerminalOpenIntent) async
```

替换为：

```swift
@discardableResult
func start(
    _ intent: AirTTYTerminalOpenIntent,
    permit: AirTTYTerminalStartPermit
) async -> AirTTYTerminalStartResult
```

新增：

```swift
public enum AirTTYTerminalStartResult: Sendable, Equatable {
    case started
    case alreadyStarted
    case revoked
}

public struct AirTTYTerminalStartPermit: Sendable {
    // 不透明、不可由普通调用方构造。
    // 由当前连接生命周期的统一授权状态机签发。
}
```

1. 本接口用于 Core 启动唯一 transport。生产实现仍只有 `AirTTYTerminalAttachment`，不得新增第二个 transport 消费者或重连循环。
2. 启动令牌绑定当前生命周期、打开意图及其授权栅栏。恢复目标包含明确 PTY ID 时，必须精确绑定。
3. transport 实现必须在实际隔离域内，将令牌的最终检查及消费、`idle → opening` 和启动任务登记作为一个不可分割的同步提交操作。禁止在 Reader 检查通过后无条件跨 actor 启动。
4. 撤权先发生时不得进入 `.opening`，不得创建打开任务，不得调用连接服务，返回 `.revoked`。
5. 启动先发生时，后续撤权必须终止相应生命周期的打开和重连工作，不得安装迟到 handle，不得交付旧生命周期事件。
6. 已经提交到外部服务的请求由现有取消、分离和资源释放机制收敛，不新增宿主关闭语义。
7. 正常存档恢复、损坏托管档回退、损坏非托管档回退、无存档显式恢复和普通新建均经过同一启动提交实现。
8. 合法独立新建连接无需获得存档权限。其连接生命周期仍须可撤销。
9. 不提供无条件授权的公开默认令牌、默认协议实现或 Core 绕过入口。未绑定 Core 的既有 P1 直接 attachment 调用可通过其独立连接生命周期委托到唯一启动提交实现。
10. 测试替身、独立客户端和基准替身遵守同一实际启动边界。

本项只解冻 Swift 启动接口及最小生产实现，不修改 Go 路由、JSON、控制帧和协议能力。

---

### §5.1 增补 · Q3 渲染访问撤销

在 `TerminalStateGuard` 增加：

```swift
public func suspendRenderAccess()
public func authorizeRenderAccess()
public func revokeRenderAccess()
```

`TerminalRenderFrame` 增加只读访问状态：

```swift
public private(set) var renderGeneration: UInt64
public private(set) var isAccessRevoked: Bool
```

**访问状态**

1. 同一个 `TerminalStateGuard` 的全部既有及未来 `TerminalRenderSource`、全部读帧重载及其绑定共享唯一渲染访问状态和单调访问代次。
2. 普通独立 guard 默认允许渲染。需要恢复授权的 Core 在公开渲染入口前暂停访问，完成身份校验和实际授权发布后才允许读取。
3. `revokeRenderAccess()` 可以从非解析线程调用，具备同步封读语义，幂等且永久撤销当前 guard。
4. 已撤销 guard 不得通过重新授权调用复活。重新取得展示资格须建立新的授权生命周期。
5. 撤权不得依靠解析队列清屏，不得从其他线程执行解析状态写入，不得创建第二个 guard、解析器或终端缓冲副本。

**读帧与撤权串行顺序**

6. 撤权与全部读帧具有明确的串行顺序，覆盖视口读取、锁外行物化和最终帧交付。禁止仅在读帧入口检查一次授权。
7. 撤权先完成时，后续调用不得读取旧终端内容。撤权期间已经开始的读取须在撤权返回前完成既有读取或放弃旧结果，其结果不得继续获得展示资格。
8. 不扩大解析及视口锁到耗时的帧构建、回调和 GPU 操作。不得违反 §1 的单解析写者与短锁约束。
9. `removeAll(accountID:)` 及等价账号撤销操作返回前必须完成上述同步封读，即使解析队列仍然暂停。

**强制空帧**

10. 当传入帧尚含旧内容或访问代次不匹配时，撤权后的 `copyFrame(into:)` 必须清除全部旧内容，更新访问代次及撤权状态，返回 `true`，触发内容失效更新。
11. 空帧不得保留文字、字形、图片、光标、输入锚点、选择、搜索、链接、语义标记或旧历史映射。
12. 已清空且代次相同的帧后续可返回 `false`。不得通过只返回 `false` 保留旧场景。
13. 撤权空帧优先于 DEC 2026、无脏行、清屏合并及保留最近完整画面的优化。
14. 访问暂停、授权和撤销产生必要的强制失效通知。通知在内部状态锁外执行。

---

### §5.2.1 增补 · 撤权后的场景与 GPU 隔离

1. 渲染撤权具有与跨会话切换相同的内容隔离要求，使用现有 Surface、绑定代次、会话门和 layer 隔离机制。
2. 撤权立即使旧帧、行缓存、图片引用、已构建场景、预准备场景、DEC 保留场景及呈现快照失去展示资格。
3. `latestPresentedSnapshot` 在撤权完成后不得返回旧内容。平台命中测试、选择、复制、链接、IME 和无障碍不得访问旧快照。
4. 离屏截图和异步截图完成必须校验访问资格，撤权后不得交付旧截图。
5. 已编码但尚未提交的 GPU 工作须在实际提交点接受访问栅栏约束。撤权先发生时不得提交旧工作。
6. 已提交的 GPU 工作通过撤销旧 layer 展示资格进行隔离，旧完成和呈现回调仅释放自身资源，不得重新安装旧快照、恢复旧场景或安排旧内容重试。
7. 隐藏、后台、零尺寸、GPU 背压和设备失效期间同样完成逻辑撤权。恢复可见时首先呈现合法新内容或空背景。
8. 不同步等待 GPU，不依赖下一帧到来才撤销访问，不另建第二套 Surface 或渲染调度路径。
9. 外部已经独立复制的值不具备物理收回能力。所有受控读取、缓存、展示及异步交付路径必须遵守访问代次。

---

### §6.2 修订 · 存档授权与目录事务

保留 v2 外层格式、四种生命周期动作、默认容量、文件保护、静默保存和持续输出保存时机。

所有读写、删除及显示保护操作均由同一规范化目录下的统一授权及事务协调器管理。

**公开存档操作调整**

```swift
public struct AirTTYCheckpointAccess: Sendable {
    // 由可信账号及宿主装配层建立的不可伪造访问能力。
}

public struct AirTTYCheckpointSavePermit: Sendable {
    // 已绑定首次排队资格的一次保存操作。
}

public struct AirTTYCheckpointRemovalPermit: Sendable {
    // 已绑定明确删除目标的一次操作。
}
```

Store 的生产写入与单项删除入口调整为：

```swift
public func save(
    _ checkpoint: TerminalCheckpoint,
    using permit: AirTTYCheckpointSavePermit
) async throws

public func remove(
    sessionID: UUID,
    using permit: AirTTYCheckpointRemovalPermit
) async throws
```

账号级删除须绑定当前可信账号生命周期：

```swift
public func removeAll(
    accountID: String,
    using access: AirTTYCheckpointAccess
) async throws
```

读取和列举绑定可信访问范围，恢复使用带已提交版本及授权来源的读取结果。不得根据调用方传入的 `TerminalCheckpoint` 字段创建新的当前登录授权。

上述公开访问对象均为统一授权状态机的受限投影，不得各自维护授权代次。

测试可通过 `@testable` 和明确的测试装配建立可信访问。不得为测试保留无条件授权的生产写入入口。

旧无凭据写入、删除重载及全部调用方在本卡一次迁移完成。

**目录事务**

1. 同一目录内的目标替换、全部淘汰项及相关目录元数据构成一个事务。
2. 每次事务在修改既有文件前持久化完整意图记录及恢复所需的全部旧档副本。
3. 事务具备唯一原子提交标记。提交标记建立前恢复旧集合，提交标记建立后保留新集合。
4. 最终提交必须原子复核目标及全部淘汰项的授权、文件版本、显示保护、容量和保存顺序。
5. 任何未完成事务对 `load`、`all`、归属判断、容量计算和其他 Store 不可见。
6. 事务应用失败时恢复全部旧档。恢复本身失败时保留恢复记录及全部必要副本，禁止将未提交目标加入已提交目录。
7. 目录进入待恢复状态后，在恢复完成前不得继续普通写入或返回未经验证的目录内容。
8. 启动时先恢复事务，再建立目录账本、执行事务性容量收敛及清理安全临时文件。所有 Store 经过统一完成屏障。
9. 恢复过程幂等，允许恢复期间再次发生进程终止。
10. 禁止仅凭临时文件名删除可能是唯一有效副本的备份。无法判定归属或恢复方向时隔离保留并记录错误。
11. 事务标记、文件和目录元数据按平台支持的持久化语义显式同步。结果不明确时必须恢复确认，不得同时报告保存失败并发布已提交新档。
12. 同目录跨进程访问必须排他协调。无法获得写入权时明确失败，不得并行执行不知情的事务或恢复。
13. 临时事务文件遵守与存档相同的权限、备份排除和 iOS 文件保护要求。不得记录终端正文或敏感元数据到诊断日志。
14. 容量按已提交有效存档实际字节计算。临时准备空间不足时保留旧档并报告 I/O 失败。

---

### §13.8.1 增补 · 有界保存和完整快照版本

1. 保存资格由 §13.10 的唯一授权栅栏决定。
2. 每个 Core 维护单调快照版本，覆盖全部影响可持久化内容的变化，包括终端解析状态、已解析偏移、输出代次、尺寸、标题、工作目录、合成解析续态标记和存档身份。
3. `.shellReplaced` 及附着时检测到的等价换代在清空标题或目录时必须推进快照版本，即使没有新的真实输出。
4. 合并操作必须在同一准入临界区验证原操作令牌仍然有效，且新旧请求具有相同的授权生命周期、完整身份、栅栏、槽位版本和快照版本。
5. 不得加入已过期、已删除、已撤权或已被新提交取代的旧操作。
6. 每个 Core 最多两个在途保存批次和一个尚未捕获的待处理批次。周期、显式和最终保存共用同一调度器。
7. 尚未捕获的请求允许在同一有效生命周期内向较新的完整快照合并。不得跨授权栅栏继承等待者。
8. 显式保存及最终保存等待真实提交、失败或明确失效，并在对应状态完成 MainActor 结算后返回。
9. 不得为同一批次的每个调用者分别创建捕获任务、后台提交任务或保存发布回调。
10. 保存结算继续分别维护实际成功提交水位和最新有效尝试水位。较旧成功不得清除较新失败，较旧失败不得覆盖较新成功。
11. 保存期间发生的新变化保持 dirty。无变化不重复周期保存。失败不启动轮询重试。
12. 存档访问被撤销时，取消定时器和待处理请求，完成所有失效等待者的结算。

---

### §13.8.2 增补 · 忘记与删除重试

1. `forget(terminating: false)` 一经接纳，立即撤销原 Core 的保存资格并推进栅栏。
2. `forget(terminating: true)` 仅在本次不可变 `TerminalCloseOutcome` 为 `.confirmedHostExit` 后进入删除状态。拒绝或未确认不得使仍合法的存档资格永久失效。
3. 删除失败保留不可变宿主结局及明确的待删除操作，返回 `.removalFailed(hostExitConfirmed:)`。
4. 待删除操作只能重试原有目标的删除，不得保存、扩大删除范围或绕过归属检查。
5. 每次删除尝试、删除失败及最终完成均推进授权栅栏。重试不得凭旧授权继续执行。
6. 删除失败期间不得签发同一待删除身份的新保存资格。
7. 已被新生命周期或其他归属替换的文件不得由旧删除操作删除。
8. 已确认其他归属或文件不存在时保留不属于本方的文件，同时使本方有权撤销的旧操作失效。
9. 无法确认归属、读取失败或事务无法确认时不得报告 `.forgotten`。
10. 删除失败后重试不得重复结束已确认退出的宿主进程。
11. 被拒绝恢复的 Core 可以结束本地标签，但不得影响其他归属的存档及操作。
12. 仅历史只读状态不证明宿主退出。未知宿主归宿的恢复记录必须经用户明确选择忘记后才能删除。

---

### §13.9.1 增补 · 身份与撤权

1. 存档完整归属为已验证账号、Core UUID、已验证宿主节点及明确托管身份。
2. 托管身份为非空真实 PTY ID 或经过可信解析器确认的 `.inProcess`。缺失、未知和非法身份不得互相替代。
3. 显式恢复目标必须区分未指定、合法指定和非法指定。空值及纯空白目标属于非法指定，禁止按未指定处理。
4. 对恢复、删除和保存使用同一完整身份定义。成功附着、成功恢复及 controller 身份均不得扩大文件归属权限。
5. 同 UUID 文件槽位必须维护已提交归属和版本，禁止不同归属通过普通保存覆盖。同一会话真实 PTY 替换仅通过可信替换事件产生的受控身份迁移完成。
6. 当前账号授权失效后，旧 Core、旧异步任务、旧恢复对象及旧公开操作不得通过重新签发恢复能力。相同账号再次登录必须建立新的授权生命周期。
7. 撤权操作返回前关闭旧生命周期的输入、存档、恢复、展示和启动能力。受控的旧标题、目录、读取结果、反馈、呈现快照及异步回调不得重新出现。
8. 账号级清理失败不恢复授权。未完成清理须隔离并保留可恢复的清理状态。
9. 禁止写盘不自动删除合法旧档。敏感策略与历史只读规则维持现有裁定。

---

### §13.10 统一授权栅栏与提交顺序

**本节是存档、恢复发布、删除、淘汰和 Core 启动的唯一授权规则。**

1. 每个规范化存档目录只有一个授权状态机。账号生命周期、会话绑定、存档归属、操作权限和授权栅栏均由该状态机管理。
2. 每个完整身份具有单调授权栅栏，UUID 物理文件槽位另具单调归属版本。二者共同构成一次操作的不可变资格。
3. 所有异步操作必须在首次接纳时取得不可变操作令牌。令牌绑定签发者、授权生命周期、完整身份、授权栅栏、槽位版本、操作种类、操作顺序及必要的预期文件版本。
4. 操作令牌仅授权指定操作。删除重试、显示权限及恢复权限不提供保存权限。
5. 所有最终生效操作必须在实际生效位置原子复核并消费相应资格。禁止检查后跨锁、跨 actor 或经过异步等待再无条件生效。
6. 保存提交点为目录事务提交标记的原子切换。恢复发布提交点为 MainActor 受保护发布。transport 启动提交点为 attachment 实际进入 `.opening` 并登记启动任务。渲染读取及提交遵循 Q3。
7. 删除、忘记、撤权、身份变化、权限变化、生命周期结束和淘汰均按作用范围推进栅栏。旧令牌永久失效，禁止使用身份豁免恢复旧权限。
8. 普通删除使此前请求失效，保留仍活跃且合法会话发起新保存的能力。忘记永久结束原 Core 的存档生命周期。
9. 账号级撤权覆盖尚无磁盘文件的会话、尚未进入 Store 的请求、正在恢复的 Core 和已经取得的渲染入口。其他账号不受影响。
10. 删除和保存不得通过缺失宿主或 PTY 字段跳过校验。公开 Store 与 Core 经过同一操作签发和提交实现。
11. 已验证的损坏档清理绑定原完整身份和精确文件版本。清理后回退启动必须消费由同一合法状态转换产生的启动资格，不得由旧异步任务重新获取最新权限。
12. 授权序列不可回绕。协调器重建不得重新接纳旧实例签发的令牌。
13. 状态转换和同步提交临界区不得包含 `await`、任意外部回调或无界耗时操作。慢速文件准备、恢复、序列化和资源释放在适当的独立执行域完成。
14. 不允许 Controller、Reader、Store、Core 或渲染层自行维护与本节平行的业务授权真相。

### §14.1 追加解冻清单

| 项目 | Swift 变更 | Go / JSON | 范围 |
|---|---|---|---|
| Q3 渲染撤权 | SwiftTerm guard、帧、Surface、GPU 最终隔离 | 不改 | 只为同步封读和场景失效 |
| 启动授权 | TerminalPTYTransport、AirTTYTerminalAttachment、全部替身 | 不改 | 只为实际启动提交及撤权收敛 |
| 存档授权 | Store 访问凭据、保存和删除入口 | 不改 | 消除公开操作旁路 |
| 目录事务 | SSHMonCore 内部实现 | 不改 | 保留 v2 存档格式 |

以上解冻不包含 Q1、Q2、主动控制申请、P2-09 认证重构或平台生产接入。

## 【补丁结束】

---

# 三、与当前 worktree 的差距及符号清单

## 1. 当前实现应保留的部分

| 文件或模块 | 保留内容 |
|---|---|
| `TerminalCheckpoint.swift` | v2 头部、大端长度、binary plist、UInt64 精度、字段及 UUID 校验 |
| `TerminalCheckpoint.swift` | `resetParserOnRestore`、元数据摘要读取 |
| `TerminalCheckpointStore.swift` | 短写注入、文件权限、备份排除、iOS 文件保护 |
| `TerminalCheckpointCoordinatorRegistry` | 规范化目录、共享实例、注册表锁外初始化 |
| `TerminalCheckpointCatalog.swift` | 已有净增长计算、完整淘汰规划、稳定写入顺序算法 |
| `TerminalSessionParserDriver.swift` | 唯一解析队列、片间捕获、真实偏移、合成段续态 |
| `TerminalSessionEventHandler.swift` | 有序输出屏障、缺口、输出代次与可写代次分离 |
| `TerminalSessionRestoration.swift` | 无跨等待强持有 Core、恢复决策表、合法恢复顺序 |
| `TerminalSessionLifecycle.swift` | `closeInternal()` 的不可变裁定、拒绝语义、真实退出事实 |
| `TerminalSessionInputGate.swift` | 构造期恢复门、historyOnly 本地布局及输入约束 |
| `TerminalSessionCheckpointController.swift` | 保存双水位结算、策略矩阵、定时器基础设施 |
| `TerminalSessionFeedback.swift` | 单一 MainActor 投递、反馈压缩 |
| SwiftTerm | 现有 StateGuard、RenderSource、Surface、SessionGate、layer 隔离 |
| netd fixture | R1–R3、真实子进程、真实宿主、L2 等待证据 |
| 全部已有有效测试 | 保留行为断言，随新契约迁移构造与故障注入 |

返工 1 已闭合的 B2、B3、B5、B6、B9，以及收尾 1 已闭合的 P1-1、P1-3、P1-4，都必须设为不可退化项。

## 2. 必须删除或重写的符号

以下行号按当前 worktree。

### A. 授权类型与协调器

| 当前符号 | 处理 |
|---|---|
| `TerminalCheckpointAccountBinding` | 删除，替换为统一生命周期绑定 |
| `TerminalCheckpointSaveTicket` | 删除，替换为统一操作令牌 |
| `TerminalCheckpointRestoreToken` | 删除，替换为统一操作令牌 |
| `TerminalCheckpointControllerSnapshot` | 删除其授权裁定职责，可保留派生状态值 |
| `OwnedSessionKey` | 重写，纳入真实 PTY 托管身份 |
| `ControllerSlot` | 重写为 Authority 的绑定记录 |
| `ControllerSlot.epoch` | 删除独立授权代次 |
| `globalSessionInvalidationGen` | 删除独立判断路径 |
| `ownedSessionInvalidationGen` | 同上 |
| `accountInvalidationGen` | 同上 |
| `activeRemovalOwnerID` | 完全删除 |
| `bindAccount` | 重写为可信生命周期绑定 |
| `isAccountBindingValid` | 删除分散的独立资格判断 |
| `issueSaveTicket` | 删除 |
| `issueBoundSaveTicket` | 删除 |
| `isTicketValidLocked` | 删除 |
| `isControllerEligibleLocked` | 删除 |
| `captureRestoreToken` 两个重载 | 删除 |
| `isRestoreTokenValid` | 删除 |
| `updateControllerAttachment` | 重写为 Authority 身份状态转换 |
| `invalidateController` | 重写为统一生命周期撤销 |

允许在 Authority 内部使用高效账号索引和槽位索引，但不能重新建立三套可独立跳过的授权判定。

### B. 删除与目录事务

| 当前符号 | 处理 |
|---|---|
| `removeOwned` | 重写 |
| `removeOwnedCheckingFailure` | 重写为令牌化删除 |
| `removeCheckingFailure` | 迁移至统一删除结果 |
| `enforceRequiredPTY` | 删除 |
| `isCurrentOrRetry` | 删除 |
| `removeIfMatching` | 重写为精确文件版本清理 |
| `removeIncompatibleVersionIfStillIncompatible` | 纳入受协调的维护事务 |
| `TargetBackup` | 替换为持久化事务记录 |
| `VictimBackup` | 同上 |
| `rollbackEvictionFailureLocked` | 删除 |
| `cleanupOrphanStagingFiles` | 重写为事务恢复后清理 |
| `isOwnedCommitBackupFilename` | 不得继续作为删除依据 |
| `isOwnedEvictBackupFilename` | 同上 |
| `finalizeCommit` | 重写为事务提交 |
| `reconcileCapacity` | 重写为同一目录事务 |
| `readCheckpointLocked` | 只读取已提交版本 |
| `performCommit(...isStillEligible:)` | 删除额外资格闭包 |
| `isStillEligible: { true }` | 完全删除 |

`TerminalCheckpointRemoval.swift` 当前第 35–39、54–68 行，以及 `TerminalCheckpointCatalog.swift` 第 20–34、199–223、329–379 行，是不能继续打补丁的核心区域。

### C. Core、恢复与启动

| 当前符号 | 处理 |
|---|---|
| `hasAuthorizedSession` | 完全删除 |
| `restoreRejected` | 不得参与授权裁定，可改为明确恢复结果 |
| `explicitRequiredPTY` 空字符串折叠 | 删除 |
| `removeOwnedCheckpointIfAuthorized()` | 重写为统一删除操作 |
| `validateCheckpointOwnership` | 重写为唯一身份解析与签发 |
| `startAuthorizationToken` | 替换为启动 permit |
| `authorizeStart` | 删除 Reader 闭包 |
| `onStartRevoked` | 改为处理实际启动结果 |
| `pendingRestorePublishToken` | 替换为统一发布资格 |
| `applyParserSnapshot` | 覆盖全部授权内容发布 |
| `launchUniqueTransport` | 重写为传递启动令牌 |
| `AirTTYTerminalAttachment.start` | 实际 actor 内原子消费 |
| `FakeTerminalPTYTransport.start` | 同一提交点及确定性测试挂钩 |

`hasStarted`、`hasLaunchedTransport`、`isDetaching` 等可以继续表示生命周期事实。不得用它们推导文件删除资格。

### D. 保存调度

| 当前符号 | 处理 |
|---|---|
| `InFlightExplicitSave` | 删除 |
| `inFlightExplicitSave` | 删除 |
| `ExplicitCaptureBox` | 替换为共享有界批次 |
| `ExplicitSaveSettlementBox` | 替换为共享批次结算 |
| `ExplicitCaptureResult.joined` | 删除当前判断路径 |
| `pendingPeriodicTicket` | 纳入统一批次 |
| `periodicSaveInFlight` | 纳入统一批次 |
| `periodicSaveDeferred` | 纳入统一待处理请求 |
| `dirtySequence` | 替换为完整 `snapshotRevision` |
| `captureForExplicitSave` | 重写 |
| `enqueueExplicitSave` | 重写 |
| `effectiveTicket` / `rebound` | 删除重新签发路径 |
| `markCapturedClean` | 重写为按捕获版本清理 |
| `TerminalFrameDelivery.Frame.completions` | 保留通用屏障用途，移除逐保存请求无限追加 |

### E. SwiftTerm

以下已有类型直接扩展，不重造：

```text
Concurrency/TerminalStateGuard.swift
Concurrency/TerminalRenderSource.swift
Apple/Rendering/Scheduling/TerminalRenderSurface.swift
Apple/Rendering/Scheduling/TerminalRenderSurfaceTypes.swift
Apple/Rendering/Scheduling/TerminalRenderSurfaceMailbox.swift
Apple/Rendering/Scheduling/TerminalSessionIsolation.swift
Apple/Rendering/Scheduling/TerminalSurfaceSubmitter.swift
Apple/Rendering/Metal/TerminalMetalRenderer.swift
Apple/Rendering/Metal/TerminalMetalOffscreenCapture.swift
```

必要时按职责增加单独的渲染访问状态文件及测试文件。

禁止增加第二套渲染器、第二个 guard 或依赖 SSHMonCore 的 SwiftTerm 类型。

---

# 四、可直接派发的实施卡全文

以下建议保存为主工作区：

`docs/refactor/dispatch/P2-02b1b-ii-fence-agy.md`

前提是 Claude 先批准并冻结上面的 P2-00 增补，更新 ACTIVE 中本卡文件归属。

---

# P2-02b-1b-ii-F · 存档事务、统一授权栅栏与渲染撤权

你是 AirTTY 重构执行代理 agy，负责 P2-02b-1b-ii 的重新设计实施。

在指定 worktree：

```text
/Users/y/data/ios/sshmon-wt/p2-02b1b-ii
```

基于该目录当前收尾 1 之后的全部现有实现继续。

不得重新从旧基线开始，不得丢弃已有未提交实现和有效测试。

## 0. 卡片性质

这是 P2-00 契约修订后重新派发的独立实施卡。

原 ii 卡三轮审查已确认正常存档、冷恢复以及真实 netd 主链路成立。

本卡统一重做：

1. 存档操作资格和生命周期授权。
2. 删除、忘记、撤权和删除失败重试。
3. 目录事务与中断恢复。
4. 恢复发布及实际 transport 启动。
5. SwiftTerm Q3 渲染撤权。
6. 显式、周期、最终保存的有界调度。

禁止继续增加局部资格豁免或独立修复分支。

## 1. 唯一规格及输入

先读取：

```text
GEMINI.md
docs/refactor/PLAN.md
docs/refactor/TASKS.md
docs/refactor/cards/ACTIVE.md
```

主工作区绝对路径：

```text
/Users/y/data/ios/sshmon/docs/refactor/
```

以主工作区以下最新文件为准：

```text
cards/P2-00-interface.md
dispatch/P2-02b1b-ii-agy.md
dispatch/P2-02b1b-ii-review-codex.last.md
dispatch/P2-02b1b-ii-r1review-codex.last.md
dispatch/P2-02b1b-ii-c1review-codex.last.md
```

P2-00 必读：

```text
§1 全部
§2 全部及启动授权增补
§3、§3.1、§4
§5.1、§5.2.1 及 Q3
§6 全部
§8.1
§13.8、§13.9、§13.10
§14 最新解冻清单
```

当前 worktree：

```text
docs/refactor/cards/P2-02.progress.md
docs/refactor/cards/P2-02.result.md
```

原卡行为要求继续有效，发生冲突时以最新 P2-00 和本卡为准。

## 2. 执行约束

- 主代理及全部子 agent 使用本次派发指定的同一模型和推理档位。禁止切换模型。
- 最多三个子 agent，不使用 monitor。
- 不 commit、不 push、不建分支。
- 不读取 `.git` 文件、目录或内部元数据，不自行执行 Git 查询或修改命令。
- 主工作区只读。
- 不修改系统网络配置。
- 不上传代码、日志、证据、截图或存档。
- 不新增第三方依赖。
- Swift 6 严格并发。
- 单个 Swift 文件不超过 500 行，按职责拆分。
- 不使用固定 sleep、概率循环、重复运行碰运气证明正确性。
- 不使用 `try?` 或空 catch 吞掉影响结局的失败。
- 不降低测试断言，不删除有效行为测试，不关闭现有验收步骤。
- 遇锁屏或系统弹窗只记录，不等待。
- 规格缺口记录「质询」，仅停止受影响部分，继续其他独立工作。
- 检查 ACTIVE 文件占用。与 P2-09、Q1/Q2、2b-2 或其他任务冲突时不得覆盖。

全量验收必须使用原有 `./scripts/test-all.sh`，不得修改、替换或绕过其源码一致性检查。该脚本内部调用 Git 的限制见本卡 §11。

## 3. 文件归属与并行

主代理先写共享内部类型和状态转换约定，写入 progress，再启动三个子 agent。

### 主代理

独占：

```text
Packages/SSHMonKit/Sources/SSHMonCore/Terminal/
    TerminalCheckpointTypes.swift
    TerminalSessionCore.swift
    TerminalSessionLifecycle.swift
    TerminalSessionRestoration.swift
    TerminalSessionStreamReader.swift
    TerminalSessionTextAndSearch.swift
    TerminalPTYTransport.swift
    新增统一 Authority、Permit 和生命周期状态机文件

Packages/SSHMonKit/Sources/SSHMonCore/Connection/
    AirTTYTerminalAttachment.swift
    仅必要的启动撤权及终止接线文件

Packages/SSHMonKit/Sources/SSHMonCore/Testing/
    FakeTerminalPTYTransport.swift

Packages/SSHMonKit/Benchmarks/TerminalSessionBench/main.swift
Packages/SSHMonKit/Package.swift
Packages/SSHMonKit/Tests/Fixtures/TerminalCheckpointClient/**

Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/
    TerminalCheckpointNetdFixture.swift
    TerminalCheckpointNetdIntegrationTests.swift
    所有 transport 替身定义文件
    新增启动、撤权和跨模块集成测试

docs/refactor/cards/P2-02.progress.md
docs/refactor/cards/P2-02.result.md
docs/refactor/phase-2-evidence/p2-02b1b-ii-fence-*
```

主代理负责共享授权状态机、transport 实际启动、跨模块状态发布、合并、全部验收、真实进程故障注入及证据准确性。

### 子代理 A：目录事务与存档 Store

独占：

```text
TerminalCheckpoint.swift
TerminalCheckpointStore.swift
TerminalCheckpointCoordinator.swift
TerminalCheckpointCatalog.swift
TerminalCheckpointRemoval.swift
新增目录事务、恢复、文件系统抽象文件

TerminalCheckpointStoreTests.swift
TerminalCheckpointStoreConcurrencyTests.swift
TerminalCheckpointReworkGroupATests.swift
TerminalCheckpointClosureGroupATests.swift
TerminalCheckpointClosureGroupCTests.swift
新增目录事务及身份删除测试文件
```

负责完整身份校验的目录接线、公开操作迁移、精确删除、事务、恢复、读取隔离、容量和初始化。

只调用主代理定义的授权状态机，不增加独立业务资格表。

### 子代理 B：快照版本、保存调度和结算

独占：

```text
TerminalSessionCheckpointController.swift
TerminalSessionCheckpointScheduler.swift
TerminalSessionParserDriver.swift
TerminalSessionEventHandler.swift
TerminalSessionFeedback.swift
TerminalSessionInputGate.swift
必要的 TerminalSessionTransportWriter.swift
新增有界保存调度文件

TerminalCheckpointPolicyAndSchedulingTests.swift
TerminalCheckpointDriverTests.swift
TerminalCheckpointLifecycleTests.swift
TerminalCheckpointReworkGroupBTests.swift
TerminalCheckpointReworkGroupCTests.swift
TerminalCheckpointClosureGroupBTests.swift
新增保存、有界压力及解析状态测试
```

负责完整快照变化、周期时机、显式保存、最终保存、逆序结算、原资格失效和构造期挂钩。

不得修改主代理或子代理 A 的文件。

### 子代理 C：SwiftTerm Q3

独占：

```text
Packages/SwiftTerm/Sources/SwiftTerm/Concurrency/
    TerminalStateGuard.swift
    TerminalRenderSource.swift
    新增渲染访问状态文件

Packages/SwiftTerm/Sources/SwiftTerm/Apple/Rendering/
    Scheduling/TerminalRenderSurface.swift
    Scheduling/TerminalRenderSurfaceTypes.swift
    Scheduling/TerminalRenderSurfaceMailbox.swift
    Scheduling/TerminalSessionIsolation.swift
    Scheduling/TerminalSurfaceSubmitter.swift
    Metal/TerminalMetalRenderer.swift
    Metal/TerminalMetalOffscreenCapture.swift
    Q3 必要契约和状态文件

Packages/SwiftTerm/Tests/SwiftTermTests/
    对应渲染撤权、场景隔离和 GPU 测试
```

不得修改 Kitty 按键、Q2 选区工作、其他 P2-04 性能调度或平台页面。

### 归属补充

未明确列出的现有测试调用点，由主代理在启动前逐文件分配并登记。

任何文件同时只能有一个编辑者。

每名子 agent 返回实际修改文件、删除符号、RED/GREEN 对照和未完成项。

## 4. 状态机与事务审查前置

编码前在 progress 写明：

1. 完整身份键及非法身份处理。
2. UUID 槽位冲突和真实 PTY 替换规则。
3. 所有状态转换、fence 推进和操作权限表。
4. 保存、删除、发布、启动和渲染的实际提交点。
5. 目录事务文件布局和每个中断点的恢复方向。
6. 锁顺序、actor 边界和禁止跨锁等待的规则。
7. 在途保存、待处理批次和内存上界。
8. 各文件唯一归属。

必须严格落实已冻结的 P2-00 §13.10。不得由执行代理自行调整授权和失败语义。

## 5. 实现要求

### 5.1 统一授权

建立每个规范化目录唯一的授权状态机。

所有保存、公开存档写入、单项删除、显式忘记、账号撤销、损坏档清理、淘汰、恢复发布和 transport 启动均消费同一机制签发的不可变授权。

不允许根据存档中的账号、宿主字符串自行建立新授权。

不允许旧任务重新签发最新令牌。

同 UUID 不同归属进行完整槽位校验。

### 5.2 删除和撤权

遵循 P2-00 §13.8.2、§13.9、§13.10。

删除失败使用精确操作记录。每次尝试、失败和完成推进栅栏。

不允许基于 Core ID 的授权豁免。

彻底区分未指定 PTY、非法显式 PTY、受验证的 inProcess 和真实托管 PTY。

账号退出时同步封闭全部旧生命周期，包括没有磁盘存档的会话。

保留宿主真实退出结局以及拒绝后的合法保存能力。

### 5.3 目录事务

采用完整意图记录、全部旧档备份、prepared / committed 原子标记和幂等恢复。

`load`、`all`、容量、所有归属判断、初始化、跨 Store 及跨进程接管必须使用同一已提交目录视图。

恢复失败禁止删除唯一旧档、禁止登记失败的新档、禁止跳过恢复。

启动恢复先于普通扫描、容量收敛和孤儿清理。

### 5.4 渲染及发布撤权

落实 SwiftTerm Q3 全部条款。

Core 冷恢复在授权发布之前暂停渲染。

撤权同步关闭所有既有渲染入口，不依赖 parser 清屏。

发布快照、反馈、文本读取、选择、搜索、呈现快照、截图及实际 GPU 提交均遵循授权失效。

### 5.5 实际启动

迁移 `TerminalPTYTransport`、生产 attachment 和全部测试、基准替身。

启动 permit 在 attachment actor 的实际 `.opening` 提交位置消费。

四条恢复分支和普通新建均通过唯一启动路径。

撤权后的打开任务、迟到 handle 和重连任务必须收敛。

保持 2b-1a 有序事件、Q40、L1/L2/L3 背压及唯一重连实现。

### 5.6 保存调度

每 Core 最多两个在途保存批次和一个待处理批次。

保存合并同时验证完整快照版本、原操作当前有效性、生命周期、身份、fence、槽位及顺序。

必须处理直接 `.shellReplaced`、恢复首次附着发现换代、同 PTY 重附着发现换代。

保持：

- 静默 2 秒。
- 持续输出 30 秒。
- 唯一解析队列片间捕获。
- 完整状态结算后返回。
- 排空后的最终保存。
- 实际成功与最新尝试双水位。
- 合成输出不推进真实偏移。
- 仅真实输出决定已解析 `shellGeneration`。

## 6. 必须删除的生产符号与路径

以下旧实现全部移除，不保留兼容开关。

```text
TerminalCheckpointAccountBinding
TerminalCheckpointSaveTicket
TerminalCheckpointRestoreToken
globalSessionInvalidationGen
ownedSessionInvalidationGen
accountInvalidationGen
activeRemovalOwnerID
hasAuthorizedSession
enforceRequiredPTY
isCurrentOrRetry
issueSaveTicket
issueBoundSaveTicket
isTicketValidLocked
isControllerEligibleLocked
captureRestoreToken
isRestoreTokenValid
authorizeStart
InFlightExplicitSave
ExplicitCaptureBox
ExplicitSaveSettlementBox
rollbackEvictionFailureLocked
```

同时移除：

- 可选宿主字段导致的资格跳过。
- Controller 独立业务授权 epoch。
- `isStillEligible: { true }`。
- 显式保存等待后重新签发票据。
- 通过文件名无条件删除备份。
- 恢复失败后基于可变布尔值决定删除。
- 逐显式请求创建独立 `Task.detached`。
- Reader 作为最终启动授权点。
- 仅异步 parser 清屏承担撤权。
- 旧无凭据 Store 写入、删除入口。

使用限定生产目录的 `rg` 核对残留。结果文件列出实际查询命令及输出。

## 7. RED-first 确定性测试

必须在修改对应生产行为前，针对当前收尾 1 补丁执行新增测试并保留原始日志。

对于新增接口尚不存在的测试，先通过现有公开行为、可控替身、故障注入或仅供测试的屏障复现缺陷。单纯编译错误不得作为行为 RED。

已闭合行为本来就通过的，标为基线回归，不得伪称 RED。

使用以下编号建立完整矩阵。

### A. 归属、删除与栅栏

| 编号 | 操作及断言 |
|---|---|
| A01 | 磁盘 PTY-A，显式空 PTY，未 start 即 forget，A 字节及有效资格不变 |
| A02 | 纯空白 PTY 同上 |
| A03 | `restoring:nil`，附着 PTY-B，尚未保存即 forget，不删 A |
| A04 | PTY-B 普通保存不得覆盖已有 PTY-A |
| A05 | 实际 `replacedSession:true` 可以完成受控迁移，旧保存迟到无效 |
| A06 | 同 UUID、不同账号，A 在途保存，B 占用磁盘，A forget 不影响 B，A 不得复活 |
| A07 | 同 UUID、同账号、不同宿主执行相同交错 |
| A08 | 同 UUID、同归属 remove 后重建，旧 Core 不得误删 |
| A09 | 首次 forget 删除 EACCES，期间公开保存，重试成功后不得复活 |
| A10 | 连续两次删除失败，第三次成功，每次旧令牌失效 |
| A11 | 删除失败后原文件被替换，旧重试不得删除新版本 |
| A12 | 文件不存在但有在途公开保存，forget 后不得生成文件 |
| A13 | 无法读取归属返回 removalFailed，恢复权限后精确重试 |
| A14 | 错误账号、错误宿主、无上下文、guest、错误恢复目标关闭均不影响合法归属 |
| A15 | 同账号退出后重新登录，旧 Core、旧公开保存及旧读取对象永久失效 |
| A16 | owner → guest → owner，第一次 owner 的旧保存仍失效 |
| A17 | 实际 PTY 替换与最终提交并发，两个串行顺序均验证磁盘 |
| A18 | Core 释放与最终提交并发，迟到操作不得写入 |
| A19 | 首次 dirty 后尚未取得快照时 removeAll，无新输出仍不得复活 |
| A20 | 显式、周期、最终保存分别停在排队、捕获、staging 和最终提交前撤权 |
| A21 | 删除重试不重复发送 close，保留自然退出及非零退出码的真实结局 |
| A22 | close 拒绝后保持附着与合法保存，未知结局不删除 |
| A23 | 同目录路径别名共享授权及槽位版本 |
| A24 | Authority 重建、序列边界及旧 permit 重放均被拒绝 |
| A25 | removeAll 清理失败后仍封闭旧账号，重新登录不能展示待清理旧档 |

### B. 恢复、发布和实际启动

以下四条恢复路径必须分别运行关键交错：

```text
正常托管档
托管损坏内层 → restore(0)
非托管损坏内层 → 合法 opening
无存档显式 restore
```

| 编号 | 操作及断言 |
|---|---|
| B01 | 恢复解析完成、MainActor 应用前撤权，旧标题、目录、偏移和 restored 不发布 |
| B02 | 损坏档异步清理期间撤权，不执行回退启动 |
| B03 | 损坏档被另一个合法保存替换，清理不得删除新档 |
| B04 | Reader 排队后、进入启动前撤权，零启动 |
| B05 | Reader 已完成旧检查，attachment actor 尚未提交 opening 时撤权，零 opening、零 openPTY |
| B06 | attachment actor 已进入但停在最终消费 permit 之前，撤权后拒绝启动 |
| B07 | opening 先提交，撤权后取消打开任务，迟到 handle 不安装、资源释放 |
| B08 | 撤权后旧重连尝试、重建尝试及迟到 attached 不恢复资格 |
| B09 | 普通合法 `.new` 仍能启动，未验证存档不能向其注入恢复参数 |
| B10 | 构造与账号撤销并发，不丢失撤权，覆盖挂钩安装前后 |
| B11 | 恢复解析阻塞时释放最后一个 Core 引用，不迟到启动 |
| B12 | 构造后尚未 start 时 send、paste、远端 resize 被正确阻止 |
| B13 | historyOnly 允许本地交互，禁止连接、远端 resize、输入及自动应答 |
| B14 | 旧普通快照、搜索、选择、文本读取和反馈在撤权后到达，不重新发布内容 |
| B15 | 撤权与实际发布分别先发生，证明两种结果符合串行顺序 |
| B16 | 多次 start、取消、detach、forget 和 Core 释放只产生一次最终结算 |

B05、B06 必须提供 actor 内部的确定性屏障。不得复用位于 Reader 授权检查之前的旧测试作为证明。

### C. SwiftTerm Q3

| 编号 | 操作及断言 |
|---|---|
| C01 | 恢复已经安装，parser 停在 `beforePublishRestore`，removeAll 返回后旧 renderSource 立即无内容 |
| C02 | 同一 guard 的两个既有 source、一个撤权后新建 source 全部封读 |
| C03 | 复用包含敏感内容的 frame，撤权后清空并返回 true |
| C04 | 多个不同旧 frame 分别清空，禁止仅第一次全局读帧有效 |
| C05 | 读帧已进入 viewport lock 时撤权，验证串行顺序 |
| C06 | viewport lock 已释放、行物化未完成时撤权，禁止旧结果重新交付 |
| C07 | DEC 2026 活跃、无脏行及持有旧画面时仍强制失效 |
| C08 | guard 正在 readContent、序列化或 staged resize 时撤权，无解析重叠崩溃 |
| C09 | Surface 已持有 latestScene、prePrepareCache 和保留场景，撤权后不得重用 |
| C10 | 已呈现快照、离屏截图及迟到截图回调不泄漏旧内容 |
| C11 | GPU 编码后提交前撤权，旧命令不得提交 |
| C12 | GPU 提交后撤权，旧 layer 被隔离，旧完成及 presented 回调不得恢复旧内容 |
| C13 | 隐藏、后台、零尺寸、GPU 满载、设备重建后不复活旧画面 |
| C14 | 撤权重复调用幂等；旧 guard 不得重新授权，新授权新 Core 可正常显示 |
| C15 | 普通断线、正常回放和 shell 换代不误触发撤权空帧 |
| C16 | 首次恢复授权发布前不得从已取得渲染入口读取待发布画面 |

### D. 目录事务

所有覆盖项都使用真实目录和真实有效 v2 文件，比较实际文件集合、逐文件字节摘要、读取结果及容量。

| 编号 | 操作及断言 |
|---|---|
| D01 | staging 短写、空间不足、文件同步失败，旧集合完整 |
| D02 | 创建第一个及中间备份失败，正式路径不变 |
| D03 | intent 写入失败、prepared 建立失败，正式路径不变 |
| D04 | 目标 rename 失败，目标及所有 victim 完整 |
| D05 | 第二个 victim 删除失败，第一个 victim 恢复 |
| D06 | 第三个 victim 删除失败，前两个全部恢复 |
| D07 | victim 回滚 rename 自身失败，唯一备份保留，重建可恢复 |
| D08 | 原目标回滚失败，新档不得被 load、all 或账本暴露 |
| D09 | 目标原先不存在，删除新目标失败，未经提交的新档不可见 |
| D10 | 替换后、淘汰中、回滚中并发 load/all，只允许完整已提交集合 |
| D11 | 提交标记切换失败，恢复全部旧档 |
| D12 | 提交标记切换后清理失败，保留完整新集合，重建继续清理 |
| D13 | 事务恢复过程中再次中断，第二次恢复结果相同 |
| D14 | 缺失必要备份、损坏 intent、错误摘要，隔离不误删 |
| D15 | 不可判定的旧版备份不得仅凭文件名删除 |
| D16 | 正在使用的 staging、无关隐藏文件和 other.tmp 保留 |
| D17 | 同目录两个 Store 并发首次创建，恢复完成前不能执行容量提交 |
| D18 | 路径别名、跨进程接管和活动事务排他 |
| D19 | 淘汰计划生成后新登记 displayed，最终提交不得淘汰受保护项 |
| D20 | 淘汰与目标或 victim 的撤权、删除及写入并发，验证全部令牌 |
| D21 | 无完整可行淘汰方案，所有既有档案逐字节不变 |
| D22 | 净增长、最旧成功写入次序、同时间稳定次序、读取不刷新 |
| D23 | 重新打开时已有超限集合，事务性收敛，失败可恢复 |
| D24 | 目标、事务文件及备份权限，备份排除和 iOS 文件保护 |
| D25 | 删除、账号清理及损坏档清理在事务准备后撤权，不得扩大目标 |
| D26 | 提交结果不明确时，不允许同时发布新档和报告确定失败 |

### E. 保存合并与结算

| 编号 | 操作及断言 |
|---|---|
| E01 | 显式保存 A 停在 beforeCommit，remove，无新输出保存 B，A stale、B committed |
| E02 | 同 E01，B 为最终 detach 保存 |
| E03 | 显式 A 在途，直接 shellReplaced，无新输出保存 B，标题与目录清空 |
| E04 | 首次恢复附着发现换代和同 PTY 重附着发现换代分别覆盖 E03 |
| E05 | resize、streamGap、synthetic、中间解析续态、标题和目录单独变化均不能错误合并 |
| E06 | 同一快照的多个并发请求只提交一次，所有调用者等待同一次结算 |
| E07 | 首个合并批次在准入期间失效，新合法请求不得加入 |
| E08 | 在途保存与待处理批次跨注销、删除及 PTY 替换均明确失效 |
| E09 | 持续输出和大量并发显式保存，慢磁盘下最多两个在途批次、一个待处理批次 |
| E10 | MainActor 暂停时，不产生逐请求无限完成回调 |
| E11 | 旧成功晚于新编码失败，lastSavedAt 更新、保留新失败 |
| E12 | 旧真实 rename 失败已发生但结算被阻塞，新成功先结算，旧失败不得覆盖 |
| E13 | 提交成功后降权再结算，保持实际磁盘时间，不恢复旧资格 |
| E14 | 捕获后新输出保持 dirty，待处理最新快照最终落盘 |
| E15 | 静默 2 秒、持续 30 秒、同时截止一次保存、无变化不重复 |
| E16 | 周期、显式及最终保存同时发生，不重复、不遗漏最终排空结果 |
| E17 | 中途半截 synthetic CSI 保存再恢复，后续真实字符、偏移及代次正确 |
| E18 | 快照序列化失败、容量失败及 I/O 失败后所有等待者均完成 |
| E19 | 等待者取消、Core 释放、重复 detach 和永久撤权无等待泄漏 |
| E20 | 较早快照迟到 Store 不覆盖较晚已成功提交的快照 |

E12 必须阻塞已经产生的 I/O 失败结算，不能用提交前被判定 `.stale` 冒充旧失败。

E09 必须记录实际峰值，包括捕获任务数量、在途快照数量、后台提交任务数量、待处理批次数量以及保存相关 MainActor 完成数量。

### F. 证据与故障注入

| 编号 | 要求 |
|---|---|
| F01 | 独立客户端 stderr 读取错误直接使测试失败 |
| F02 | stderr 归档失败直接使测试失败 |
| F03 | 若结果声称原子归档，代码实际使用原子写入 |
| F04 | R3 记录 Core 实际解析前后游标，禁止只复制记录器的 lastKnownOffset |
| F05 | 确认 observer 已实际暂停，记录 L2 容量等待 |
| F06 | 编号记录检查严格顺序、恰好一次及完整性 |
| F07 | 原 71/84 项及收尾 1 回归矩阵重新映射到真实测试方法 |
| F08 | iOS 文件保护运行时验证与编译验证分开记录 |

## 8. 真实进程验收

保留并重跑：

### R1 连续两次冷恢复

必须证明：

- 同一真实 netd。
- 同一 PTY ID。
- 同一宿主 PID。
- 两次独立磁盘重载与非空回放。
- 已解析偏移准确。
- 编号严格有序且恰好一次。
- shell 数量保持一个。

### R2 离线回放缺口

必须证明：

- 请求偏移落后于真实缓冲起点。
- 只出现应有的有序 gap。
- 清理半截解析状态。
- 新存档采用真实恢复偏移。
- 第二次续接不重复产生已经处理的缺口。

### R3 在线溢出、synthetic 与 SIGKILL

保留独立 observer 子进程。

必须记录：

- 已实际暂停。
- L2 容量等待。
- 宿主真实缓冲溢出。
- `streamGap` 及合成段。
- 实际解析器处理 synthetic 前后的偏移和输出代次。
- 存档真实提交。
- 独立进程被 SIGKILL。
- 同一宿主存活。
- 新客户端磁盘重载和后续正确续接。
- 子进程 stderr 及 TSan 检查。

不得通过第二个 transport 消费者记录事件。

### R4 新增：目录事务真实中断恢复

使用同源真实 netd、独立测试客户端、真实有效存档和真实目录。

测试客户端通过只在测试构建启用的故障屏障，通知父进程当前发生的真实文件系统阶段。

父进程收到明确通知后发送 SIGKILL，确认客户端实际因信号退出。保留 netd 和宿主进程。

至少覆盖下列中断位置：

| 子场景 | SIGKILL 位置 | 重启结果 |
|---|---|---|
| R4.1 | staging 已写，prepared 前 | 完整旧集合 |
| R4.2 | prepared 已同步，替换前 | 完整旧集合 |
| R4.3 | 目标已替换，尚未淘汰 | 完整旧集合 |
| R4.4 | 第一项 victim 已移除 | 完整旧集合 |
| R4.5 | 全部 victim 已移除，提交标记前 | 完整旧集合 |
| R4.6 | 提交标记完成，清理前 | 完整新集合 |
| R4.7 | 已提交，清理部分备份 | 完整新集合 |
| R4.8 | 回滚已开始，仅恢复部分 victim | 完整旧集合 |
| R4.9 | 启动恢复进行到一半再次 SIGKILL | 再次启动后完整旧集合 |
| R4.10 | 原目标已存在且回滚前发生恢复失败 | 唯一备份保留，恢复后原目标字节一致 |

覆盖目标原先存在和不存在两种情形，至少两项 victim。

每个场景保存：

```text
事务 ID 和阶段
新旧档案测试标识
文件长度及脱敏摘要
SIGKILL 退出证明
重启后已提交集合
load/all 实际结果
容量
恢复前后目录清单
再次初始化结果
PTY ID 和宿主 PID
恢复后的真实输出连续性
子进程 stderr
```

不得使用两字节假备份、正常保存后缩容、正常 detach 或进程内重新初始化代替独立进程真实中断。

### R5 新增：真实启动撤权

真实 attachment 在 actor 内启动提交前暂停。

完成账号撤销后放行，证明：

- 没有发起新的 PTY 打开。
- 不新增托管 shell。
- 不安装旧 handle。
- 旧 renderSource 不返回旧画面。
- 不发布旧标题、目录或恢复状态。

另跑打开先提交、撤权后到达 handle 的对照场景，证明资源收敛。

## 9. 构建与测试命令

在指定 worktree 根目录执行。

### 9.1 SSHMonKit 全量

```sh
swift test --disable-sandbox \
  --package-path Packages/SSHMonKit \
  --scratch-path .build/p2-02b1b-ii-fence-spm
```

### 9.2 SwiftTerm 全量

```sh
swift test --disable-sandbox \
  --package-path Packages/SwiftTerm \
  --scratch-path .build/p2-02b1b-ii-fence-swiftterm
```

### 9.3 SSHMonKit 定向 TSan

```sh
swift test --disable-sandbox \
  --package-path Packages/SSHMonKit \
  --scratch-path .build/p2-02b1b-ii-fence-tsan \
  --sanitize thread \
  --filter 'TerminalCheckpoint|TerminalColdRestore|TerminalSession|AirTTYTerminalAttachment'
```

### 9.4 SwiftTerm 定向 TSan

```sh
swift test --disable-sandbox \
  --package-path Packages/SwiftTerm \
  --scratch-path .build/p2-02b1b-ii-fence-swiftterm-tsan \
  --sanitize thread \
  --filter 'TerminalStateGuard|TerminalRender|TerminalSurface|TerminalSessionIsolation|TerminalMetal|TerminalCheckpoint'
```

按实际新增类名扩展过滤器。

不得以匹配零项、跳过新增测试或只检查父进程日志作为通过。

全部关键撤权、授权、初始化和读帧交错必须进入 TSan，零竞态告警。

### 9.5 真实 netd

```sh
bash scripts/build-netd-fixture.sh \
  "$PWD/.build/p2-02b1b-ii-netd-fixture"
```

```sh
swift test --disable-sandbox \
  --package-path Packages/SSHMonKit \
  --scratch-path .build/p2-02b1b-ii-fence-spm \
  --filter 'TerminalCheckpointNetdIntegrationTests|TerminalCheckpointTransactionCrashTests|TerminalCheckpointStartRevocationTests'
```

实际新增类名不同时调整过滤器并记录。

R1–R5 必须使用本次源码构建的夹具。不得复用无法验证来源的历史二进制。

记录夹具及独立客户端 SHA-256、构建命令、退出状态和全部 stderr。

确认 TSan 运行中的独立客户端实际由启用对应检查的配置构建。

### 9.6 Release Bench

```sh
swift build --disable-sandbox \
  --package-path Packages/SSHMonKit \
  --scratch-path .build/p2-02b1b-ii-fence-release \
  -c release \
  --product TerminalSessionBench
```

只验证现有基准调用方和新契约的 Release 编译，不改变指标或基准方法。

### 9.7 未接线检查

```sh
./scripts/check-unwired-hooks.sh
```

### 9.8 全量 direct 验收

```sh
./scripts/test-all.sh
```

禁止设置：

```text
TEST_RUNNER_AIRTTY_NETD_KILL_FIXTURE_DIR
AIRTTY_NETD_KILL_FIXTURE_DIR
```

必须取得独立运行的 direct `PASS`。

引用：

```text
.build/test-all/<时间戳>/summary.txt
```

记录全部步骤、必跑真实用例、起止源码快照一致性及失败摘要。

`PARTIAL`、`NOT-ACCEPTANCE`、历史 PASS、只跑分包均不算通过。

## 10. 证据与结果

证据前缀统一：

```text
docs/refactor/phase-2-evidence/p2-02b1b-ii-fence-
```

至少包含：

```text
baseline-source-sha256.txt
red-authority.log
red-restore.log
red-render.log
red-transaction.log
red-scheduler.log
red-evidence.log
green-targeted.log
matrix.md
sshmonkit.log
swiftterm.log
tsan-core.log
tsan-swiftterm.log
netd.log
netd-r3-child-stderr.log
netd-r4-*.log
netd-r5-*.log
release.log
unwired.log
direct-summary.txt
symbols.txt
```

基线和完工源码摘要使用明确限定的源码路径计算，不读取 `.git`。

每个新增行为矩阵必须列出：

```text
编号
原审查项
测试方法
确定性屏障位置
修复前失败断言与日志行号
修复后结果及日志行号
TSan 覆盖
当前实现文件
```

已闭合项目注明基线已通过。新增接口测试、真实进程测试和无法生成行为 RED 的场景如实说明。

不得将编译失败、跳过、未执行或仅测试记录器推导的数据描述为已取得行为证据。

结果追加到：

```text
docs/refactor/cards/P2-02.result.md
```

新增章节：

```text
2b-1b-ii-F · 存档事务与统一授权栅栏
```

包括：

1. 实际修改及每名子 agent 文件清单。
2. 最终状态机、授权令牌和提交点。
3. 目录事务恢复表。
4. 渲染撤权及 GPU 隔离证据。
5. 有界保存峰值。
6. 原阻断逐项 RED/GREEN。
7. 三轮已闭合项目回归。
8. R1–R5 完整证据。
9. 删除符号查询结果。
10. 全量门禁结论。
11. iOS 运行时证据、平台仍待接入项及未完成事项。

## 11. Git 限制与验收责任

执行代理禁止主动读取 `.git` 及运行 Git 查询命令。

原有 `./scripts/test-all.sh` 内部通过 `scripts/lib/test_all_report.py` 调用 Git 生成源码快照，不能移除或伪造。

若派发环境允许标准验收脚本自身执行既有只读 Git 查询，由主代理直接运行原始脚本。

若环境对任何进程读取 `.git` 均绝对禁止，则由具备标准门禁执行权限的独立验收方在同一份冻结源码上运行原始脚本。执行代理完成其余全部工作并记录门禁待验收，拿到对应 PASS 后才允许结案。

不得用禁用 Git、伪造源码快照、修改脚本或历史 PASS 规避该要求。

## 12. 完成定义

以下全部满足才允许交付审查：

- [ ] P2-00 新增授权与 Q3 契约完整落实。
- [ ] P0-1、P0-2、P0-3、P1-2、P1-5 全部闭合。
- [ ] 原 B1–B9 及 P1-1、P1-3、P1-4 无退化。
- [ ] 不存在旧凭据、授权豁免和公开保存旁路。
- [ ] 全部操作在实际生效点复核授权。
- [ ] 所有真实目录中断点可以确定恢复方向。
- [ ] 回滚失败不丢唯一旧档，不暴露未提交新档。
- [ ] SwiftTerm 旧入口同步封读，缓存和旧 GPU 工作完成隔离。
- [ ] 显式保存合并具备完整资格判断和固定工作量上界。
- [ ] 新增测试具备可核验的 RED-first 或如实标明的基线回归记录。
- [ ] SSHMonKit 全量通过。
- [ ] SwiftTerm 全量通过。
- [ ] 两组定向 TSan 零竞态。
- [ ] 真实 netd R1–R5 全部通过。
- [ ] Release Bench 编译通过。
- [ ] unwired hooks 通过。
- [ ] `./scripts/test-all.sh` direct PASS。
- [ ] 结果、证据、删除清单完整。
- [ ] 不 commit、不 push、不切换模型。

本卡结束后交 Claude 独立审查。执行代理不得自行标记审查通过。

---

# 最终建议

Claude 派发前应一次批准三个契约调整：

1. **Store 公开操作必须携带可信授权**，消除无凭据的保存及删除旁路。
2. **transport 启动许可必须由实际 attachment actor 消费**，闭合跨 actor 窗口。
3. **SwiftTerm Q3 必须覆盖 guard、Surface 和 GPU 展示资格**，同步撤权不能止于 parser 清屏。

另一个需要明确的执行细节是，原始 direct 门禁内部确实调用 Git 生成源码快照，位置为 `scripts/lib/test_all_report.py:142–157`。本实施卡已将其与执行代理禁止读取 `.git` 的要求分开处理，避免验收时再产生冲突。

**建议将本卡视为契约重定后的新实施，不再命名为收尾 2。** 现有三轮积累的有效主链路和测试继续使用，授权与事务部分一次替换并删除旧实现。