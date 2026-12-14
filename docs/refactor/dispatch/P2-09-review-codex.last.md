# P2-09 审查裁定：REJECT

**不可合入。** 存在可恢复的外部密钥证书进入 SSE、认证完成后仍持有原始材料、跨主机误用凭据、Q47 身份隔离失效等阻断问题。

已只读审查指定 worktree 的未提交改动及 untracked 文件，核对执行卡、冻结接口、progress、result、三份专项证据及全量门禁摘要。现有 `test-all` 的 **PASS 属实，但不足以证明本卡验收通过**。遵照只读要求，未修改文件，未重新运行会写入构建目录或证据目录的测试。

以下行号均相对于 `sshmon-wt/p2-09`。Swift 路径中的 `Core/`、`Mac/` 分别代表 `Packages/SSHMonKit/Sources/SSHMonCore/`、`Packages/SSHMonKit/Sources/SSHMonSSHMac/`。

---

## 1. 安全阻断

### S1 · P0 · 外部密钥证书实际进入 SSE，测试主动排除了这条泄漏路径

**位置**

- `mesh/sshcore/external_signer.go:103–116,217–226`
- `mesh/connsvc/events.go:75–99,173–205`
- `mesh/connsvc/http_events.go:96`
- `mesh/connsvc/p2_09_acceptance_test.go:1069–1089`

**触发场景**

使用带证书的外部密钥认证目标或跳板。`ssh.NewCertSigner` 包装外部 signer，SSH 用户认证待签名数据包含完整证书的二进制编码，随后执行：

```go
PromptText: base64.StdEncoding.EncodeToString(data)
```

该字段进入 `externalSign` prompt，随后进入 SSE 分发队列、当前提示快照及 replay。

已核对项目锁定的 `x/crypto@v0.33.0/ssh/client_auth.go:350–356` 和 `common.go:348–368`，签名数据确实包含 `pub.Marshal()`。Base64 解码后可以恢复证书内容。

这直接违反 B.1、B.2。冻结接口没有给 `externalSign` SSE 第三个敏感交付例外。

另外，`events.go:203` 在 prompt 结束时原地清零 replay 的 `[]byte`，该数组与已分发事件共享。既无法撤回已经发送的数据，也可能与慢消费者并发读写，产生损坏的 JSON。

**必须修改**

- 在发布前保证普通 SSE 中不存在可恢复的证书内容。
- 由平台利用本地证书重建签名数据，或由接口负责人裁定受限的签名交付机制。不得擅自增加 B.2 白名单，也不能一律改成签摘要而破坏现有签名算法。
- 已发布的事件保持不可变，删除事后原地清零共享事件的方案。
- 增加实时 SSE、replay、快照、慢消费者及 `-race` 测试。对签名载荷解码后直接比对证书二进制。

### S2 · P0 · iOS 旧终端可能将新主机密码提交给旧主机

**位置**

- `App/iOS/MobileTerminalSessionController.swift:29–31,127–128`
- `App/iOS/Settings/ServerEditorView.swift:342`
- `App/iOS/Stores/FleetStore.swift:377–391,418–422`
- `App/iOS/Stores/FleetStore+Targets.swift:186–235`
- `App/iOS/Terminal/TerminalSessionPage.swift:251–264`
- `App/iOS/SFTP/MobileSFTPBrowserSheet+Operations.swift:24–28`

**触发场景**

1. 保存主机 A，打开终端，终端持有 A 的连接目标。
2. 编辑同一条服务器记录，保留 UUID，将地址改为 B，并保存 B 的密码。
3. 从旧终端打开 SFTP、转发或重新建立连接。
4. `savedDialCredentials(for:)` 根据 UUID 读取当前 Keychain 材料，但仍使用旧目标 A。

如果 A 已受信任，B 的密码可能被提交给 A。跳板编辑也存在同类风险。

目前凭据引用只绑定记录 ID，没有验证读取时的认证目标是否仍与创建终端时一致。

**必须修改**

