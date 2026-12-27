# ACC-00-G · ACC Swift Wire 类型、19 项错误码与 27 份 Golden 注册交付报告

- **卡片**：`ACC-00-G`（依据已冻结契约 `docs/refactor/cards/ACC-00-interface.md` §1.1–§1.5, §2.2, §2.5, §2.7, §2.8, §3.1–§3.5, §4.1, §4.3, §5.1, §5.3, §5.4, §6.1, §6.2 #26）
- **工作区基线提交（`<BASE>`）**：`35a7ba28`（在共享工作树中基于 Wave-1 已落盘 Go 契约与 27 份 `acc/*.json` 夹具建立）
- **统筹扩围与裁定引用**：
  - **`#82`**：批准同步更新 `ConnectionInvariantTests.swift` 的 42 错误码穷举基线（并拆出 `ConnectionErrorCodeInvariantTests.swift` 以守住全文件 ≤ 500 行硬上限），以及 `App/macOS/Mesh/AirTTYNetdLifecycle+Recovery.swift:92` 与 `AirTTYNetdLifecycleState.swift:194` 两处 `.server` 穷举 `switch`。
  - **`#94`**：统筹裁定依据 `P2-11-interface.md:85`，全部 4 项 `connection.upgrade.{app,localNetd,peerNetd,server}` 升级引导文案均延后至 UI 阶段统一接入，M0 线缆契约卡不修改 `Localizable.xcstrings`；本卡保持 `AirTTYUpgrade.Target.server.localizationKey == "connection.upgrade.server"` 并在下文显式记录延后边界。
  - **`#102`**：统筹冻结 R3 验收终点线（一次性闭环 `#101` 全部 4 P1 + 4 P2 项，全 Swift 文件 ≤ 500 行、零 `try?`、`SSHMonKit` 与静态门禁全绿）。
- **状态**：已完成 R1–R6 全部实现与审查收口（完整闭环 `#93`、`#101`/`#102`、`#111`、`#114` 与 `#118` 全部审查项），提交至 `@verifier-w2` 终审签发。

## 做了什么

### 1. `Packages/SSHMonKit/Sources/SSHMonCore/RemoteAccess/Contract/**`（16 个按域拆分文件，单文件 155–471 行，零 `+Part2`、零 `try?`、零敏感秘密字段）

1. **严格校验、Go 空白原语、字节键 JSON 扫描与精确纳秒 `ACCTimestamp`**：
   - `ACCContractValidation.swift`（420 行）：`ACCContractError`、`ACCGoString`（统一对齐 Go `strings.TrimSpace` / `unicode.IsSpace`，不将 `U+200B` 误判为空白，替换全契约所有 `.whitespacesAndNewlines`）、`ACCAnyCodingKey`、`ACCStrictCoding`（未知键与非空键严格拒收）、`ACCStrictJSONObject` + `ACCStrictJSONScanner`（统一按 UTF-8 `[[UInt8]: Data]` 字节键扫描、存储与查询，不发生 Swift `String` 规范等价合并；递归检测重复键、嵌套深度上限 64 与尾随 token）、共享 `ACCProtocolVersion` 语义版本校验。
   - `ACCTimestampAndRFC3339.swift`（332 行）：公开值类型 `ACCTimestamp`（直接存储精确 UTC 整数 `wholeSecondsSinceEpoch: Int64` + `nanoseconds: Int32`，封闭约束于 RFC 3339 四位 UTC 年份合法区间 `0000-01-01T00:00:00Z...9999-12-31T23:59:59.999999999Z`；全部构造入口 `init?(wholeSecondsSinceEpoch:nanoseconds:)` / `init(validatingWholeSeconds:nanoseconds:)` / `init?(_ date: Date)` / `init(validating date: Date)` 均防整数溢出并拒收非有限 `Date`（`NaN`/`±infinity`）及越界 UTC 时间，提供 `.date` 访问器、精确 `isGoZeroTime` 与 Go `time.RFC3339Nano` 无损 `Codable` 往返）、`ACCTimestampValidation.requireNonZero` 与纯公历 `ACCRFC3339Parser`（仅接受大写 `T`/`Z`，超过 9 位小数截断到纳秒，零 `try?`，并拒收换算 UTC 后超出 `0000...9999` 年份的带偏移时间戳）；全 8 个含时间戳 ACC 结构均直接持有 `ACCTimestamp`，解码与公开 `validate()` 走完全同一条校验路径，零 `checkTimestamps` 绕过参数。
   - `ACCNetworkAndCanonicalEncoding.swift`（286 行）：`ACCNetworkValidation`（纯 Swift IPv4 校验、先验证严格字符集 `[0-9a-fA-F:.]` 与每组 ≤ 4 位十六进制且拦截嵌入 NUL 的 IPv6 校验、与 Go `netip.ParseAddrPort` 对齐的 `isValidAddrPort`、与 Go `netip.ParsePrefix` 对齐的 `isValidCIDR`、与 Go `net.SplitHostPort` + `strconv.Atoi` + `ACCGoString.isBlank` 对齐的 `isValidHostPort`、POSIX/Windows 规范绝对路径 `cwd`）及 `ACCCanonicalEncoding`（unpadded Base64URL、与 Go `encoding/json.Marshal` 逐字节一致的字符串转义含 `\b`/`\f`/`\n`/`\r`/`\t`/`<`/`>`/`&`/`\u2028`/`\u2029`）。
