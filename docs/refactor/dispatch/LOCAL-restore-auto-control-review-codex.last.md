**VERDICT: APPROVE**
**P0: 0 | P1: 0 | P2: 3**

Round 5 指定范围内，R4 三项 P1 均已结构性修复，P2-01 原反例已消除。未发现新增 P0/P1。

## 一、R4 逐项复核

| 编号 | 结论 | 核验依据 |
|---|---|---|
| P1-01 | ✅ 已修复 | `TerminalSessionControl.swift:19-35,191-205,268-276`，合并条件包含申请策略，手动申请优先，旧请求清理使用对象身份判断。 |
| P1-02 | ✅ 已修复 | `AirTTYPTYFrameSplitter.swift:73-104,226,267-274,323-325`，四条路径统一安装控制态，回放边界保留不可逆的其他控制者记录。 |
| P1-03 | ✅ 已修复 | `AirTTYLocalPTYSessionController.swift:188,236-241,288-291,451-454`、`AirTTYLocalPTYSessionController+Lifecycle.swift:128-129,231-238`，申请资格绑定实际 Core，创建期间旧回调无法消费新资格。 |
| P2-01 | ✅ 原反例已修复 | `AirTTYLocalPTYSessionController+Lifecycle.swift:185-195`，条件申请正常失效时静默退出，真实 `.failed` 仍保留错误处理。 |

## 二、非阻断性发现

### P2-01　R4 P2-02 仍未关闭

`LocalPTYInitialControlClaimTests+R3Concurrency.swift:135-156,209-235`

Section 6、7 仍仅挂起解析队列。恢复后解析与 MainActor 发布可以交错，测试通过不能确定性证明中间快照确实被合并。建议增加发布边界屏障或断言中间状态从未发布。

### P2-02　Section 8 尚未确定性证明请求发生重叠

`LocalPTYInitialControlClaimTests+R3Concurrency.swift:300-323`

`Task.yield()` 不保证手动请求已经进入 Core 的请求合并分支。若手动任务延迟到条件请求结束后执行，测试仍可能通过。此外，断言只检查帧类型 `.control`，未解码确认 `claim_control`。

建议在释放条件写入前确认无条件请求已成为 `pendingControl`，并校验实际帧载荷。

### P2-03　迟到的条件申请可能清除手动申请错误

`AirTTYLocalPTYSessionController+Lifecycle.swift:155-169,185-189,263-268,423-429`

条件申请等待权威列表核验期间，手动接管若先失败并记录错误，随后条件申请核验失败，会直接将 `lastControlClaimError` 清空。

建议让静默放弃仅结束自身等待状态，避免覆盖其他申请已经发布的错误。

## 三、只读验证

| 检查项 | 结果 |
|---|---|
| HEAD | `0f8f3bb7` |
| R4 报告及指定六个文件 | 已复核 |
| `git diff --check 0f8f3bb7` | 空，退出码 0 |
| `git diff --name-only 0f8f3bb7 -- mesh/` | 空，退出码 0 |
| 仓库文件修改 | 无 |

注意，`LocalPTYInitialControlClaimTests+R3Concurrency.swift` 当前为未跟踪文件，已直接读取复核，提交时需确保纳入版本控制。

本次为增量只读静态复审。用户提供的 53/53、83/83 测试及脚本通过记录未独立重跑。

## 四、最终裁决

三个核心阻断问题均已消除，剩余三项为非阻断性问题。本轮通过。

**VERDICT: APPROVE**
**P0: 0 | P1: 0 | P2: 3**