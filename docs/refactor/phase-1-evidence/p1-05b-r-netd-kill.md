# P1-05 5b-r · netd SIGKILL 端到端

2026-12-10，macOS 26.6，Xcode 27.2。直装版 macOS App 的 XCTest 宿主运行真实终端驱动、`ConnectionClient`、`UnixSocketTransport` 和 `MeshDaemonController`。测试为 netd 指定独立的临时状态目录和控制 socket，通过现有 ensure 启动并恢复守护进程。

## 复现

```sh
mkdir -p .build/p1-05b-r-e2e
export GOTOOLCHAIN=local GOSUMDB=off
export GOPATH="$PWD/.build/gopath" GOCACHE="$PWD/.build/gocache"
go -C mesh build -o ../.build/p1-05b-r-e2e/sshmon-netd ./netd/cmd/sshmon-netd
go -C mesh build -o ../.build/p1-05b-r-e2e/connection-ssh ../Packages/SSHMonKit/Tests/Fixtures/connection-ssh.go
export TEST_RUNNER_AIRTTY_NETD_KILL_FIXTURE_DIR="$PWD/.build/p1-05b-r-e2e"
export CLANG_MODULE_CACHE_PATH="$PWD/.build/xcode-module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$CLANG_MODULE_CACHE_PATH"
export CFFIXED_USER_HOME="$PWD/.build/xcode-user" SSHMON_SKIP_PREACTION_SYNC=1
xcodebuild -project SSHMon.xcodeproj -scheme SSHMon -configuration Debug \
  -destination 'platform=macOS' -derivedDataPath "$PWD/.build/XcodeDerivedData" \
  -clonedSourcePackagesDirPath "$PWD/.build/XcodeSourcePackages" \
  -packageCachePath "$PWD/.build/xcode-package-cache" \
  -disableAutomaticPackageResolution -IDEPackageSupportDisableManifestSandbox=YES \
  CODE_SIGNING_ALLOWED=NO ONLY_ACTIVE_ARCH=YES SSHMON_MAS_BUILD=NO SSHMON_SKIP_PREACTION_SYNC=1 \
  "CLANG_MODULE_CACHE_PATH=$CLANG_MODULE_CACHE_PATH" \
  -only-testing:SSHMonAppTests/AirTTYNetdKillTests test
```

测试打开一条指定 `local: true` 的本机托管 PTY 和一条连向回环 sshd 夹具的 SSHCore PTY。Go 将回环地址的直连路由标记为 `.lan`。两条 PTY 都产生输出后，测试核对守护进程为本轮创建的子进程，再向该 PID 发送 SIGKILL。测试传输只暂停建立新的 IPC，原有 PTY 和 SSE 接收真实进程退出产生的 EOF。两个终端进入重启状态后，从终端输入入口提交测试字节，再放行新 IPC。

## 观测结果

```text
P1-05b-r SIGKILL netd 25669 -> 26102, epoch HP4BZEFRTZ5PODISJQCLP5IBRL -> 62AYFQYZW3VP4MUG4MLCC24P4D: local and direct SSH reopened with retained output and replacement notice; local discarded 39 queued bytes; direct had no resumable input queue
Test Case '-[SSHMonAppTests.AirTTYNetdKillTests testRealDaemonKillRecoversLocalAndDirectSSHTerminalsWhenRequested]' passed (3.397 seconds).
```

| 场景 | 断开与恢复 | 输入 |
| --- | --- | --- |
| 本机托管 PTY | 旧 ID 随 netd 结束。App 自动打开新 ID，保留旧输出并插入「原会话已随连接服务重启结束，已打开新会话」。新 shell 返回恢复后标记。 | 停机期间排队 39 字节，续接失败后丢弃并显示「断线期间输入的内容未发送」。队列归零，丢弃的命令未在新 shell 执行。 |
| 回环 SSHCore | 原句柄无持久 PTY ID。App 自动打开新流，保留旧输出并插入同一提示。新 SSH shell 返回恢复后标记。 | 真实 EOF 时没有积压，终端在恢复期间关闭该句柄的输入，尝试输入的标记未到达新会话。已有积压在 EOF 时丢弃及提示由 `testUnmanagedTransportInterruptionOpensNewShellAndReportsDiscard` 验证。 |

本轮宿主使用隔离状态目录，走控制器的 detached 启动分支。没有配置可用的 Mesh 对端，也没有在用户现有 LaunchAgent 或图形窗口中注入故障。保留相同托管 ID 后写出队列的行为由 socketpair 和 App 驱动测试验证。显式 `.local` 路由的结果也独立于尚待 P2-05 迁移的 Workbench 本机 App 内 fork 入口。 [测试日志](p1-05b-r-test.log)