2. **强类型身份（封闭合法性不变量 + UTF-8 字节相等/哈希）与 URL 规范化（§1.1, §1.5）**：
   - `ACCIdentityIDs.swift`（353 行）：`ACCValidatedStringID` 协议（已移除 `init(uncheckedRawValue:)`，默认 `==`/`hash(into:)`/`<` 均基于 UTF-8 字节）与全部 14 种强类型 ID（`ImmutableUserID`、`LocalHostID`、`SHA256Fingerprint`、`NodeID`、`OnlineSessionID`、`AccessID`、`RequestID`、`BackendID`、`ShareID`、`GrantID`、`OperationID`、`CredRef`、`RefreshFamilyID`、`DeliveryID`）。
   - `ACCServerIdentity.swift`（389 行）：`isValidImmutableUserID`、`normalizeUsername`（`ACCGoString.trimSpace` + 逐标量 Go `unicode.ToLower` 映射，确保 `U+0130` `'İ' -> 'i'` 与希腊字母 `Σ -> σ` 逐字节一致）、`normalizeServerURL`（全部结构分隔符 `://`/`/`/`?`/`#`/`@`/`:`/`[`/`]` 均按原始 UTF-8 字节切分，修复 `a/\u{0301}b` 字素粘连；路径按原始字节解转义/重编码支持 `%FF`；主机按 Go `net/url.parseHost` 解转义并以 `String(decoding:as: UTF8.self)` 对非法非 UTF-8 字节替换为 `U+FFFD` 后再小写，与 Go 1.25 逐字节一致）、`ServerIdentity` 与 `MeshPrincipal`（持有 `ImmutableUserID`）。
3. **单一写入者持久化清单与设备状态机（§1.2, §1.4）**：
   - `ACCMembershipTypes.swift`（439 行）：`accMembershipStoreSchemaVersion = 1`、`DeviceIdentityState`、`PendingOpKind`、`AuthSessionScope`、`DesiredOnline`、`DeviceIdentityRecord`、`PendingMembershipOp`、`MembershipStoreSnapshot`（直接持有 `ACCTimestamp`；校验同字节 `MeshPrincipal` 唯一活跃身份、`removed` 不保留凭据引用及 `revokeRefresh` 关联一致性）。
4. **Ed25519 持钥证明、带版本移除预检与协调服协商（§1.4, §1.5, §2.8 #5, §3.1）**：
   - `ACCDeviceProofs.swift`（278 行）：`ACCProofConstants`、`DeviceProof`（使用 `ImmutableUserID`）、`RecoveryDeviceProof`（按 UTF-8 字节比对 `normalizedLowercaseUsername`、Go 规范签名载荷与 CryptoKit Ed25519 签验、±120s 时间窗校验）。
   - `ACCRemovalAndCoordinatorHello.swift`（330 行）：`RemovalPlanVersionInput`（显式 UTF-8 字节精确 `Equatable`/`Hashable` 与 `computePlanVersion()` 字节去重/排序完全一致，使用 `ACCGoString.isBlank` 保留 `U+200B`）、`RemovalPlan`、`RemovalConfirmRequest`、`RemovalResult`（持有 `ACCTimestamp`）、`CoordinatorHello`。
