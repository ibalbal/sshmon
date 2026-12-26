Verdict: REQUEST_CHANGES
P0: 0 | P1: 1 | P2: 1

### P0（0）

- `mesh/connsvc/openssh/argv.go:280-292,357,474-479` — 新建端点、各级跳板及复用客户端统一禁止 GSSAPI 委派，保留别名认证配置。`mesh/conn/engine.go:174-175` 的回退语义未变。
- 本机 OpenSSH 10.3p1 实测 `Match final all` 二次解析、`Match exec`、混合大小写、引号及多条 `SetEnv`，均未发现继承变量绕过。正对照有效。空 `COLORTERM` 不含 AirTTY 品牌标识，无别名非 PTY 不额外设置变量。

### P1（1）

**复用 PTY 的 `COLORTERM=truecolor` 缺少真实会话验证，存在主连接配置覆盖风险。**

`mesh/connsvc/openssh/argv.go:111-113,207,235-237,323`；`mesh/connsvc/openssh/isolation_test.go:223-253`

`MasterOnly` 或非 PTY 别名首连持有 `SetEnv COLORTERM=`，同时清空全部 `SendEnv`。复用 PTY 仅在复用客户端指定 `SetEnv=COLORTERM=truecolor`。现有测试使用模拟监听器和 `ssh -G`，没有经过实际 multiplex 会话建立，无法证明主连接向 B 发送的值。

复现建议：使用隔离的本地 sshd，允许 `AcceptEnv COLORTERM`，依次执行 `MasterOnly → PTY`、`Script → PTY`、`PTY → Script`，断言远端实际环境。若存在串用，由连接所有者统一隔离不同环境策略的主连接。

本次临时 Unix 套接字验证的授权请求失败，尚未实证远端行为。

### P2（1）

**测试假定所有 Linux OpenSSH 均编译了 GSSAPI。**

`mesh/connsvc/openssh/isolation_test.go:49-55,135-138`；`mesh/connsvc/openssh/argv_test.go:285-291`

当前仅检查可执行文件存在。未编译 GSSAPI 的 OpenSSH 无法满足相关 `ssh -G` 键值断言。建议独立探测 GSSAPI 支持能力，仅跳过不适用的认证断言，始终执行环境隔离测试。

### 工程纪律

`argv.go` 共 494 行，满足硬限。隔离策略归属集中，未发现新增生产测试特例、双轨开关或吞错。两份测试均无 `time.Sleep`，新增测试在执行 SSH 前替换真实配置 Include 路径，具备非空洞正对照。

本次严格只读，未修改仓库，未重跑重型门禁。