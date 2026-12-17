**APPROVE（P2-09 R1 + R2 完成）**

**1. P0-4 已闭合。** 符合契约 §6 及 fix2 裁定第 87 行。以下路径均相对 `mesh/connsvc/`。

- `openssh/identity.go:19–21`、`openssh/argv.go:361–370`：显式密码跳板启用 VERBOSE，每跳使用独立私有 FIFO，隔离认证证明。
- `openssh/stderr_stream.go:117–157`、`openssh/master.go:245–254`：提交 master 前逐端点验证，`none`、证明缺失或重复均拒绝。
- `http_internal.go:207–216`、`helper_grant.go:125–136`：全部验证通过后，按端点索引及实际供密的 prompt ID 一次性确认。
- `openssh_password_proof_test.go:50–95,157–177`、`openssh/argv_test.go:180–204`：覆盖单跳、双跳、任一跳 `none` 拒绝且零确认，以及目标证明不能替代跳板证明。

**2. 未发现本次改动引入新的 P0/P1。** 按契约第 88 行分级，无新增必修项。

本次仅做只读核对，沿用所报 direct、mas 双 PASS 门禁结论，未重跑测试。