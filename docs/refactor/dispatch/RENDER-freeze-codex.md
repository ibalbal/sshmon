# 派发单 · RENDER-freeze：窗口被遮挡期间高速输出后，终端画面永久冻结（P1，2026-12-23 实机复现）

## 现象（用户可见）
1. Mac App 新建本机终端，运行 `seq 1 200000`。运行期间窗口被别的应用遮挡（台前调度里不在主舞台上）。
2. 窗口回到前台后，画面只刷新了一次，停在 `199942…199977`，不是最终状态（`200000` 和新提示符都没出现）。
3. 之后不论滚动、按回车还是改窗口尺寸（状态栏已显示 102×36 → 135×36），画面都不再变化。标签标题能正常变回 `zsh`，说明数据已经收到并解析了，只是没有画出来。

## 现场证据（`docs/refactor/phase-2-evidence/render-freeze-20261223/`）
- `frozen-window.png`：冻结时的窗口截图。
- `app-sample-frozen.txt`：2 秒采样。渲染线程 `com.airtty.render.workbench-*` 在 `CFRunLoopRun` 空闲等待，主线程正常，没有锁等待。所以这不是死锁，而是渲染线程根本没被唤醒。

## Claude 的初步判断（你要验证，不要照搬）
- 窗口被遮挡时提交的 drawable，presented 回调可能一直不来，或者被丢弃。之后 `inFlight` 计数（`submitter.surfaceInFlightCount` / `drawableSource.inFlightDrawableCount` / `mailbox.waitingForInFlightRelease`）一直停在上限。`TerminalRenderSurface.swift:162,180,236-243,288-329` 的 `inFlightFull` 分支于是永远成立，后面的帧都提交不了。
- 另一种可能：遮挡切回可见时，`applyPolicyChange` 或 cadence 时钟没有恢复，有待渲染的工作却没被调度。
- 先用确定性测试把根因钉死，再修。

## 要求
1. **先写 RED**：用可控的假 drawable 源或假时钟复现「遮挡中提交 → presented 不回 → 回到可见后仍不再出帧」，并把 RED 输出存进证据目录。如果根因不是上面两种之一，就按实际根因写。
2. **结构性修复**：「在途名额」的释放必须有唯一所有者，并且能在所有路径上结构化地释放。例如以 GPU completion 为准释放，presented 只用来统计；或者在遮挡、可见性切换时由所有者统一回收在途帧。不要在某个调用点额外加「如果卡住就重试」的定时补丁。不要新增标志位来豁免某个场景。现有的 watchdog 如果本来就是为这类情况设计的，要说明它为什么没生效，并在它的所有者那里修。
3. 遵守 `docs/refactor/cards/AGY-CODE-RULES.md` 的全部硬规则，尤其是第 3 条：锁内不调用外部代码。在结果文件里列出你改到的每个锁体。
4. 跑完 SwiftTerm 包的测试，以及 `./scripts/test-all.sh --only swiftterm`（或等价的分步命令），附上命令和结果摘要。双轨全量门禁由 Claude 来跑。
5. 交付 `docs/refactor/cards/RENDER-freeze.result.md`：根因（引用文件和行号）、改了什么、删了什么、测试与证据、未完成项。

## 禁止
不运行 git，不读 `.git`；不读任何凭据文件；不修改系统网络配置；只改 `Packages/SwiftTerm/**`，以及确有必要时的 `App/macOS/Terminal/**`（要说明理由）。节省额度：回复不超过 10 行，细节写进 result.md。

## 追加证据（11:16，派发之后）
- 冻结之后在同一窗口里按 ⌘T 新开一个标签：新标签只画出了第一帧（提示符），之后输入的字和命令输出都不再显示。
- 但 `/dev/ttys003`（新标签对应的 tty）的读写时间戳在 11:16:00 更新了，说明输入送达了 shell，shell 也有输出。
- 结论：冻结的范围是整个窗口的渲染管线（每个窗口一条渲染线程），不只是出事的那个窗格。根因要能解释这一点。
