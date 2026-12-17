# P2-09 · D4a 共享客户端 provider 事件通路（部分完成）

2026-12-17，按调度「省额度规则」在首个编译通过的子段停止。**D4 未验收，当前不具备业务联调条件。**

- 主代理修改 SSHMonCore/Connection 下的 AirTTYControlProtocol、AirTTYControlNegotiator、AirTTYConnectionHTTP、AirTTYSSEReader、ConnectionSSEWireTypes、ConnectionEventWireTypes、ConnectionEventStore、AirTTYPromptPresenter、ConnectionClient，新增 AirTTYProviderEvents。控制面改用 2.0，基线移除 conn.authGrant、conn.authOutcome，强制 conn.credentialSplit、conn.credentialProvider。每个客户端以同一实例头登记 events?provider=1 和应答。删除公共 SSE 对游标提示的解码和快照提示夹具。无 id 的三类定向事件不推进公共游标。
- 事件层按活动请求、epoch、快照有效性回调、目标与有序跳板、端点、修订和 need 检查。静默读与交互分离，静默读限时 5 秒，退出时取消。已提交的密码按 flight、attempt、端点和 prompt 匹配 authResult，一次确认。promptClosed 不确认。
- 主代理新增 P209ProviderEventTests，修改 ConnectionScriptPrimitives、ConnectionEventSocketTests、ConnectionInvariantTests、ConnectionControlNegotiationTests 和 ConnectionControlNegotiationRecoveryTests。wire 子代理新增 AirTTYProviderWire.swift、P209ProviderWireTests.swift，核对 Go 的 credential、authResult、五种材料、四种否定应答。Go 与 golden 未改。

## 测试（Packages/SSHMonKit）

- RED `swift test --filter P209ProviderEventTests`，旧端仍为 1.0，缺失 provider 时未正确报告缺失能力。
- GREEN `swift test --filter 'P209Provider|ConnectionEventSocketTests|ConnectionControlNegotiationTests.testEpochReplacement|ConnectionControlNegotiationRecoveryTests|ConnectionInvariantTests.testSection8PromptAnswer'`，编译通过，24 项、0 失败。含 socket 收发、重连与快照、异步读取取消、拒绝外来请求、错 attempt 和重复确认。证据为上述可复跑测试。全量 SSHMonKit 留待 D4 最后一次执行。

## 剩余与风险

1. 当前实际 SSE 和应答已接通，活动请求由测试注入。生产 ticket、test、deploy-key、forwards.sync 尚未登记新请求，旧授权门仍要求 Go 已删除的能力，SSH 业务将被阻断。下一段优先迁移无材料请求、注册与结束、实时账号及完整父链校验、按端点读取和交互期限。保留 SFTP 就绪、取消、epoch 与禁止重放。
2. 删除 Grant、Lease、旧能力常量、Offer/Handle、退役窗口、leader/waiter、全链预读、authOutcome 和旧错误路径。迁移 Fake、旧授权测试及 golden 注册表，完成 §9。
3. 接入 App/Shared/InProcess 的候选保存与释放，拆开存储版本和认证修订，完成全量验收。契约无新增疑问。部分旧类型仍被归属外的 Testing/FakeConnectionRequests、FakeConnectionHandlesAndServices 和 SSHMonSSHMac 引用，删除时需协调文件归属。

## D4b · 生产业务迁移与验证（2026-12-17）

**D4a 的生产阻断已解除。** 主代理将 PTY、exec、SFTP、监控、test、deploy-key、forwards.sync 接入 `AirTTYProviderOperation`。SSH 请求先登记实例与活动 ID，再发目标声明，静默按端点和 need 取材，校验账号、父链、修订及取消状态。纯恢复、本地和 peer 不取材。业务结束释放来源，跨 socket 迟到的 authResult 仅保留已提交候选的标识与确认通道，最长 5 秒。已核实密码缺失时首次保存只推进写版本，替换才轮换认证修订。冷加载复用已持久化的有效修订。

- 删除 AuthGrant/Lease、证明头、leader/waiter、退役授权、409 重试、DialCredentials、authOutcome、旧认证帧和 FakeAuthProtocolNetd。流子代理迁移 AirTTYClientPTY、StreamHandles、ClientSFTP、SFTPWaiter 和 socket 测试，保留就绪、取消、epoch 和禁止重放。Fake 子代理迁移四个 FakeConnection 文件和旧协议测试。wire 子代理迁移五个模型文件及 golden 注册表，覆盖 Go 的 146 个 JSON。提示测试子代理迁移去重和输入队列夹具。Go 与 golden 未改。
- RED → GREEN 覆盖 HTTP 先于 authResult、首次持久化、跨重启修订。定向 `swift test --filter 'P209ProviderBusinessTests|testFirstPersistenceChangesStorageOnly'` 等通过。真实 netd 空账号拒绝登记，测试临时 session 加无令牌账号后，PTY、exec 和错密码通过。`./scripts/check-unwired-hooks.sh` PASS。
- 包级仅一次，Go 1.25，`GOFLAGS=-buildvcs=false GOPROXY=off`，在 Packages/SSHMonKit 执行 `swift test --skip 'testGitRunner|testGitHubCLIParsingBackoffAndSanitization|testSubprocessCancellationAndStaleStatusGenerationInvalidation'`，**766 通过，0 失败，1 跳过**（未构建 SSHMonAskpass）。按禁令排除 4 个启动 Git 的测试，未运行 Git。临时日志 `/private/tmp/sshmon-d4b-package.log`。
- **D5 边界**：SSHMonSSHMac 与 App 仅适配签名。App 改动通过语法解析，未构建 App。平台修订持久化（含无既存修订的 macOS 记录）、实际密码存储及旧 App/Tests 调用方仍需 D5 接线验证。空账号 provider 的产品行为需协议侧确认。
