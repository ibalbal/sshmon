F-Go 9 项已实现，已按要求写入[修复报告](docs/refactor/phase-2-evidence/p2-09-pull-fix1-go.md)。

- `go vet ./...`、e2e 自测、真实 sshd 专项通过。
- 全量 `-race` 首次运行失败，已修复并通过定向复测。遵守额度限制，未重复跑全量，完整验收仍待确认。

未运行 git、test-all，未修改 Swift。已停止。