# P2-09 收尾 1 复审裁定：REJECT

**收尾 1 尚未闭合，不能按 PASS 进入 B.10。**

本轮确实修复了多项原有阻断，但仍存在跨身份复用、拒签后继续认证、凭据错误归属、合法连接失败及 OpenSSH 输出泄漏等问题。

已只读核查指定 worktree 的未提交实现、新增测试、收尾结果、五份专项证据及 direct 门禁原始记录。未修改任何文件，未重新运行会写入磁盘的测试。

以下行号均相对于 `/Users/y/data/ios/sshmon-wt/p2-09`。`Core/` 代表 `Packages/SSHMonKit/Sources/SSHMonCore/Connection/`。

## 一、R1–R11 逐条复审

| 编号 | 裁定 | 核查结果 |
|---|---|---|
| R1 | **闭合** | `mesh/sshcore/external_signer.go:83–97` 对外部签名错误、空签名及验签失败设置不可逆终止态，`pool_handshake.go:189–195` 拒绝接受握手结果。原坏签名后密码认证成功的反例已修复。原生 agent 拒签另计 R7。 |
| R2 | **未闭合** | `Core/AirTTYCredentialBinding.swift:223–235,289–313` 已防止改址后的迟到确认，首笔配置落盘失败也已传播。但 `App/iOS/Stores/FleetStore.swift:406–418,460–466` 与 `MobileKeychainStore.swift:284–293` 仍存在配置和钥匙串部分提交导致凭据错配的路径。 |
| R3 | **闭合** | `mesh/connsvc/maintenance_managed_forwards.go:137–167` 已删除跨规则持有的秘密副本，`remote_process_maintenance.go:150–158` 在认证成功后释放脱敏列表。原 agent 阻塞撤销路径也已有修复。 |
| R4 | **未闭合** | 托管 PTY 已接入统一消费器，临时文件有界重试及错误报告成立。但 `mesh/connsvc/openssh/stderr_stream.go:282–296,311–334` 在脱敏前截断原文，仍可泄漏部分秘密。服务关闭也存在提前清除脱敏依据的竞争。 |
| R5 | **闭合** | `Core/AirTTYConnectionHTTP.swift:180–225`、`ConnectionClient.swift:225–242,264–272` 已实现取消后有界排空响应并主动回收 ticket，头后取消和读体中途取消均有对应测试。 |
| R6 | **未闭合** | 原明确携带 A 的等待者借用 B 已修复。但 `mesh/sshcore/pool.go:239–244` 仍允许空会话 ID 跟随其他会话的新摘要。新增精确复用还存在多条独立阻断，见第二节。 |
| R7 | **未闭合** | 密码取消、私钥口令取消及快速连接身份保留已有修复。`mesh/sshcore/agent_unix.go:211–230` 返回的原生 agent signer 没有绑定尝试终止态，拒签或签名超时后仍可使用备用认证方法。 |
| R8 | **未闭合** | 卡中列明的七个新测试分支均已修复。但 `mesh/sshcore/auth_keys.go:38–45,339–350` 对非空损坏私钥仍返回普通解析错误，后台转发继续重试。 |
| R9 | **未闭合** | agent 已传播 `ErrInvalidRequest`，旧加密 PEM 成功解密后公钥不匹配也已拦截。但 `mesh/connsvc/http_internal.go:118–126` 将无法核验视为通过。iOS 旧密钥懒回填另有安全与可用性回归。 |
| R10 | **未闭合** | 原 D1 保持闭合，R3 对应的材料副本已消除。D2 仍受 R4 的认证 stderr 和清理顺序问题阻断。 |
| R11 | **未闭合** | 待回答快照、活连接持有者、真实握手超时及真实 OpenSSH master 生命周期已有有效补测。结构白名单仍有可验证的绕过分支，且本轮新增复用路径存在关键测试盲区。 |

## 二、仍存在及新增的正确性、安全、并发阻断

### P0-1 · 新开托管 PTY 丢失已采用的身份摘要，可能借用其他连接

这是本轮最明确的新增阻断。

调用链如下。

