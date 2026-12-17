# P2-09 D5a · macOS 与未登录账号 · 2026-12-17

**结论**　已修复已知失败，修后定向 35/35 通过。唯一一次 macOS 全量为 FAIL，按用户要求未重跑全量。

- macOS 在首次发放快照前补齐并保存旧主机、跳板修订。按记录轮换，身份材料更新覆盖绑定记录。首次保存沿用已接受候选的修订，替换、部分写入与账号切换使旧确认失效。Mesh 升级同步 HostState。
- provider 按端点、父链、修订和 need 读取 Keychain、文件、SE 证书，保留 agent 路径，核对证书完整指纹。ssh_config 手输密码或口令先由 netd 解析别名。删除编辑时销毁终端、关闭连接的逻辑，转发按新配置同步。主动断开停止重连并按记录作废旧键，普通退出保留托管会话。
- 未登录 SSH 原可用。主仓快照 `.build/snapshots/p2-09-rework1-final.diff:15155`、`mesh/connsvc/http_plan_ticket.go:31–48` 无登录门，`mesh/netd/agent_local_pty_control.go:32–55` 可返回空 UserID。统一 requestAccount 取 local，保留 hook 错误与账号代次隔离，无需改 http_events.go。
- 删除旧测试对 authCoordinator、authorizationLedger、revokeAuthorizations、grant 结果及公共密码提示的依赖。分工（省略 .swift）为 provider 改 SSHMonSSHMac/Credentials 下 AirTTYConnectionCredentials、SSHConnectionConfiguration+Target、AirTTYExternalSignMac、SecureEnclaveKeyManager；local 改 mesh/connsvc/{business,pull_business_test}.go；mactests 改 P209{Closure1App,MacMaterialWrite,Rework1MacAuth,Rework1MacCaller,R2MacCaller}Tests、AirTTY{NetdKillTests,ConcurrentAuthenticationScenario,MASRemoteProbe}。主代理负责 App/macOS 接线、P209PullMacTests、HybridSSHEngineAndOperationsTests、MeshHostSSHAppTests+MonitoringAndUpgrade 与 SettingsTokensAndSafeSaveTests。

## 验证
- Go 1.25 在 mesh 执行 `go test -count=1 ./connsvc -run '^(TestPullSignedOutProvider|TestPullTicketAccountSwitch|TestPullParticipants)$'`，3 项通过，0.603 s。修前未登录登记失败。
- `bash scripts/build-netd-fixture.sh "$PWD/.build/d5a-fixture"` 成功。使用 `xcodebuild -project SSHMon.xcodeproj -scheme SSHMon -configuration Debug -destination platform=macOS -derivedDataPath .build/XcodeDerivedData CODE_SIGNING_ALLOWED=NO test`，定向追加 `-only-testing:SSHMonAppTests/<类或方法>`。本地日志前缀 `.build/d5a-`。red7/8/9/10/11、real2 复现修订、取材、编辑、断开、转发、账号与别名缺陷；green6.log 27/27 通过。
- macos.log 全量 421 项，417 通过（含 6 项真实 netd），1 项旧本地 PTY 跳过，3 项失败。修正持久化修订断言、跨通道测试共用注册表及 Mesh 升级状态后，verify.log 定向 HybridSSHEngineAndOperationsTests、MeshHostSSHAppTests、P209{PullMac,MacMaterialWrite,R2MacRegistryIdentity}Tests，35 项全部通过，含原 3 项。

**边界**　硬件 SE 签名与真实 OpenSSH ProxyJump 未实测。无手输的 ssh_config 别名沿用 D4 端点匹配，解析前后地址不同时仍有拒答风险。iOS 条件分支与全量双轨门留后续。无新增契约裁定请求。
