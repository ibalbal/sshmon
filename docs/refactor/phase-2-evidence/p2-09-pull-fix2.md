# P2-09 pull fix2 · 2026-12-17

四项均已修复，定向验证通过。未运行 Git、读取 .git、提交或运行 test-all。

| 项目 | 修复前复现 → 修复后结果 |
| --- | --- |
| 1 · 恢复 | 附着 PTY 在 SSE 中断时进入 failed，冷启动 resume 缺 requestId。现在 PTY、监控、转发在取材无法投递时释放本次拨号，发出 authRequired(credentialsRequired)，等待同实例登记。原修订退役即退出。转发虚拟时钟推进 1 分钟，恢复尝试从 4 次降到 1 次。Swift 冷启动登记新活动，附着时读取 0 次，后续定向取材 1 次。 |
| 2 · 作废 | SSH 服务端不回答 tcpip-forward 时登出超时。现在锁内封闭、取消作用域、等待 pin、关闭传输。真实 SSH 夹具验证 1 秒内返回并关闭两条旧传输。 |
| 3 · 转发 | 同引擎切换认证失败曾导致旧流 EOF，17 跳规划失败仍显示活跃。排空与强关独立管理。Swift 在原队列发送无目标的启用规则，netd 停止新入站并返回 invalidRequest，界面显示本地错误。旧流仍可回显，显式关闭可终止。 |
| 4 · 实例 | 未握手实例原可收到 HTTP 200。删除默认 App 域，未知非空实例返回 invalidRequest。连接自测夹具在 hello 绑定原实例 ID。 |

**改动归属**（含对应测试） 主代理负责 conn 的 provider 等待、connsvc 恢复、sshcore 退役与转发时限、e2e 握手、SSHMonKit 和 macOS。pins 负责 sshcore/pool_scope、pool_lease、pool_retire 的取消顺序和 openssh/forward。drain 负责 sshcore/portforward 和 connsvc/maintenance_forwards 的排空。instance 负责 connsvc/control_protocol、business 的实例校验和 netd、mobile 夹具。

**定向验证** 本地日志在 `.build/p209fix2/`。按用户限制未跑全量 `./...`。

- Bash 加载 `scripts/lib/go-toolchain.sh` 后执行 `sshmon_use_go_toolchain "$PWD"`，Go 1.25.14，`GOFLAGS=-buildvcs=false`。mesh 下 `go vet` 和 `go test -race -count=1 -timeout=120s -run 'Test(Provider|Pull|SSHCoreReconnectWhileDetached|SSHMonitorReconnectsOnSameStream|P209PasswordAReconnectScenario|SSHPTYReconnect|Forward|Scope|ExternalScope|StartupPin|PortForwardLocalRemoteAndDynamicSOCKS5|HTTPOpenSSHForwardGolden|UnknownInstanceRequiresHello|HelloDeterminesSSHReuseDomain|SSEProvider|ConnPeerPolicyDenialHTTPErrorBody|RuntimeConnectSSHExecAndPrompt|RuntimeControlProtocol|ControlProtocolHello|HelloRequiresExplicitClientKind)'`，conn、connsvc、connsvc/openssh、sshcore、netd、mobile 六包全过（go.log）。`scripts/e2e/selftest.sh` PASS（e2e.log）。
- `swift test --package-path Packages/SSHMonKit --skip-update --filter 'P209Provider(Lifetime|Event|Business|Wire)Tests|ConnectionCredentialSplitTests|AirTTYTerminalAttachment(Recovery|AuthDedup)Tests'`，40/40（swred.log、swgreen.log）。
- `xcodebuild -scheme SSHMon -destination platform=macOS CODE_SIGNING_ALLOWED=NO test`，用 -only-testing 选择 SSHMonAppTests 的七个 P209 类，51/51（macred.log、macgreen.log）。使用 .build/p209fix2 下链接工作区源码的临时工程，跳过本地签名同步和构建脚本中的 Git 路径探测，原工程及脚本未改。

## 第二阶段

第 5–8 项均已先复现后修复。第二阶段的本地日志位于 `.build/p209fix2/`。

| 项目 | 复现与修复结果 |
| --- | --- |
| 5 · 退役乱序 | C3 已生效后，迟到的 C2 原会使真实 C3 连接失效。现在快照与退役请求携带正整数 `publishSeq`，netd 在池锁内按账号、代次和记录 ID 更新最大值并退役。迟到及重复请求返回 204，C3 可继续借用。WIRE 和两端 golden 已同步。 |
| 6 · 迟到的 C1 | 同路径换证后，旧目标和旧跳板都曾重新获得有效快照。Swift 在读取元数据前记录顺序，先校验整条链，再更新各记录声明。迟到的首次观察、旧目标及仅序号过期的快照均被拒绝。序号分段预留到 UserDefaults，重建分配器并跨过预留边界后仍递增。 |
| 7 · peer 终止 | 同代终止原返回 sessionNotFound。现在复用 ptyhost 墓碑，附着、观察、接管都返回不可重试的 sessionTerminated，shell 总启动次数为 1。未知 ID 仍返回 sessionNotFound。 |
| 8 · OpenSSH | 真实 NoClientAuth 服务原能提交密码 master。现在显式 password 通过 VERBOSE 认证 stderr 验证实际方法，none、缺行、截断、冲突均拒绝提交。密码成功时仅确认对应 prompt，证明原文在脱敏前清除。托管 PTY 与普通进程共用校验。 |

**定向验收**（按用户要求未跑全量）

