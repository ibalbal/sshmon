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

## 返工 1

上一轮把可取消的等锁放进 `Config.Context`，nil 再回退成 `context.Background()`，并且 `Start` 失败后如果 `Close` 期间才收到信号会返回 0。返工改成：ctx 只作为 `NewDaemon` 的参数，用完即丢；`Start` 的错误一律向外返回；等锁的重试直接 `select` 上下文和 `time.After`；取消测试用 `synctest.Wait` 确认已经堵在重试里。没有在产品代码里加进程测试用的同步屏障。

`Start` 看不到信号 ctx（ctx 不进 `Daemon`）。所以「信号让 Start 半途停住」不会变成 `Start` 的返回值。采用的语义：`Start` 返回了错误就返回这个错误，哪怕此时信号已经到了；退出码 0 只发生在 `Start` 还没返回错误的时候——等锁被取消（`NewDaemon` 返回 `context.Canceled`，没有 daemon），或者锁已经拿到、`Start` 尚未调用时 ctx 已取消（唯一的 `defer` 里 `Close`，再返回 nil）。信号若赶在一次成功的 `Start` 进行中到达，走和运行中一样的退出：`select` 看到 ctx，`Close`，退出 0。

### 1. ctx 作为参数

删除 `Config.Context`（原 `daemon_startup.go:40`）。`NewDaemon(ctx context.Context, cfg Config)`（`daemon_startup.go:47`）把 ctx 只传给 `acquireStateDirLock`（`daemon_startup.go:51`），不写入 `cfg`，因此也不会进 `d.cfg`。

`acquireStateDirLock`（`state_lock.go:44`）删掉 `ctx == nil` 时换成 `context.Background()` 的回退（原 `state_lock.go:46-48`）。ctx 为空会在 `ctx.Err()` 处 panic。

调用点 60 处，全部迁完。`NewDaemon(` 命中 62 行：1 行是函数定义，1 行是 `e2e_integration_test.go:257` 的错误文案，其余 60 行都是调用。

- 进程入口：`main.go:173` 传入 `signal.NotifyContext` 的 ctx。
- 嵌入式引擎：`mesh_engine.go:103` 的 `startDaemon(ctx)` 在 `mesh_engine.go:107` 把 ctx 交给 `NewDaemon`。`ensureDaemon`（`mesh_engine.go:152`）和 `restartDaemon`（`mesh_engine.go:185`）把自己已有的 ctx 传下去。`EnsureDaemon` / `getDaemonForPeer` 没有调用方 ctx，仍用 `context.Background()`。
- 测试：有 `*testing.T` 的调用改成 `t.Context()`。

字段残留：`cfg.Context`、`Config.Context`、`Context context.Context` 在 `mesh/` 下无命中。`grep -rn "Config{" mesh | grep Context` 这条管道命令未被执行；同一行同时出现 `Config{` 和 `Context` 的，是 `NewDaemon(t.Context(), Config{...})` 这种新调用，不是结构体字段。`Context:` 在 `mesh/netd` 里只剩 `DialContext`、`NetDialContext`、`BaseContext`。

### 2. 不吞掉 Start 的错误

`runDaemonCmd`（`main.go:124`）改成命名返回值。`NewDaemon` 成功之后只注册一次 `defer`（`main.go:192-204`）调用 `d.Close`：`err != nil` 时保留原错误；`err == nil` 时才采用 `Close` 的错误，然后再看 `BinaryReplaced`（退出 76）。

`Start` 失败（`main.go:211-213`）直接 `return err`。信号若在这次 `Close` 期间才到，不再把结果改成 nil。`Close` 今天的实现固定返回 nil（`daemon.go:463`），所以这条路径实际送出的就是 `Start` 的错误。

信号在 `Start` 之前：`NewDaemon` 返回 `context.Canceled` 时还没有 daemon（`main.go:185-187`），返回 nil；已经有 daemon 但还没调用 `Start`（`main.go:208-210`）则靠同一个 `defer` 收尾后返回 nil。`--exit-with-parent` 和 `ShutdownCh` 仍走原来的 `select`（`main.go:223-225`）。

### 3. 计时器

`lockWithin`（`state_lock.go:91-95`）改为：

```go
select {
case <-ctx.Done():
    return ctx.Err()
case <-time.After(lockRetryInterval):
}
```

删掉 `time.NewTimer`、`timer.Stop` 和 `<-timer.C`。`state_lock.go` 里这三处都不再出现。

### 4. 确定性测试

`TestCancelledLockWaitDoesNotTakeTheLock`（`state_lock_test.go:113`）包进 `synctest.Test`。waiter 启动后 `synctest.Wait()`（`state_lock_test.go:144`）返回时，它已经堵在重试的 `select` 上（`flock` 带 `LOCK_NB`，立刻得到「锁被持有」，随后才堵在气泡内的 `ctx.Done()` 和 `time.After` 上）。然后再取消，第二次 `Wait`（`state_lock_test.go:161`）确认 waiter 已结束。真实 flock 可以放进气泡：它不长期停在系统调用里。没有改用 sleep。

