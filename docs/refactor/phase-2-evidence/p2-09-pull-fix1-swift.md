# P2-09 pull fix1 · F-Swift · 2026-12-17

五项及 hello 追加项已实现。唯一一次 SSHMonKit 全量 **FAIL**，两条失败用例修后定向 2/2 通过。未运行 git、test-all，双轨门禁留主代理。

## 修复与确定性复现

- **P0-1**　SSHMaterialStorage、AppModel、SSHJumpChannelEditorSheet、Core 记录及 SSHMac/CredentialRevisionStore 按记录与修订写新 Keychain 键，配置携带字段版本，快照与读取视图释放后回收。迁移主机、跳板、身份、密钥、签名与确认，删除 saveManualJumpChannelSecrets、mutateMaterial、rotateStoredRevision 和展示层固定键保存回退。写 B 后注入中断，原 16 次并发读及冷加载均读 B，现均读 A。另覆盖单独持有快照延迟 GC、首次记住后原活动恢复。见 .build/f1-{macred,pinred,firstred,mac5,macfinal}.log。
- **P1-A**　ConnectionClient、ProviderEvents、EventStore、PTY/流句柄和 PTYSessionService 按业务持有登记，删除打开即注销，resume 沿用活动 ID。脚本传输从零供材恢复到一次，覆盖同实例在线、重连、监控、转发、删除。P209ProviderLifetimeTests 等 28/28。
- **P1-C**　AirTTYConnectionCredentials 去除解析地址三项比较，Core 与 iOS 区分拒读和已查无值。别名目标、跳板及拒读三项断言从失败到通过。见 .build/f1-{aliasred,combined}.log。
- **P1-D**　CredentialBinding 按声明推进代次，macOS / iOS 发布后 ConnectionClient+Retire POST 当前无材料目标，覆盖跳板。C1 拒读、拒开新业务，已有流保留。P209RetireTests 等 24/24。
- **P1-F / hello**　TerminalAttachment 将 sessionTerminated 收为正常结束，只有 sessionNotFound 走原重建分支。ControlNegotiator 声明 app，connsvc/control_protocol 删除缺类型默认，缺失从 200 改为 invalidRequest。同步控制协议测试及 golden 149 项。Swift 定向 5/5。上述分组见 .build/p209-{lifetime,retire,wire-*}-*.log。

## 验证与边界

- Go 1.25.14，mesh 下 go test -count=1 -run '^(TestHelloRequiresExplicitClientKind|TestControlProtocolHello|TestHelloDeterminesSSHReuseDomain|TestControlProtocolAfterAuthentication|TestRuntimeControlProtocol)$' ./connsvc ./netd ./mobile 通过。
- xcodebuild -project SSHMon.xcodeproj -scheme SSHMon -destination platform=macOS -derivedDataPath .build/XcodeDerivedData CODE_SIGNING_ALLOWED=NO test，-only-testing 选 P209 七组 50/50，最后两组复测 16/16。iOS 重建 SSHMonCore 后 bash App/Tests/Prototypes/run-ios-p209-r2.sh F9CCA35F-6EFE-4AE1-8461-5FB87CBC0255 .build/f1-ios 72/72（9 个重启点，补入 FleetCredentialVault+Types.swift）。bash scripts/check-unwired-hooks.sh PASS。见 .build/f1-{iosfinal,hooks}.log。
- swift test --package-path Packages/SSHMonKit --skip-update 共 782 项，1 项签名助手跳过，2 项失败（3 处断言）。ConnectionUnknownFieldTests 更新计数 134/63，ConnectionNetdIntegrationTests 夹具原误用 Go 1.24.3，加载 scripts/lib/go-toolchain.sh 并执行 sshmon_use_go_toolchain 后仅 --filter 两条失败用例，通过真实 netd。见 .build/f1-{kit,retest}.log。未重跑全量。
- macOS 以注入异常及重新加载模拟退出，未做进程强杀，未发布的孤立键不可由旧配置寻址。恢复测试限同一 App 实例重连。退役 HTTP 失败只记日志。mesh/conn/WIRE.md 旧默认文案超出授权范围，待同步。

