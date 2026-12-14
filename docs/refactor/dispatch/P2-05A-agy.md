## P2-05A · macOS 终端分屏统一到 TerminalSplitTree

你是 AirTTY 重构执行代理 agy。

### 0. 唯一目标

将 macOS 现有终端分屏的布局、焦点、拆分、移除、比例调整全部迁移至已实现的 `SSHMonCore.TerminalSplitTree`，删除 App 中重复的两套分屏树及其算法。

保留现有页面布局、键盘操作、会话生命周期和业务功能。

本卡独立合入、独立验收，不接入 `TerminalSessionCore`，不切换渲染器，不修改连接层。

### 1. 前置与阅读

依赖 P2-02a 已通过审查。

先读：

1. `GEMINI.md`、`docs/refactor/PLAN.md`，重点为执行总则、阶段 2、页面规范。
2. `docs/refactor/TASKS.md`、`docs/refactor/cards/ACTIVE.md`。
3. `docs/refactor/cards/P2-00-interface.md` §7、§10。
4. `docs/refactor/cards/P2-02.result.md` 的 2a、行为差异与测试迁移。
5. `Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSplitTree.swift`。
6. `Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalSplitTreeTests.swift`。
7. `.claude/skills/apple-design/SKILL.md`。

确认 Claude 已登记 P2-05A，检查实际工作区差异与 ACTIVE 文件归属。若存在冲突，停止冲突文件，记录在结果中。

最多使用 3 个子 agent。不得 commit、push、建分支，不修改系统网络配置，不上传任何文件。

### 2. 允许修改的生产文件

以 `App/macOS` 为根目录。

```text
Terminal/Session/TerminalSplitContainer.swift
Terminal/Session/TerminalSplitNode.swift
Terminal/Session/SSHTerminalSession+SplitPanes.swift

Terminal/Views/TerminalSplitTreeView.swift
Terminal/Views/TerminalStageView.swift
Terminal/Views/TerminalSplitDividerView.swift
Terminal/Views/SplitDividerGrabNSView.swift
Terminal/Views/SplitDividerHandleRepresentable.swift

Workbench/WorkbenchCommandRouter.swift
```

`SSHTerminalSession+SplitPanes.swift` 仅允许修改分屏相关入口，不改外观、认证、终端输出与连接行为。

允许修改对应分屏测试，包括：

```text
App/Tests/SSHMonAppTests/
    TerminalSplitAndPasteSanitizationTests.swift
    TerminalSplitAndPasteSanitizationTests+MenuAndMetal.swift
    TerminalSplitPolishTests.swift
    TerminalArchitectureUpgradeTests+PaletteAndSplits.swift
```

允许新增职责明确的 App 分屏测试文件。

### 3. 禁止范围

不得修改：

- `mesh/**`
- `Packages/SSHMonKit/**`
- `Packages/SwiftTerm/**`
- `App/iOS/**`
- `TerminalConnectionDriver.swift`
- `SSHTerminalSession+Connection*.swift`
- `Workbench/LocalPTY*.swift`
- 认证、凭据、连接目标与重连代码。
- Metal、CG、解析器、输入编码及输出合并器。
- 其他任务的结果文件和接口契约。

不得新增页面、设置、开关、临时模型或持久化格式，不在本卡实现跨启动恢复。

### 4. 实现要求

#### 4.1 唯一布局状态

`TerminalSplitContainer` 持有且只持有一份 `TerminalSplitTree`。

```swift
private var tree: TerminalSplitTree
```

初始化使用主会话已有 UUID。

视图与代码需要的根节点、叶子顺序、数量、焦点全部从 `tree` 派生。不得另存 `layoutRoot` 或第二份可写焦点状态。

叶子只保存会话 UUID。平台继续负责：

- 主会话与伴随会话对象的生命周期。
- UUID 到会话的映射。
- AppKit 第一响应者。
- 广播输入开关与分发。
- 跨主机目标选择及当前目录继承。
- 未读、响铃、审批状态的聚合展示。