`TestLockWaitForeverOutlastsAFiniteWaitAndTakesOver` 里的 150ms 仍是「有限等待必须走到截止时间」的断言，不是为了碰调度。

### 删除的符号

- 字段 `Config.Context`
- `acquireStateDirLock` 里 `ctx == nil` 回退到 `context.Background()`
- `lockWithin` 里的 `timer`、`timer.Stop`、排空 `timer.C`

没有新增导出符号。`NewDaemon` 的签名从 `NewDaemon(cfg Config)` 改为 `NewDaemon(ctx context.Context, cfg Config)`，旧签名无残留。

```
rg -n 'cfg\.Context|Context[[:space:]]+context\.Context' mesh/netd/daemon_startup.go
rg -n 'if ctx == nil' mesh/netd/state_lock.go
rg -n 'NewTimer\(lockRetryInterval\)|timer\.Stop' mesh/netd/state_lock.go
```

三处均为零命中。

### 测试

Go 为 `/opt/homebrew/opt/go@1.25/bin/go`（go1.25.14），`GOPATH` / `GOMODCACHE` 为 `.build/gopath`，`GOCACHE` 为 `.build/gocache`，`GOFLAGS=-mod=readonly`。模块根是 `mesh/`。

没有单独的修复前 RED 日志。`synctest` 用例是对着新的 `lockWithin` 写的，第一次 `-race -count=1` 即通过。

```
go test -race -count=1 -timeout 90s -run TestCancelledLockWaitDoesNotTakeTheLock ./netd/
ok  sshmon/mesh/netd  1.695s
```

`state_lock_test.go` 三个相关测试 `-race -count=200`：

```
go test -race -count=200 -timeout 30m -run 'TestCancelledLockWaitDoesNotTakeTheLock|TestLockWaitForeverOutlastsAFiniteWaitAndTakesOver|TestSecondDaemonForStateDirFailsBeforeBindingSocket' ./netd/
ok  sshmon/mesh/netd  51.296s
```

进程用例 `-race -count=50`：

```
go test -race -count=50 -timeout 30m -run 'TestSecondDaemonExitsWithoutTouchingTheRunningOne|TestSIGTERMAfterTheSocketIsPublishedExitsZeroAndRemovesIt|TestSIGTERMWhileWaitingForTheLockExitsZeroWithoutTakingOver' ./netd/cmd/sshmon-netd/
ok  sshmon/mesh/netd/cmd/sshmon-netd  274.228s
```

门禁（结论都是 PARTIAL，因为 `--only` 没跑其余步骤；退出码 0，失败用例 0）：

- `./scripts/test-all.sh --only go`  
  summary：`.build/test-all/20261224-150745-72075/summary.txt`  
  go-vet PASS，go-test 2132 passed / 0 failed，go-race 1230 passed / 0 failed，required-tests PASS。
- `./scripts/test-all.sh --only standards`  
  summary：`.build/test-all/20261224-150745-72073/summary.txt`  
  apple-standards、data-isolation、unwired-hooks、go-file-size 全 PASS。

### 改动文件

- `mesh/netd/daemon_startup.go`
- `mesh/netd/state_lock.go`
- `mesh/netd/state_lock_test.go`
- `mesh/netd/cmd/sshmon-netd/main.go`
- `mesh/mobile/mesh_engine.go`
- 测试调用点：`mesh/netd/daemon_restart_test.go`、`daemon_restart_confirm_test.go`、`daemon_status_test.go`、`snapshots_signal_test.go`、`local_forwards_lan_test.go`、`upgrade_architecture_test.go`、`machine_id_test.go`、`p2p_fastpath_test.go`、`peers_snapshot_pending_test.go`、`pty_windows_test.go`、`pty_sessions_test.go`、`pty_sessions_multi_test.go`、`host_ssh_test.go`、`security_netd_test.go`、`relay_only_test.go`、`relay_only_integration_test.go`、`conn_environment_test.go`、`net_prefs_test.go`、`netd_test.go`、`mesh/e2e_integration_test.go`、`mesh/connsvc/stream_pty_demo_test.go`、`mesh/internal/testkit/e2e/conn_selftest_test.go`

未改 `App/`。未提交。

### 锁

没有新增 Go mutex。`lockWithin` 在持锁之前等待；抢到之后若 ctx 已取消，仍是关掉该 fd 再返回，不写 holder PID。持锁期间没有新增外部调用。

### 自查（AGY 第 2 节）

