检查点 4 Go 部分已完成，全部自查通过。

- 修复失去传输后仍能签票、同身份跨传输代次复用旧转发的问题。
- 补齐撤权、双实例隔离、跳板交叉借用及真实 sshd 专项测试。
- 全包 `-race`、`go vet`、文件大小检查、真实 OpenSSH E2E 均通过。

[检查点 4 报告](docs/refactor/phase-2-evidence/p2-09-r12-rw1-R1W-cp4.md) · [真实 sshd 日志](docs/refactor/phase-2-evidence/p2-09-r1-redo-real-sshd.log)

未改 Swift，未运行总门禁，未提交。已按要求停止。