不得把会话对象放回共享树。

#### 4.2 全部树操作迁移

| 操作 | 唯一实现 |
|---|---|
| 初始化 | `TerminalSplitTree(leaf:)` |
| 分屏 | `tree.split` |
| 关闭窗格 | `tree.remove` |
| 更新比例 | `tree.setRatio` |
| 设置焦点 | `tree.focus` |
| 读取顺序 | `tree.leaves` |
| 方向邻居 | `tree.neighbor` |
| 全部等分 | `tree.equalize`，仅用于现有对应操作 |

现有下一窗格、上一窗格继续按阅读顺序循环。方向导航使用几何邻居，不能改变这两类操作的既有语义。

单个分隔条双击恢复 0.5，只重置该分隔条，不能误调用整树等分。

#### 4.3 统一限制

按照 P2-00 §7 与 P2-02a 的已确认行为：

- 上限使用 `TerminalSplitTree.maxLeaves`，当前为 8。
- 比例由共享树限定在 0.1～0.9。
- 初始比例 0.5。
- 无效比例、重复 UUID、错误目标处理复用共享实现。

删除 App 内独立的 6 叶上限、0.2～0.8 限制及重复 clamp 算法。

窗口太小时可以在视图层处理实际可用尺寸，不能反向生成第二套布局模型。

#### 4.4 保留现有会话行为

- 同主机分屏继承当前目录。
- 跨主机分屏不得继承源主机目录、凭据或错误的跳板配置。
- 关闭主窗格后，存活的伴随窗格继续工作。
- 关闭非最后窗格不得关闭整个标签。
- 分屏失败时不得遗留被创建但不属于树的会话。
- 达到 8 叶时，第 9 次请求必须在创建会话前被拒绝。
- 只剩一个窗格时关闭广播输入。
- 分屏内输入、菜单、焦点、未读、响铃、连接数量保持原有行为。
- 不新增认证请求，不改变同主机连接复用策略。

#### 4.5 视图迁移

`TerminalSplitTreeView` 直接递归展示 `TerminalSplitTree.Node`。

遇到 `.leaf(UUID)` 时通过容器解析会话对象。不得通过 `buildSplitNode` 重新构建包含会话对象的镜像树。

视图边界负责 `Double` 与 `CGFloat` 的转换。分隔条拖动、鼠标状态、双击复原和现有 resize 时机保持一致。

### 5. 必须删除

```text
App/macOS/Terminal/Session/TerminalSplitNode.swift
SplitNode
TerminalSplitContainer.LayoutNode
SplitAxis
buildSplitNode(from:)
layoutRoot
replacingLeaf(_:with:)
updatingRatio(splitID:ratio:)
removingLeaf(_:)
```

删除旧树持有的独立焦点状态及重复布局算法。

允许保留查询性质的计算属性，以减少平台调用方重复解析。禁止以 typealias、包装旧树或复制共享算法来通过删除检查。

### 6. 并行文件归属

| 执行者 | 文件归属 |
|---|---|
| 主 agent | `TerminalSplitContainer.swift`、`TerminalSplitNode.swift`、必要的分屏会话入口、集成与结果 |
| 子 agent A | `TerminalSplitTreeView.swift`、`TerminalStageView.swift`、3 个分隔条文件 |
| 子 agent B | `WorkbenchCommandRouter.swift`、分屏快捷键及关联测试 |
| 子 agent C | 分屏生命周期、比例、焦点、对象释放及新增回归测试 |

主 agent 开始前明确每个测试文件的唯一编辑者。子 agent 不得同时修改同一文件。

### 7. 验收清单

以下全部必须有证据。

