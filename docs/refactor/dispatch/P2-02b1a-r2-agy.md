你是 agy（AirTTY 重构的执行代理），执行 **P2-02b-1a 阻断修复（返工 2，只修阻断）**。用 swarm 并行，按下文三组分工，文件不交叉。

**工作目录**：worktree `/Users/y/data/ios/sshmon-wt/p2-02b1a`（分支 `refactor/p2-02b1a`），保留现有全部改动；不 commit、不 push，不进入主工作区。**所有 worker 只用 Gemini 4 Neon (XHigh)，不得切换模型。**

## 先读
1. 复审：`/Users/y/data/ios/sshmon/docs/refactor/dispatch/P2-02b1a-r1review-codex.last.md`（第一、三节的阻断及证据）。
2. 主工作区契约 `/Users/y/data/ios/sshmon/docs/refactor/cards/P2-00-interface.md` §2 的 **「2b-1a 阻断修复补定」1–10 条与「协议名称冻结」**（以它为准；与此前补定冲突处以它为准）。先把这个契约文件复制进 worktree 覆盖同名文件。

## 范围
**只修复审第三节的 8 项阻断**（6 P0、2 P1）及「恢复触发」风险，按补定 1–10 条实现。复审第五节的非阻断项不做（Claude 记入 BACKLOG）。不得扩大到其他重构。

| 组 | 阻断 | 补定条款 | 归属 |
| --- | --- | --- | --- |
| A · 输入安全 | ACK 早于 `.shellReplaced` 交付；无 pending 时屏障失效；权限检查过晚 / 失权又恢复 | 1、2、3、4 | `AirTTYPTYActivity.swift`、`AirTTYPTYHandshake.swift`、`AirTTYClientPTY.swift`（输入部分）、`ConnectionClient.swift`、`AirTTYStreamBuffer.swift`（交付通知）、`AirTTYTerminalAttachment.swift`（放行时点）及对应测试 |
| B · 角色与关闭 | 跨 handle 续接升权；关闭传输错误被当正常结束；关闭拒绝丢失 | 5、6、10 | Go：`mesh/ptyhost/**`、`mesh/connsvc/**`、`mesh/proto/**`、`mesh/conn/**`（WIRE、golden、能力）；Swift：`ConnectionWireTypes.swift`、`PTYControlWireTypes.swift`、`AirTTYControlProtocol.swift`、`AirTTYTerminalEvent.swift`、关闭相关测试 |
| C · 预算与终态 | 超大控制事件截断计费；升级终态清空 L1；恢复边沿可丢 | 7、8、9 | `AirTTYStreamFrame.swift`、`AirTTYPTYFrameSplitter.swift`（计费）、`ConnectionEventStore.swift`、`AirTTYTerminalAttachmentObservers.swift`、终结路径及对应测试 |

`AirTTYTerminalAttachment.swift`、`AirTTYClientPTY.swift` 被 A 与 C 共用：主 agent 先在 progress 里按函数切分归属，同一时间只有一个 agent 编辑。B 先冻结 Go/Swift 共享的新字段类型（`attachIntent`、`controlLease`、`requestID`、`closeDenied`、能力名），A、C 只读。

## 必测（确定性屏障，无 sleep / 轮询，所有等待有 deadline 且失败时释放）
| 分组 | 必测窗口 |
|---|---|
| 输入 | L2 已入队但未消费时无 ACK；G1→G2→G3 连续换代；ACK 写失败；Go bridge 已完成输入代次快照且正在等待 leg |
| 交接 | 空 pending、旧输入丢弃、Q44 新开、opening 并发写；确认写任务实际进入屏障；消费者处理事件时发起写入无死锁 |
| 权限 | 无权→有权、有权→无权→有权、P1 直接拒绝、shared observer |
| 角色 | 新 bridge、本机托管、降权通知未送达即断链、原 controller 已离开 |
| 关闭 | 拒绝洪峰、裁定后送达前换链、重复请求、迟到拒绝、拒绝后重新关闭、真实进程退出、写超时与裸 EOF |
| 预算与终态 | 256 KiB 边界及超一字节、JSON 转义膨胀、编码失败、L1/L2 满时升级、跨层在途事件排空、取消解除 |
| 恢复 | 消费者暂停期间 down/up 被状态洪峰覆盖、同 epoch 恢复、重复 up、手动恢复交错、升级错误随后被兼容状态覆盖 |

另外：删除 `ConnectionPTYBackpressureTests.swift:458–462` 认可截断计费的断言，改为验证协议错误；`AirTTYTerminalAttachmentClosingTests.swift:273–293` 宿主不读时不得断言正常结束。

## 验收
- `cd mesh && go vet ./... && go test -count=1 ./... && go test -race -count=1 ./connsvc/... ./conn/... ./ptyhost/... ./frame/...`
- `swift test --disable-sandbox --package-path Packages/SSHMonKit --scratch-path .build/p2-02b1a-spm`
- 原卡 TSan 命令（命中数）
- golden 数量变化逐项写明
- `./scripts/check-unwired-hooks.sh`
- `./scripts/test-all.sh` 结论 **PASS**，再跑 `--track mas`（已知基线失败 `testDaemonStderrWritesOver64KB…` 之外不得有新失败）

## 交付
`docs/refactor/cards/P2-02.result.md` 新增「2b-1a 返工 2（阻断修复）」节：8 项阻断 + 恢复触发逐条怎么改、删了什么、测试名、新增字段与能力、golden 数量。证据 `docs/refactor/phase-2-evidence/p2-02b1a-r2-*`。