将凭据来源绑定到不可变的认证身份，包括地址、端口、用户名、peer 身份、有序跳板以及配置版本。编辑认证目标时使旧来源失效，读取与验证必须避免并发更新窗口。

增加旧终端改址、改用户名、替换跳板后的回归测试，断言旧服务器收到新凭据的次数为零。

### S3 · P0 · SSHCore 已认证连接仍可能通过 Auth 回调长期持有材料

**位置**

- `mesh/sshcore/auth.go:47–62,498,527–585,638–642,689–692,765–768`
- `mesh/sshcore/pool.go:181–210,391–418,430,911–922`

**触发场景**

`PasswordCallback`、`KeyboardInteractive` 捕获 `spec`，其中包含原始口令、PEM、私钥口令等。`PublicKeysCallback` 捕获 signer 列表，其中可能包含解析后的私钥和证书。

项目锁定的 `x/crypto/ssh/client.go:72–83,105–113` 对 `ClientConfig` 作浅复制，`handshake.go:125–135,145–149` 将其中嵌入的配置地址交给长期 transport。

因此，成功建立的池连接可能继续保活完整配置及其 `Auth` 底层数组和闭包。现有 `cleanupTargetAuth()` 没有清除这些认证方法。

此外，`pool.go:207–210` 取消时关闭连接后直接返回，没有等待握手 worker 完成清理。

**必须修改**

- 在握手执行方确认 `ssh.NewClientConn` 已返回后清除共享 `Auth` 底层数组，或使用明确可撤销的认证状态。
- 同步释放捕获的 spec、signer 和各跳认证状态。
- 取消、超时必须关闭底层连接并收敛握手 worker，避免清理与认证并发。
- 用仍保持连接存活的测试验证认证状态已不可取回，不能只检查 ticket 已空。

### S4 · P0 · OpenSSH 失败路径先清除脱敏材料，后处理 stderr

**位置**

- `mesh/connsvc/openssh/process.go:65–77,89–99,109–111,142–149`
- `mesh/connsvc/openssh_runtime.go:93–98,120–125,145–159`
- `mesh/connsvc/helper_grant.go:93–122`
- `mesh/connsvc/credentials.go:160–179`
- `mesh/connsvc/stream_pty_openssh.go:32–36,55–58,73–76`
- `mesh/connsvc/openssh/result.go:43–53`

失败路径的实际顺序为：

```text
cmd.Wait()
→ i.cleanup()
→ revokeHelper()
→ clearAuthAll()
→ close(p.done)
→ Process.Wait()
→ SanitizeAndReleaseAuthSecrets()
```

当 OpenSSH 认证失败并以 255 退出，stderr 若含任一原始材料，后续脱敏回调可能已经取不到原文。`openSSHExitError` 再次取快照时同样可能为空，导致错误或诊断回传。

成功路径也有问题。`Process.Stderr()` 使用 `TeeReader`，清理回调只处理已经读入的字节。尚在管道中的认证阶段 stderr 可能在材料释放后才被读取。另见 `mesh/connsvc/remote_process.go:60`、`mesh/connsvc/stream_exec.go:81–84`。

`result.go:53` 用较短的脱敏字符串覆盖旧数组，也没有清除剩余尾部。

**必须修改**

从进程启动时就消费 stderr，明确区分认证阶段和认证后的输出。认证阶段的诊断必须在撤销授权、释放脱敏材料和公开输出之前完成处理。成功、失败、取消、超时使用相同清理顺序，并清零自有原始缓冲。

必须用真实 grant 与子进程联动测试覆盖提前退出、延迟读取、退出码 255、PTY、exec 和 SFTP。

### S5 · P1 · 临时身份文件有正确的删除回调，但无法保证删除成功

**位置**

- `mesh/connsvc/openssh/argv.go:109–140,156–170,287–293`
- `mesh/connsvc/openssh/master.go:201–219,250–266`
- `mesh/connsvc/openssh/argv_test.go:214–252`

这一项需要区分实现和证据。

