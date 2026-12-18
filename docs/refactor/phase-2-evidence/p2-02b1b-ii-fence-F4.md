# P2-02b-1b-ii-F4 · 2026-12-18 · 实现待审，验收未通过

证据均在本目录，前缀 `p2-02b1b-ii-fence-F4-`。命令见 [commands.txt](p2-02b1b-ii-fence-F4-commands.txt)。仅改 worktree，单代理。读取派发单前误执行了一次只读 `git status --short`，此后未运行 Git。

- **启动和发布**　Core 按可信上下文取得连接生命周期，公开恢复使用带版本读取。拒绝空白显式 PTY。MainActor 在 Authority 锁内提交状态与指标，锁外通知。精确清理后的许可、正常恢复和独立启动均由 attachment 在登记 opening 任务时消费。撤权同步封读并取消实际 actor，迟到句柄走分离。断线暂停，重连与 shell 换代更新读帧代次。合并忘记请求，失败重试保留原宿主结局，首次不可读文件须复核物理版本和完整归属。
- **迁移和删除**　移除旧 Core 布尔授权、Reader 授权、F1 票据、控制器过渡适配和客户端无凭据读取。已迁移协议、替身、基准及独立客户端。[delete.txt](p2-02b1b-ii-fence-F4-delete.txt) 逐项列出 §6 的 21 条生产查询，全部无输出且 exit 1。DEBUG 内部解析夹具仍可提供内存快照。
- **B / F**　red.log 两例五处行为失败。B01–04 对应 ReworkGroupB 的 B4、ColdRestore 的 corrupt、ClosureGroupB 的 P03。B05–09 覆盖两处 actor 屏障、五分支、非法目标和 R5。B10–13 对应 P14、B5、historyOnly。B14–15 覆盖发布后排队读取、反馈和发布前撤权。B16 由 Lifecycle、CloseAndDetach 和 B5 覆盖。F01–03 注入 stderr 读写错误并核验原子归档。F04–06 见真实进程。F07 [matrix.txt](p2-02b1b-ii-fence-F4-matrix.txt) 对照旧 71、84 和收尾 1 共 96 行，97 处方法引用均在普通运行通过。F08 ios.log 仅对保护函数做 iPhoneOS SDK 类型检查，未跑 iOS 运行时或整包构建。
- **R1–R5**　fixture.log 记录源码夹具摘要。final.log 和 tsan.log 记录独立客户端摘要，两次 R1–R5 都通过。R1 两次冷续接，R2 离线缺口，R3 实停、L2 等待、SIGKILL 和续接。普通运行 synthetic 解析游标 3201841 → 3201841，代次 1 → 1。两份 r3-stderr.log 均 0 字节。R4 十场景共 11 次信号退出，逐次验证目录、摘要、load/all、已提交容量、二次初始化和原 PID 输出。R4.1、7 残留非账本工作目录，未计入已提交容量。R5 两种顺序均一个 shell、零安装。
- **§9**　按 Codex 限额定向执行。final.log 306 项中通过 305、跳过原可选 50 MiB 基准 1。SwiftTerm 普通与 TSan 各 36 通过，含 Metal。SSHMonKit 单次 TSan 304 通过、1 跳过、1 断言失败，无竞态告警。DriverTests:128 读屏早于恢复任务退出，与 spm.log 的历史只读失效同因。已把本地就绪移至授权发布，readiness.log 26 通过，再跑普通定向全绿。按限额未重跑 TSan。bench.log 和 unwired.log 均 exit 0，Release 编译早于最后就绪修正。未运行包全量或 §9.8，留 Claude 验收。
