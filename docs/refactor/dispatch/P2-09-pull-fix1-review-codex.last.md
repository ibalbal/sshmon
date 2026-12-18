# P2-09 契约 v2 · Fix1 复审

**结论：REJECT。R1 + R2 尚未完成，暂不进入 R3/R4。**

本轮修复方向总体正确，12 项中 **6 项闭合、6 项未闭合**。另发现启动保护机制可能阻塞账号作废，以及退役请求乱序的问题。

已核实指定 direct、MAS 两份 `summary.txt` 均为无标记 PASS，`unwired-hooks` 均通过。本次只读静态复审，未修改文件、运行 Git 或重复执行测试。以下竞态依据代码路径判定，未做动态复现。

## 一、上轮问题逐项核销

| 编号 | 判定 | 依据与触发场景 |
|---|---|---|
| P0-1 | **已闭合** | `SSHMaterialStorage.swift:109,127–137`、`AppModel+CredentialRevisions.swift:98–124`、`CredentialRevisionStore.swift:21–54`。材料按修订独立存储，配置发布后回收，旧快照持有读取引用。A→B 写入中断不再使 A 读取 B。 |
| P0-2 | **已闭合** | `sshcore/pool_scope.go:135–150`、`openssh/process.go:58–65`、`stream_pty_openssh.go:81–101`、`pool_lease.go:261–275,306–314`。原检查后迟到启动窗口已由统一 Enter/Exit 封闭。新增阻塞风险见下文。 |
| P0-3 | **已闭合** | `netd/state_tx.go:28–35,84–88,116–117`、`connsvc/business.go:34–63,81–98`。账号事件主动推进代次并清理旧 provider 和连接，覆盖无后续请求及 A→B→A。 |
| P0-4 | **未闭合** | `openssh/identity.go:19–21` 已禁用 keyboard-interactive 和公钥，但 OpenSSH 仍先发送 `none`。服务端允许免认证时，未提交密码也能成功。`openssh/master.go:236–248,267` 仍以控制套接字确认认证。 |
| P1-A | **未闭合** | `ConnectionClient.swift:101–112,120–122`、`ConnectionEventStore+ProviderActivity.swift:13–17`。同实例正常重连已改善，但 App 被杀后活动表为空，resume 不登记新来源，Go `conn/prompt_events.go:98` 拒绝空请求 ID。另有 SSE 离线期间恢复失败路径。 |
| P1-B | **已闭合** | `conn/prompts.go:225`、`conn/prompt_events.go:238–257`、`sshcore/pool_ops.go:103–118`。提交后按候选提示 ID 定向确认，A 退出、B 接手供密时不再依赖原 leader。 |
| P1-C | **已闭合** | `AirTTYConnectionCredentials.swift:229–248`、`AirTTYCredentialSource.swift:102–108`。按记录、角色、索引及修订匹配，别名解析变址不再阻断读取，拒读与密码缺失已区分。 |
| P1-D | **未闭合** | `AirTTYCredentialBinding.swift:101–115`、`+Snapshots.swift:34–55,145–147,182–184`、`AirTTYCredentialIdentityBinding.swift:306–310`。旧快照已失效，但同路径 C1→C2 后，迟到的 C1 target 仍可重新签发快照，将当前声明改回 C1。 |
| P1-E | **未闭合** | `sshcore/portforward.go:173–194,370–381`、`connsvc/maintenance_forwards.go:198–209,277–286`。同引擎切换时，新目标认证失败会取消正在排空的旧流。 |
| P1-F | **未闭合** | 本机路径 `ptyhost/host.go:130–145`、`stream_pty_hosted.go:199–210` 已闭合。peer 同代终止仍经 `netd/pty_inbound.go:213–218`、`connsvc_hooks.go:218–219` 返回 `sessionNotFound`，触发 `AirTTYTerminalAttachment.swift:172,443–447` 自动新建。 |
| P1-G | **未闭合** | `connsvc/control_protocol.go:78–89,102–107`、`business.go:167–170`。已声明 CLI 正确隔离，但跳过 hello、携带非空未知实例 ID 的请求仍默认进入 App 域。 |
| P1-H | **已闭合** | `sshcore/pool_scope.go:162–182`、`pool_lease.go:169,220–231,242,256`。关闭时解除资源登记，原长期转发短连接强引用累积路径已消除。 |