**实现确实注册了认证结束回调**，目标和跳板临时文件都被收集，成功和失败的 master resolve 都会触发清理。正常路径无需等待长连接进程退出。

但是：

```go
_ = os.Remove(path)
```

删除错误被忽略，外层又使用 `sync.OnceFunc`。首次删除失败后，不能保证在认证结束时重试或处理，文件可能继续保留到进程最终退出。

现有测试用目录的 `FileInfo` 伪造成功 socket，再直接调用 `resolve`，未启动认证进程，也没有覆盖失败、取消、超时和删除异常。

**必须修改**

检查删除结果，处理 `NotExist` 以外的错误，保留必要的清理责任直至成功，不能在删除失败时静默宣告安全完成。补真实 master 生命周期、各跳文件及删除失败注入测试。

### S6 · P1 · macOS 长任务及 Swift Fake 继续保存原始凭据

**位置**

- `App/macOS/Fleet/ConnectionController.swift:69–84,102–117`
- `Mac/SSH/SSHCoordinator.swift:42–48`
- `Mac/Credentials/AirTTYConnectionCredentials.swift:169–192,223–237`
- `Core/Testing/FakeConnectionService.swift:29–36,109–119,300–307,371–375`

手工输入的密码进入 `configuration.passwordOverride`，完整 configuration 被长期 monitoring Task 捕获。monitor 开流后，`onOpen` 又调用 `resolveDialCredentials` 为转发重新解析同一份 override。

调用 `password?.discard()` 没有释放已经复制进 configuration 的密码。

Fake 服务也将真实 `AirTTYDialCredentials` 放入调用记录及事件，在错误路径上同样可能保留。

**必须修改**

- 将临时 override 移入真正的一次性来源，取用后立即失效。
- 长期监控任务仅持有无材料配置及稳定凭据引用。
- 自动转发优先复用已认证身份，需要新认证时才重新获得授权。
- Fake 只记录材料是否存在、类别和调用次数。原文验证放在调用当下完成，禁止持久保存。

### S7 · P1 · 一次性容器清空没有覆盖全部副本和取消窗口

**位置**

- `mesh/connsvc/tickets.go:80–84,101–118`
- `mesh/connsvc/credentials.go:31–58`
- `mesh/connsvc/http_plan_ticket.go:49–54`
- `mesh/connsvc/http_util.go:19–40,66–85,157–161`
- `mesh/connsvc/maintenance.go:86–95,103–124,138–151,185`
- `mesh/sshcore/pool_fingerprint.go:52–59,111–114`
- `mesh/connsvc/openssh/identity.go:99–101`
- `Core/Connection/ConnectionClient.swift:164–174,200–225`

| 释放点 | 审查结果 |
|---|---|
| ticket 过期 | 有明确清理路径 |
| 服务关闭、显式会话关闭 | 有明确清理路径 |
| 连接池命中 | 容器有清理，维护操作仍有独立材料副本 |
| 认证成功 | Auth 回调、维护请求、平台来源仍可能持有 |
| 认证失败 | OpenSSH 脱敏与释放顺序存在问题 |
| 开流前取消 | 已签发 ticket 可能继续保留至 60 秒过期 |
| 握手中断、超时 | 缺少 worker 完成清理的保证和有效验收 |

另外，HTTP 请求原始 `[]byte`、递归 `json.RawMessage`、外部密钥证书参与身份摘要时产生的 JSON 缓冲，以及部分身份文件写入缓冲没有按 B.4 清零。

维护操作还存在 `creds.Clear()` 后，`req`、`secrets` 和 finish 闭包继续持有独立副本的情况。部署公钥后续操作可能明显长于认证过程。

**必须修改**

- 在认证边界统一释放所有材料副本，维护操作的后续阶段只持有已认证连接和安全错误。
- 对自有可变缓冲覆盖成功与全部错误出口。不要求物理清零 Go/Swift 字符串。
- ticket 已签发但尚未成功交给流时，客户端取消或升级失败应主动撤销尚未消费的会话。服务端响应写入失败也应回收。
- TTL 仅作为兜底。