5. **能力、策略交集、隐私与 `ACCESS_REQUEST` / `ACCESS_RESPONSE`（§2.2, §2.3, §2.7, §3.4, §4.1）**：
   - `ACCCapabilitiesAndPrivacy.swift`（263 行）：`RemoteCapability`、`CapabilityDecision`、`CapabilityPolicy`、`PrivacyMode`、`PrivacyModeUpdateRequest`、`RelayWakeSignal`、`ShareRecipientState`、`AccessScopeKey`、`PeerHello`、`PingDiag`。
   - `ACCAccessRequestTypes.swift`（415 行）：`AccessRequestAction`、`AccessSubjectKind`、`AccessSubject`、`AccessResourceKind`、`AccessResource`、`AccessTargets`、`AccessRequest`、`AccessResponseStatus`、`AccessResponse`（持有 `ACCTimestamp?`；`denied` + `upgradeRequired` 强制 `target == .peerNetd`）。
6. **权威 `AuthSnapshot`、P3-04 `ApprovalDelivery`、出站与连接作用域（§2.4, §2.8, §4.1, §4.3, §5.1, §5.4）**：
   - `ACCAuthSnapshotTypes.swift`（425 行）：`GrantResource`、`AuthSnapshotPeer`、`AuthSnapshotGrant`（持有 `ACCTimestamp`）、`AuthSnapshotViewer`、`AuthSnapshot`（持有 `ACCTimestamp`；`validate(for:)` 基于字节精确 `MeshPrincipal` 强制 D17 与 `relayOnly` 零端点）。
   - `ACCDeliveryAndEgressTypes.swift`（288 行）：`ApprovalDelivery`（持有 `ACCTimestamp`；禁止 `once -> workspace` 提权）、`EgressPurpose`、`EgressMode`、`DialEgressDecision`、`ConnectionScopeKind`、`ConnScopeKey`（持有 `ImmutableUserID?`）。
7. **远端终端白名单与 ACC 2.0 严格开流编解码（§2.5, §3.3, §3.5）**：
   - `ACCRemoteTerminalOptions.swift`（189 行）：9 键严格白名单与 UTF-8 locale 校验。
   - `ACCStreamOpenRequest.swift`（471 行）：`ACCStreamKind`、`streamAccessRequestKind`、`ACCPTYAttachMode`、`ACCPTYAccessScope`、`StreamOpenErrorCode`、`ACCStreamOpenRequest` 与 `decodeStrict(from:)`。
   - `ACCStreamOpenResponse.swift`（155 行）：ACC 2.0 字段、持有 `ACCTimestamp?` 及 Peer `upgradeRequired` 强制 `target == .peerNetd`。
8. **19 项 ACC 错误分类表与结构化 `totpRequired` 路由（§3.5, §5.3）**：
   - `ACCErrorClassification.swift`（325 行）：`ACCErrorChannelName`、`ACCErrorChannel`、`ACCErrorSpec`、`ACCUpgradeValidation`、`CoordinatorErrorCode`、`CoordinatorErrorResponse`、`ACCAuthErrorDisposition` 及 `isTOTPRequired` / `accAuthDisposition`。

### 2. 既有连接错误码、严格编解码与穷举 `switch` 适配

- `Packages/SSHMonKit/Sources/SSHMonCore/Connection/AirTTYConnectionErrors.swift`（479 行）：
  - `AirTTYConnectionErrorCode` 追加 18 项新增 ACC 错误码（40 线缆码 + 2 客户端专用码 = 42 项），`isRetryableByDefault` 仅 `authorizationUnavailable` 为 `true`；
  - `AirTTYUpgrade.Target` 追加 `.server`（`localizationKey == "connection.upgrade.server"`）并实现 `CaseIterable`；
  - `AirTTYConnError` 在构造（`init`）、属性修改（`code`/`retryable` setter）、编码（`encode(to:)`）与解码（`init(from:)`）全路径统一维持 19 项 ACC 错误码的 `ACCErrorSpec.retryable` 冻结不变量（同时完整保留非 ACC 错误的合法 `retryable` 覆盖行为）；
  - `AirTTYConnError.init(from:)` 与 `AirTTYDenyDetail.init(from:)` 接入生产未知键严格拒收；
  - 消除基线既有 3 处 `try?`（`Detail.init(from:)` 显式捕获 `DecodingError.typeMismatch`；`parseRFC3339`/`formatRFC3339` 统一委托无 `try?` 的 `ACCRFC3339Parser`）。
