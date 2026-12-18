已修复 OpenSSH 显式密码跳板的证明缺口。每跳独立验证，任一跳缺证明或方法不符即拒绝整条连接。成功后仅确认对应的 prompt。

RED 已复现，单跳、两跳及缺证明回归测试全部通过。

- `go vet ./...` 通过
- `go test -race ./connsvc/...` 通过
- `scripts/e2e/selftest.sh` PASS

已追加[跳板密码证明](docs/refactor/phase-2-evidence/p2-09-pull-fix2.md)证据。未运行 Git、读取 `.git`、提交或运行 test-all。