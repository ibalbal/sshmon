# NETD-signal-early 结果

卡的方案是把 `ctx` 放进 `Config` 或 `NewDaemon` 参数，让等锁可取消，并在进程入口只留一个信号所有者。采用的是 `Config.Context`：等锁只有 `acquireStateDirLock` → `lockWithin` 这一条路径，`nil` 在入口归一成 `context.Background()`（不可取消）。在进程里构造 daemon 的调用方不用改。代价是这个 `Context` 只取消等锁，不负责已经跑起来的 daemon；跑起来之后仍由 `runDaemonCmd` 用同一个信号 `ctx` 调用 `Close`。

## 根因与改法

`runDaemonCmd` 先 `d.Start()`（公开控制 socket），原先要到 Start 返回后才 `signal.Notify(SIGINT, SIGTERM)`。socket 已经能连上、Notify 还没装上的时候，SIGTERM 走默认动作：进程被直接杀掉，不 `Close`、不删 socket、不放锁。等锁在 `NewDaemon` 里，更在 Notify 之前，这一段收到 SIGTERM 同样不收尾。

现在 daemon 子命令一进来就装信号（`main.go:128`），早于 `NewDaemon` 和 `Start`。同一个 `signal.NotifyContext` 贯穿两个阶段：

- 等锁：`Config.Context`（`daemon_startup.go:40`）传进 `NewDaemon`（`daemon_startup.go:52`）和 `acquireStateDirLock`（`state_lock.go:45`）。`lockWithin`（`state_lock.go:81`）每轮先看 `ctx.Err()`，没抢到锁就 `select` 在 `ctx.Done()` 和 25ms 重试上。取消则返回 `context.Canceled`，不写 holder PID。若刚好在取消的同一刻抢到锁，先关掉 fd 再返回（`state_lock.go:68-70`），锁随 fd 释放，状态目录不换主人。`runDaemonCmd` 把这个错误当成正常结束（`main.go:183-186`），进程退出码 0。
- 已经拿到锁、尚未 `Start`：`Close` 后退出 0（`main.go:191-192`），socket 还没公开。
- `Start` 失败且信号已经到了：先 `Close`，再退出 0（`main.go:194-200`）。`Start` 自己的错误在没有信号时照旧返回。
- `Start` 成功之后：`select` 等这个 `ctx` 或 `ShutdownCh`（`main.go:211-214`），然后 `Close`（删 socket、放锁），退出 0。`--exit-with-parent`、二进制被替换（退出 76）仍走 `ShutdownCh`，没有第二条信号通道。

`runOpenSSHHelper`（`main.go:66`）和 `runStreamMetricsCmd`（`main.go:287`）各自的 `NotifyContext` 留着。它们和 daemon 是互斥的子命令，每个进程模式只有一个信号所有者。

## 删除的符号

没有删除导出符号。删掉的是 `runDaemonCmd` 里晚装的那一套：局部 `sigCh`、`signal.Notify(sigCh, SIGINT, SIGTERM)`、`signal.Stop(sigCh)`。

`acquireStateDirLock` 增加了第一个参数 `ctx`。调用点都在包内：`NewDaemon` 和 `state_lock_test.go`。没有旧签名残留。

```
rg -n 'signal\.(Notify|Stop)\(' mesh/netd/cmd/sshmon-netd/main.go
```

三处都是 `signal.NotifyContext`（helper、daemon、stream-metrics）。`signal.Notify(` 和 `signal.Stop(` 为零。

## 测试

定向测试在 `mesh/` 下跑（模块根在这里），Go 为 `/opt/homebrew/opt/go@1.25/bin/go`，`GOPATH`/`GOMODCACHE` 为 `.build/gopath`，`GOCACHE` 为 `.build/gocache`，`GOFLAGS=-mod=readonly`。

修复前的新用例没有留下失败日志：第一条测试命令未被执行。修复后的结果如下。

锁取消与原有等锁用例（`-race -count=1`）：

```
go test -race -count=1 -timeout 180s -run 'TestCancelledLockWaitDoesNotTakeTheLock|TestLockWaitForeverOutlastsAFiniteWaitAndTakesOver|TestSecondDaemonForStateDirFailsBeforeBindingSocket' ./netd/
ok  sshmon/mesh/netd  2.036s
```

三个进程用例各 50 次（一次 `-run` 三个名字，`-count=50` 对每个匹配测试各跑 50 次），最终源码上重跑：

