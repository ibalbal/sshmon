# P2-09 返工 1 复审裁定：REJECT

**不可合入。** 外部证书 SSE 泄漏已经修复，但仍存在跨身份复用、凭据错误归属、取消后启动 shell、认证材料超期持有及取消阻塞等问题。

已只读审查指定 worktree 的未提交改动，包括新增文件、主工作区 B.9、返工结果与三份专项证据。`.build/test-all/20261214-114529-92247/summary.txt:545–556` 的 **direct PASS、12/12 通过属实**。未修改文件，未重新运行会写入磁盘的测试。

下文行号相对于指定 worktree。`Core/` 代表 `Packages/SSHMonKit/Sources/SSHMonCore/Connection/`。

## 一、R1–R12 逐条复审

| 编号 | 裁定 | 依据与场景 |
|---|---|---|
| R1 | **未闭合** | S1 本身已修复。`mesh/sshcore/external_signer.go:112–174` 改用结构化请求并验签，`mesh/connsvc/events.go:156–181` 不再修改已发布事件。但坏签名返回错误后，`mesh/sshcore/auth.go:378–404` 仍允许其他认证方法成功，违反 B.9-2 要求的 `authFailed`。 |
| R2 | **未闭合** | `Core/AirTTYCredentialBinding.swift:320–358` 已保护正常读取。但 `App/Shared/InProcess/AirTTYConnectionPresentation.swift:189–224` 确认密码后直接按旧 UUID 写回。A 的认证尚未完成时将记录改为 B，A 的迟到确认可覆盖 B 的密码。另外 `App/iOS/Stores/FleetStore.swift:369–397` 忽略配置落盘失败，重启后可能恢复旧地址并读取新密码。 |
| R3 | **未闭合** | SSHCore Auth 撤销、Fake、普通部署密钥路径已有实质修复。`mesh/connsvc/maintenance_managed_forwards.go:137–162,123–128` 仍独立保存 `creds.Secrets()`，master 认证完成后继续在转发规则处理阶段使用原文。另有 agent 阻塞导致无法撤销，见第二节。 |
| R4 | **未闭合** | `mesh/connsvc/stream_pty_openssh.go:34–48,67–71,86–89` 托管 PTY 绕过新版 stderr 消费器，master 成功时仅脱敏已到达缓冲区的数据，迟到的认证 stderr 仍可能进入诊断。`openssh/argv.go:133–164` 删除持续失败后仍可能等进程退出才再清理。 |
| R5 | **未闭合** | `Core/AirTTYConnectionHTTP.swift:22–59` 的发送门禁已修复，`ConnectionClient.swift:224–252` 已处理取得 ticket 后的取消及升级失败。但 `Core/AirTTYHTTPClient.swift:32–43` 在收到 HTTP 头后检查取消，此时服务端可能已成功签发，客户端尚未取得 sessionID，凭据仍等 TTL 回收。S8.2 按裁定排除。 |
| R6 | **未闭合** | `mesh/sshcore/pool.go:603–610,631–638,689–710` 已恢复原摘要查池，但等待者无条件采用 `inf.resolvedFP`。以旧密码 A 的摘要合并拨号，发起者重新输入 B 成功后，明确携带 A 的并发请求也可能借用 B 的连接。自动转发另有复用回归，见下。 |
| R7 | **未闭合** | 单密码提示去重有效，独立 OTP 有测试。但取消没有覆盖整个认证尝试。`mesh/sshcore/auth.go:191–227,335–344,378–404` 仍可切换认证方式。`Core/AirTTYDialCredentials.swift:234–253` 快速连接耗尽后删除内联身份并可能改为 automatic，无法精确复用原认证身份。平台独有材料恢复另见第三节。 |
| R8 | **未闭合** | 删除文件、权限拒绝、密码和口令缺失的主要路径已经修复。但 `mesh/sshcore/auth_keys.go:307–337`、`external_signer.go:269–305` 对路径变成目录、空文件、损坏或过期证书等仍返回普通错误，`portforward_reconnect.go:133–139,196–212` 未将其归入停止重试的错误。 |
| R9 | **未闭合** | FIDO2 精确 agent 匹配已有恢复，但 `mesh/conn/request_builder.go:102–119` 对缺口令的旧格式加密 PEM 延迟核验，`mesh/connsvc/openssh/identity.go:24–45` 随后直接写文件交给 OpenSSH，缺少解密后公钥一致性核验。SSHCore agent 分支也会吞掉部分 `ErrInvalidRequest`。 |
| R10 | **未闭合** | D1 已闭合，`mesh/sshcore/pool_client.go:9–46` 已使用独立 `PooledClientMeta`，内嵌证书兼容分支也已删除。D2 仍受 R3、R4 的材料持有路径阻断。 |
| R11 | **未闭合** | 已删除 SSE 豁免，具有真实认证、原始事件扫描及正向对照。但缺少完整结构白名单、真正的待应答快照和活连接持有者扫描，详见下文。 |
| R12 | **闭合** | 按 `cwd`、golden 和重新交付证据的范围，`mesh/connsvc/p2_09_release_test.go:263–340` 三项契约测试成立，新增 golden、三份专项日志、result 与 direct 门禁摘要均存在。其他 B.9 行为缺口分别计入 R1、R5、R9。 |

