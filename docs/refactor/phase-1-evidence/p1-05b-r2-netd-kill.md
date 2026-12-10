# P1-05 5b-r2 · netd SIGKILL 端到端

2026-12-10，macOS 26.6，Xcode 27.2。直装版 App XCTest 宿主通过 `TerminalConnectionDriver`、`AirTTYTerminalAttachment`、`ConnectionClient`、`UnixSocketTransport` 和 `MeshDaemonController` 启动并恢复隔离的 netd。夹具用独立的临时状态目录和控制 socket。

## 复现

```sh
mkdir -p .build/p1-05b-r2-e2e
export GOTOOLCHAIN=local GOSUMDB=off
export GOPATH="$PWD/.build/gopath" GOCACHE="$PWD/.build/gocache"
go -C mesh build -o ../.build/p1-05b-r2-e2e/sshmon-netd ./netd/cmd/sshmon-netd
go -C mesh build -o ../.build/p1-05b-r2-e2e/connection-ssh ../Packages/SSHMonKit/Tests/Fixtures/connection-ssh.go
export TEST_RUNNER_AIRTTY_NETD_KILL_FIXTURE_DIR="$PWD/.build/p1-05b-r2-e2e"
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

全量宿主验收设置同样的夹具环境变量并省略 `-only-testing`。测试先等待初始 `.up` 并记录 epoch，再打开本机托管 PTY 和回环 SSHCore PTY。两条终端均产生输出后，测试核实 netd PID 属于本轮创建的子进程，再发送 SIGKILL。测试传输暂停新 IPC，已有 PTY 和 SSE 接收真实 EOF。观察到两条终端进入重启状态并提交测试输入后，测试恢复新 IPC。

首轮宿主测试曾在 `.attached` 把终端置为 `.connected` 后立即读取 SSE epoch，暴露出终端可先于 SSE 快照完成的问题。夹具现在直接订阅事件库，初始与替换 epoch 都从 `.up` 取得。

## 观测结果

```text
P1-05b-r2 SIGKILL netd 73195 -> 73632, epoch I7GFVUVGWVXZLC3H74RLJ4MXLS -> 3SKPFWD73JABSDG7L3BERJQ3PO: local and direct SSH reopened with retained output and replacement notice; local discarded 39 queued bytes; direct had no resumable input queue
Test Case '-[SSHMonAppTests.AirTTYNetdKillTests testRealDaemonKillRecoversLocalAndDirectSSHTerminalsWhenRequested]' passed (3.588 seconds).
```

| 场景 | 恢复与输入 |
| --- | --- |
| 本机托管 PTY | 替换 netd 生成新 PTY ID。App 保留旧输出、显示新 shell 提示并接收新输出。停机期间排队的 39 字节全部丢弃并提示，队列归零，新 shell 未执行测试输入。 |
| 回环 SSHCore | 连接通过 `.lan` 路由和 `.sshcore` 引擎。新流替换了旧会话 ID，保留旧输出并显示新 shell 提示。无可续接队列，停机期间尝试输入的标记未出现在新 shell。 |

夹具覆盖隔离的 detached 启动分支和回环 sshd。Mesh 对端、用户现有 LaunchAgent 和图形窗口未参与故障注入。保留同一个托管 PTY ID 的输入重放由 `AirTTYTerminalAttachmentTests` 和 socketpair 测试覆盖。 [测试日志](p1-05b-r2-test.log)
