# P2-09 pull D3b · Go 删除审计与真实 sshd

**PASS**。仅执行 D3 第 3 项，未运行 git。Go 1.25，Go 命令在 mesh 下执行。门禁退出码见 `.build/d3b/status.log`。

## 删除审计

- `rg -n -g '*.go' -g '!*_test.go'` 分组检查 AuthGrant、authOutcome、Offer、授权 Handle 与请求头、旧能力、needsSSHAuthorization、DialCredentials、请求 credentials 字段及全链预读、复制和组装符号。两组均为 0 匹配（rg 退出 1）。完整表达式、同名 Handle 逐项核对与旧测试符号结果见 `.build/d3b/audit.log`。普通 HTTP、PTY 和系统句柄不属授权协议。OpenSSH helper 进程令牌与单端点按需材料保留。
- 主代理删除 conn/credentials.go 未使用的 EndpointCredentials.IsEmpty、Clone、Secrets，清理 sshcore/{auth_identity_decl,portforward_reconnect}.go 过时注释，改写 connsvc/p2_09_rw1_cp4_sshd_test.go。
- conn 与 sshcore 审计代理修改 conn/p2_09_rw1_k1_wire_test.go 和 sshcore/p2_09_{r1_redo_adapter,r1_redo_pool,r1_redo_identity,rw1_cp2_pool,rw1_adapter,c1_pool_waiter,rw1_outcome}_test.go。删除空壳 r1AwaitFlightWaiter，用参与者加入和取材屏障验证恢复不能换身份、缺修订独立认证，按端点核对密码确认。
- 其余包审计代理删除 connsvc/p2_09_rw1_adapter_test.go 的 rw1Constraint、rw1ConstraintEqual，修改 connsvc/p2_09_{rw1_p11,rw1_cp2,release}_test.go。直接比较 AuthDeclaration，在替换文件前冻结原声明，清理无主夹具。未发现其他空壳授权测试。

## 真实 sshd 与最终验证

`AIRTTY_P209_REQUIRE_REAL_SSHD=1 go test -race -count=1 -timeout 45s -run '^TestP209RealSSHDIdentity$' -v ./connsvc` 通过，无 SKIP。[专项日志](p2-09-pull-real-sshd.log) 记录本机 sshd -i 回环夹具结果。

1. 首次拨号等待三路业务加入。PTY 就绪、监控收到样本、SFTP stat 成功，1 次 TCP 拨号、1 条密钥 A 认证成功记录。
2. 关闭传输后 PTY 恢复一次，原 AuthIdentity 相等，sshd 确认 A。推进修订并换为 B 后，旧 PTY 仍能回显，两次新 exec 共用 B 连接。
3. 保持 B 修订但换回 A，恢复返回 authRequired，未发布替代连接。主动 evict 后等待 PTY 退出，旧票据与原业务恢复均被拒绝，0 重拨、0 活跃传输。

`go vet ./...`、`go test -race ./...`、仓库根目录 `scripts/e2e/selftest.sh` 均退出 0。日志为 `.build/d3b/{vet,race,selftest}.log`。本段无未完成项或契约疑问。