- `App/macOS/Mesh/AirTTYNetdLifecycle+Recovery.swift`（455 行，`:92`）与 `App/macOS/Mesh/AirTTYNetdLifecycleState.swift`（215 行，`:194`）（统筹 `#82` 批准）：补齐 `.server` 穷举分支。

### 3. 全量 27 份 ACC Golden 严格注册与跨语言反例测试（全部测试文件 ≤ 499 行、零 `try?`）

- `ConnectionContractRegistry.swift`（300 行）：`expectedGoldenCount = 177`、`expectedACCGoldenCount = 27`，零跳过注册全部 27 份 `acc/*.json`，全部 21 份 `AirTTYConnError` 夹具（含全部 **27/27** 份 ACC 夹具）走 `.strictObject` 生产严格解码路径。
- `ConnectionGoldenRoundTripTests.swift`（499 行）：验证 `177` 总夹具、`162` 非 null 夹具、`27` 份 `acc/` 夹具强类型往返。
- `ConnectionUnknownFieldTests.swift`（364 行）：验证 `162/162` 顶层未知键与所有 ACC / `AirTTYConnError` / `AirTTYDenyDetail` / `AirTTYUpgrade` 嵌套未知键的生产解码拒收。
- `ConnectionInvariantTests.swift`（460 行，消除 2 处既有 `try?`）与 `ConnectionErrorCodeInvariantTests.swift`（109 行，统筹 `#82` 批准）：覆盖 42 项错误码与 34/8 重试分类。
- 新增 5 个测试文件（均 ≤ 495 行）：
  - `RemoteAccessContractTests.swift`（441 行）：端到端跨账号授权链、Go golden Ed25519 / SHA-256 校验、19 项 ACC 错误码构造/修改/编码/解码全路径 `retryable` 不变量（含非 ACC 覆盖保留）、结构化 `totpRequired` 反子串兜底、以及从 `goldenFixtureRegistry` 动态派生全部 **27/27** 份 `acc/*.json` + 8 类无 golden 编码结构的全量秘密字段扫描。
  - `RemoteAccessIdentityContractTests.swift`（410 行）：14 种强类型 ID 封闭不变量与格式矩阵、URL 规范化、`MembershipStoreSnapshot` 与 `revokeRefresh` 一致性、`DeviceProof`/`RecoveryDeviceProof`/`RemovalPlan`。
  - `RemoteAccessAccessPolicyContractTests.swift`（235 行）：能力展开与 `DENY > ASK > ALLOW` 策略交集、`AccessRequest`/`AccessResponse`、`AuthSnapshot` 查看方与严格 JSON 反例、`DialEgressDecision`/`ConnScopeKey`/`PrivacyMode`/`PeerHello`/`PingDiag`。
  - `RemoteAccessStreamContractTests.swift`（361 行）：`RemoteTerminalOptions` 严格白名单与全表驱动 `ACCStreamOpenRequest` 矩阵（覆盖 `PEER_PTY` 全部 4 模式含 `takeover` + 全部 9 类非 PTY 流；独立拆分的缺失字段、原地替换为 `null`（明确断言非 `duplicateJSONKey`）、显式重复键、尾随 token、禁止/零值/未知附加键及端口边界 `1..65535`）。
  - `RemoteAccessParityAndNegativeTests.swift`（495 行）：NFC/NFD 跨账号规范等价反绕过、`normalizeServerURL` Go 1.25 双向向量（含 `a/\u{0301}b`、`%FF` / `%C0%AF` 主机 `U+FFFD` 替换、`bad\host`）、Go 跨语言固定向量（`RemovalPlanVersionInput` UTF-8 字节去重排序/`\b`/`\f` SHA-256、`U+200B` 非空白保留与真空白拒收、字节精确 `Equatable`/`Hashable`、`ACCStrictJSONScanner` 规范等价不同字节双键保留、`normalizeUsername` 土耳其语 `İ`/希腊语 `Σ` 及 Go Ed25519 签名验证）、直接原始 JSON 的 `ACCTimestamp` 精确纳秒零时间边界（`0001-01-01T00:00:00.000000001Z` 解码 + 公开 `validate()` + 无损往返通过、`.0000000009Z` / `+08:00` 拒收、小写 `t`/`z` 拒收、>9 位小数截断）、`ACCTimestamp` 整数溢出（`(.max, 1_000_000_000)` / `(.min, -1)`）、非有限或超大 `Date`（`NaN` / `±infinity` / `±1e20`）、精确 `Date` 下界/排他上界及其 `nextDown` 邻点与区间外整数经纳秒归一化恰好回落端点（`(min-1, +1e9)` / `(max+1, -1)`）、带偏移跨出 UTC 四位年份（`9999-12-31T23:59:59-01:00` / `0000-01-01T00:00:00+01:00`）拒收及 `0000-01-01T00:00:00Z` / `9999-12-31T23:59:59.999999999Z` 无损往返，以及网络地址 NUL 截断防线与 `"\u{200B}:80"` 边界。

