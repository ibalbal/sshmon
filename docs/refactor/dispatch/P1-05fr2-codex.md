你是 Codex，执行 AirTTY 重构任务 **P1-05 5f-r2：删除多余的全局状态读取锁**。范围很小，只删不加。

**执行方说明**
- 工作区中有 5f-r 尚未提交的改动，那是本卡的基础，**不要回退，也不要改动 Go 部分**。不要 commit。
- 允许修改的范围：`App/macOS/Mesh/**`、`App/Tests/**`、`docs/refactor/phase-1-evidence/p1-05fr2-*`、`docs/refactor/cards/P1-05.progress.md`、`docs/refactor/cards/P1-05.result.md`。
- 构建目录统一放在 `.build/p1-05fr2*`，测试结束后删掉用完的 xcresult。

## 问题（Claude 审查 5f-r，见 `P1-05.progress.md`）
- `MeshDaemonController+DaemonProcess.swift` 中的 `readStatusFromDaemon` 用手写的等待者字典 `statusReadWaiters`，把 App 内**所有**状态读取串成一条队列：
  - 事件触发的刷新；
  - 热升级前的 PTY 检查（`probeDaemonStatus(timeout: 1.2)`）；
  - `performEnsureDaemonRunningIfNeeded` 的探测；
  - 启动就绪检查。
- 后几项原本有自己的超时，现在可能要先排在一次 3 s 的读取后面，热升级和掉线恢复都会变慢。
- 卡里没有这个要求：合并读取已经由 `requestStatusRefresh`（带「待刷新」标记）完成。
- 另外，`startObservingDaemonLink` 的 `.down` 分支在 `ensureDaemonRunningIfNeeded` 之前先 `await statusRefreshTask?.value`，掉线恢复要多等一次读取。

## 要做的
1. 删除 `readStatusFromDaemon` 和 `statusReadWaiters`。
2. `probeDaemonStatus` 和就绪检查恢复为直接调用 `client.status(timeout:)`；`readDaemonStatus` 同样直接调用 `client.status(timeout: 3)`。
3. `.down` 分支删除等待 `statusRefreshTask` 的代码，直接调用 `ensureDaemonRunningIfNeeded`。观察循环结束时等待刷新任务的那一行，如果不再需要也一并删除；如果需要保留，在进度文件中写明理由。
4. `requestStatusRefresh` 的合并逻辑保持不变。
5. 测试：
   - 删除或改写只为验证全局排队而写的测试；
   - 新增一条测试：事件刷新被挂住期间，`probeDaemonStatus` 仍按自己的超时立即返回，不排在刷新后面；
   - 「50 个 revision 只读取 2 次」的测试和 Q51 双轨测试继续通过。

## 硬性要求
- 只删不加新机制：不得用别的锁、队列或标记代替被删的读取锁。
- 不得轮询，不得用 `sleep` 等待，不得用 `try?` 吞掉决定结局的错误，不 commit。

## 验收（写进 `P1-05.progress.md` 的「5f-r2（Codex）」一节）
1. `git grep -n "readStatusFromDaemon\|statusReadWaiters" App` 的结果为 0。
2. 新测试和合并测试的输出。
3. `TEST_RUNNER_AIRTTY_NETD_KILL_FIXTURE_DIR=$PWD/.build/p1-05ctr2/fixtures ./scripts/test-all.sh` 全绿。
4. 在 `P1-05.result.md` 的 5f 部分补一行 5f-r2。