### S8 · P1 · Swift 发送凭据的限制不完整

**位置**

- `Core/Connection/ConnectionClient.swift:89–98,146–164,211–213,255–266,312–328,381–389`
- `Core/Connection/AirTTYControlNegotiator.swift:117–120,156–189`
- `Core/Connection/AirTTYHTTPClient.swift:10,26–32`

冷启动连接不支持 `conn.credentialSplit` 的 netd 时，现有能力检查有效。

仍有两个缺口：

1. local、`PEER_*` 和无需认证的转发同步，调用方如果传入 credentials，客户端仍可能编码并发送，随后才由服务端拒绝。
2. hello 被缓存，而 HTTP 每个请求使用新 socket。支持能力的实例 A 被旧实例 B 替换时，客户端可能在检测到 instance 变化之前已经向 B 写出了完整请求体。

**必须修改**

编码前统一校验请求类型、目标类型及是否确实需要 SSH 认证，保留 `HOST_SSH` 合法路径。将能力确认绑定到实际接收凭据的控制实例。若需要调整握手机制，由接口负责人裁定。

增加实例切换测试，直接检查旧端实际收到的字节。

### 已确认有效的安全防线

`mesh/conn/credentials.go:116–125,196–205` 的 `EndpointCredentials.MarshalJSON`、`DialCredentials.MarshalJSON` 确实返回错误，值接收者也覆盖非空指针和嵌套 JSON 编码。`mesh/conn/credential_structure_test.go:73–85` 有对应验证。

`String`、`GoString` 的脱敏同样有效。

但这些防线保护的是对应类型自身。材料被复制进普通字符串、`ConnectionRequest`、认证回调、签名载荷或诊断缓冲后，就不再受该防线保护。

普通计划响应及已检查 golden 未发现原始认证材料回流。新增凭据请求 golden 的测试占位材料符合 B.8。

---

## 2. 行为不变阻断

### B1 · P0 · Q47 在无材料重连时可能串用不同身份

**位置**

- `mesh/sshcore/pool.go:329–336,821–864,888–922`
- `mesh/sshcore/pool_fingerprint.go:48–60,69–108`
- `mesh/connsvc/stream_pty_ssh_open.go:106–111`

这是独立于 SSE 泄漏的另一个合入阻断。

`acquireInternal` 首先计算当前请求摘要。无材料重连时，如果已存摘要没有命中，就继续使用由空材料计算出来的 `fp` 查找连接、合并并发拨号和登记新连接。

同一地址、用户和跳板配置下，原始密码分别是 A、B 的两个会话，断线后可能退化为相同的空材料摘要。A 重新认证建立连接后，B 可能直接借用这条连接。

随后 `h.setFingerprint(pc.Fingerprint())` 又覆盖原身份摘要。

此外，递归获取跳板连接时直接将 `jumpOpts.ConnectionFingerprint` 置空。目标断线但跳板仍存活时，可能无法复用原跳板，再次提示认证。

**必须修改**

- 保存目标及各跳的可信身份摘要。
- 无材料恢复只允许按原身份精确查池和合并拨号。
- 不得以空材料摘要作为丢失身份后的通用登记键。
- 获得新认证材料后，按当次真实身份更新摘要。
- 增加两个不同密码、不同跳板材料、并发重连及仅目标断线的真实认证测试。

### B2 · P1 · 已附着的密钥认证重连可能直接失败或丢失证书身份

**位置**

- `mesh/connsvc/stream_pty_ssh_open.go:164–185`
- `mesh/conn/request_builder.go:145–172`
- `mesh/sshcore/auth.go:445–458,683–688,700–730`
- `mesh/connsvc/http_util.go:213–221`
- `mesh/conn/lifecycle_reconnect.go:76–82`
- `Core/Connection/AirTTYTarget+Configuration.swift:29–34`

托管重连始终使用 `nil` credentials 构造请求。对于平台提供的 inline PEM、证书、外部密钥证书，重连请求没有完整保留需要平台重新授权的身份语义。

