P1-03h 的 Go 实现已完成。SSHCore 和 OpenSSH ControlMaster 共用连接身份定义，旧车道已删除。真实 netd 测试确认，PTY、SFTP、监控和 exec 并发打开同一主机时，**TCP 拨号、密码认证回调和 SSE 密码提示各 1 次**。

`go vet ./...`、`go test ./...`、定向 race 测试和 `scripts/e2e/selftest.sh` 均通过。旧符号扫描仅命中 magicsock UDP 保留的 Darwin 服务类型常量。详见 [3h 交付记录](/Users/y/data/ios/sshmon/docs/refactor/cards/P1-03.progress.md:1160)、[Go 验收日志](/Users/y/data/ios/sshmon/docs/refactor/phase-1-evidence/p1-03h-test.log)和 [E2E 日志](/Users/y/data/ios/sshmon/docs/refactor/phase-1-evidence/p1-03h-e2e.log)。

**行数门禁是唯一待完成项。** `pool.go` 从 1334 行缩到 1302 行，门禁要求同步下调清单。临时清单已验证只改这一行即可通过。请确认是否授权更新原范围外的 [scripts/go-file-size-allowlist.txt](/Users/y/data/ios/sshmon/scripts/go-file-size-allowlist.txt)。