## 删了什么

- 删除 `ACCValidatedStringID.init(uncheckedRawValue:)` 协议要求及全部 13 个强类型 ID 的公开 `init(uncheckedRawValue:)` 构造入口。
- 删除 `AirTTYConnectionErrors.swift`（原 `:317, :398, :402`）与 `ConnectionInvariantTests.swift`（原 `:175-176`）中共 5 处既有 `try?`。
- 删除 ACC 契约及 `AirTTYConnectionErrors.swift` 中全部 26 处 Darwin `.whitespacesAndNewlines` 调用，统一收口到共享 `ACCGoString.trimSpace` / `isBlank`。
- 删除 6 个文件中的 9 个 `validateInvariants(checkTimestamps:)` 绕过方法（及 9 处 `checkTimestamps: false` 调用）与 `decodeRequiredNonZeroDate`/`decodeOptionalNonZeroDate` 辅助，改为 8 个契约结构直接持有 `ACCTimestamp`，解码与公开 `validate()` 完全统一。
- 删除不安全的非可失败 `ACCTimestamp.init(wholeSecondsSinceEpoch:nanoseconds:)` 与 `ACCTimestamp.init(_ date: Date)`（原在整数溢出或非有限 `Date` 时可能崩溃或静默归零），统一收口为防溢出且封闭约束 UTC `0000...9999` 边界的可失败/可抛出构造入口。
- 未删除任何 M0 现行运行路径依赖的既有导出符号（`AirTTYProtocolHandshake.local` 仍保持 `2.0`，旧 `isTOTPChallengeError` 替换留待 M4 按 `ACC-00-interface.md §5.3` 收口）。

## 验证命令与输出摘要（基于已提交代码树 `f42e20c5`）

1. **文件行数与零 `try?` 纪律检查**：
   - 本卡全部 29 个修改/新增 Swift 文件最大生产文件 **479 行**（`AirTTYConnectionErrors.swift`），最大测试文件 **499 行**（`ConnectionGoldenRoundTripTests.swift`），总计 10,181 行，100% 满足 `<= 500` 行硬上限。
   - 全 29 个 Swift 文件 `grep -n 'try?'` 返回 **0 匹配**。
2. **标准检查分步门禁（`bash scripts/test-all.sh --only standards`）**：
   - 汇总路径：`.build/test-all/20261227-150817-59749/summary.txt`
   - 结论：`PARTIAL`（退出码 `0`，HEAD `f42e20c5`，源码一致性：`一致`；全部 4 项标准检查 PASS）：
     - `apple-standards`: PASS（`1m01s`，macOS 0/2644 missing `en`，iOS 0/846 missing `en`，所有目标 Swift 源码 ≤ 500 行）
     - `data-isolation`: PASS（`0m04s`）
     - `unwired-hooks`: PASS（`0m06s`）
     - `go-file-size`: PASS（`0m06s`）