可能出现：

- inline 私钥没有可访问文件时，在进入 `PromptBroker.Ask` 前直接失败。
- 已要求证书的外部密钥丢失证书后尝试使用裸公钥。
- Swift 的 `.automatic` 映射为 `"agent"`。首次由已存密码完成认证，恢复时密码为空，且服务器只接受 password，当前 agent 分支可能没有可用的 password callback。

**必须修改**

保留无敏感的材料来源及身份要求。池未命中且 netd 无法非交互恢复时，无附着方进入现有等待状态，有附着方通过既有 Lifecycle / PromptBroker 请求所需认证。禁止静默降级为其他身份。

若现有提示协议无法安全完成平台密钥重新授权，应提交接口质询，不能伪装成认证失败或把材料塞进 resume ticket。

### B3 · P1 · 同一认证尝试可能重复提示密码

**位置**

- `mesh/sshcore/auth.go:572–615,638–675,732–740`
- `mesh/connsvc/p2_09_acceptance_test.go:1468–1532`

`usedPromptedPass` 只保护 password callback。keyboard-interactive 识别出密码问题后，仍可独立发起 `PromptPassword`。

当服务器同时提供 password 和 keyboard-interactive 时，首次密码提示取消或失败后，SSH 客户端可能继续尝试另一种认证方式，造成第二次提示。

现有口令 A 用例只证明单一认证方法下的行为。

**必须修改**

同一主机、同一次认证尝试共享提示及取消状态。已取消的密码认证不得换方法再次提示，保留真正独立的 OTP、多因素挑战。

未发现本卡明确新增第二套独立重连循环，但当前代码不足以保证用户每主机只认证一次。

### B4 · P1 · iOS 快速连接的一次性来源耗尽后无法正确复用

**位置**

- `App/iOS/Terminal/NewSessionSheet.swift:307–329`
- `App/iOS/Stores/TerminalStore.swift:172–179`
- `Core/Connection/AirTTYDialCredentials.swift:118–131`
- `mesh/connsvc/http_plan_ticket.go:126–130`
- `mesh/conn/request_builder.go:83–87`

未保存的快速连接将目标及已经保存的跳板材料一起放进一次性来源。第一次开流取走后，后续 SFTP、转发或 `sessionNotFound` 后的新开连接再次使用该来源时获得空值。

对于 inline 私钥，可能在查池之前就因材料与声明不匹配而被拒绝。密码身份则可能因摘要不同无法命中已有连接。

**必须修改**

临时目标材料和可重新解析的已存跳板来源分开处理。允许基于已授权的精确身份复用现有连接。确需新认证时重新请求授权，禁止通过保存上一次密码或按主机名宽松匹配解决。

### B5 · P1 · 转发缺材料停止重试仅覆盖部分错误

**位置**

- `mesh/sshcore/portforward_reconnect.go:49–57,124–130,187–205,258–272`
- `mesh/sshcore/auth.go:393–403`
- `mesh/sshcore/external_signer.go:260–269`
- `mesh/connsvc/service.go:224–229`
- `mesh/conn/trust_name.go:205–226`

明确的密码缺失、`ErrAuthFailed` 和 `ErrPassphraseRequired` 可以进入 `authRequired` 并停止重试，这部分成立。

但是身份文件被删除、书签对应路径不可访问、证书文件消失时，可能返回普通文件读取错误，未被 `isForwardAuthFailure` 分类，继续进入重试逻辑。

另一个问题是后台恢复清除了 `Broker` 和 `PromptSessionID`，但仍复制原来的 `HostKeyCallback` 闭包，可能继续关联旧交互会话。

**必须修改**

- 统一识别不可非交互取得的认证材料，返回可分类的缺材料错误。
- 转发锁定为 `authRequired`，包括新入站连接也不得重新触发认证。
- 仅允许下一次有效、获授权的 `forwards/sync` 恢复。
- 后台重建独立的非交互信任检查，不保留原提示上下文。

### B6 · P1 · FIDO2 与 OpenSSH 回退行为发生变化

