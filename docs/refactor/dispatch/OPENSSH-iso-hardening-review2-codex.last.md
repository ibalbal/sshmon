Verdict: REQUEST_CHANGES
P0: 0 | P1: 0 | P2: 1

### P0（0）

未发现新增凭据泄露、环境串用或并发状态污染。端点、跳板及复用客户端均保留禁止 GSSAPI 委派的统一策略。

### P1（0）

**R1 P1 已关闭。** `mesh/connsvc/openssh/argv.go:118,180,203-207,237-255,259-281,327` 将主连接许可与会话环境分离。PTY 独立注入 `truecolor`，非 PTY 剥离宿主 `COLORTERM`，不依赖 `term` 是否为空。`isolation_test.go:403-505` 的六组真实复用测试覆盖原缺陷及反向泄露。

### P2（1）

**GSSAPI 能力探测使用被测结果作为跳过条件，可能静默掩盖隔离失败。**

`mesh/connsvc/openssh/isolation_test.go:52-63,69,82,138-142,166`

探测要求 `gssapidelegatecredentials no` 已经成立才启用相关断言。若支持 GSSAPI 的客户端未正确应用禁止委派选项，或探测命令异常退出，测试会直接返回 `false`，同时取消正对照和保护断言。

建议独立执行 `ssh -G -F /dev/null localhost`，按配置键是否存在识别编译能力。探测执行失败应报告错误，支持 GSSAPI 时必须执行全部正反断言。本机 OpenSSH 10.3p1 已验证默认配置可输出两个 GSSAPI 键。

### 工程纪律

`argv.go` **498/500 行**，符合硬限。生产实现未发现新增测试特例、双轨开关或重复状态。上述探测吞错仍需收紧。

本次严格只读，仅核对指定文件、`git diff -- mesh/` 及轻量 `ssh -G`。未重跑全量测试，未检查范围外的 `Invocation` 构造调用方。