1. `mesh/connsvc/http_plan_ticket.go:42–48` 对所有非 resume ticket 尝试采用活会话身份。
2. `tickets.go:76–82` 将可信摘要写到 `entry`，同时移除 ticket 凭据并设置 `adoptedPoolOnly`。
3. `stream_pty_ssh_open.go:23–25,106–108` 创建新的 `sshCorePTY`，没有继承 `entry` 的摘要。
4. `stream_pty_reconnect.go:122–128` 返回新对象的空摘要。
5. `stream_lifecycle.go:230–241` 仍然设置 `PoolOnly`。
6. `mesh/sshcore/pool.go:194–203,251–254` 最终按照无材料请求计算的摘要查池。

**场景 A，合法连接失败。** monitor 已使用密码或内联私钥认证成功，随后新开无材料 PTY。原连接仍然存活，PTY 却查不到它并返回 `authRequired`。

**场景 B，错误复用。** 另一个 ServerID 在相同地址、用户名及其余连接参数下，已经通过 agent 建立无材料摘要连接。`pool_fingerprint.go:76–92,117–161` 的摘要没有包含 ServerID、AuthMethod 和 ExpectedPublicKey，新的 PTY 可能取得这条连接。

现有 `p2_09_c1_adopt_test.go:280–334` 覆盖的是 PTY → SFTP，遗漏了 monitor → 新 PTY。

该问题发生在首次开流，与 B.10 无关。

### P0-2 · 恢复旧 PTY 后，新身份可以借用旧身份的连接

- `mesh/connsvc/stream_pty_hosted.go:192–215`
- `stream_pty_openssh.go:39–44`
- `stream_pty_reconnect.go:149–150,212–226`
- `session_adopt.go:108–144`

`sameHostedTarget` 只比较地址、用户名、ServerID、peer 和信任名称等字段，没有比较认证密钥和跳板链。

新加入的 `liveConnectedSessionIdentityLocked` 却用附着请求的 `entry.plan.Target` 判断身份一致，再从原托管对象取得实际连接摘要。

**场景**：原 PTY 使用密钥 A。用户把同一主机记录改成密钥 B，随后恢复旧 PTY。恢复请求可以绑定原托管对象。此时按 B 发起的无材料 SFTP 或转发请求能匹配新的附着记录，却取得 A 的连接摘要。

原有 resume 行为不在此次重审范围内。阻断来自本轮新增的身份采用逻辑将该附着记录作为其他操作的认证依据。

### P0-3 · 后台转发可以跟随另一会话的 A → B 认证结果

`mesh/sshcore/pool.go:239–244` 的判断包含：

```go
inf.recoverySessionID == "" ||
opts.PromptSessionID == "" ||
inf.recoverySessionID == opts.PromptSessionID
```

而 `portforward_reconnect.go:49–66` 明确将后台转发的 `PromptSessionID` 清空，同时保留原认证摘要并解除 `PoolOnly`。

**场景**：后台转发和 PTY 原先共用 A。断线后，PTY 先以 A 的摘要开始重拨，用户重新输入 B 成功。后台转发在同一拨号上等待，因为自身会话 ID 为空，被允许采用 B。

`portforward_reconnect.go:285–296` 随后还会继续保存 B 的摘要。

原明确携带 A 的等待者测试已经通过，但「只有获准随原会话恢复者可跟随」仍未成立。

### P0-4 · 原生 ssh-agent 拒签或签名超时后仍可认证成功

- `mesh/sshcore/agent_unix.go:136–170,211–230`
- `mesh/sshcore/auth.go:56–80,226–234,306–335`
- `mesh/sshcore/pool_handshake.go:189–203`

新增的尝试终止态覆盖了 `externalSSHSigner`，原生 `ag.Signers()` 返回的 signer 仍直接交给 x/crypto。

项目锁定的 `x/crypto@v0.33.0/ssh/client_auth.go:356–359,72–114` 在 signer 返回普通错误后可以继续尝试下一种认证方式。

**场景**：用户在 agent 中拒签，或者触发本轮新增的 30 秒签名截止时间。服务器同时接受密码，客户端已有有效密码。此时没有代码设置 `state.abort`，密码仍可提交成功，随后入池并启动 shell。

另一个较窄的缺口是密码取消后仍可能发送 keyboard-interactive 的初始请求。`client_auth.go:549–555,593–594` 可以在调用 challenge 回调前直接收到成功。现有握手结果复核能够阻止这种情况下的入池及新 shell，但尚未满足收尾卡要求的零备用认证尝试。

