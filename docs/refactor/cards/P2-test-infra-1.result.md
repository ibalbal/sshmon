# P2-test-infra-1
- 修改 `Packages/SwiftTerm/Tests/SwiftTermTests/TerminalRenderIntegrationHost.swift`，锁内二次检查后才创建、激活并登记计时器。单次等待只在激活后的回调中取消。
- 新增同目录 `RenderTestAsyncSignalTests.swift`，立即满足、登记前变真、并发通知各测 10,000 次。
- 修改 `scripts/test-all.sh`，新增 `scripts/lib/test_all_retention.py` 和 `scripts/e2e/test-all-retention.sh`。新运行计入最近 10 次，另保留活 PID。
- 删除局部变量 `waiterID` 和未激活即取消的路径。`rg -n waiterID Packages/SwiftTerm/Tests/SwiftTermTests/TerminalRenderIntegrationHost.swift` 零命中。
- RED 在旧代码执行 `swift test --disable-sandbox --build-system native --package-path Packages/SwiftTerm --filter RenderTestAsyncSignalTests`，信号 5 退出，见 `.build/infra-swiftterm-red.log`。脚本测试在清理模块创建前退出 2。
- GREEN 同命令改用 `--filter 'RenderTestAsyncSignal|TerminalRenderIntegration'` 连跑 3 次，每次 2 通过、19 跳过、0 失败，见 `.build/infra-swiftterm-{1,2,3}.log`。
- `scripts/e2e/test-all-retention.sh` 通过，见 `.build/infra-retention.log`。15 个目录保留最新 10 个、旧活 PID 和 latest，另测 TEST_ALL_KEEP_RUNS=2 及同形链接和文件。
- 自查未新增绕过所有权、场景豁免、事后对账、可选依赖回退、吞错、暂态拼凑或测试补丁。PID 权限不足或溢出时保留目录。
- 未完成默认构建验证。沙箱内无法发现 Metal 工具链，沙箱外审批请求失败。native 下 14 项缺 Metal 设备、5 项未启用基准而跳过。