3. **Swift 契约与协议协商测试（`SSHMonCoreTests`，`--build-system native` 沙箱内编译执行）**：
   - 专项契约与协商套件（`--filter "ConnectionGoldenRoundTripTests|ConnectionUnknownFieldTests|ConnectionInvariantTests|ConnectionErrorCodeInvariantTests|ConnectionControlNegotiation|RemoteAccess"`）：
     结果：**62/62 PASS（0 failures，0.464s）**（含 **177/177** 全量 Golden、**27/27** 严格 `acc/*.json`、**162/162** 顶层与嵌套未知键拒收、42 错误码与 19 项 ACC 构造/修改/编码/解码 `retryable` 不变量、`0001-01-01T00:00:00.000000001Z` 解码 + 公开 `validate()` + 无损往返、`ACCTimestamp` 溢出/非有限 `Date`/精确 `nextDown` 与整数归一化边界/UTC 四位年份边界回归、全表驱动 4 模式开流与全部 Go 1.25 跨语言向量）。
   - 广域回归套件（`--filter "Connection|AirTTY|P209|RemoteAccess" --skip "RealNetd|Socket|Handoff|MeshIPC"`）：
     结果：**389/389 XCTest + 2/2 Swift Testing = 391/391 PASS（0 failures，13.056s）**。
4. **沙箱环境说明（供 `@verifier-w2` 独立复跑参考）**：
   - 本 worker 的 Seatbelt 沙箱内，默认 `swiftbuild` 编译 `SwiftTerm/Shaders.metal` 访问宿主 cryptex 会被阻断，且真实 `netd`/Unix Socket 测试受沙箱限制；未受限环境下的完整 `swift test --package-path Packages/SSHMonKit` 与双轨门禁由 `@verifier-w2` / 统筹主终端复跑验收。

## 证据路径

- R6 标准检查汇总：`.build/test-all/20261227-150817-59749/summary.txt`
- Swift ACC 契约源码：`Packages/SSHMonKit/Sources/SSHMonCore/RemoteAccess/Contract/*.swift`（16 个文件）
- 连接错误码与严格编解码更新：`Packages/SSHMonKit/Sources/SSHMonCore/Connection/AirTTYConnectionErrors.swift`
- 全量 177 Golden 注册与契约测试：`Packages/SSHMonKit/Tests/SSHMonCoreTests/{ConnectionContractRegistry,ConnectionGoldenRoundTripTests,ConnectionUnknownFieldTests,ConnectionInvariantTests,ConnectionErrorCodeInvariantTests,RemoteAccessContractTests,RemoteAccessIdentityContractTests,RemoteAccessAccessPolicyContractTests,RemoteAccessStreamContractTests,RemoteAccessParityAndNegativeTests}.swift`

## 未完成项与下游 M1–M5 边界

- **UI 升级提示本地化延后（统筹裁定 `#94` / `P2-11-interface.md:85`）**：`connection.upgrade.app`、`connection.upgrade.localNetd`、`connection.upgrade.peerNetd`、`connection.upgrade.server` 全部 4 个升级引导键均有意不在 M0 线缆契约卡写入 `App/{macOS,iOS}/Resources/Localizable.xcstrings`，留待后续 UI 升级引导阶段统一补齐双端文案与 UI 查询测试。
- **本卡（M0 `ACC-00-G`）**：纯契约层已完成 R1–R6 全部审查项（`#93`、`#101`/`#102`、`#111`、`#114`、`#118`）收口，待 `@verifier-w2` + Codex 6.3 独立复审签发 `APPROVE`。
- **下游里程碑明确边界（不在本卡范围）**：
  - **M1（`ACC-01-H` / `ACC-01-I`）**：Mac 60s 确认队列运行时接入、主版本升 `3.0`/`2.0` 与消费 `ACCStreamOpenRequest` / `AccessRequest` / `AccessResponse`。
  - **M2**：`MembershipSupervisor` Swift 只读投影接入 `MembershipStoreSnapshot`、`AuthSnapshot`、`DeviceProof` / `RecoveryDeviceProof` 与 `RemovalPlan`。
  - **M3**：`ConnScopeKey` 与 `DialEgressDecision` 接入连接作用域与出站策略消费。
  - **M4**：在 `MeshDaemonController+Authentication.swift` 中删除旧 `isTOTPChallengeError` 字符串子串兜底，迁移至本卡提供的 `isTOTPRequired` / `accAuthDisposition` 结构化路由；清理旧 `onWillLogoutAccount` 本机封存。
  - **M5 / P3-04**：全量双轨无标记 `./scripts/test-all.sh`（`direct` + `mas`）验收及 `ApprovalDelivery` 远程审批流接线。
