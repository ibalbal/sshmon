# P2-08a · 阶段 2 门 2 对比

对照 `docs/refactor/phase-0-evidence/terminal-baseline.md`（2026-12-08）与本次两次 Debug 复跑。
原始 JSON：`run-1.json`、`run-2.json`。摘要：`run-1.md`、`run-2.md`。

达标取两次中较差的一次：吞吐取低，主线程最大阻塞取高，上屏帧率取低，内存取高。

## 环境

| 项目 | P0 基线 | 本次 | 是否相同 |
| --- | --- | --- | --- |
| 机型 | Mac14,6 | Mac14,6 | 相同 |
| CPU / 内存 | Apple M2 Max，12 核，64 GiB | Apple M2 Max，12 核，64 GiB | 相同 |
| 操作系统 | macOS 26.6 (25G72) | macOS 26.6 (25G72) | 相同 |
| 构建 | Debug，`SSHMON_MAS_BUILD=NO`，hosted `SSH Mon.app` | 相同 | 相同 |
| 显示器硬件 | 1920×1080，UI Looks like 1920×1080 @ 60.00Hz，Main Display=Yes，scale 1.0x，Chipset Apple M2 Max | 相同字符串 | 相同 |
| 节拍模式 | `hasLiveDisplay=false`。无物理显示回调，主线程 120 Hz `DispatchSourceTimer`，再调用 `drawNowOnActiveVSync` | `hasLiveDisplay=true`。活的 `CADisplayLink`，屏幕最大 60 Hz。基准把策略请求设为 120 Hz；`MacWindowRenderHost` 随后按窗口状态改写，结束时 `policyHz` 为 30（run 1 的 ssh 滚动为 60）。`measuredCadenceHz` 两次都是 60.00 | 硬件相同，采集节拍不同。见下方说明 |
| SSH 目标 | 临时回环 OpenSSH，`127.0.0.1:59862`，engine=native | 临时回环 OpenSSH，run 1 `127.0.0.1:53809`，run 2 `127.0.0.1:61935`，engine=sshcore（同一原生引擎） | 同一类目标，端口每次新建 |
| 数据集 | 52,428,800 字节 cat；100,000 行滚动 10 s；5 会话 × 2,000 行/秒 × 10 s | 相同 | 相同 |
| 网格 | 137×35 | 140×35 | 差 3 列 |
| 数据目录 | （P0 未隔离到此口径） | `/tmp/airtty-app.AVgMag`、`/tmp/airtty-app.EsJjdL`。socket 为 `<root>/run/c.sock`。netd 是本工作区 Debug `SSH Mon.app/Contents/Helpers/sshmon-netd`，参数 `--state-dir <root>/mesh` | 本次隔离 |

节拍说明：本机是 60 Hz 外接屏，没有 ProMotion。没有安装假的 120 Hz 时钟，也没有关掉垂直同步。上屏帧来自渲染线程的 `presentedFrames`（`MTLDrawable.presentedTime`）。P0 表里约 118 fps 的 Metal `draw()` 是回退路径里 `setNeedsDisplay` 与 `drawNowOnActiveVSync` 各记一次，基线正文已写明那不是 120 Hz 扫描。

## 门 2

### (a) 50 MiB cat

| 指标 | 模式 | 基线 | run 1 | run 2 | 本次（较差） | 变化 | 达标 |
| --- | --- | ---: | ---: | ---: | ---: | --- | --- |
| 吞吐 (MiB/s) | local | 3.42 | 3.63 | 3.55 | 3.55 | +0.13 | 是 |
| 吞吐 (MiB/s) | ssh | 3.13 | 3.64 | 3.39 | 3.39 | +0.26 | 是 |
| 最大主线程阻塞 (ms) | local | 13241.21 | 18.23 | 25.74 | 25.74 | −13215 | 是 |
| 最大主线程阻塞 (ms) | ssh | 102.60 | 18.49 | 21.23 | 21.23 | −81.4 | 是 |
| 主线程掉帧率 | local | 99.8%（相对 120 Hz 定时器） | 0.0% | 0.1% | 0.1%（相对 60 Hz 显示链路） | 主线程不再被 cat 冻住 | 是（占用下降） |
| 主线程掉帧率 | ssh | 88.7% | 0.0% | 0.0% | 0.0% | 下降 | 是 |

