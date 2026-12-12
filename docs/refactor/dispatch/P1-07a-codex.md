你是 Codex，执行 AirTTY 重构任务 **P1-07a：查清 `TestOpenSSHInternalDialNativeProxy` 偶发失败的根因并修复**。

**执行方说明**
- HEAD 为本卡的派发提交，工作区干净。不要 commit，不要修改 P1-00。
- 允许修改：
  - `mesh/connsvc/**`、`mesh/conn/**`，只限根因所在之处；
  - `docs/refactor/phase-1-evidence/p1-07a-*`；
  - `docs/refactor/cards/P1-07a.result.md`。
- Go 构建和测试缓存放在 `.build/p1-07a*`。

## 现象
`mesh/connsvc/http_internal_darwin_test.go:25` 的 `TestOpenSSHInternalDialNativeProxy`，在 Go 全量测试中偶发失败，复跑通过。失败输出：

```
http_internal_darwin_test.go:54: helper response = "", error = signal: killed
```

失败日志见 `docs/refactor/phase-1-evidence/p1-05fr-go-initial.log`。

## 要求
1. **先复现**：用 `go test -run TestOpenSSHInternalDialNativeProxy -count=200 ./connsvc/`，再加并行压力（与 `./...` 同跑、`-race`、`-cpu=1,4,8`）。记录复现率和复现条件。
2. **找根因**，回答三个问题：
   - helper 进程是被谁杀掉的：测试自己的超时、context 取消，还是父进程退出时的清理？
   - 为什么没有响应：卡在 askpass 或控制 socket 握手、端口或文件竞争，还是全量测试时 CPU 争用导致的固定超时？
   - 这是测试本身的缺陷，还是生产代码（OpenSSH 内部拨号、helper 生命周期）的缺陷？如果是生产代码，用户会遇到什么现象？
3. **修复根因**：
   - 不得加长超时、加重试或加 `t.Skip` 来掩盖问题；
   - 不得用 `sleep` 等待；
   - 等待改由事件驱动，例如 helper 就绪信号或进程退出通知。
4. **验证**：修复后同样的压力跑 1000 次以上零失败，并跑 `cd mesh && go vet ./... && go test ./...`。

## 验收（写 `P1-07a.result.md`）
- 复现方法与复现率；
- 根因，附代码位置和证据；
- 修改说明，写明是测试缺陷还是生产缺陷；
- 修复后的压力测试输出和全量测试输出；
- 质询。