### 修复前失败测试是否真实

**可以确认回归测试存在并在修复后执行通过，不能独立确认逐条修复前先失败的执行事实。**

- `P2-09.result.md:203–212` 提供了 R1–R10 的失败摘述，多数与上轮缺陷及当前断言相符，具有可信度。
- 未找到对应返工前原始失败日志或可核验的中间源码。部分最终测试已经直接引用新增类型和字段，无法直接放回旧源码执行。
- R2 的失败摘述是 macOS 目标不匹配测试，无法证明旧 iOS 终端改址场景已经先失败。
- R11、R12 的失败列主要描述原先缺失的测试与文件，没有实际失败输出。

不能据此认定造假，也不能认定「每条先红后绿」已经获得完整证据。

### R11 专项核验

| 项目 | 核验结果 |
|---|---|
| 删除 SSE 豁免 | **是**。`p2_09_canary_test.go:219–260,355–374` 对外部签名事件保留原始字节，使用全部金丝雀扫描。 |
| 真实认证与输出 | **部分成立**。七类材料经过真实 SSH 认证入口，扫描实际响应与事件队列数据。 |
| 结构白名单 | **否**。`p2_09_scanner_test.go:191–231` 主要是禁止字段检查及可选顶层字段检查，SSE 调用传入 `nil, nil`，无法拒绝任意未知嵌套结构。 |
| 待应答快照 | **否**。`p2_09_canary_test.go:247–255,349–367` 已应答并关闭 PTY 后才取快照。日志 `sse_snapshot=2` 对应 `events.go:236–252` 的首尾边界。 |
| 活连接持有者 | **不完整**。`p2_09_scanner_test.go:314–325` 跳过 `sync/atomic`、Pool、ForwardManager、ptyhost 等。`stream_pty_reconnect.go:108,153–155` 的真实连接由原子指针持有，现有反射扫描无法到达。 |
| 正向对照 | **是**。`p2_09_canary_test.go:385–407` 包含嵌套 JSON、Base64 证书二进制、畸形 JSON、私有字符串及字节字段。 |
| 中断测试 | **部分成立**。`p2_09_release_test.go:192–260` 有真实阻塞握手取消，但另一分支仍是升级失败，未证明握手超时清理。 |
| OpenSSH 实际生命周期 | **不足**。`p2_09_scanner_test.go:359–414` 使用 `fake-ssh.sh`、测试主动发送 askpass 请求。`openssh/p2_09_r1_s4_s5_test.go:232–299` 手动 resolve 或 `/bin/sh` 模拟退出，未证明真实成功 master 的完整生命周期。 |

### R9 改前改后行为对照是否可信

**部分可信，不能接受“全部一致”的结论。**

`mesh/connsvc/p2_09_identity_test.go:262–342,358–367` 实际运行的是当前 planner、配置替身和测试 agent，部分日志由断言通过后写入固定文本。没有相同输入下旧实现与新实现的双跑结果。

尤其是：