P95 主线程间隔：local 基线 1276.99 ms，本次较差 16.70 ms；ssh 基线 86.55 ms，本次较差 16.74 ms。

### (b) 10 万行滚动，上屏帧率

门限是 macOS ≥ 120 fps。本次数字是渲染线程真正上屏的帧。

| 指标 | 模式 | 基线 | run 1 | run 2 | 本次（较差） | 达标 |
| --- | --- | ---: | ---: | ---: | ---: | --- |
| 上屏平均 FPS | local | 118.4（双计的 `draw()`，不是扫描） | 58.4 | 55.7 | 55.7 | 否 |
| 上屏平均 FPS | ssh | 118.0（同上） | 59.3 | 58.3 | 58.3 | 否 |
| 上屏最差 1s FPS | local | 116.0（同上） | 54.3 | 46.6 | 46.6 | 否 |
| 上屏最差 1s FPS | ssh | 117.0（同上） | 54.9 | 54.2 | 54.2 | 否 |
| 主线程滚动步进 FPS | local | 60.1 | 60.0 | 60.0 | 60.0 | 与 60 Hz 面板一致 |
| 主线程滚动步进 FPS | ssh | 60.0 | 60.0 | 60.0 | 60.0 | 与 60 Hz 面板一致 |

两次的 `measuredCadenceHz` 都是 60.00。上屏间隔的中位在 16.7 ms。最差 1 秒 46.6 fps 是一次顿一下，不是 30 Hz 封顶。数值没有到 120，因为这块屏和它的显示链路就是 60 Hz。

### (c) 5 会话内存

顺序与基线相同：先 cat，再 10 万行滚动，再采样。ssh 段仍留着前面滚动缓冲的页。基线把 `phys_footprint` 峰值和 RSS 增量当作更可比较的数。

| 指标 | 模式 | 基线 | run 1 | run 2 | 本次（较差） | 达标 |
| --- | --- | ---: | ---: | ---: | ---: | --- |
| 峰值 RSS (MiB) | local | 384.1 | 715.3 | 710.1 | 715.3 | 否 |
| 峰值 RSS (MiB) | ssh | 781.8 | 381.5 | 763.3 | 763.3 | 是 |
| RSS 增量 (MiB) | local | +69.1 | +99.1 | +122.2 | +122.2 | 否 |
| RSS 增量 (MiB) | ssh | +25.6 | +58.8 | +23.1 | +58.8 | 否 |
| 峰值 footprint (MiB) | local | 234.1 | 307.8 | 233.6 | 307.8 | 否 |
| 峰值 footprint (MiB) | ssh | 252.8 | 614.8 | 127.0 | 614.8 | 否 |

local 峰值 RSS 两次都在 710–715 MiB，采样开始时已经是 588–616 MiB（基线同时点 315.0）。这组是稳定偏高。ssh 的 footprint 两次分别是 614.8 和 127.0，不能当成一个稳定值；较差一次仍高于基线。

## 滚动期间标签 chip

测了。方法：滚动开始前用 `withObservationTracking` 读标签 chip 会读的同一组属性。local 读 `core.state.controllerDeviceName`、`isHistoryOnly`、`link`。ssh 读 `SSHTerminalSession.tabActivitySubtitle`。滚动 10 秒内的作废次数：

| 运行 | local 作废 | local 滚动步数 | local `statePublishDelta` | ssh 作废 | ssh 滚动步数 | ssh `statePublishDelta` |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| run 1 | 601 | 601 | 1 | 602 | 602 | 0 |
| run 2 | 604 | 603 | 1 | 600 | 601 | 0 |

作废次数和滚动步数相同，大约每秒 60 次。`statePublishDelta` 几乎不动，所以不是那一个发布计数。滚动更新 `core.state` 时，标签 chip 的观察被整份作废。这就是 BACKLOG 里「粗粒度 core.state 观察」在这台机器上的量级。