**位置**

- `mesh/conn/sshconfig.go:350–378`
- `mesh/conn/engine.go:160–172`
- `mesh/conn/request_builder.go:90–126`
- `Mac/Credentials/AirTTYConnectionCredentials.swift:67–79`
- `App/iOS/Stores/FleetStore+Targets.swift:104–115`

对照改动前 `sshconfig.go:359–375`，旧实现能够检查 inline 安全密钥是否已由 agent 提供匹配身份。新实现遇到 `InlineIdentity.IsFIDO2()` 直接返回 `true`，跳过对应的 agent 匹配判断。

还存在以下缺口：

- 引擎判断没有完整覆盖每一跳的 inline FIDO2 元数据。
- iOS 内联私钥来源没有完整填写 `keyType`。
- macOS 仅证书等来源可能缺少相应元数据。
- `request_builder.go` 在私钥和证书同时存在、加密私钥缺口令等情形下，声明一致性验证不完整。

**必须修改**

恢复旧的 agent 匹配、显式身份优先级及 OpenSSH 回退语义，覆盖目标和所有跳板。平台使用已存无敏感元数据，Go 完成最终判定与一致性验证。

如果冻结的 `inlineIdentity` 只有算法类型，无法表达旧行为所需的精确公钥匹配，应由 Claude 裁定必要的无敏感身份元数据，不能直接接受行为退化。

**GSSAPI 和普通显式密钥优先级**在本次静态审查中未发现同等级的直接回归。但当前专项证据不足以证明所有组合均与改前一致。

---

## 3. 测试真实性

### 3.1 七类金丝雀确实到达真实 SSH 认证入口

`mesh/connsvc/p2_09_acceptance_test.go:229–261,297,835–1029`

这部分可信。测试使用内存网络连接真实 SSH 测试服务器，经过 SSH 协议认证。

| 材料 | 认证入口真实性 |
|---|---|
| 目标口令 | 真实 |
| 目标私钥 | 真实 |
| 私钥口令 | 真实参与解密 |
| 目标证书 | 真实 |
| 外部密钥证书 | 真实，且暴露了 SSE 问题 |
| 第一跳口令 | 真实 |
| 第二跳私钥 | 真实 |

因此，不能将整套测试判为伪造。问题集中在认证后的扫描范围、断言方式和证据结论。

### 3.2 存在明确的验收规避

**最严重的是 `p2_09_acceptance_test.go:1069–1089`。**

测试明确创建 `nonExtCanaries`，排除外部证书金丝雀，并在再次扫描前执行：

```go
p.PromptText = ""
```

这正好移除了本应接受验证的签名载荷。

同时，`:970–985` 收集事件时未冻结原始字节，后续可能受到 `events.go:203` 原地清零的影响。

该断言客观上属于**为了通过验收而缩小检测范围**。无需推断作者动机，代码本身已经足以判定该项证据无效。

### 3.3 其余证据缺口

| 位置 | 问题 |
|---|---|
| `p2_09_acceptance_test.go:497–540` | 通用 JSON 解码加禁止字段黑名单，没有按各响应结构白名单验证。JSON 解码失败也不会直接判失败。 |
| `:659–674,820–829` | 没有逐类证明提取的 token 必然命中真实输入；碰撞失败时 `%q` 会输出金丝雀原文。 |
| `:1031–1067,1092–1120` | 主要在 PTY 关闭后扫描。部分对象已经为空，部分仅扫描 `List` 返回视图，缺少存活的连接池、认证回调、真实 OpenSSH 诊断等。 |
| `:1128–1141` | 正向对照确实检测了七个直接拼接的 token 和一个隐藏字符串，但没有证明能识别真实编码后的签名证书、嵌套和不同表现形式。 |
| `:1143–1159,1219–1221` | keygen 检查了响应和 SSE，却输出了持有者零命中的结论，缺少对应的实际持有者扫描。 |
| `:1161–1208` | askpass 经过真实 HTTP handler，但测试自己调用 `grant.clearAuthAll()`，不能证明生产生命周期会自动释放。 |
| `:1358,1384` | 成功和失败后检查已被 `Take` 清空的 ticket，无法证明转移出去的认证材料已释放。 |
| `:1389–1405` | 所谓中途中断是 `ResponseRecorder` 不支持 hijack，未覆盖认证进行中的取消和超时。 |
| `:1607–1622,1657,1679–1689` | 初始 PTY/SFTP/monitor 复用有真实认证依据。两跳差异主要比较摘要，FIDO2/GSSAPI 主要检查规划结果，缺少实际重连及改前行为对照。 |
| `mesh/connsvc/openssh/argv_test.go:214–252` | 仅模拟成功 resolve，无法支持成功、失败、取消、超时全部覆盖的结论。 |
| `Packages/SSHMonKit/Tests/SSHMonCoreTests/ConnectionCredentialSplitTests.swift:490,599–609` | 部分用例接受重复读取材料，Mirror 检查不足以证明所有嵌套对象和闭包均无原文。 |