- 绕过所有权：无。ctx 只活在等锁的调用栈上，不进 `Daemon`。
- 豁免与特例：无新布尔、无环境变量分支、无测试专用生产路径。进程测试没有同步屏障。
- 事后对账：无。
- 可选依赖 + 回退：删掉了。nil ctx 不再换成 `Background`。
- 吞错：`Start` 的错误不再因为收尾时出现信号而变成 nil。等锁失败时 `_ = file.Close()` 仍是原路径（关掉 fd 即放锁）。
- 暂态拼凑：无。拥有 daemon 之后只有一处 `Close`。
- 测试补丁：取消用例不再靠 150ms 碰调度。`synctest.Wait` 证明 waiter 堵在重试里。

### 质询 / 未完成（返工 1）

无质询。未做不带 `--only` 的全量 `./scripts/test-all.sh`。用户点名的 `grep -rn "Config{" mesh | grep -n Context` 管道没有跑成；字段是否还在，以上面的 `rg` 为准。

## 返工 1 补

上一张卡让 `restartDaemon` 把请求 ctx 一直传到 `startDaemon`。旧 daemon 已经 `Close`、新凭据已经写入之后，请求若在这两步之间取消，`acquireStateDirLock` 看到 `ctx.Err()` 就放弃，状态目录上只剩新凭据，没有 daemon。采用卡上的改法，没有另起设计：提交阶段才脱离请求取消；提交之前什么都还没改，取消仍然失败。

`restartDaemon` 在写入新凭据之后启动新 daemon（`mesh/mobile/mesh_engine.go:185-186`）改为 `startDaemon(context.WithoutCancel(ctx))`。注释写明：提交阶段不受请求取消影响。`context.WithoutCancel` 去掉的是取消和截止时间，值仍然从请求 ctx 继承。`beginDaemonChange` 仍用原来的 ctx（`mesh_engine.go:169`）：还没关闭旧 daemon 时，请求取消直接返回，不进入提交。`ensureDaemon` 的首次启动仍是 `startDaemon(ctx)`（`mesh_engine.go:152`）。其后的 `syncPeerDirectory` 仍用请求 ctx（`mesh_engine.go:195`），失败本来就被丢掉；要保住的是 daemon 本身。

### 测试

`mesh/mobile` 里没有调用 `restartDaemon` 的测试。`mesh/netd` 里的 `restartDaemon` 是另一个测试辅助函数，测的是二进制替换，不覆盖这条路径。因此没有新写用例。

已取消的 ctx 也到不了这一行：`beginDaemonChange` 在取走旧状态之前就看 `ctx.Err()`。调用入口已经取消时，旧 daemon 不会被关掉，`WithoutCancel` 不会执行。要打中的窗口是关闭之后、启动之前，现有测试没有能插在这两步之间的钩子。

定向竞态（模块根是 `mesh/`，所以包路径是 `./mobile/` 与 `./netd/...`）。Go 为 `/opt/homebrew/opt/go@1.25/bin/go`，`GOPATH` / `GOMODCACHE` 为 `.build/gopath`，`GOCACHE` 为 `.build/gocache`，`GOFLAGS=-mod=readonly`。

```
go test -C mesh -race ./mobile/ ./netd/...
ok  sshmon/mesh/mobile                 10.729s
ok  sshmon/mesh/netd                   55.825s
ok  sshmon/mesh/netd/cmd/sshmon-netd   23.900s
```

门禁：

- `./scripts/test-all.sh --only go`  
  summary：`.build/test-all/20261224-151801-92561/summary.txt`  
  结论 PARTIAL（`--only` 未跑其余步骤）。退出码 0。go-vet PASS，go-test 2132 passed / 0 failed，go-race 1230 passed / 0 failed，required-tests PASS。源码差异只有 `mesh/mobile/mesh_engine.go`。

没有新用例，所以没有单独的 RED 日志。

### 改动文件

- `mesh/mobile/mesh_engine.go:185-186`

没有删除符号。未改 `App/`。未提交。

### 锁

没有新增或修改锁。`WithoutCancel` 只换了传给 `NewDaemon` 的 ctx；等锁仍在 `acquireStateDirLock` 里完成。

### 自查（AGY 第 2 节）

- 绕过所有权：无。取消策略放在拥有提交的 `restartDaemon`，不在 `startDaemon` 或 `NewDaemon` 上加分支。
- 豁免与特例：无新布尔、无环境变量分支、无测试专用生产路径。
- 事后对账：无。
- 可选依赖 + 回退：无。提交前和提交后是同一条启动函数，只是 ctx 不同。
- 吞错：无新的吞错。`syncPeerDirectory` 的错误仍按原样丢掉。
- 暂态拼凑：无。
- 测试补丁：没有新测试，也没有放宽已有断言。

### 质询 / 未完成（返工 1 补）

无质询。未做不带 `--only` 的全量 `./scripts/test-all.sh`。未为 `restartDaemon` 新增测试，原因见上面。