### P0-5 · iOS 配置和钥匙串仍可能错误配对

`App/iOS/Stores/FleetStore.swift:406–418,460–466` 已改为先写配置，再写钥匙串。但两者没有共同的持久化版本绑定。

有两个独立失败窗口。

- **进程中断。** A 改为 B，新配置已经原子落盘，钥匙串仍是 A，此时进程被杀。重新启动后 `FleetStore.swift:368–378` 将 B 注册为当前身份，`FleetStore+Targets.swift:293–295` 可以读取 A 的旧密码。
- **部分写入失败。** `MobileKeychainStore.swift:284–293` 先保存跳板新密码，再保存私钥和口令。后续步骤失败时，`FleetStore.swift:464` 只回滚 JSON。恢复后的旧跳板可能取得新密码。

现有锁及 mutation revision 能够保护进程内的正常读写，无法消除上述持久化错误归属。

### P1-1 · iOS 已保存主机的转发会发生会话 ID 冲突

`App/iOS/Terminal/TerminalSessionPage.swift:260–265` 和 `Fleet/FleetHostDetailView.swift:218–223` 同时传入活会话 ID 与凭据来源。

`PortForward/MobilePortForwardSheet+Operations.swift:104–124` 在启用规则时仍解析已存凭据，并将凭据和活 ID 一起发送。

服务端随后执行：

- `mesh/connsvc/session_adopt.go:48–51` 因存在目标凭据而拒绝采用。
- `maintenance_forwards.go:256–261,282` 只有成功采用时才清空维护操作的 ID。
- `maintenance.go:181,217–220` 因该 ID 已被活会话占用而返回 `invalidRequest`。

**合法场景**：已保存密码或私钥的主机，在终端或监控仍在线时启用转发。

新增 iOS 测试 `MobileIOSFeatureVerificationSuite+P209Closure1Tests.swift:103–122` 使用 `credentialSource:nil`，没有覆盖生产路径。

### P1-2 · OpenSSH 回退路径仍无法实现每主机一次认证

`mesh/connsvc/session_adopt.go:48–51,66–69` 将身份采用限定为 SSHCore。

因此：

- `maintenance.go:59–74` 对 OpenSSH 转发直接执行凭据一致性校验。内联密钥且 `credentials:nil` 时仍会在复用前失败。
- `App/macOS/Fleet/ConnectionController.swift:125–135` 已对所有引擎传入 monitor 活会话 ID。OpenSSH 的 `remote_process_maintenance.go:103–118` 会在尝试复用 master 前注册这个已占用的 ID。
- `http_plan_ticket.go:138–145` 对 OpenSSH 快速连接后的无材料 SFTP 同样可能在查找 master 前失败。

真实 master 测试 `p2_09_c1_openssh_lifecycle_test.go:295–306` 的第二次 exec 又传入了 PEM 和口令，不能证明这些无材料复用场景。

### P1-3 · `PoolOnly` 被错误延续到 monitor 后续重连

`mesh/connsvc/tickets.go:77–81` 设置的 `entry.adoptedPoolOnly` 在首次成功采用后没有清除。

`stream_monitor.go:69–81` 在后续断线时继续使用同一 session 调用 `openRemote`，`stream_lifecycle.go:230–249` 因而再次强制 `PoolOnly`。

**场景**：monitor 由另一活连接精确复用启动，随后底层 SSH 连接断开。即使本机存在合法可用的身份文件或 agent，仍因池未命中直接失败。

首次采用时限制查池有合理的安全目的。当前实现将限制延伸到了正常恢复阶段，造成可恢复连接失败。

### P1-4 · OpenSSH stderr 仍有泄漏及输出损坏

**认证材料泄漏。**

`mesh/connsvc/openssh/stderr_stream.go:282–296` 在处理认证数据时先截断，只保留最后 32 KiB，随后在 `311–334` 按完整秘密匹配脱敏。

若认证诊断以一段口令开头，总长度恰好为 32 KiB 加一个字节，首字节被裁掉后，剩余口令不再匹配完整字符串，仍可进入诊断和输出。

