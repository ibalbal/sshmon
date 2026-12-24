# NETD-signal-early · netd 收到 SIGTERM 时，无论处于哪个阶段都要干净退出（Grok 执行，只改 Go）

**不要使用任何 MCP 工具、记忆工具、技能或子代理。**命令被拒绝时不要重试，直接继续下一步。

先读 `/Users/y/data/ios/sshmon/docs/refactor/cards/AGY-CODE-RULES.md`。工作区：`/Users/y/data/ios/sshmon-wt/daemon-timing`，这张卡与 DAEMON-handoff-timing 共用一个工作区。**只允许改 `mesh/` 下的文件**，App 目录不要动。不要运行 git，不要读 `.git`。所有命令都在前台运行，报告写完之前不要结束。

Go 一律用脚本固定的 go@1.25：`/opt/homebrew/opt/go@1.25/bin/go`。测试用 `./scripts/test-all.sh --only go`，定向测试用 `/opt/homebrew/opt/go@1.25/bin/go test -race -count=N -run <名字> ./mesh/netd/cmd/sshmon-netd/`。
- **如果 `go test` 需要 GOPATH 或 GOCACHE**，用工作区里的 `.build/gopath`、`.build/gocache`，具体做法照抄 `scripts/test-all.sh` 里的设置。不要写到 `~/go`。

## 现象与根因（Claude 读代码确认）
- 门禁 mas 20261224-141208-18048，go-race 中 `TestSecondDaemonExitsWithoutTouchingTheRunningOne` 失败（`single_instance_test.go:116`），报错 `daemon exit after SIGTERM: signal: terminated`。单独重跑 3 次失败 1 次。
- 根因：`mesh/netd/cmd/sshmon-netd/main.go` 先执行 `d.Start()`，这一步会公开控制 socket；第 191–192 行才 `signal.Notify(SIGINT, SIGTERM)`。测试先等 socket 能连上，再发 SIGTERM。如果 SIGTERM 落在这两步之间，进程会按默认动作直接被杀：不走 `Close`，不删 socket，状态不收尾。
- 产品影响：netd 刚启动时，launchd 要停它，或 App 退出，它都会不干净地退出。

## 要求（结构性修法）
- **信号处理在进程入口就装好**，早于 `NewDaemon` 等锁，也早于 `Start`。之后收到 SIGTERM / SIGINT，在任何阶段都能干净退出：
  - **等锁期间**：放弃等待，不接管状态目录，以 0 退出。要让 `NewDaemon` / `acquireStateDirLock`（`mesh/netd/state_lock.go`）能被取消，例如把 ctx 传进 Config 或参数；具体写法选最简单、最统一的。
  - **Start 期间或之后**：走 `d.Close()`，删掉 socket，释放锁，以 0 退出。
- 只保留一个信号所有者。删掉 `main.go:191–192` 那段晚装的 `signal.Notify`，不要新旧两套并存。
- 不要在测试里加 sleep，也不要让测试「等 netd 就绪后再发信号」来绕开问题。测试应当证明的是：任何阶段收到 SIGTERM 都能干净退出。

## 新增确定性测试
1. SIGTERM 发生在 socket 公开之后的那一刻：用现有测试的写法，等 socket 能连上之后立刻发送。连跑 `-count=50 -race` 全部通过，并断言退出码为 0、socket 已被删除。
2. SIGTERM 发生在等锁期间：先由一个实例持有锁，第二个实例用 `--lock-wait` 无限等待，此时向第二个实例发 SIGTERM。断言它以 0 退出、没有接管状态目录，第一个实例不受影响。

## 验证
- 两个新测试和 `TestSecondDaemonExitsWithoutTouchingTheRunningOne` 各跑 `-race -count=50`，全部通过。
- `./scripts/test-all.sh --only go`、`./scripts/test-all.sh --only standards` 通过。

## 报告
写到 `docs/refactor/cards/NETD-signal-early.result.md`，内容包括：
- 根因与改法（文件:行）；
- 删除了哪些符号；
- 测试命令与 summary 路径；
- 改动文件清单。