- HEAD 的 `mesh/conn/sshconfig.go:350–375` 只检查目标自身，新版 `sshconfig_fido2.go:16–27` 新增逐跳判断。逐跳 FIDO2 符合返工要求，但不能声称旧实现已经具有相同行为。
- GSSAPI、PKCS11、显式身份优先级有当前目标侧断言，没有覆盖结果表宣称的每一跳组合。
- iOS 旧 Keychain 私钥没有新增的 `kSecAttrGeneric` 公钥元数据。`App/iOS/MobileKeychainStore.swift:119–134,190–194` 会得到 `hasPrivateKey=true`、`publicKey=nil`，随后 `Core/ConnectionTargetModels.swift:135–140` 拒绝编码。已有密钥可能无法连接。

## 二、本轮新增及仍存在的安全、正确性、并发阻断

### P0 · 取消后仍可能启动 shell

这是本轮最明确的阻断之一。

1. `mesh/sshcore/auth.go:335–344` 仅记录密码提示取消。
2. 项目锁定的 `x/crypto@v0.33.0/ssh/client_auth.go:72–114` 对普通认证回调错误仍会尝试下一种认证方法。
3. 同文件 `549–555,593–594` 允许 keyboard-interactive 无问题直接认证成功，绕过密码取消检查。
4. `mesh/connsvc/stream_pty.go:62–65` 仍可启动远端 shell。

另外，`auth.go:378–404` 的 agent 分支在没有显式证书时能够吞掉私钥口令取消错误。外部签名取消或坏签名也可能随后通过已存密码认证成功。

**必须将取消和强制验签失败设为整个认证尝试的终止条件**，并在接受握手结果、进入连接池及启动 shell 前复核。

现有 `p2_09_reconnect_test.go:26–150` 确实证明了特定 password + 单一密码型 keyboard-interactive 场景取消后没有新增 shell，无法覆盖上述反例。

### P0 · 并发请求可能跨身份借用连接

R6 的 `inf.resolvedFP` 更新没有区分已有明确材料的等待者和获准随原会话恢复的等待者。

必须补充「原摘要 A、重新认证改为 B、同时另一请求明确携带 A」的并发测试。等待者不能仅因共享同一次拨号而取得 B 的认证结果。

### P1 · 用户每主机只认证一次仍未保证

`App/macOS/Fleet/ConnectionController.swift:112–122` 在 monitor 已认证后，自动转发明确传入 `credentials:nil`。

- 内联私钥或证书场景经 `mesh/connsvc/maintenance_forwards.go:170–171`、`maintenance.go:37–40`，在查池之前即因为材料与声明不一致失败。
- 密码场景经 `mesh/sshcore/portforward.go:140–150` 重新计算无材料摘要，不能保证命中刚认证的 monitor 连接，可能再次认证。
- 快速连接后续 SFTP 同样缺少原认证身份的可信复用依据。

现有真实并发终端、SFTP、Fleet 测试通过，只覆盖调用者使用相同认证输入的路径。

### P1 · 取消或关闭可能无限等待

- `mesh/sshcore/pool_handshake.go:157–166` 关闭 SSH 连接后等待握手 worker。
- `mesh/sshcore/agent_unix.go:140–191` 的认证 agent 连接没有读写截止时间。
- `mesh/sshcore/pool.go:262,270–273` 等握手返回后才撤销认证状态并关闭 agent。

若 agent 在签名期间停止应答，取消方和握手 worker 可以互相等待，材料无法释放。

另有 `mesh/connsvc/openssh/process.go:97–107,145–174,326–340` 的截止时间竞争。认证排空操作可能清除进程退出设置的读取截止时间，继承 stderr 的进程仍存活时，`Wait/Close` 可能卡住。`stderr_stream.go:13–36` 还引入了无上限内存缓冲。

### 重连循环结论

**未发现新增独立的第二套重连循环。**

托管 SSHCore 仍复用 `SessionLifecycle`，无附着方时等待状态有效。R8 的未分类错误仍能触发现有转发循环反复拨号，需要修复。

## 三、质询评估

### 方案裁定

**原则同意 Claude 新增 `credentialRequired`，但必须补充授权绑定与一次性交付约束。**

当前 fail-closed 是冻结契约下正确的安全选择。不过，有附着方时的行为存在实际恢复缺口。

`mesh/connsvc/stream_pty_ssh_open.go:176–185` 返回 `authRequired` 后，`mesh/conn/lifecycle_reconnect.go:76–82` 结束重连，`stream_pty_reconnect.go:320–325` 随后结束托管运行。用户需要重新建立会话，无法完成 B.7 所要求的原会话就地恢复。

### 推荐方案