另外，`mesh/connsvc/service.go:156–183` 在等待流结束前直接执行 `g.clearAuthAll()`。结合 `credentials.go:148–157,180–194`，尚未排空的认证数据可能失去脱敏依据。

**新增输出正确性回归。**

`openssh/stderr_stream.go:35–58` 超过 64 KiB 后静默丢弃早期数据，并报告完整写入成功。`openssh/process.go:115` 将该缓冲用于实际远端 stderr。

`stream_exec.go:71–85,98–125` 按读取出来的字节累计输出限额。

因此慢读取或突发输出时，合法 stderr 会丢失，累计超过 256 KiB 的命令也可能正常返回，违反 `mesh/conn/WIRE.md:147,151`。新增测试 `openssh/p2_09_c1_hardening_test.go:20–43` 甚至明确要求早期标记被丢弃。

### P1-5 · 损坏的私钥仍可触发持续重试

`mesh/sshcore/auth_keys.go:38–45,339–350` 对非空但无法解析的私钥返回普通错误。

`portforward_reconnect.go:134–139,197–214,268–282` 不将其归类为终态认证错误。

例如身份文件轮换过程中留下截断 PEM，后台转发仍会持续重拨。当前七项分类测试覆盖空私钥及损坏证书，未覆盖损坏私钥。

### P1-6 · OpenSSH 旧加密 PEM 核验仍存在放行分支

`mesh/connsvc/http_internal.go:95–135` 已能拒绝成功解密后公钥不匹配的 PEM。

但在已经定位到暂存身份文件的情况下，`118–126` 对读取失败、解析失败、仍缺口令或未取得公钥均返回 `nil`，随后 `81–92` 继续向 askpass 返回口令。

这条路径没有建立声明与实际密钥一致的证明。尤其是暂存身份文件无法读取时，不应将核验判定为成功。

### P1-7 · iOS 钥匙串懒回填违反凭据读取边界，并可能永久禁用旧密钥

**提前读取原文。**

`App/iOS/Fleet/FleetHostDetailView.swift:50–56,136–142` 在绘制操作按钮时就会解析目标。

经 `Stores/FleetStore+Targets.swift:92–120,205–207,376–378`，最终进入 `MobileKeychainStore.swift:151–178`，调用 `readString` 获取完整旧 PEM。

用户尚未发起认证就可以触发原始私钥读取，违反冻结契约 B.5、B.7 的材料读取边界。未发现正常回填将 PEM 原文写入 `kSecAttrGeneric`。

**不可恢复的错误标记。**

`MobileKeychainStore.swift:72–79,160–163,176–195` 将暂时读取失败也转换成空字符串。如果随后属性更新成功，就会写入不可提取哨兵，未来不再尝试读取。

同时，`Core/AirTTYOpenSSHPublicKey.swift:86–103,220–226,272–279` 仅支持未加密的传统 RSA DER 提取。已有传统加密 RSA PEM 即使保存了正确口令，当前回填仍无法取得公钥，最终在 `FleetStore+Targets.swift:164–176` 被拒绝。

现有 iOS 测试 `MobileIOSFeatureVerificationSuite+P209Closure1Tests.swift:169–195` 使用的是内容为 `AAAA` 的无效密文，不能证明合法旧加密密钥的可用性。

## 三、R11 与修复前失败日志核验

### R11 专项

| 核验项 | 结论 |
|---|---|
| 真正待回答的 externalSign 和 password 快照 | **闭合**。`p2_09_canary_test.go:234–250,299–314` 在回答前订阅新客户端，并确认快照包含对应 prompt。 |
| 活 PTY、atomic.Pointer、Pool 等持有者 | **闭合**。`p2_09_canary_test.go:381–397` 先验证实时回显再扫描，并断言访问到关键类型。 |
| 真实握手超时 | **闭合**。对应真实超时测试已执行通过。 |
| 真实 OpenSSH master 生命周期 | **闭合**。`p2_09_c1_openssh_lifecycle_test.go:257–306` 有真实认证、活会话材料释放、临时文件检查及 mux 复用。 |
| 完整递归结构白名单 | **未闭合**。`p2_09_schema_test.go:85–90` 对 `time.Time` 类型直接返回，将 `ticket.expiresAt` 替换成含未知嵌套键的对象仍不会报告结构错误。 |
| 全部 HTTP 路由覆盖声明 | **不成立**。`p2_09_canary_test.go:104–109,145–175,350–379,467–469` 计数的是响应样本，包含重复 `/test` 及七份拒绝响应。未证明成功的 `/forwards/sync` 和 `/deploy-key` 等响应均经过该结构扫描。 |