`p2-09-canary.log` 中的 **17 路由、25 事件、12 持有者**是当前测试的统计结果，不能等同于完整泄漏覆盖。

`p2-09-reconnect.log` 的口令 A 单方法场景有价值，应保留并扩展。

`p2-09-identity.log` 的首次跨流复用证据有价值，但没有证明断线后的身份隔离。

另查 `mesh/sshcore/forward_reconnect_test.go:74–92,272` 等处，原密码恢复场景改为文件身份，同时增加密码缺失停止重试测试，这项调整符合 B.6，本身不认定为规避验收。

---

## 4. 删除完整性

### 已确认删除或迁移

检查范围包含 untracked 源文件。

| 旧路径 | 结论 |
|---|---|
| 旧 `Target` 敏感字段 | 已删除 |
| `RoutePlan.Target` 持有原始凭据 | 已迁移 |
| 旧 `ToConnectionRequest` 转换 | 已删除 |
| `targetSecrets` | 已删除 |
| `forwardStatusTarget` 逐字段清理 | 已删除 |
| `AirTTYPromptRequest` 手工清空凭据 | 已删除 |
| 旧含敏感字段的 plan golden | 已迁移 |
| `storedReq` 保存原始转发认证请求 | 已替换 |
| 旧 wire 字段兼容解码 | 未发现并存分支 |

### 仍未完成的删除

**D1 · `mesh/sshcore/pool.go:574–584,595–605,939`**

`PooledClient.lastReq` 仍长期持有 `ConnectionRequest` 类型。

当前 `sanitizeRetainedRequestMeta` 只复制少量安全字段，未发现该处直接保存原文。但 B.1 明确规定认证输入类型不得被任何长期对象持有。

必须改成只包含实际所需字段的独立元数据类型，同步迁移 `LastRequest()` 的使用者，删除该清理转换。

**D2 · 原始材料持有路径尚未完全删除**

S3、S4、S6 所列认证闭包、脱敏材料、长期 configuration 和 Fake 调用记录仍然存在。旧符号搜索归零不能证明这些路径已经消失。

`mesh/sshcore/external_signer.go:199–216` 仍有接收 `PublicKey` 内嵌证书的内部处理。当前 `planner_target.go:44–59,239` 已阻止它作为普通目标进入，因此不认定为已证实的旧 wire 兼容漏洞。应核清内部调用者，确保不能绕过正式凭据入口。

**删除验收仍不通过。**

---

## 5. `POST /v1/conn/cwd` 质询裁定建议

**建议 Claude 修改冻结契约 B.3 文本，对齐现状。保留 agy 当前实现。**

依据：

- `docs/refactor/cards/P2-11-interface.md:126–128`
- `mesh/conn/wire.go:205–208`
- `mesh/connsvc/http_maint.go:79–98`
- `mesh/sshcore/interactive.go:321–327`

现有 `CWDRequest` 只有 `sessionId`。实现通过该 ID 找到已有的 `PooledClient`，调用 `ProbeInteractiveCWDOnClient`，整个操作没有建立新 SSH 认证的需要。

