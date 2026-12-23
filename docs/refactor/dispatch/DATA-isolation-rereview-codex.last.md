**APPROVE**（最近 3 个提交，只读静态复审，未运行测试）

**1. 上轮问题**
- 钥匙串 P0：是。默认模型使用内存存储。`AppModel.swift:150,159`、`SSHMaterialStorage.swift:21–38`
- 快照 P0：是。目录仅从数据根派生。`AirTTYDataRoot.swift:46–50`、`PersistenceBackend.swift:16–18`
- SwiftTerm 入口：是。宿主注入读写，静态检查已覆盖。`MobileTerminalSessionController.swift:221–229`、`check-data-isolation.sh:11–12`
- 外观身份判断与重复持久化：是。`AppModel+PanelsAndAppearance.swift:282`、`AppAppearanceStore.swift:72–76`
- 无效 suiteName 校验及特例：是。`TerminalStore+Appearance.swift:10–17`

**2. 未发现新增 P0/P1。** 生产服务名仍为 `com.airtty.mac.credentials`、`com.airtty.ios.secrets`，既有凭据不会因本次改名而读不到。对照旧 `BrandConstants.swift:26–27` 与新 `AirTTYDataRoot.swift:43,53–59`。

**3. 未发现阻断性补丁。** P2：Demo 外观仍有两个实例，模型更新独立 Store，回调却应用 `.shared`。`SSHMaterialStorage.swift:38`、`ApplicationDelegate.swift:125–128,185`。