因此 R11 已有实质改善，但仍不足以支持完整安全验收结论。

### 修复前原始失败日志是否真实对应

**大部分可以确认对应，仍不能认定每个修复项都有独立的先红后绿证据。**

| 证据 | 核验 |
|---|---|
| `p2-09-c1-prefix-go.log:1–20` | 外部坏签名回退、密码取消、agent 分支吞错、挂死 agent、显式 A 借用 B 的失败输出与测试断言对应。 |
| `:23–52` | 七项错误分类失败与实际测试对应。 |
| `:55–70` | PTY 收到带 `ptySessionId` 的帧、monitor 转发 ID 冲突、内联身份校验失败均对应。PTY 该条原始输出为严格解码失败，没有独立打印 shell 计数。 |
| `:71–89,92–102` | OpenSSH 口令核验、stderr 泄漏、扫描器缺口、缓冲无界、退出挂死及临时文件残留均有对应失败。 |
| `p2-09-c1-prefix-swift.log:24–34,51–59` | 快速连接降级、ticket 取消未回收、monitor ID 缺失及两条迟到确认覆盖均与断言对应。 |
| `:80–88` | 有 iOS 落盘及旧钥匙串失败输出，但属于独立 runner 记录，指定证据内没有对应的完整绿测原始日志。 |

修复后 Go 用例可在 `.build/test-all/20261214-124513-48375/go-test.json` 查到通过记录，Swift 用例可在 `logs/swift-sshmonkit.log:1538–1551` 和 `logs/macos-app.log:5605–5634` 核对。

需要明确的例外：

- Go 修复前日志第 22、70、89 行对应的单元测试、歧义负例及握手超时原本已通过。
- 未见转发原文副本、真正待答快照及真实 master 生命周期各自独立的修复前失败输出。
- 未提交工作区没有保存可独立复现全部修复前状态的源码快照。

没有依据认定日志造假。证据支持所列多数具体失败及后续通过，不能证明完整的逐项先红后绿过程。

## 四、非阻断项与范围裁定

- **direct 门禁 PASS 属实。** `.build/test-all/20261214-124513-48375/summary.txt:10,589,603–622` 确认源码一致、12/12 步骤通过，Go 测试 1935、race 1033、SSHMonKit 704、macOS App 374 项通过。iOS 步骤为构建通过。
- **agent 挂死后的主动取消已闭合。** `mesh/sshcore/pool_handshake.go:158–184` 已在等待 worker 前撤销认证状态、关闭连接，并设置有界等待。
- **OpenSSH 原退出截止时间竞争及临时文件重试已闭合。** `openssh/stderr_stream.go:136–144,251–279` 与 `openssh/argv.go:134–165` 的修复成立。
- **未发现新增独立重连循环。**
- Golden 计数、跳板 FIDO2 新增行为的说明已经更正。
- S8.2 继续按既有裁定排除。
- **B.10 尚未实施的附着态平台独有材料恢复，保持 `authRequired` 不算本轮阻断。** 不要求在收尾 1 提前实现 `credentialRequired`。

## 五、最终裁定

**REJECT。**

阻断限定为以下七组。

1. 身份摘要传递错误、恢复附着记录错误授权及跨会话等待者复用。
2. 原生 agent 拒签或签名超时后仍可通过备用认证。
3. iOS 配置与钥匙串错误归属。
4. iOS 转发、OpenSSH 复用及 monitor 正常重连失败。
5. OpenSSH 认证 stderr 泄漏和远端 stderr 静默丢失。
6. 损坏私钥重试、旧 PEM 核验及 iOS 旧密钥读取与可用性问题。
7. R11 结构白名单仍未完整覆盖上述安全边界。

其中前四组已有明确的生产调用链反例。即使单独接受 R11 的证据缺口，其他正确性与安全问题仍足以独立构成 REJECT。