- Go 1.25.14 沿用第一阶段工具链。七包 `go vet` 通过，`go test -race -count=1 -timeout=90s -run` 过滤 HTTPRetire、契约 golden、PeerPTY、墓碑、OpenSSH 证明和托管生命周期等。conn、connsvc、connsvc/openssh、sshcore、netd、ptyhost 通过，proto 编译通过且无匹配测试（phase2-go.log）。`scripts/e2e/selftest.sh` PASS（phase2-e2e.log）。
- `swift test --package-path Packages/SSHMonKit --skip-update --filter 'P209RetireTests|P209R2|P209Rework1K9|P209Rework1K1RevisionTests|P209Provider|P209Closure1CoreTests|ConnectionGoldenRoundTripTests|ConnectionUnknownFieldTests'` 87/87（phase2-swred.log、phase2-seqred.log、phase2-swgreen.log）。沿用第一阶段临时工程及 xcodebuild 参数，macOS 七个 P209 类 51/51（phase2-macgreen.log）。
- 主代理负责 SSHMonCore 的发布序号、绑定、目标、退役请求和测试。retire 负责 mesh/conn、connsvc/http_retire、sshcore/pool 的退役与契约。peer 负责 netd/pty_inbound、connsvc_hooks、ptyhost/attach、proto/stream_open。proof 负责 connsvc/openssh、helper_grant、http_internal、stream_pty_openssh 及测试。未运行 Git、读取 .git、提交或运行 test-all。

## 门禁回归

对照 `.build/test-all/20261217-220315-60458/` 的失败日志，三项原回归均已修复。复测日志位于 `.build/p209fix2/gate/`。

1. **Apple 行数门禁**。将材料轮换和跳板依赖更新移至已有的 `AirTTYCredentialBinding+Mutations.swift` 扩展。主文件从 503 行降到 447 行，扩展 174 行。direct 和 mas 行数检查均通过。临时脚本跳过需调用 Git 的跟踪文件 IP 扫描，原脚本未改（`standards-direct.log`、`standards-mas.log`）。
2. **内联私钥恢复**。旧用例等待 PTY 终止帧，与契约 §8 的保留会话、发布可恢复状态冲突。仅调整 `mesh/connsvc/p2_09_r1_regression_test.go`，用生命周期事件和 `synctest.Wait()` 验证 authRequired(credentialsRequired)、无重试计时、不复用旧私钥。同实例重登只取材一次，原流收到第二代 shell 输出。定向 `go test -race ./connsvc -run '^TestP209R1B2InlinePrivateKeyReconnectClassifiesAuthRequired$' -count=1` 及完整运行中的 connsvc 均通过。
3. **HOST_SSH 相等性**。失败日志中两个目标只差本地 observedSeq（12486 和 12484），该值未编码。修正 `ConnectionTargetModels.swift`，从目标和跳板的相等与哈希计算中排除观察顺序，保留绑定层的顺序校验。未改 macOS 原断言。新增集合去重、编码及证书差异断言，修前两个集合均有 2 项，修后各 1 项。SSHMonKit 定向 17/17（`identity-red.log`、`identity-green.log`）。

**完整复测**

- macOS Direct Debug 沿用临时工程，用当前源码重建 netd 和 connection-ssh 夹具。运行一次 `xcodebuild -project .build/p209fix2/SSHMon.xcodeproj -scheme SSHMon -destination platform=macOS -derivedDataPath .build/p209fix2-dd CODE_SIGNING_ALLOWED=NO test`，无测试过滤。425 项中 424 通过、1 个已迁移的旧 forkPTY 用例跳过、0 失败，原 HOST_SSH 用例通过（`netd-build.log`、`macos-all.log`）。
- **Go 全量未通过**。Go 1.25.14 在 mesh 执行一次 `go test -race ./...`，未过滤。按禁用 Git 的要求设置 `-buildvcs=false` 并从测试 PATH 排除 Git。27 包通过，4 包无测试，5 包失败。cmd/airtty 3 项、diff 4 项、dispatch 1 项、netd 3 项、worktree 5 项共 16 项均在调用 Git 创建临时仓库时失败，无法验证其后续断言。未发现其他失败或数据竞争（`go-race-all.log`）。

未运行 Git 或 test-all，未提交。

## 跳板密码证明

**RED**　改实现前在 mesh 运行 `go test -vet=off ./connsvc -run '^TestOpenSSHJumpPasswordMethodProof$' -v -count=1`。真实 OpenSSH 经进程内 SSH 跳板连接私钥目标。跳板配置显式 password，服务端 `NoClientAuth=true` 接受 none，旧实现仍成功提交 master。正常密码跳板则缺少 prompt 确认。

**修复**　目标与跳板共用显式 password 的 `LogLevel=VERBOSE` 配置。每个密码跳板通过 `-E` 将认证诊断写入独立的私有 FIFO，复用 `StderrPipeConsumer` 和 `consumePasswordProof`，不公开证明原文。提交 master 前逐一校验，任一端点缺行或方法不符即拒绝整条连接。全部通过后按跳板索引和目标索引一次性确认实际供密的 prompt。

**GREEN**　`TestOpenSSHJumpPasswordMethodProof` 单跳 none 被拒，正常密码仅确认该跳。两跳中任一跳为 none 均拒绝且零确认，两跳均为密码时分别匹配各自的 prompt ID。原目标用例通过。`TestMissingJumpPasswordProof` 验证目标的有效证明不能替代跳板缺失的证明。

Bash 加载仓库工具链，Go 1.25.14，`GOFLAGS=-buildvcs=false`。三项各跑一次，全部通过。mesh 下 `go vet ./...` 退出 0、无诊断，`go test -race ./connsvc/...` 两包通过（31.122s、3.189s），仓库根目录 `scripts/e2e/selftest.sh` PASS（含真实 OpenSSH）。日志在 `.build/p209fix2/jump-proof/` 下的 `vet.log`、`race.log`、`e2e.log`。
