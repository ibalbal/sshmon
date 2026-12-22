# 05C / 06C Wave 0 · 平台内部边界先行（Claude 2026-12-22）

共用的 Core 接口已经由 `P2-0506-pre` 合入（`e4efe26`）。并行子块开工前，每端还要先冻结一份**平台内部边界**，让各子块按同一份协议编码，不在集成时才发现对不上。两张卡并行，各用一个 worktree。只新建契约文件、占位实现和最小测试，**不迁移任何调用方**。

## 05C-0（Mac）
按 `cards/P2-05C.plan.md` §3.2 的「Wave 0」，去掉已由 pre 卡完成的部分：
- 新建 `App/macOS/Terminal/Host/MacTerminalHostContracts.swift`：
  - `MacWindowRenderThreadProviding`；
  - `MacTerminalSessionDriver`：`SSHShellView` 调用的会话动作与只读状态。列全 05C-C 需要的输入、选区、搜索、IME、语义、投递、生命周期动作，签名直接对应 Core API；
  - `MacTerminalLayoutMetrics`、`MacTerminalPresentationBuilder`。
- 新建 `App/macOS/Terminal/Host/DemoTerminalPTYTransport.swift`：Demo 走与生产相同的 Core 链路，不调用 `terminal.feed`。
- 在每个协议成员的文档注释里写明唯一实现方（05C-A / B / C / D 中的哪一块），以及调用的 Core API。
- 测试：Demo transport 的事件序列；协议能被一个测试替身实现。

## 06C-0（iOS / iPadOS）
按 `cards/P2-06C.plan.md` §3.2–3.3，冻结 06C-A（SwiftTerm iOS 视图）与 06C-B（会话控制器）、06C-C（恢复入口与状态界面）之间的边界：
- 新建 `Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalHostContracts.swift`，内容是视图对外的协议与回调：
  - 视图向控制器上报的输入、手势、选区、IME、可见性事件；
  - 控制器向视图下发的绑定、呈现策略、布局；
  - 视图只读 `TerminalPresentedSnapshot`。
- 新建 `App/iOS/Terminal/MobileTerminalSessionContracts.swift`：06C-C 依赖的控制器只读状态与动作，包括连接、控制权、存档状态、历史只读，以及关闭 / 分离 / 忘记 / 申请控制 / 重新连接。签名对应 Core API。
- 在每个成员的文档注释里写明唯一实现方（06C-A / B / C / D），以及调用的 Core API。
- 测试：协议能被测试替身实现；编译通过。

## 共同要求
- 先读 `cards/AGY-CODE-RULES.md`、本卡对应端的 `P2-05C.md` / `P2-06C.md`、对应的 `.plan.md`，以及 `design/interaction-motion.md`。
- 契约里不出现第二份状态（只读投影，或者直接转发 Core）；不出现「以后再接」的空动作（零假按钮）。
- 报告写入 `docs/refactor/phase-2-evidence/p2-05c-0.md` / `p2-06c-0.md`，列出每个成员及其唯一实现方，写完即停止。