| 编号 | 验收项 | 通过条件 |
|---|---|---|
| A1 | 初始化 | 单叶 UUID 与焦点一致 |
| A2 | 横向与纵向分屏 | 阅读顺序、方向、焦点正确 |
| A3 | 非对称嵌套 | 几何邻居与共享树结果一致 |
| A4 | 上限 | 8 叶成功，第 9 次拒绝，无多余会话 |
| A5 | 比例 | 0.1、0.9、0.5 边界及复原正确 |
| A6 | 同主机目录 | 继承当前焦点会话目录 |
| A7 | 跨主机目录 | 不继承另一主机目录 |
| A8 | 焦点 | 快捷键、菜单、鼠标点击与第一响应者一致 |
| A9 | 关闭主窗格 | 存活伴随窗格不消失、不复活已关闭主窗格 |
| A10 | 关闭其他窗格 | 只关闭目标窗格，焦点移到正确兄弟节点 |
| A11 | 广播 | 每个有效目标恰好收到一次，源窗格不重复 |
| A12 | 单窗格 | 广播关闭，控制状态一致 |
| A13 | 生命周期 | 关闭和整体清理后无残留 companion 或重复停止 |
| A14 | Codable | 共享树往返保持 ID、比例、焦点，非法布局被拒绝 |
| A15 | 视觉 | 原有工具栏、标题、分隔条、焦点指示与快捷键无非预期退化 |
| A16 | 连接复用 | 分屏代码不引入额外认证或新的连接管理路径 |

保留原有测试的有效行为断言。涉及旧 6 叶和旧比例的断言按 2a 契约更新，并在 result 解释行为变化。不得通过删除测试、跳过测试或放宽其他断言获得通过。

### 8. 验证命令

共享树定向验证：

```sh
swift test --package-path Packages/SSHMonKit \
  --scratch-path .build/p2-05a-spm \
  --filter TerminalSplitTreeTests
```

App 开发期回归：

```sh
./scripts/test-all.sh --only app
```

旧符号删除检查：

```sh
git grep -n -w -E \
'SplitNode|LayoutNode|SplitAxis|buildSplitNode|layoutRoot|replacingLeaf|updatingRatio|removingLeaf' \
-- App/macOS App/Tests
```

结果应为零。同步清理测试中的旧类型描述。

最终门禁：

```sh
./scripts/check-unwired-hooks.sh
./scripts/test-all.sh
```

`--only app` 只计 PARTIAL。最终 direct 必须 PASS，不使用外部 netd 夹具。

### 9. 证据与交付

```text
docs/refactor/cards/P2-05A.progress.md
docs/refactor/cards/P2-05A.result.md

docs/refactor/phase-2-evidence/p2-05a/
    split-tests.txt
    deletion-audit.txt
    test-all-summary.txt
    before/
    after/
```

至少提供：

- 单窗格、横向、纵向、嵌套、8 叶、关闭主窗格后的真实 App 截图。
- 分隔条拖动、焦点切换、广播和关闭的录屏或可重复测试证据。
- 同主机分屏没有新增认证路径的验证记录。
- 每个 agent 的实际修改文件。
- 测试命令、输出摘要、删除检查、全量 summary 原始路径。
- 未完成项与超出范围的问题。

本卡不新增页面。如果执行中发现必须改变用户操作、增加控制项或重做分屏视觉，先停止对应 UI 变化，提交 Claude 按 PLAN §5.3 裁定。

完成后标记待审，由 Claude 按 `REVIEW.md` 审查。不得自行标记通过。

**派发卡结束。**

---


### 执行约束（Claude 补充）
- 在独立 worktree `/Users/y/data/ios/sshmon-wt/p2-05a`（分支 `refactor/p2-05a`）执行；主工作区只读。同时有 agy 在另外两个 worktree 做 P2-09 与 P2-02b-1b-i，互不相干。
- 只用 Gemini 4 Neon (XHigh)；不要 monitor；最多 3 个子 agent；不 commit、不 push；构建目录 `.build/p2-05a*`；遇系统弹窗或锁屏只记录不等待。
- 规格缺口写进结果「质询」并停在该项。
