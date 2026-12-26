## 1. Verdict

**REQUEST_CHANGES — P0: 0 | P1: 0 | P2: 2**

修复有效，已有 Direct 定向测试全部通过。但两处测试辅助逻辑降低了断言的严格性，尚不满足「零断言弱化」要求。

## 2. Delta Verification

| 检查项 | 结果 |
|---|---|
| 仅修改两个测试文件，零生产代码改动 | PASS |
| 零断言弱化 | **FAIL** |
| 零新增 `sleep` / `Task.yield()` | PASS |
| 公开 AX API、可选 selector 调用、无强制转换 | PASS |
| 未发现新增崩溃或资源泄漏路径 | PASS |
| Direct 定向测试 | PASS，4/4，4.024s |
| MAS build-for-testing | PASS，0 errors |
| 数据隔离 | PASS，已核实 `/tmp/airtty-vis-test` |
| 文件行数上限 | PASS，482 / 485 行 |
| `git diff --check` | PASS |

## 3. Remaining Findings

### P2-1 — 缺失 enabled selector 时默认通过

`App/Tests/SSHMonAppTests/TestSupport/NetdNoticeTestSupport.swift:458`

```swift
enabled: node.isAccessibilityEnabled?() ?? true
```

原实现读取真实 enabled 状态。新实现将无法读取的状态视为可用，使 `XCTAssertTrue(button.enabled)` 可能误通过。

**建议**：缺失 selector 时返回 `false`，或者保留未知状态并要求断言明确验证为 `true`。

### P2-2 — NSButton 分支绕过 AX Press 验证

`App/Tests/SSHMonAppTests/TestSupport/NetdNoticeTestSupport.swift:391–394`

```swift
if let button = element as? NSButton {
    button.performClick(nil)
    return true
}
```

`performClick(nil)` 不验证 `accessibilityPerformPress()` 是否成功，且无条件返回 `true`。即使后续业务副作用断言通过，原有的无障碍操作能力验证仍可能被绕过。

**建议**：统一使用现有的可选 selector 调用，删除 `NSButton` 特判。

```swift
func performPress() -> Bool {
    element.accessibilityPerformPress?() ?? false
}
```

---

**审查边界**：已核对 `d67908e3` 实际增量及现有测试、构建记录。未修改任何文件，未运行构建或测试，未接触实时 daemon、launchd 或用户数据。修复后的完整 Direct/MAS 双轨验收仍待执行。