## 二、必须修复的剩余路径

**P0-4 的指定修法不足以满足契约 §6。** 零问题 keyboard-interactive 用例已经修复，但 [OpenSSH 客户端源码](https://github.com/openssh/openssh-portable/blob/master/sshconnect2.c#L479-L485) 明确先执行 `userauth_none`。[RFC 4252 §5.2](https://www.rfc-editor.org/rfc/rfc4252.html#section-5.2) 允许服务端直接接受。应补 `NoClientAuth: true` 的真实 OpenSSH 用例，并保证无法证明密码被接受时不得提交成功。

**P1-A 还有同实例恢复缺口。** PTY 保持附着，仅 SSE 暂断，此时 SSH 传输失效。`conn/prompts.go:142–144` 立即返回缺少凭据，`stream_pty_ssh_open.go:214–218` 直接结束此次恢复，`conn/wire.go:54–58` 将错误判为不可重试，`stream_pty_reconnect.go:316–321` 结束 PTY。provider 回来后已无恢复对象。需要保留可恢复状态，并确保原修订有效时只恢复一次。

**P1-E 还有 Swift 本地规划失败路径。** 上游跳板编辑导致下游链超过 16 跳时，`AppModel+ConnectionMaintenance.swift:69–71`、`SSHJumpChannel.swift:120–125` 在发送请求前失败，`AppModel+PortForwards.swift:36–51` 只记录诊断，netd 旧监听仍可接受新入站。

## 三、本轮新引入的 P0 / P1

| 严重度 | 问题与必须修复的边界 |
|---|---|
| **P0** | **启动 pin 可无限阻塞账号作废。** `pool_lease.go:187–200` 将无 context 的远端 `Listen` 请求直到应答全部包在 pin 内。`pool_scope.go:295–306` 先等待全部 pin，随后才取消并关闭传输。服务端保持在线但不回应 `tcpip-forward` 时，登出可能一直等待，其他旧账号传输也无法及时关闭。必须使启动等待可独立中断，并补远端不应答的确定性测试。 |
| **P1** | **退役请求可乱序覆盖新声明。** `ConnectionClient+Retire.swift:12–34` 每次独立创建 Task，仅在写入前校验快照。`http_retire.go:25–38` 经规划后执行 `pool_retire.go:30–48`，没有发布顺序校验。C2 请求已发出、C3 先完成、C2 后完成时，当前 C3 连接可能被错误退役。需按记录保证发布与退役有序。 |
| **P1** | **同引擎失败切换误杀旧流。** 上述 P1-E 中，先清空 `server.route` 再排空，失败清理见空路由而调用 `server.cancel()`，经 `portforward_listener.go:102,154,232` 关闭已有连接。应独立管理排空路由与强制关闭。 |

## 四、结构性与删除审计

不可变材料、业务所有者、账号事件、候选确认、资源解除登记及本机墓碑均属于结构性修复。账号推进关闭旧 provider、Swift 复用 SSE 重登记、删除 MAS 启动等待的处理方向正确。

未发现旧授权协议重新并存、额外兼容开关或假按钮。**未知实例默认 App 域**仍存在隐式回退，应与 P1-G 一并删除。

测试服务器截止时间调整、`stderr_stream.go` 格式化未发现生产语义问题。SwiftTerm 间歇性 SIGTRAP 可按已登记 BACKLOG 处理，不作为本卡阻断项。

**最终判定：REJECT。** 必须关闭 P0-4、P1-A/D/E/F/G，以及新增的 pin 阻塞和退役乱序问题。现有双轨 PASS 保留为有效回归证据。