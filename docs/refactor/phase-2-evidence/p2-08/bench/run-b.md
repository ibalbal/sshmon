# Terminal Performance Run (Phase 2 · P2-08a)

> 与 `docs/refactor/phase-0-evidence/terminal-baseline.md` 同设备、同 Debug 构建、同数据集。
> 原始 JSON 数据同目录保存于 `terminal-bench.json`。

## 1. 测试环境

| 项目 | 值 |
| --- | --- |
| 采集时间 (UTC) | `2026-12-24T11:31:49Z` |
| 提交 | `n/a` |
| 构建配置 | `Debug`（Hosted `SSH Mon.app` via `xcodebuild`, `SSHMON_MAS_BUILD=NO`） |
| 机型 | `Mac14,6` |
| CPU | `Apple M2 Max`（12 核） |
| 内存 | `64 GiB` |
| 操作系统 | `macOS 26.6 (25G72)` |
| 显示器 / 帧节拍模式 | `live display TerminalWindowRenderThread (60 Hz)`（scale `1.0x`）；Chipset Model=Apple M2 Max; Resolution=1920 x 1080 (1080p FHD - Full High Definition); UI Looks like=1920 x 1080 @ 60.00Hz; Main Display=Yes; |
| Metal 硬件支持 | `True` |
| SSH 测试目标 | ephemeral loopback OpenSSH sshd (127.0.0.1:51205, engine=native; zero network latency) |

## 2. 测量方法与复现命令

- **复现命令**：
  ```sh
  ./scripts/bench/terminal-bench.sh
  # 指定外部真实远端 SSH 主机：
  # ./scripts/bench/terminal-bench.sh --ssh-host <host> --ssh-user <user> --ssh-key ~/.ssh/id_ed25519
  ```
- **宿主**：`TerminalPerformanceBaselineBench` 在真实 `SSH Mon.app` 内打开可见窗口。本机是 netd 托管的 `LocalPTYSession`，SSH 是 `SSHTerminalSession`。两者都用 `MacTerminalSurfaceView` 和窗口上的 `MacWindowRenderHost` 渲染线程。
- **帧率**：主线程 `CADisplayLink` 只衡量主线程阻塞。滚动帧率取渲染线程 `presentedFrames`（`MTLDrawable.presentedTime`）。无 ProMotion 时策略请求 120 Hz，并记下屏幕实际刷新率。
- **三组负载**：
  - **(a) 50 MiB `cat`**：确定性 `52,428,800` 字节（`50.00 MiB`，80 B/行）ASCII 日志文件，发送 `cat <file> && printf '\n<sentinel>\n'` 至终端末行命中哨兵。
  - **(b) 100,000 行 scrollback 滚动**：设置 `changeScrollback(100,000)` 并经会话 `awk` 灌满 `100,000` 行，随后在每个 `CADisplayLink` tick 调用 `SSHShellView.smoothScroll(pixelDeltaY: ±140pt)` 往返持续滚动 `10` 秒；分别输出平均 FPS、最差 1 秒窗口 FPS 与最差瞬时 FPS（`1 / maxDt`）。
  - **(c) 5 会话并行持续输出**：5 个并排可见终端窗格同时以 `python3` 每 50ms 批量输出（每会话 `2,000` 行/秒，约 `160 KiB/s`，5 会话合计约 `800 KiB/s`），预热 1s 后每 250ms 采样一次 `mach_task_basic_info.resident_size`（RSS）、`task_vm_info.phys_footprint` 与 `getrusage(RUSAGE_SELF)` 进程 CPU%，持续 `10` 秒。

## 3. 汇总结果

### (a) `cat` 50 MiB 文本文件耗时与掉帧

| 会话模式 | 渲染器 | 网格 (col×row) | 耗时 (s) | 吞吐 (MiB/s) | 目标 Hz | VSync 回调数 | VSync 掉帧数 | 掉帧率 (%) | P95 帧间隔 (ms) | 最大主线程阻塞 (ms) | 上屏帧数 |
| --- | --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `local` | Metal | 140×35 | 13.986 | 3.58 | 60 | 839 | 0 | 0.0% | 16.70 | 18.48 | 753 |
| `ssh(sshcore)` | Metal | 140×35 | 13.830 | 3.62 | 60 | 830 | 0 | 0.0% | 16.69 | 18.03 | 752 |

### (b) 100,000 行 scrollback 持续滚动 10 秒 FPS

| 会话模式 | 灌满耗时 (s) | 实际 `yBase` | 滚动步数 | 主线程步进 FPS | 主线程最差 1s | 最差瞬时 FPS | 主线程掉帧 | P95 / P99 / Max (ms) | 上屏平均 FPS | 上屏最差 1s | 上屏帧数 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | --- | ---: | ---: | ---: |
| `local` | 2.31 | 99,973 | 600 | 60.0 | 60.0 | 56.2 | 0 | 16.73 / 16.76 / 17.81 | 57.6 | 52.4 | 576 |
| `ssh(sshcore)` | 2.41 | 99,975 | 602 | 60.0 | 60.0 | 55.2 | 0 | 16.74 / 16.97 / 18.11 | 59.4 | 55.8 | 597 |

### (c) 5 会话并行持续输出：App 内存（RSS / Physical Footprint）与 CPU

| 会话模式 | 采样点数 | 基线 RSS (MiB) | 平均 RSS (MiB) | 峰值 RSS (MiB) | RSS 增量 (MiB) | 峰值 Footprint (MiB) | 平均 CPU (%) | 峰值 CPU (%) |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `local` | 40 | 201.8 | 300.1 | 323.8 | +121.9 | 187.0 | 115.7% | 138.3% |
| `ssh(sshcore)` | 40 | 642.2 | 703.5 | 720.8 | +78.6 | 165.5 | 119.4% | 161.9% |

## 4. 备注

- pipeline dataRoot=/tmp/airtty-app.CFt3OZ socket=/tmp/airtty-app.CFt3OZ/run/c.sock netd=/Users/y/data/ios/sshmon-wt/p2-08a/.build/XcodeDerivedData/Build/Products/Debug/SSH Mon.app/Contents/Helpers/sshmon-netd daemon --state-dir /tmp/airtty-app.CFt3OZ/mesh --control-socket /tmp/airtty-app.CFt3OZ/run/c.sock --lock-wait 5000ms --exit-with-parent
- frame counter TerminalRenderDiagnostics.presentedFrames (MTLDrawable.presentedTime); screen max 60 Hz; requested cadence 120 Hz

## 说明与局限

- CPU% 由 `getrusage(RUSAGE_SELF)` `(utime + stime) / wall × 100%` 计算（多核可超过 100%），仅计 `SSH Mon.app` 宿主进程（含进程内 Go `sshcore` 运行时），不含外部 shell/`python3`/`sshd` 子进程。
- 本次 `Debug` 构建基线用于与阶段 2 同样 `Debug` 配置下跑同一脚本做同口径对比；若需发布态对比，可将脚本中 `-configuration Debug` 改为 `Release`。
- 默认 SSH 模式使用本机临时回环 `sshd`（`127.0.0.1`），剥离公网抖动以聚焦 SSH 加解密/通道/合并器/解析/渲染开销；如需测真实广域网 SSH，传入 `--ssh-host <host> --ssh-user <user>`。
