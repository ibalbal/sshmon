## 06A fix1 复审：REJECT

**上轮 P0 已闭合，未发现新的确定性 P0。** 会话注册、广播授权和满树替换已有实质改善。剩余问题应先调整所有权与文件归属，避免再开一轮局部补丁。

### 一、五项设计裁定

| 项目 | 裁定 | 理由 |
|---|---|---|
| `WorkspaceLayout` | **方向正确，P2** | `TerminalStore.swift:69–88,124–136` 统一提交布局与撤销授权，合理。但 `TerminalSplitWorkspaceView.swift:152,175–176` 渲染读当前 `geo.size`，Store 读上次回写尺寸，存在短暂分歧。建议渲染也消费 `displayedLayout`，几何回调只提交尺寸。未发现可确定复现的误投。 |
| `deliverInput` | **接受** | `TerminalStore.swift:49–56,328–330` 是构造注入，生产与测试共用发送路径，无运行时测试分支，且 §0 已说明。无需为此新增协议或修改控制器。 |
| `replaceLeaf` | **行为通过，P2 质询** | `TerminalSplitWorkspaceView.swift:104–138` 使用公开操作重建，保住拓扑和比例，但重新生成全部 split ID，且 App 开始承担树遍历与重建。建议 Claude 补 Core 原生 `replaceLeaf`，保留节点身份。当前不单独阻断。 |
| 第一响应者 | **P1，未完全统一** | `MobileFullScreenTerminalView.swift:8–85` 的 pending 交接会校验活动会话，`RunLoop.perform` 本身未发现无条件抢夺。但 `TerminalRepresentable.swift:32–40` 仍有截图豁免及无条件异步 `becomeFirstResponder()`，存在第二个所有者。 |
| Demo 单次广播 | **接受** | `SSHMonIOSApp.swift:88–91,235–241` 属于 Debug 场景初始化，经过真实布局授权入口，没有绕过生产约束。 |

### 二、必须返工

1. **P1｜右侧打开动作与实际行为不符。** `TerminalTabStrip.swift:61–65,385–388`、`TerminalStore.swift:229–245`。双屏 `[A,B]`、焦点 B 时，长按 A 可选「置于右侧分屏」，执行后只聚焦 A，布局仍为 `[A,B]`。已有可见叶应隐藏该动作，或真正执行位置交换。补行为回归。

2. **P1｜第一响应者所有权仍分裂。** 上轮 `⌘W` 交接已修复，但旧宿主异步请求仍可覆盖协调器决策。建议 Claude 释放 `TerminalRepresentable.swift` 的挂载职责，让真实终端宿主直接通知协调器，删除旁挂的 `TerminalPaneResponderMountObserver`、延迟重试与旧异步抢焦点路径。无需再给每个异步窗口增加校验。

3. **验收缺口｜A7 尚未闭合。** `+TerminalSplitTests.swift:406–439` 证明了挂载、命中、改宽、独立 Diff 解析和导航栏存在。空白容器也可能通过命中断言。至少补一次真实伴随操作及可观察结果，例如 Diff 操作写入指定终端、SFTP 导航改变目录、监控内容匹配当前主机。可使用本地夹具。

### 三、上轮问题与证据

- **已闭合**：双屏 UI 上限、零宽叶排除、退出及紧凑切换撤销广播、统一注册、嵌套满树比例与拓扑、快捷键关闭交接。旧符号与直接写 `sessions` 扫描零命中。
- **A5/A6 通过**：`:264–307,310–378` 已验证真实输入代理目标、响应者交接、广播调用次数及隐藏叶排除。A6 证明发送端调用次数，不证明远端收包。
- **合并注意**：A8 `:487–490` 仍断言临时缩放跨会话传播，合入 06B 时必须改为会话隔离断言。验证套件主文件 `:356` 的单行迁移属于卡片归属冲突，可追认。

只读核对现有证据，RED `36/3`，两台模拟器 GREEN 均 `36/0`，hooks、Apple standards 均 PASS。未运行 Git 或测试。

**建议停止继续派发同范围 fix2。** 由 Claude 先解决宿主归属，再集中完成上述三项，Core 替换接口作为独立质询处理。