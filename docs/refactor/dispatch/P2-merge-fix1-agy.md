# 合并后整合修复（主线，agy，微卡）

先读 `docs/refactor/cards/AGY-CODE-RULES.md`。
- 工作区：`/Users/y/data/ios/sshmon`（主线工作区）。
- 不要运行 git。不要运行门禁，Claude 来跑。只修下面两处，别的都不碰。

背景：05C-D 和 06C-D 合并后，主线 direct 门禁失败，原因是两张卡各自通过、合到一起后才暴露的整合问题：

1. **iOS 编译失败**：`App/iOS/Terminal/TerminalSearchBar.swift` 找不到 `TerminalSearchSummary`。05C-A 已经把这个类型统一挪到了 SwiftTerm 模块（`Packages/SwiftTerm/Sources/SwiftTerm/TerminalSearchTypes.swift:43`），而这个 iOS 文件只 `import SSHMonCore`。补上 `import SwiftTerm`。另外 grep 一遍 `App/iOS` 下所有用到 SwiftTerm 搜索类型的文件（`TerminalSearchQuery` / `TerminalSearchDirection` / `TerminalSearchSummary` 等），缺 import 的一并补上。不要新建类型别名或桥接。
2. **go-file-size 棘轮**：ring 修复让两个文件变短了，要把 `scripts/go-file-size-allowlist.txt` 里对应的上限调下来：
   - `mesh/agent/broker.go` 改为 1034
   - `mesh/netd/agent_broker_control.go` 改为 813

验证：
- 运行 `bash scripts/build-ios.sh`，输出写到 `.build/merge-fix-ios-build.log`，退出码必须为 0。
- 运行 `bash scripts/check-go-file-size.sh`（如果脚本名不是这个，就按 test-all.sh 中 go-file-size 一步实际调用的命令来跑），输出写到 `.build/merge-fix-gofs.log`，必须 PASS。
- 每次只执行一条简单命令，不要用管道、`&&` 或 `;`。耗时长就用 `sleep 60` 循环等待。
- 最后列出改动的文件。