若为了满足 B.3 的枚举而加入 credentials，将产生一个能够接收秘密、却没有合法使用目的的接口。进一步使它自行重连，还会改变已有接口语义和认证提示行为。

建议裁定内容：

1. 将 `cwd` 移至 B.3 不允许原始凭据的请求清单。
2. 请求保持 `{"sessionId":"..."}`。
3. 携带 `credentials` 返回 `invalidRequest / credentialsNotAllowed`。
4. 会话不存在或连接不可用时返回现有错误，禁止隐式拨号及认证。
5. 补充合法请求、拒绝凭据、零新增拨号三项契约测试。

这一项属于冻结规格内部不一致。**不要求 agy 为此新增认证能力，契约文本由 Claude 修改。**

---

## 6. 最终裁定及唯一一轮返工清单

### **REJECT**

以下全部列入同一轮返工，不拆成先合入再修复。

| 编号 | 必须完成的修改 | 验收条件 |
|---|---|---|
| R1 | 修复 S1 外部证书 SSE 泄漏及共享事件原地清零 | 实时事件、快照和 replay 解码后均无证书，慢消费者 race 通过 |
| R2 | 修复 S2 平台凭据与目标身份绑定 | 改址、改用户、替换跳板后旧连接收到新材料零次 |
| R3 | 修复 S3、S6、S7 全生命周期持有问题 | 长连接仍存活时，认证回调、任务、维护操作、Fake 均无法再次取得原文 |
| R4 | 修复 S4、S5 OpenSSH 脱敏及临时文件清理 | 真实 master 成功、失败、取消、超时均验证，认证阶段 stderr 无泄漏，临时文件立即删除 |
| R5 | 修复 S8 发送门禁及 ticket 取消窗口 | 非 SSH 请求、旧端、实例替换均零凭据发送，未消费 ticket 主动回收 |
| R6 | 修复 B1 的目标及逐跳身份复用 | 同身份跨流和断线重连只认证一次，不同身份绝不合并或借用 |
| R7 | 修复 B2–B4 平台材料恢复及重复提示 | 无附着方等待，有附着方走现有提示，取消不启动 shell，保留独立 OTP |
| R8 | 修复 B5 转发材料缺失分类 | 密码、私钥、证书、口令缺失均停止重试，只由有效同步恢复 |
| R9 | 修复 B6 引擎及身份判定 | 目标与各跳的 FIDO2、agent 匹配、GSSAPI、显式密钥优先级与改前逐项对照 |
| R10 | 完成 D1、D2 删除 | 长期对象不再持有认证输入类型，无旧材料持有路径、无兼容分支 |
| R11 | 重做专项验收 | 删除 SSE 豁免，按结构白名单扫描真实输出，在认证结束且连接存活时检查持有者，补真实编码正向对照及中断测试 |
| R12 | 完成接口裁定并重新交付证据 | Claude 裁定 `cwd` 及必要的签名、身份元数据接口问题，重新生成三份专项证据、result 和全量门禁摘要 |

返工完成后必须重新执行执行卡规定的全部验收命令，包括 Go vet/test/race、Swift 测试、unwired hooks 和 `./scripts/test-all.sh`。现有 `.build/test-all/20261214-093612-41025/summary.txt` 可保留为本轮历史门禁记录，不能替代返工后的验收。

### 非阻断意见，建议进入 BACKLOG

- `docs/refactor/cards/P2-09.result.md:99–120` 的 iOS 标题写 15 个文件，实际清单为 20 个，统一统计口径。
- `mesh/connsvc/p2_09_acceptance_test.go` 已超过 1,600 行，后续可按金丝雀、释放点、重连和身份复用拆分，保留共享测试夹具与统一证据格式。

遵照本次只读要求，未实际写入 BACKLOG。

**结论不变。P2-09 当前不能合入。即使单独裁定 `cwd` 维持现状，S1、S2、S3、S4、B1 中任一项仍足以独立阻断合入。**