# P2-08a · 终端基准：阶段 2 与阶段 0 对比

- 测量者：Claude，2026-12-24 约 19:25–19:45。机器空闲，屏幕解锁，`caffeinate -u -d -i`。
- 隔离：用源码构建 netd 夹具，数据目录 `/tmp/airtty-app.*`，sshd 只监听 127.0.0.1，`UserKnownHostsFile=/dev/null`。不碰真实数据目录。
- 环境与基线相同：Mac14,6（M2 Max，64 GiB），Debug 构建，外接 1920×1080 @ 60 Hz 显示器（没有 ProMotion）。
- 基准管线：本机是 netd 托管的 `LocalPTYSession`，SSH 是 `SSHTerminalSession`（sshcore），两者都走 `MacTerminalSurfaceView` 和窗口渲染线程。
- **测量顺序与阶段 0 一致**：先 cat，再 5 会话，再 10 万行滚动（`f3855140` 中 `TerminalPerformanceBaselineBench+Workloads.swift` 的注释说明了原因）。Grok 第一版把 5 会话放到了滚动之后，「内存翻倍」就是这个顺序造成的假象，那一版数据作废。
- 原始数据：`run-a.md/json`、`run-b.md/json`。下表每项取两次中较差的一次。

| 指标 | 阶段 0 基线 | 阶段 2（较差的一次） | 判定 |
| --- | ---: | ---: | --- |
| local cat 吞吐 | 3.42 MiB/s | 3.58 | ✅ |
| ssh cat 吞吐 | 3.13 MiB/s | 3.57 | ✅ |
| local 主线程最大阻塞 | 13241 ms | 18.48 | ✅ |
| ssh 主线程最大阻塞 | 102.60 ms | 18.39 | ✅ |
| local 滚动上屏平均 / 最差 1 s | —（见注 1） | 56.5 / 52.4 fps | 60 Hz 屏，接近显示上限 |
| ssh 滚动上屏平均 / 最差 1 s | — | 59.4 / 55.8 fps | 60 Hz 屏，到达显示上限 |
| local 5 会话峰值 RSS | 384.1 MiB | 323.8 | ✅ |
| ssh 5 会话峰值 RSS | 781.8 MiB | 720.8 | ✅ |
| local 5 会话峰值 footprint | 234.1 MiB | 204.4 | ✅ |
| ssh 5 会话峰值 footprint | 252.8 MiB | 264.8（另一次 165.5） | ⚠ 较差的一次高 4.7%，见注 2 |

注：
1. 阶段 0 在 120 Hz 计时器下记录的「Metal draw 118 fps」按 `draw()` 调用计数，不是实际上屏的帧数，不能和本表的上屏帧数比较。本机只有 60 Hz 屏，主线程步进稳定在 60.0 fps，P99 帧间隔 16.8 ms，上屏帧率受显示器限制。120 Hz（ProMotion）验收推迟到有对应设备时进行，见 BACKLOG。
2. ssh footprint 两次之间相差约 100 MiB（165.5 和 264.8），远大于与基线的 12 MiB 差距，看不出稳定的回归。归为测量噪声，记 P2：以后基准应让每种模式各用一个独立进程，以减小波动。RSS 峰值两次都低于基线。
3. 进程 CPU 约 120%，基线约 64%。这是因为阶段 0 的主线程被阻塞，几乎不出帧（local 50 MiB cat 只画了 7 帧），而阶段 2 的渲染线程按显示节拍持续出帧。CPU 不是门 2 的指标，这里只作记录。

**门 2 结论**：吞吐和主线程两项达标。内存方面，峰值 RSS 达标；footprint 有一次略高，差距在噪声范围内，按 P2 处理。滚动在 60 Hz 屏上达到显示上限，120 Hz 推迟验收。