## 门禁回归修复

1. provider 活动登记、恢复、确认及回收拆至 ConnectionEventStore+ProviderActivity.swift（70 行），主文件 460 行。单独执行 check-apple-standards.sh 第 3 节，超 500 行的 Swift 源文件为 0。其余章节未跑，脚本含 git 调用。
2. SSHMaterialDraft.persistedFields 统一空映射为 nil，保留显式删除标记。修正主机、跳板、身份与导入发布入口，保留 ServerDefinition 合成相等性及往返原断言。Direct 往返通过。
3. SSHConfigImport 先发布含修订的记录再创建会话，CredentialsStore 的私钥、身份和公钥元数据解析按配置选键。原测试按 UUID 查固定键与不可变修订契约冲突，改验固定键为空、会话读到私钥、重载可取材、删除后修订键消失。Direct、MAS 均通过。
4. MAS 首次启动嵌入式 daemon 时推进账号代次。此前 SSE 已在旧代登记，PTY 取不到密码，单测复现且无拉取事件。AirTTYInProcessRuntime 在首次建连前共享一次异步状态请求，待账号绑定后才开放控制连接。复测匹配 1 个活动、供密 1 次。诊断输出已移除，未改探针。

证据在 .build/f1-regression/。用源码构建 netd 及回环 SSH 夹具，按 test-all.sh 的 Debug 参数运行 xcodebuild -project SSHMon.xcodeproj -scheme SSHMon -destination platform=macOS -derivedDataPath .build/XcodeDerivedData CODE_SIGNING_ALLOWED=NO test。Direct 全量一次 **FAIL**（direct/mac.log，424 项中 422 通过，1 项因本地 PTY 已迁移跳过，1 项 Metal 跨会话偏好同步断言失败）。MAS 仅 -only-testing:SSHMonAppTests/MacAppStoreSandboxComplianceTests **8/8**（mas/mac.log，真实 PTY 回显，exec 退出 0）。Direct 未改渲染代码，单独复测 testMetalRendererPreferenceTogglePersistenceAndCrossSessionSync 通过（direct-metal/mac.log），未重跑全量。未运行 git 或 test-all。

## 账号代次与 provider

- Go 子代理修改 `mesh/connsvc/{business,http_events,events_test}.go` 和 `mesh/conn/prompts.go`。登记与账号推进共用锁，推进时摘下旧代订阅，锁外取消该代提示、关闭全部旧 provider 流。公共流和清理前已登记的新代流保持可用。
- 主代理修改 `ConnectionEventStore.swift`、`P209ProviderLifetimeTests.swift`、`AirTTYInProcessRuntime.swift`。复用 SSE 自动重连，由服务端按当前代次登记。重登记暂时失败时，新业务继续等待，沿用原 5 秒期限。删除 `MASConnectionTransport` 和首次建连前的状态请求。
- Go 1.25.14 在 `mesh/` 跑 `go test -race -run 'Test(SSEProvider|PullSignedOutProvider|PullTicketAccountSwitch|ProviderDisconnect)' ./connsvc ./conn`。RED 为旧提示未取消，GREEN 两包通过，覆盖同账号推进、两条旧流 EOF、新代供材。
- Swift `swift test --filter 'P209ProviderLifetimeTests|ConnectionEventBackoffTests|P209ProviderEventTests'`。RED 为 `Provider event stream unavailable`，GREEN **14/14**。终端打开时模拟同 epoch 旧流正常结束、重登记一次 503，新转发业务取材恰好一次。
- MAS Debug 仅跑一次 `SSHMonAppTests/MacAppStoreSandboxComplianceTests`，**8/8**。真实回环 SSH 收到 `airtty-mas-remote`，exec 退出 0。命令和日志见 `.build/account-provider/{mas.bash,mas.log,mas.xcresult,swift-red.log,swift-green.log}`。仅做定向验证。
