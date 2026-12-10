# Terminal Performance Baseline (Phase 0 · P0-02)

> 供阶段 2（终端层：解析移出主线程、共享行模型、Metal 渲染、本机 PTY 迁入 `netd`）前后对比。
> 原始 JSON 数据同目录保存于 `terminal-baseline.json`。

## 1. 测试环境

| 项目 | 值 |
| --- | --- |
| 采集时间 (UTC) | `2026-12-08T06:31:04Z` |
| 基线提交 | `338fd38` |
| 构建配置 | `Debug`（Hosted `SSH Mon.app` via `xcodebuild`, `SSHMON_MAS_BUILD=NO`） |
| 机型 | `Mac14,6` |
| CPU | `Apple M2 Max`（12 核） |
| 内存 | `64 GiB` |
| 操作系统 | `macOS 26.6 (25G72)` |
| 显示器 / 帧节拍模式 | `non-ticking/headless display -> 120 Hz main-thread DispatchSourceTimer + MetalTerminalRenderer.drawNowOnActiveVSync`（scale `1.0x`）；Chipset Model=Apple M2 Max; Resolution=1920 x 1080 (1080p FHD - Full High Definition); UI Looks like=1920 x 1080 @ 60.00Hz; Main Display=Yes; |
| Metal 硬件支持 | `True` |
| SSH 测试目标 | ephemeral loopback OpenSSH sshd (127.0.0.1:59862, engine=native; zero network latency) |

## 2. 测量方法与复现命令

- **复现命令**：
  ```sh
  ./scripts/bench/terminal-bench.sh
  # 指定外部真实远端 SSH 主机：
  # ./scripts/bench/terminal-bench.sh --ssh-host <host> --ssh-user <user> --ssh-key ~/.ssh/id_ed25519
  ```
- **宿主与零产品代码侵入**：通过 `App/Tests/SSHMonAppTests/TerminalPerformanceBaselineBench.swift`（仅在 `TEST_RUNNER_AIRTTY_RUN_TERMINAL_BENCH=1` 时激活）在真实 `SSH Mon.app` 宿主进程内分别创建可见 `NSWindow`（`1120×680` 单窗 / `1400×760` 五窗格）与真实 `LocalPTYSession`（`forkpty`，**无** `TerminalOutputCoalescer`）及 `SSHTerminalSession`（Go `sshcore` 原生通道 + `TerminalOutputCoalescer`）。
- **帧率与掉帧采集**：
  - 主线程 `CADisplayLink`（`window.displayLink`，`preferredFrameRateRange = 60...maxFPS`）：连续回调间隔 `dt > 1.5 × (1/targetFPS)` 记为掉帧，掉帧数累加 `max(1, round(dt / targetPeriod) - 1)`，直接反映主线程解析阻塞。
  - `MTKViewDelegate` 转发代理：在不改动 `SwiftTerm` 的前提下记录每次 `MTKView.draw(in:)` 时间戳，统计真实 GPU 绘制帧数与 FPS。
- **三组负载**：
  - **(a) 50 MiB `cat`**：确定性 `52,428,800` 字节（`50.00 MiB`，80 B/行）ASCII 日志文件，发送 `cat <file> && printf '\n<sentinel>\n'` 至终端末行命中哨兵。
  - **(b) 100,000 行 scrollback 滚动**：设置 `changeScrollback(100,000)` 并经会话 `awk` 灌满 `100,000` 行，随后在每个 `CADisplayLink` tick 调用 `SSHShellView.smoothScroll(pixelDeltaY: ±140pt)` 往返持续滚动 `10` 秒；分别输出平均 FPS、最差 1 秒窗口 FPS 与最差瞬时 FPS（`1 / maxDt`）。
  - **(c) 5 会话并行持续输出**：5 个并排可见终端窗格同时以 `python3` 每 50ms 批量输出（每会话 `2,000` 行/秒，约 `160 KiB/s`，5 会话合计约 `800 KiB/s`），预热 1s 后每 250ms 采样一次 `mach_task_basic_info.resident_size`（RSS）、`task_vm_info.phys_footprint` 与 `getrusage(RUSAGE_SELF)` 进程 CPU%，持续 `10` 秒。

## 3. 汇总结果

### (a) `cat` 50 MiB 文本文件耗时与掉帧

| 会话模式 | 渲染器 | 网格 (col×row) | 耗时 (s) | 吞吐 (MiB/s) | 目标 Hz | VSync 回调数 | VSync 掉帧数 | 掉帧率 (%) | P95 帧间隔 (ms) | 最大主线程阻塞 (ms) | Metal `draw()` 帧数 |
| --- | --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `local` | Metal | 137×35 | 14.629 | 3.42 | 120 | 4 | 1750 | 99.8% | 1276.99 | 13241.21 | 7 |
| `ssh(native)` | Metal | 137×35 | 15.959 | 3.13 | 120 | 211 | 1660 | 88.7% | 86.55 | 102.60 | 318 |

### (b) 100,000 行 scrollback 持续滚动 10 秒 FPS

