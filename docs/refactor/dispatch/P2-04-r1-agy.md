你是 agy（AirTTY 重构的执行代理），执行 **P2-04 返工 1（唯一一轮返工）**。用 swarm 并行，按下文归属分工，文件不交叉。在主工作区 `/Users/y/data/ios/sshmon` 进行，保留第一轮全部改动；不 commit、不 push。**所有 worker 只用 Gemini 4 Neon (XHigh)，不得切换模型。**

## 先读
1. 审查：`docs/refactor/dispatch/P2-04-codereview-codex.last.md`（B1–B8、S1–S9、四、五、六节；逐条证据与修改建议，本轮以它为准）。
2. 契约 `docs/refactor/cards/P2-00-interface.md` §5.2.1 末尾新增的 **「P2-04 返工补定」**（Claude 裁定，逐条遵守），以及 §9。
3. 原卡 `docs/refactor/dispatch/P2-04-agy.md`（范围、禁止目录、验收项不变）。

## 必修
| 编号 | 问题 | 要求 |
| --- | --- | --- |
| B1 | 「4T 平台下限」不成立 | 按「延迟基线先做对照实验」建独立最小 Metal 探针（完整源码放 `docs/refactor/phase-2-evidence/p2-04-r1-probe/`），逐帧原始数据 + Instruments 轨迹；结果文件撤回「平台下限」「内核零额外帧」 |
| B2 | 调度放大离散交互延迟 | 按「延迟验收口径」：输入事件立即唤醒 + 提前准备，`Update.drawable` 到达只核对、编码、提交；采用探针最优 layer 配置与 drawable 数；内核相对探针最优配置额外延迟 P95 ≤ 0.5T（回显、滚动、首帧、外观切换分别计算）。空闲首键当前 8T 必须解释并消除多出的部分 |
| B3 | 延迟测试不关联画面 | 按「测量规则」重写 UX 延迟与连续性基准：提交 ID 关联、第一份含目标内容的有效呈现、每条件 ≥ 1000 个随机相位样本、超时计数、预算断言、不阻塞主 RunLoop；补拖选 |
| B4 | 跨会话旧帧 | 按「会话与资源隔离」；四类反例测试；用真实 Metal 重做「100 次迁移逐帧错误会话像素为 0」 |
| B5 | 图片缓存跨会话碰撞 | 内部身份 `(sourceID, ImageResourceKey, deviceGeneration)`；异步插入原子核对；超预算返回背压；两真实 guard 相同局部 ID、不同纯色图片交替绘制逐帧验像素 |
| B6 | 三次重试丢画面、恢复不完整 | 按「恢复不设会丢画面的上限」；测：连续丢弃 > 3 次、旧代次占满在途槽位、异步持续失败、atlas 永久不足、设备重建，均在无新输出时最终呈现最新画面 |
| B7 | 提交 / GPU / 呈现混用 | 按「有效呈现」；删除合成正值 `presentedTime` 及对它的正值断言 |
| B8 | 锁预算超限 | 按「锁预算是绝对上限」；C5 最大 1.6 ms 定位修复；C1、C6、C7、`resize_reflow_hold`、`scroll_wait` 计量边界改正；10 万行滚动等待 P99 45 ms 定位；高基数反向语料（S8） |
| S1 | 窗口线程生命周期 | 按「窗口线程独占」 |
| S2 | 历史锚点 | 保留原始锚点及来源代次，两端分别校验，裁掉即明确拒绝；reflow 后无法映射即拒绝 |
| S3 | 几何映射不统一 | 行变换、裁剪、像素取整、字符映射进 `TerminalPresentedSnapshot`，绘制、命中、IME、选择手柄、链接、无障碍共用；补尾列、双宽行、余量、反向拖选、跨 scale 测试 |
| S4 | 调色板默认色判定 | 引擎记录默认 / 显式来源，不以 RGB 相等判断；OSC 10/11/12、110/111/112 等于默认值时查询与像素一致 |
| S5 | Surface 策略缺口 | 隐藏时零唤醒（保留 dirty，可见时一次取最新）；解绑清定时器与待提交；焦点、光标模式、辅助功能偏好收进唯一策略状态；按键、焦点、IME 开始产生亮相位绘制 |
| S6 | DEC / 清屏 / copyFrame | 先清本轮增量再判 DEC；清屏硬截止从 `lastMutationTime` 起算；保留旧场景的重复提交不计有效变化 |
| S7 | 选区主题重排字、LRU 引用环 | 排字键只含文字、布局、字体、逻辑连字断点；颜色与交互覆盖独立；独立逻辑光标位置；LRU 拆环；断言底层排字次数 |
| S9 | 可访问性 / signpost / HUD 高估 | 十个阶段 signpost 实际打点 + Instruments 轨迹；Debug 宿主 HUD 截图；`reduceMotion`、强调色的消费路径 |
| 4.3 | 轮询 | 删除 `while !resizeDone` / `!renderDone` / `parseDone` 轮询，改事件驱动与屏障 |
| 严格并发证据 | | 完整命令、文件列表、原始诊断 |

