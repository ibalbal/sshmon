# DATA-isolation · 用户数据只能经过一个数据根（Claude 2026-12-23）

## 安全不变量（终点线）
在 macOS 上，任何测试都**结构上不可能**读写用户真实数据，包括 `~/Library/Application Support/AirTTY/**`，以及偏好域 `com.airtty.mac`。生产环境的所有持久化（文件、数据库、偏好）只能经由 App 启动时构造的**唯一数据根**。

## 事故
- 12-08 至 12-23 16:21，App 宿主测试持续写入用户真实目录：
  - 测试 Bot 544 个（已清理并备份）；
  - `history.sqlite3`、`workspace.sqlite`、`Snapshots` 同期也被写入。
- 来源之一是 `WorkbenchV3RedesignTests.swift:83-88` 等用例：用 `AppModel(isDemo:false)` 加一个独立的 UserDefaults，但 JSON / SQLite 走的是默认路径。
- 17 点合入的 `AirTTYDataPaths` 守卫只覆盖经过它解析的路径。目前还有 33 处直接使用 `UserDefaults.standard`；测试宿主的 bundle id 与正式 App 相同，所以这些写入落在用户自己的偏好域里。

## 设计
1. **`AirTTYDataRoot`（扩展 `AirTTYDataPaths`）是唯一入口**，同时提供文件根和偏好存储：
   - 生产环境：Application Support/AirTTY 加上 `.standard`；
   - 覆盖时（`AIRTTY_DATA_ROOT` 或测试）：`<root>` 加上一个绑定到该根的偏好 suite，用完随根目录一起删除。
2. **Store 只接受注入**：删除所有「默认 URL / 默认 defaults」的便捷构造，由 `AppModel` 用唯一数据根统一构造。macOS 上直接写 `UserDefaults.standard` 的调用（`AppAppearanceStore`、`SSHSFTPSession`、`RuntimeOptions`、`AppModel*`、`MultiHostStripController`、`WorkbenchTopBar`、`ObservationMigrationSwitch` 等）全部改为注入。SSHMonKit 里的 `SSHIdentityProfile`、`RemoteCollectorScript`、`AirTTYExternalSignMac`、`L10n` 一并处理：只读系统语言之类的情况可以保留，但要逐条说明理由。
3. **测试默认使用内存存储**：确实需要落盘的测试，只能用 `test-all` 注入的临时根。测试宿主缺少这个根时，守卫照旧 `preconditionFailure`。
4. **静态检查**：在 `scripts/check-*.sh` 新增一项，禁止 App 和 SSHMonKit 的 Sources 直接使用 `UserDefaults.standard`、`.applicationSupportDirectory`，只允许出现在数据根实现文件里；把这项检查接入 test-all 的标准检查。
5. iOS 在模拟器沙箱里，风险较低，但为了让「只有一个入口」的规则统一，同样迁移；`MobileSecureJSONFile` 等也改为从数据根取路径。

## 测试
- 新增回归测试：在测试宿主里构造 `AppModel(isDemo:false)`，执行一次 Bot 创建、外观修改和 SFTP 偏好写入，断言真实目录和真实偏好域的修改时间、键集合都没有变化（只读取元数据和键名，不读取内容）。
- 静态检查需要先红后绿：先故意加一处 `UserDefaults.standard`，确认检查会报错。

## 删除
默认 URL / 默认 defaults 的便捷构造和所有 `.standard` 直写，提交信息里列出删除的符号。

## 范围外
清理用户 `history.sqlite3` 和 `workspace.sqlite` 中的测试数据：这两份没法逐条区分，需要单独评估，并先征得用户同意。