| 会话模式 | 灌满耗时 (s) | 实际 `yBase` | 滚动步数 | VSync 平均 FPS | VSync 最差 1s FPS | 最差瞬时 FPS | VSync 掉帧 | P95 / P99 / Max (ms) | Metal 平均 FPS | Metal 最差 1s FPS | Metal `draw()` 总帧数 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | --- | ---: | ---: | ---: |
| `local` | 2.49 | 99,973 | 603 | 60.1 | 59.0 | 51.3 | 584 | 17.86 / 18.19 / 19.51 | 118.4 | 116.0 | 1187 |
| `ssh(native)` | 2.69 | 99,976 | 603 | 60.0 | 60.0 | 43.2 | 584 | 17.97 / 19.11 / 23.14 | 118.0 | 117.0 | 1186 |

### (c) 5 会话并行持续输出：App 内存（RSS / Physical Footprint）与 CPU

| 会话模式 | 采样点数 | 基线 RSS (MiB) | 平均 RSS (MiB) | 峰值 RSS (MiB) | RSS 增量 (MiB) | 峰值 Footprint (MiB) | 平均 CPU (%) | 峰值 CPU (%) |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `local` | 38 | 315.0 | 378.9 | 384.1 | +69.1 | 234.1 | 61.3% | 66.0% |
| `ssh(native)` | 38 | 756.2 | 781.3 | 781.8 | +25.6 | 252.8 | 64.6% | 74.0% |

## 4. 备注

- 当前会话的 CADisplayLink 在 200ms 探测期内未触发（无活跃物理显示输出 / 锁屏或虚拟屏，CVDisplayLink -6661），脚本自动切换至 120 Hz 严格主线程 DispatchSourceTimer，并在脏帧/滚动 tick 上同步调用 MetalTerminalRenderer.drawNowOnActiveVSync() 驱动真实 Metal GPU 渲染。

## 5. 关键基线发现（供阶段 2 参照）

1. **`cat 50 MiB` 主线程阻塞差异显著**：
   - `local`（`LocalPTYSession`）**没有** `TerminalOutputCoalescer`，每个 PTY 读块都直接 `Task { @MainActor in receiveInProcessOutput(bytes) }`，导致主线程最长连续冻结 **13,241.21 ms（13.24 s）**、期间仅收到 4 个定时器 tick（相对 120 Hz 掉帧 **99.8%**）、仅绘制 7 帧 Metal。
   - `ssh(native)`（`SSHTerminalSession`）具备 `TerminalOutputCoalescer`，最大阻塞降至 **102.60 ms**（P95 **86.55 ms**），绘制 **318 帧** Metal；但由于 `Terminal.feed` 仍在主线程同步执行，相对 120 Hz 仍掉帧 **88.7%**。两者吞吐均约 **3.1–3.4 MiB/s**（Debug 构建）。
2. **`100,000` 行滚动受当前虚拟屏 60 Hz 交换链节拍限制**：
   - 当前显示输出为 `1920 × 1080 @ 60.00Hz`，主线程滚动步进稳定在 **60.1 / 60.0 FPS**（最差 1s **59.0 / 60.0 FPS**，P95 **17.86 / 17.97 ms**）；表中 `584` 掉帧是相对 `120 Hz` 定时器目标计算所得（相对 `60 Hz` 交换链几乎零掉帧）。`Metal draw()` 次数（`1187 / 1186`）约为滚动步数（`603`）的 2 倍，因回退模式下每步同时触发了 AppKit `setNeedsDisplay` 与 `drawNowOnActiveVSync`。阶段 2 需在物理 ProMotion 120 Hz 屏幕上复跑以验证真机 `>= 120 fps` 目标。
3. **5 会话并行内存口径**：
   - `ssh(native)` 段的基线 RSS（`756.2 MiB`）保留了此前 `local` 段 `100,000` 行 scrollback 释放后尚未归还 OS 的 malloc 常驻页；更准确的活跃内存对比应看 `phys_footprint` 峰值（`local` **234.1 MiB** vs `ssh(native)` **252.8 MiB**）及 RSS 增量（`+69.1 MiB` vs `+25.6 MiB`）。
   - CPU 均值 `local` **61.3%**（峰值 **66.0%**）、`ssh(native)` **64.6%**（峰值 **74.0%**），对应合计 `10,000` 行/秒（约 `800 KiB/s`）的 5 窗格并行输出。

## 说明与局限

- CPU% 由 `getrusage(RUSAGE_SELF)` `(utime + stime) / wall × 100%` 计算（多核可超过 100%），仅计 `SSH Mon.app` 宿主进程（含进程内 Go `sshcore` 运行时），不含外部 shell/`python3`/`sshd` 子进程。
- 本次 `Debug` 构建基线用于与阶段 2 同样 `Debug` 配置下跑同一脚本做同口径对比；若需发布态对比，可将脚本中 `-configuration Debug` 改为 `Release`。
- 默认 SSH 模式使用本机临时回环 `sshd`（`127.0.0.1`），剥离公网抖动以聚焦 SSH 加解密/通道/合并器/解析/渲染开销；如需测真实广域网 SSH，传入 `--ssh-host <host> --ssh-user <user>`。