保留现有 Lifecycle、PromptBroker 和 `POST /v1/conn/prompts/{id}`，新增专用提示种类。建议进一步收窄交付范围。

1. **按需请求单个端点材料。** 只请求当前目标或跳板实际缺少的字段，包括所需凭据类别、跳 ID、公钥指纹及适用的 `keyRef`。避免一次返回整条链的全部秘密。
2. **只允许获授权的附着方应答。** 平台必须使用本地已绑定的凭据来源，核对连接实例、会话、认证尝试、附着者、目标地址、用户名、peer、跳板顺序和配置版本。不能仅凭 SSE 中的 `keyRef` 自动查询 Keychain。
3. **优先使用平台签名能力。** 对不可导出的私钥继续使用 `externalSign`。仅缺证书时只补证书。普通可导出 PEM 才使用新增的 credentials 应答。
4. **静默读取与用户交互严格分开。** 自动应答禁止弹出 Keychain、Touch ID 或书签授权界面。确需用户授权时进入现有适用提示。缺少指定证书时禁止静默换用裸密钥或密码。
5. **一次性消费。** 服务端以 prompt ID、认证尝试及端点共同绑定容器，拒绝重复、迟到、错误种类和跨会话应答。成功、失败、取消、超时、分离、服务关闭均立即释放。
6. **能力协商。** 新增明确能力，旧端安全停在 `authRequired`。`resume` 继续禁止携带 credentials，后台转发继续等待下一次有效同步。

特别注意 `mesh/conn/prompts.go:154–182,259–271` 目前主要按 prompt ID 投递回答。直接给现有 `PromptAnswer` 增加 credentials 而不收紧授权和生命周期，会形成新的凭据错误交付风险。

### 必须测试

| 场景 | 必须断言 |
|---|---|
| 内联 PEM、内联证书、外部密钥证书，目标及两跳 | 原 PTY 就地恢复，身份正确，每个需要认证的主机仅一次有效认证 |
| 池命中、精确 agent 命中 | 零平台凭据请求、零额外认证 |
| 无附着方、分离、重新附着 | 无后台索取材料，无持续重试，恢复后只发一次有效请求 |
| 多附着方、并发回答、SSE replay、旧实例 | 只有当前获授权方的一次回答有效 |
| 改址、改用户、替换跳板、密钥轮换、切换账户 | 错误端点收到材料零次 |
| 取消、超时、拒签、坏签名、备用认证可成功 | 零新增 shell，零备用身份降级，保留合法独立 OTP |
| 正常及异常释放 | B.4 全释放点、真实活连接检查、SSE/日志/诊断零泄漏及扫描正向对照 |
| 新旧端混用 | 能力不匹配时零凭据发送，保持安全失败 |

### 是否阻断本卡

**建议另开接口与实现小卡，作为 P2-09 最终验收的前置依赖。**

当前 fail-closed 本身不构成新增安全漏洞，执行方提交质询符合返工卡要求。但 B.7 的附着态就地恢复尚未实现，不能直接将 R7 标记为闭合。若 Claude 正式修订范围并接受暂时降级，可以独立追踪该能力。

即使暂时豁免这项恢复能力，本轮其他安全与正确性问题仍足以独立阻断合入。

## 四、最终裁定

**REJECT**

合入阻断限定为：

- 跨身份连接复用及凭据错误归属。
- 取消、拒签或验签失败后仍可能认证成功、启动 shell。
- 原认证身份无法精确复用，导致重复认证或连接失败。
- 认证材料超期持有、OpenSSH 迟到 stderr 泄漏及临时文件清理缺口。
- agent 与 stderr 取消阻塞、无界缓冲。
- 缺材料错误继续重试、密钥声明一致性及旧密钥可用性回归。
- R11 验收尚未有效覆盖上述安全边界。

### 非阻断项

- S8.2 按 B.9 明确排除，不作为本轮退回理由。
- `result:213` 将 `TestAirTTYContractGoldens` 写成 125/125，实际本次 Go 日志中该测试有 90 个通过的子测试。125 是更大范围的 golden 文件总数。
- 修复前失败摘述缺原始执行记录，建议后续拆卡保存可复核的失败日志。

按 PLAN 的唯一返工轮次限制，建议进入**重新拆卡与必要的契约增补**，不再安排原卡第二轮返工。