可选：O1–O3（做了列出）。

## 文件归属（swarm）
| Agent | 范围 |
| --- | --- |
| probe | B1 探针（独立目录，不进 SwiftTerm 包）与数据分析，产出最优配置建议给 sched |
| sched | B2、B6、B7、S1、S5、S6：`TerminalMetalDisplayLink`、`TerminalFrameScheduler`、`TerminalWindowRunLoopRuntime`、`TerminalWindowRenderThread`、`TerminalRenderSurface*`、`TerminalSurfaceSubmitter`、`TerminalRenderInvalidation`、`TerminalBlinkAndEraseController`、`TerminalMetalRenderer`（呈现时钟部分）及测试 |
| iso | B4、B5：`TerminalImageTextureCache`、`TerminalMetalSceneEncoder`、`TerminalGuardImages`、会话门与绑定代次相关文件及测试（与 sched 共用文件时由主 agent 先切分职责，不得同时编辑） |
| state | B8、S2、S4、S6 中 `copyFrame` 部分、S7：`TerminalStateGuard`、`TerminalRenderSource`、`TerminalViewport`、`TerminalColorResolver`、`TerminalGuardPalette`、`KittyGraphics`、`TerminalGuardImageRelayout`、`TerminalRowModel`、`TerminalRowCache`、`TerminalPresentedSnapshot*`、`TerminalIMEGeometryBuilder`、`TerminalOverlayBuilder` 及测试 |
| bench | B3、4.3、S9：`TerminalRenderIntegration*Benchmarks`、`TerminalRenderIntegration*Tests`、`TerminalRenderDiagnostics`、宿主 |
| verifier | 门禁、逐项验收、结果文件 |

主 agent 先在 progress 里写清共享文件的切分；任何文件同一时间只归一个 agent。

## 验收
- 原卡全部命令（Debug、Swift 6 严格并发、TSan、Release 基准、Metal API + Shader Validation、iOS Simulator 宿主、iOS Device 构建、`check-unwired-hooks.sh`）与 `./scripts/test-all.sh` 结论 **PASS**。
- 审查第五、六节 14 项功能与 12 项体验验收逐项重判：本轮修完的标「通过」并给测试名与数据；只缺真实 App / PTY / 120 Hz / 实机条件的标「待 P2-08」并写清缺什么；其余如实标「不通过」。**不得把内核原因的未达标写成平台限制。**
- 延迟表：每项给探针最优配置值、内核值、差值（以 T 计）、样本数、超时数。

## 交付
`docs/refactor/cards/P2-04.result.md` 新增「返工 1」节：逐条（B1–B8、S1–S9）怎么改的、删了什么、测试名、数据；修正首轮被审查指出高估的结论（第 4.4 节列出的项）。证据 `docs/refactor/phase-2-evidence/p2-04-r1-*`。