```
go test -race -count=50 -timeout 30m -run 'TestSIGTERMAfterTheSocketIsPublishedExitsZeroAndRemovesIt|TestSIGTERMWhileWaitingForTheLockExitsZeroWithoutTakingOver|TestSecondDaemonExitsWithoutTouchingTheRunningOne' ./netd/cmd/sshmon-netd/
ok  sshmon/mesh/netd/cmd/sshmon-netd  274.978s
```

- `TestSIGTERMAfterTheSocketIsPublishedExitsZeroAndRemovesIt`（`single_instance_test.go:123`）：socket 能连上之后立刻 SIGTERM。断言退出码 0、socket 已删除。
- `TestSIGTERMWhileWaitingForTheLockExitsZeroWithoutTakingOver`（`single_instance_test.go:148`）：持有者先公开 socket，第二个 `--lock-wait=forever`。等到第二个进程打开了 `netd.lock` 且文件里的 PID 仍是持有者，再 SIGTERM。断言退出码 0、socket 仍是持有者的、锁 PID 不变，随后第三个 `--lock-wait=0` 仍以 75 被拒。
- `TestSecondDaemonExitsWithoutTouchingTheRunningOne` 同一命令里各跑了 50 次。
- `TestCancelledLockWaitDoesNotTakeTheLock`（`state_lock_test.go:112`）覆盖库内取消：已取消的 ctx 立刻返回 `context.Canceled`；阻塞在等锁中的调用被取消后不持锁，原持有者仍持有。

门禁：

- `./scripts/test-all.sh --only go`  
  summary：`.build/test-all/20261224-144044-45897/summary.txt`  
  选出的步骤全过：go-vet PASS，go-test 2132 passed / 0 failed，go-race 1230 passed / 0 failed，required-tests PASS。脚本总判 PARTIAL，因为 `--only` 未跑其余步骤。退出码 0，失败用例 0。
- `./scripts/test-all.sh --only standards`  
  summary：`.build/test-all/20261224-144302-53179/summary.txt`  
  apple-standards、data-isolation、unwired-hooks、go-file-size 全 PASS。总判同样是 PARTIAL（分步）。退出码 0，失败用例 0。

## 改动文件

- `mesh/netd/cmd/sshmon-netd/main.go`
- `mesh/netd/cmd/sshmon-netd/single_instance_test.go`
- `mesh/netd/daemon_startup.go`
- `mesh/netd/state_lock.go`
- `mesh/netd/state_lock_test.go`

未改 `App/`。未提交。

## 锁

没有新增 Go mutex。改的是状态目录的 flock 等待：`lockWithin` 在持锁之前等 `ctx`；抢到之后若 `ctx` 已取消，关掉该 fd（释放 flock），不调用 `writeLockHolder`，也不调用回调或别的包。持锁期间没有新增外部调用。

## 自查（AGY 第 2 节）

- 绕过所有权：无。信号只在 `runDaemonCmd` 入口登记一次；等锁的取消进到锁函数，不在调用点补判断来代替。
- 豁免与特例：无新布尔、无环境变量分支、无测试专用生产路径。
- 事后对账：无。
- 可选依赖 + 回退：`Config.Context == nil` 只在 `acquireStateDirLock` 入口换成 `context.Background()`。等待循环只有一个，都会 `select` `ctx.Done()`。Background 的 Done 不会就绪，所以「不取消」不是第二条锁实现。
- 吞错：等锁失败或放弃时 `_ = file.Close()` 沿用原失败路径（关掉 fd 就是放锁，关闭错误改变不了「未持锁」）。`Start` 失败和信号提前到达都返回 `d.Close()` 的错误，不再丢掉。
- 暂态拼凑：无新的中间状态。阶段差是「还没有 daemon」和「已经有 daemon」：前者不持锁退出，后者 `Close`。
- 测试补丁：没有用 sleep 换过信号窗口。socket 用例沿用 `waitForSocket`，连上后立刻发信号。等锁用例等到 waiter 打开 `netd.lock` 且 holder PID 没变再发信号。`TestCancelledLockWaitDoesNotTakeTheLock` 里的 150ms 是一次有限的 `acquireStateDirLock`，用来证明取消发生在等待循环之中；2s 是取消未被理会时的失败期限。

## 质询 / 未完成

无质询。未做全量 `./scripts/test-all.sh`（卡要求的是 `--only go` 和 `--only standards`）。修复前的 RED 输出没有记下来。
