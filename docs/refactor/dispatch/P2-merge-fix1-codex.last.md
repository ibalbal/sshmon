已完成微卡，仅修改 2 个文件。
- `App/iOS/Terminal/TerminalSearchBar.swift`：补上 `import SwiftTerm`，其余 iOS 文件无遗漏。
- `scripts/go-file-size-allowlist.txt`：两项上限分别降至 1034、813。
- iOS 构建 **PASS（退出码 0）**，日志 `.build/merge-fix-ios-build.log`。
- Go 行数检查 **PASS**，日志 `.build/merge-fix-gofs.log`。

验证使用临时配置禁用 Git、指定本机 Metal 工具链，未修改构建脚本。