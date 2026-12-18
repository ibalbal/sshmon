# P2-09 pull fix1 · F-Go

九项已实现，定向复测通过。**全量竞态验收未通过**。按额度约束只跑一次全量，修复后仅做定向复测。仅改 mesh 与本报告，未运行 git、test-all 或 Swift。

## 修复与 RED → GREEN 证据

| 项 | 改动、删除与用例（路径相对 mesh） |
| --- | --- |
| 1 P0-2 | sshcore/pool_{scope,lease} 统一 Enter/Exit，锁内封闭，锁外等在途启动再关闭。connsvc 的 OpenSSH、PTY、mux 转发、SSH 会话、SFTP 与首写共用准入，移除启动前后分散检查及 SFTP 二次登记，锁外回收进程。connsvc/pull_start_test.go 真实 sshd + 已连接 master，检查后作废从进程、命令均启动变为两者均无。TestStartupPinSealsBeforeWaiting 验证另一顺序。 |
| 2 P0-3 | netd/{daemon_startup,state_tx}、connsvc/business 将惰性检测改为事件推进账号代次、锁外 DisconnectAccount。netd/conn_account_test.go 真实 sshd 登出与 A→B→A 从无请求仍存活变为传输关闭。 |
| 3 P0-4 | connsvc/openssh/identity 移除显式密码的交互回退，禁用公钥和键盘交互。identity_password_test.go 实际 ssh 客户端从零问登录成功变为密码被拒后失败，交互次数 0。 |
| 4 P1-B | sshcore/pool_{flight,ops}、conn/{prompt_events,prompts} 按候选提示 ID 记供材者，提交后发确认，删除 leader 手动回报。TestProviderHandshakeHandoff 从漏报变为 A 退出后 A 0、B 1。 |
| 5 P1-E | connsvc/maintenance_*、sshcore/portforward、netd/local_forwards 将切换和强关分开。规划失败保留错误状态。OpenSSH 取消监听，每个 master 最多保留一个排空所有者至传输关闭。TestForwardReplacementDrain、TestMeshLocalForwardDrain 从旧入口可连或旧流 EOF 变为拒新且旧流仍可收发，含先退役再跨引擎。 |
| 6 P1-G | connsvc/control_protocol 按 hello 绑定实例类型，删除 provider 决定域的逻辑。TestHelloDeterminesSSHReuseDomain 覆盖 App 无 provider、CLI 有 provider 及恢复。旧 v2 有实例省略类型按 app，无实例逐次隔离。scripts/e2e/lib/conn.sh 已声明 cli/e2e，internal/testkit/e2e 增加断言。 |
| 7 P1-H | sshcore/pool_lease、connsvc/openssh 用可解除的登记替换只追加资源表。TestShortForwardResourcesReleased 从保留 10001 个引用变为 1 万次 direct-tcpip 短连接和会话关闭后为 0。 |
| 8 P1-D | connsvc/http_retire、sshcore/pool_retire 共用锁内匹配退役，覆盖复用域和跳板。TestHTTPRetireRecord、Validation 从 404 到通过。POST /v1/conn/servers/{serverId}/retire 传当前无材料 ConnectionTarget，含各级修订，成功 204。 |
| 9 P1-F | ptyhost/host、connsvc/stream_pty_hosted 用 Host 代次前缀及 1024 个外部 ID 墓碑，删除终止与丢失共用错误。TestHostedPTYTerminationSurvivesDetachUntilRestart 同代从 sessionNotFound 改为 sessionTerminated，重启后仍为 sessionNotFound。 |

## 验收与待办

- 仓库根目录加载 scripts/lib/go-toolchain.sh 并执行 sshmon_use_go_toolchain "$PWD"。mesh 下 Go 1.25，go vet ./... 通过。根目录 scripts/e2e/selftest.sh PASS。
- go test -race ./... **FAIL**，29 包通过。失败涉及 connsvc/openssh 两个进程夹具缺 owner、mobile 旧断言期待跨账号提示仍有效、sshcore 监听器值不可比较导致 panic。已补夹具、验证旧提示取消与新代次成功执行、改用指针包装。
- 修后 go test -race -count=1 -run 精确选取上述失败用例与关联转发用例通过。最终 AIRTTY_P209_REQUIRE_REAL_SSHD=1 定向复测 mobile、connsvc/openssh、connsvc、netd、sshcore 全通过，含 TestP209RealSSHDIdentity、TestAccountEventsCloseDirectSSH、TestRealSSHDInvalidateBeforeMuxStart。全量仍待下一轮门禁确认。
- conn/WIRE.md、conn/testdata/contract 已同步。Swift 后续需接第 8、9 项与 golden。无其他契约质询。
