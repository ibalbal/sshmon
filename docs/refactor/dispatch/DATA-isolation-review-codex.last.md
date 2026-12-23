**REJECT**（最近 4 个提交，只读静态审查，未运行测试）

**1. 测试隔离仍有漏洞**
- **P0 · Keychain**：`AppModel.swift:158` 默认构造 `SSHMaterialStorage.swift:13–14`，仍使用正式服务 `com.airtty.mac.credentials`，内存根无法隔离。
- 已有实际调用链：`MeshAppTests.swift:286–295` → `AppModel+Identities.swift:64,94` → `SSHMaterialStorage.swift:151` → `CredentialRevisionStore.swift:54` → `SecItemDelete`。测试使用随机 ID，但确实向正式钥匙串发出删除请求。
- **P0 · Snapshots**：`MonitoringServices.swift:83–85` 接受未经根目录校验的 `sharedDirectory`，`PersistenceBackend.swift:16,44,56` 可直接写入、删除真实目录中的快照，内存模式同样有效。
- **P2 · 子进程**：`MeshDaemonController+NetdLifecycle.swift:314–329` 继承 HOME，虽显式指定状态目录和 socket，仍未结构性隔离其他用户目录。
- 未发现 SQLite 默认路径、真实偏好域、App Group、NSUbiquitousKeyValueStore 的确定性误写链。

**2. 生产行为**
- 未发现明确的功能退化。正式偏好域和 iOS App Group 路径仍保留。
- 但 SwiftTerm 的 `MobileTerminalAccessoryToolbar.swift:127,137` 仍直接读写 `.standard`，静态门禁未覆盖，唯一入口尚未成立。

**3. 补丁式写法**
- `AppModel+PanelsAndAppearance.swift:284–285,317–319` 按 defaults 对象身份决定是否调用共享 Store，同时自行重复持久化。
- `TerminalStore+Appearance.swift:16–22` 已改用内存，却保留无实际用途的 suiteName 校验及 `NSGlobalDomain` 特例，对应测试仍断言该特例。