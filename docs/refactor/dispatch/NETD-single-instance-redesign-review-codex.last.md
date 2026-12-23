**结论：修改后采用。** 保留 netd 持锁、socket 协商、App 不向外部 PID 发信号的主架构。但现稿仍有一个误杀窗口和多个自动恢复缺口，不能直接交付实现。

### 1. 漏掉的用户可见失败场景
- **P0｜升级静默终止长期任务。** 设计第 16 行直接 shutdown，现有 `daemon.go:451–456` 会关闭全部 PTY。必须保留延期升级，并由 netd 原子判断空闲与进入退出状态。`PLAN.md:440` 明确禁止无提示终止。
- **P1｜首次升级无法保证单实例。** 旧版可能既不持锁，也不支持新 shutdown；旧 socket 无响应时新版仍能启动。需明确一次性迁移策略，无法确认旧实例退出时禁止接管。`daemon_startup.go:43–56`、`control_unix.go:74–79`。
- **P1｜两次 75 后服务仍可能消失。** socket 关闭早于释放锁，两次启动都可能撞上旧实例清理阶段。应让新 netd 在截止时间内等待取得锁，再初始化。`daemon.go:417,440–458`、设计第 16–21 行。
- **P1｜崩溃后可能永久离线。** 当前仅在链路转为 down 时触发 ensure，失败后持续 down 不再触发。需要有界退避恢复。`MeshDaemonController.swift:322–339`。
- **P1｜旧 App 可能降级新版 netd。** Swift 将双向不兼容统一映射为 `localNetd`。必须区分该升级 App 还是 netd，并通过 hello 提供可靠构建身份。`AirTTYControlProtocol.swift:41–46`、`AirTTYControlNegotiator.swift:74–79,101–105`。
- **P1｜唯一性范围不符。** 当前锁按 state-dir 隔离，同用户不同目录仍可启动多个实例。若目标是每用户唯一，锁必须使用固定的用户级路径。`state_lock.go:29–40`。

### 2. 是否重新引入旧问题
- **P0｜子进程 exec 问题仍在。** `SpawnedDaemonHandle.swift:130–165` 的互斥确实防止回收与发送信号交错，但不能防止 exec。设计第 18、24 行结论过强。建议彻底删除 App 对 netd 的信号停止路径。
- **P1｜socket 换代窗口。** hello 探测 A，A 退出、B 接管，shutdown 发给 B。请求必须携带预期服务端 epoch，由接收方比较，不匹配则重新探测。`control_protocol.go:14–15,106`。
- **P1｜缓存拒绝仍可能复现。** launchd 自行重启、其他 App 拉起时，本 App 没有执行拉起动作。生命周期探测必须绕过旧协商缓存。`AirTTYControlNegotiator.swift:109–143`。
- 额度先检查、受限模式只 attach 的设计正确。关闭期间禁止 detached 回退的保护也必须保留。`MeshDaemonController+DaemonProcess.swift:118–125`。

### 3. hello / shutdown 能否冻结
- **可以。** 在 `control_protocol.go:106–123` 设置响应实例头之后，仅对精确方法和路径跳过版本检查。hello 保留 `declareClient`，业务请求保留 428 机制。
- 请求 `AirTTY-Instance` 是客户端身份，响应同名头是服务端 epoch。shutdown 单设预期 epoch，禁止跨实例自动重放。`AirTTYControlNegotiator.swift:64–71,203–208`。
- 建议沿用现有 `POST /v1/shutdown`，限定本机监听器，保留宿主鉴权。新路径 `/v1/conn/shutdown` 当前会被分派到共享 connsvc；旧版本也不会自动获得豁免。`control_routes.go:8–20`、`control.go:47–52,70–74,127–137`。

### 4. 是否改用纯 launchd
- **推荐 Direct 正式版优先 launchd，暂不强制取消 detached。** 已有单 label、`SuccessfulExit=false` 和 RunAtLoad，迁移成本较低。`com.airtty.netd.plist:5–26`。
- 纯 launchd 能简化崩溃拉起，但需处理注册批准、旧 detached 迁移和升级交接。未批准、ad-hoc、缺清单时将失去当前启动能力。`DaemonLaunchAgentController.swift:15–29,167–192`。
- 普通启动用 kickstart；`-k` 会杀掉当前实例，仅允许用户明确确认后使用。75 在现有 KeepAlive 配置下还会触发重复拉起。见 [launchctl](https://manp.gs/mac/1/launchctl)、[launchd.plist](https://manp.gs/mac/5/launchd.plist)。
- 若要求 App 退出后 netd 崩溃也必须自动恢复，detached 无法独立满足，届时应强制 LaunchAgent。

### 5. 最终问题归类
- **整类消失**：外部 PID 复用误杀、身份核实与发信号竞态、App 试锁干扰启动。删除子进程信号路径后，exec 误杀也消失。
- **仍需单独解决**：跨代 shutdown、旧版迁移、锁交接、协商缓存、升级方向、长期任务保护、无响应持锁者，以及旧实例后台写入收尾（`daemon.go:401–406,417,442`）。

仅做静态审查，未修改文件、运行 git 或测试，未读取凭据。