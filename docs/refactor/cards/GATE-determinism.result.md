# GATE-determinism 定向交付 · 2026-12-23

卡片要求先明确关闭语义、等待所有者事件，失败后单例重跑只做诊断。  
本次复用真 PTY 的关闭契约和 socket 脚本已有的响应完成事件，在 SSH 连接池增加匿名参与人数日志。  
这样可以在回答口令前证明两个跟随者已加入同一次拨号，不需要新增协议字段或测试专用的生产开关。  
代价是共享拨号多一行日志，真实进程测试依赖这行格式和独立夹具。静态检查和定向验证通过，未跑全量门禁。

## 结果和证据

[证据目录](../phase-2-evidence/gate-determinism/) 内有命令摘录 `commands.txt`、按用例核对的 `verification.log`、原始结果摘要、逐行等待清单和文件清单。日志只摘录测试状态、错误及必要的非敏感计数。

|高负载单例|独立调用通过数|证据|
|---|---:|---|
|AirTTYLocalPTYLaunchTypesTests.testPlainShellUnconfirmedExitDoesNotReturnForgottenWithoutCheckpointing|20/20|kit-20.log、load-kit.log|
|P209ProviderLifetimeTests.testMonitorUntilClose|20/20|kit-20.log、load-kit.log|
|AirTTYNetdKillTests.testRealNetdAuthenticatesConcurrentTerminalSFTPAndFleetOnce|20/20|app-20.log、load-app.log|

逐轮检查 Round 1–20，每个选择器每轮恰好一条 passed。Kit 两项轮流启动单用例 xctest 进程，App 每轮启动一次单用例 test-without-building。App 每轮拒绝、接受两条路径均输出 `tickets=3 passwordReads=1`。同时独立循环运行六 worker 的 Swift 定向负载，Kit 期间 2 轮，App 期间 28 轮。首末轮一分钟 load average 分别为 16.30→16.36 和 14.25→27.31。沿用网络中断前在三处修复完成后的证据，后续旁支等待整理和诊断汇总改动只做增量定向验证，未重新跑 60 次。

## 三个现场和 RED → GREEN

### 1. 并发认证的取消

- `mesh/connsvc/tickets.go` 发出 connecting 时还没有完成流升级。三张票据齐只证明请求已登记。旧测试在这时就答复 Fleet，慢一步的 PTY 或 SFTP 可能错过已取消的一轮，另起一次认证。原先 3 秒的等待无法区分这种顺序和 CPU 忙。
- `mesh/sshcore/pool_flight.go:196–203` 在插入参与者后取人数，解锁后仅跟随者记录共享拨号人数。夹具独占服务，测试在连接前记录日志偏移，观察该轮新增字节。文件源注册时先检查一次，后续按写入通知重查。票据计数通过 AsyncStream 传递。二者都达到 3 后才回答。取消仍要求三方结束连接且未连上，接受仍验证真实终端回显、SFTP 和 Fleet 数据，另验取密次数、公有事件及认证轨迹。
- `AirTTYNetdKillTests+Authentication.swift:194–266` 用 90 秒防挂死，取消和就绪超时含三方状态，拨号超时给日志偏移。旧夹具没有参与者事件，`app-old.log` 在 91.285 秒失败。这个 RED 证实旧实现给不出同步依据，未原样复现机器负载下的 3 秒超时。中间版文件回调继承 actor 隔离触发 trap，见 `app-red.log`，已改为显式 Sendable 回调。新夹具见 20 轮及 app-selected.log。

### 2. plain shell 未确认退出

- `FakePTYHandle.requestHostClose` 原来连脚本返回 nil 或读取错误也标记收到主机退出。流终止与调用方等待 send 后登记 requestID 交错，使缺失确认有时被当作已确认。真实连接只有收到退出帧才确认，主动关闭后裸 EOF 必须保留会话并报告明确错误，不重连。
- `FakePTYHandle.swift:376–403` 仅在存在脚本退出码且没有读取错误时接受退出。`AirTTYLocalPTYLaunchTypesTests+Lifecycle.swift:53–198` 将原先期待 nil 的断言收紧到 terminationUnconfirmed、daemonUnavailable、channel、不可重试。保留传输错误、拒绝、确认退出 130 可忘记、旧目标变更后替代会话仍存活的断言。与真实附件的 testControllerCloseBareEOFSurfacesExplicitErrorWithoutReconnect 一并验证。
- `red-held.log` 旧实现得到 `terminationUnconfirmed(error: nil)`。修复后 `selected.log` 和 `kit-20.log` 通过。未修改 LocalPTYSession 或数据存储实现。

### 3. 监视关闭取消了在途应答

- `ConnectionSocketScript` 在写 204 前已登记 POST。原 pull 读到请求就允许关闭，provider 结束时会取消尚在响应的请求，服务端可报 unavailable，客户端可抛 CancellationError。
- RED 临时用脚本 beforeResponse 闸门扣住 live 应答，关闭 monitor 后再放行写端，见 `red-held.log` 两个错误，`red.log` 是早期试跑。闸门仅用于制造反例，未留在正常流程。最终 `P209ProviderLifetimeTests.swift:83–101` 的公共 pull 在请求到达后等这一笔 reply.waitForResponseComplete，再切换生命周期。保留前后台来源、读取次数及关闭后不得再取材料等检查。六个生命周期场景共用同一顺序，未忽略断开错误。

## 门禁失败诊断

`scripts/test-all.sh` 在各原始结果解析后调用 `test_all_diagnostics.py`。macOS 在 MAS 回环夹具回收前执行。原始命令退出码和解析退出码单独保留。每个失败标识串行跑 3 次，各自有新临时数据根，输出放在 `diagnostics/<source>/<序号>/<轮次>/`，不写回 results。汇总按原始失败行和步骤定结论，随后附上重跑结果。即使运行器异常返回 0，原始 TSV 有失败也必须 FAIL 1。原退出码 65 则保留 65。

|来源|如何隔离|
|---|---|
|Go 与 race|按包和每级子测试转义并锚定 -run，保留 -race，-count=1|
|SSHMonKit、SwiftTerm|复用 scratch 和构建产物，--skip-build 加完整 XCTest 名的锚定正则|
|macOS App|原配置和夹具，-only-testing 加 test-without-building，每轮独立 xcresult|
|iOS 自检|原设备和完整名称，--only-ios-test 过滤两层检查，保留 [06C-B] 前缀。失败名与消息用制表符分隔，名称中的冒号、斜杠不被截断。共享测试账号由内存夹具准备|

只把同源同名的单条结果计为有效，成功还要求运行器成功。缺失、崩溃无结果、跳过、解析失败或超时单列“无有效结果”。setup、suite-launch 和无用例名的包级失败没有可单跑目标，明示原因。诊断故障不覆盖最初失败。没有在本次工作中启动整条门禁或操作模拟器。

- `diagnostics-red.log` 在实现模块前导入失败。补充的 `diagnostics-zero-red.log` 复现原始失败行被汇总成 PASS 0。
- `bash -n scripts/test-all.sh` 成功，`python3 -B scripts/lib/test_gate_diagnostics.py -v` 输出 Ran 5 tests、OK，见 diagnostics.log。覆盖 0/3、3/3、混合与缺失、原始字节不变、零退出码、嵌套 Go/race、App 选择器和模拟 iOS 命令的设备、名称、根目录隔离。日志中的 FAIL 65 和 FAIL 1 是被验证的汇总输出。
- `diagnostics-real.log` 从人工构造的三条失败 TSV 驱动真实的 TestScopeParticipants、testMonitorUntilClose、并发认证单例。每个实际启动三次，均为“单独重跑 0/3 失败”。只验证诊断通路，未谎报为实际门禁失败。

## 等待改动清单

|范围|删除的顺序假设及替代|
|---|---|
|SSHMonTestSupport、App 终端测试、两套 LocalPTY 测试|合并三个状态等待入口，MainActor 上注册 Observation 时同时判断，变化经缓冲流唤醒并重新订阅。AirTTYTestWait 使用单调时钟区分成功、超时、取消和流结束。默认 30 秒，外部进程 90 秒。输出先订阅 core 和 parsed bytes 再异步读屏，返回前核对 core，避免最后一批输出丢失，超时给已解析字节。|
|GenerationAdmission、Checkpoint A/B、P209Closure1|关闭操作同 actor 先撤销资格，再由排队的 actor 工作释放写入。检查线上首帧、请求结果和结束事件。存盘等真正的提交收尾钩子并查暂存文件，恢复等发布前闸门和恢复任务退出。取消用例等脚本头或部分正文已送出，删除 50ms 猜测。|
|ConnectionNetdIntegration、BotCLI、子进程|进程退出回调发信号，超时含 PID。Bot 本地和远端先按 token 注销再结束事件流，消除流结束后另等 50ms。取消夹具创建 ready 文件，按注册和目录写通知等存在，保留取消耗时断言。|
|服务器、Mesh、设置和工作台|服务器更新、分享、登录、采样和 Bot 回合等可观察状态。同步循环注入手动节拍，逐次接收报告，停用后等循环退出。窗口标题用 KVO，认证弹窗等关闭回调，侧栏等窗口尺寸与呈现，安全测试等操作真正开始，布局显式刷新。|
|SFTP、Quick Look、外部编辑|等队列、预览、同步计数、窗口和错误。相同内容等管理器完成哈希判定，连续写入同一轮完成，真实上传和符号链接拒绝由文件监听器触发。后台同步用 onItemsChanged 通知。iOS 以 AsyncGate 表示任务开始，以完成数和空闲同时达到为结束条件。|
|终端、基准、SwiftTerm|视觉铃等任务，AI 等具体输出，基准等连接和哨兵、解析器空闲。移动 Metal 用 CADisplayLink 采样及驱动，失去刷新时报告 tick 和附着数。macOS 监听激活、键窗口和遮挡变化，隐藏后用原有刷新和渲染线程 drain，洪流等解析第一块。|

## 等待盘点和保留理由

扫描 App/Tests、App/iOS/Testing、Packages 下两个包的 Tests 及 SSHMonTestSupport 的 447 个 Swift 文件。按行匹配 sleep、yield、asyncAfter、RunLoop、Timer、RenderTestOneShotTimer、deadline、timeout、XCTest、条件变量、事件等待接口和手动时钟，跳过独立注释。[waits.tsv](../phase-2-evidence/gate-determinism/waits.tsv) 列出 247 文件 2131 个候选行的完整路径、行号、近邻函数、类型和理由。包含定义、参数、调用和超时反例，不能把行数当作独立休眠次数。

- O 678 行是可观察条件、输出或完成事件，E 544 行是脚本、闸门、XCTest 等信号，W 211 行是防挂死及错误传播，D 441 行含操作预算、参数及超时语义，C 184 行是手动推进或记录注入时钟。普通事件只要已到立即继续。保留已有连接脚本的短超时、进程关闭宽限和超时行为反例，各自的期限用途见附录。真实 netd 就绪、连接、回显、进程退出走长预算；大批输出基准哨兵保留 120/180 秒。
- 例如 TerminalCheckpointClient/main.swift 的 waitForCondition、TerminalSessionTestHelpers.waitUntil 和 iOS ControllerTests+Doubles.waitUntil 本来就用 Observation 加一次性最后期限。TerminalRenderIntegrationHost 等真实提交或呈现信号。TerminalCheckpointNetdFixture:383 的 2 秒只决定对自有夹具从 TERM 升级到 KILL，退出仍等 waitUntilExit。AirTTYTestWait:41、MobileDisplayFrameWait:30、TerminalRenderIntegrationPlatformHosts 中 Task.sleep 只结束超时等待，绝不作为成功事件。
- 其余 M、N、S、F 的每处见下表，单位为毫秒，明确写 s 的除外。文件省略 .swift。时间窗口仍可能受机器负载影响。

|文件与行|保留目的和边界|
|---|---|
|ObservationAndActivitySnapshotTests 340、392|440、420 跨过收回阈值，验证固定详情及移入监控后不会误收回。没有“未收回”事件。|
|TerminalAIActivityStateTests+Sessions 93、106、223、237，TerminalAICLIProtocolTests 293|700、550、650、650 覆盖状态栏静默和工具停顿时不闪烁，600 验证安静的 shell 命令不被误判。现有集成路径未注入这些计时器。|
|TerminalAppearanceStoreMigrationTests+IsolationAndLimits 417、423、483、488，TerminalSplitTreeMigrationTests 1131、1136|可选离屏截图两阶段各 220、100，让 SwiftUI 挂载及更新。未暴露该帧完成信号，保留为截图限制。|
|TerminalSplitTreeMigrationTests 708、719|20、20 驱动 RunLoop 释放延迟引用后检查弱引用。没有可订阅的销毁事件，未修改分屏生产所有者。|
|MacTerminalP205CDScreenshotTests 401，WorkbenchV3ScreenshotTests 301，WorkbenchWave2ScreenshotTests 189|50、200、180 用于独立截图的 AppKit 或 SwiftUI 提交，缺少最终合成回调。|
|MobileIOSFeatureVerificationSuite+TerminalAppearanceTests 66、+TerminalSplitTests 68、75、77、278、282、295、379、384、388|40 和 pumpLayout 的调用、定义与循环，驱动 UIKit 布局及托管视图入窗。尚未得到确定的跨层完成信号。|
|TerminalPerformanceBaselineBench+Metrics 151、166|200 检测显示链是否能在无头窗口出帧，之后按屏幕节奏产生备用采样。|
|TerminalPerformanceBaselineBench+Workloads 30、39、47、84、173、244、249、253、264、280|三个 300 是场次冷却，100 和 250 为显示预热，50 为滚动采样，Python 50 为发流速率，1s 是稳态前窗口，250 是资源采样，150 是中断后的排空宽限。仅性能基准，未作为连接成功判据。|
|DarwinCollectorTests 403，BotCLIRunnerTests 120、153，GitAndGitHubCLIRunnerTests 362|模拟 2.8s 慢采集以验证产品超时，两个 shell 每 50 让出 CPU 等信号，120s 令待取消脚本保持存活。启动由 init 输出或 ready 文件确认。|
|TerminalSessionThroughputTests 39，TerminalFeedBenchmarkTests 43，TerminalRenderFrameTests 179，TerminalRenderIntegrationDebugHUD 131，TerminalRenderIntegrationLockConcurrentBenchmarks 71|各为吞吐、120Hz 输入、渲染、4Hz HUD、并发锁采样时钟。|
|TerminalRenderIntegrationDiagnosticsAndAccessibilityTests 220、236、242、306|25 和 30 控制连续帧输入分布，650 跨过显示重试进入空闲，600 验证 HUD 自刷新期间没有额外提交。|
|TerminalRenderIntegrationUXContinuityBenchmarks 103、120、266、328、401、439、443、460|滚动节拍及 3s 连续窗口，两处随机相位、持续输入计时器，700 跨过空闲门限，5s 可见空闲和 25×200 隐藏输出用来量化零唤醒。|
|TerminalRenderIntegrationUXLatencyBenchmarks 56、169、219，TerminalRenderIntegrationUXLatencyConditions 79、81、216、226、240、316、338、366、394|随机相位分布、空闲最短间隔、三处 560 加随机相位、6 的洪流节奏及三类回显与交互采样。改变时长会改变测量条件。|

## 删除符号和调用方

删除 App 启动、Kit 启动及移动 Metal 的三个私有 waitForCondition、isClosingForTest、SleepIntervalRecorder、waitForSidebarCondition、外部编辑和对话各自的 waitUntil、iOS SFTP 的私有 waitUntil。App 本地 waitForAirTTYTerminalState 实现移到 SSHMonTestSupport，原入口由导入共享模块替代。移动端 runAll、基准 tailText、attachAndWaitReady、waitForSentinel 和 macOS 前台等待改签名，原参数形式已清除。未删真实 checkpoint 客户端使用 Observation 的同名私有函数。

以下每条退出码为 1、零命中，见 symbols.log。最后一条过滤了既有注释中的示例。

```sh
rg -n 'isClosingForTest|SleepIntervalRecorder|waitForSidebarCondition|func waitForCondition\(' App/Tests Packages/SSHMonKit/Tests/SSHMonCoreTests Packages/SwiftTerm/Tests
rg -n 'func waitUntil\(' App/Tests/SSHMonAppTests/SFTPQuickLookAndExternalEditTests.swift App/Tests/SSHMonAppTests/WorkbenchV31BotConversationTests.swift App/iOS/Testing/MobileIOSFeatureVerificationSuite+SFTPQueueTests.swift
rg -n 'func tailText\(maxLines|func (waitForSentinel|attachAndWaitReady).*timeoutSeconds|MobileTerminalSessionControllerTests.runAll\(\)|ensureForegroundKeyWindowAsync\(maxAttempts' App/Tests App/iOS/Testing Packages/SwiftTerm/Tests
rg -n '^\s*[^/[:space:]].*(Task\.yield\(|\.asyncAfter\()|^\s*Task\.yield\(' App/Tests App/iOS/Testing Packages/SSHMonKit/Tests Packages/SwiftTerm/Tests Packages/SSHMonKit/Sources/SSHMonTestSupport -g '*.swift'
```

## 行为对照

未迁移产品 UI 文件或用户操作。为遵守单文件上限，将两个测试类按职责拆成同名扩展，保留 XCTest 名。下列为原测试覆盖的行为对应关系，行号指新测试入口。未访问版本库。

|行为|位置和覆盖|
|---|---|
|请求边界、默认 shell 直连、带参数创建及冷恢复、仅重附着、创建错误不重试|AirTTYLocalPTYLaunchTypesTests.swift:10、89、127、259、332 的五个原用例|
|不确定创建时查到既有 PTY、查到已退出、创建期间终止保留标签|AirTTYLocalPTYLaunchTypesTests+Reconciliation.swift:11、85、156 的三项 reconcile/forget 测试|
|打开失败重试、关闭确认和过期目标、重启身份、仅实时配额输出|AirTTYLocalPTYLaunchTypesTests+Lifecycle.swift:11、53、201、291 的四项测试。脚本启动器和闸门在 LocalPTYLaunchFixtures.swift:18–72|
|真实守护进程恢复、SFTP/监控、控制面|AirTTYNetdKillTests.swift:24、160、167 的原用例，复用 +Loopback.swift 中的回环夹具，本次未运行这三项|
|多通道单次认证、快速连接和保存材料跨 epoch|AirTTYNetdKillTests+Authentication.swift:14、43、126 的三个原用例，本次运行第一项|
|Bot 回合结束后立即不再运行|BotCLIRunner.swift 和 +Process.swift 的本地、远端结束路径，BotCLIRunnerTests 的本地事件、远端流及取消用例|

## 锁体审计

- `mesh/sshcore/pool_flight.go:196–203` 已有 p.mu 内新增读取参与者集合长度，日志写在 Unlock 后。
- `FakePTYHandle.swift:376–394` 既有 airttySync 内只用退出码和错误队列决定是否更新本地 closeTracker，关闭及拒绝事件仍在锁外。
- `AirTTYNetdKillTests+Authentication.swift:110–122` recorder 锁内插入 ticket 或 prompt ID、返回数量。所有 events 快照锁只读集合或判空。锁外调用 onTicket 和 yield。
- `MeshAppTests+PlanASync.swift:237、266–271` 一处取报告数组副本，一处追加报告、取下一间隔和数量。通知在解锁后。旧 SleepIntervalRecorder 的记录及读取锁已删除。
- `TerminalCheckpointReworkGroupBTests.swift:274` restoreTaskLock 仅读取任务句柄，解锁后解包和等待。拆分带过的 LocalPTYLaunchFixtures:18、21 锁仅读请求数组、入列请求、出列已有脚本结果或构造本地错误。+Lifecycle 的 recordedChunks 锁仅追加或判空。
- 删除重复条件等待的状态锁及 iOS siblingRan 布尔锁。iOS 复用 AsyncGate，continuation 从锁内取出，在锁外恢复。未新增锁内调用框架、观察者或外部回调的交接。

## 测试命令与输出摘要

运行环境使用临时 AIRTTY_DATA_ROOT、TMPDIR、CFFIXED_USER_HOME，App 测试通过 TEST_RUNNER_ 注入。定向构建在 .build 下使用隔离宿主工程，跳过签名和会访问版本库的预动作，使用 isolation-host、已有 Metal 和 Go 模块缓存、GOPROXY=off 和 -buildvcs=false。真实 netd 与 connection-ssh 来自本工作区源码。此宿主和外部夹具只用于定向验证。未读取用户数据目录或凭据，未停止其他作业。

```sh
# 先在 .build/env.sh 的隔离根中构建两个回环夹具
(cd mesh && go build -mod=readonly -o "$ROOT/.build/green-fixture/sshmon-netd" ./netd/cmd/sshmon-netd)
(cd mesh && go build -mod=readonly -o "$ROOT/.build/green-fixture/connection-ssh" ../Packages/SSHMonKit/Tests/Fixtures/connection-ssh.go)
swift test --disable-sandbox --package-path Packages/SSHMonKit --scratch-path "$ROOT/.build/kit" --filter 'BotCLIRunnerTests/testLocalTurnStreamsEvents|BotCLIRunnerTests/testRemoteTurnBuffered|AirTTYGenerationAdmissionTests/testCloseInvalidates|ConnectionTestDeadlineTests|P209ProviderLifetimeTests|AirTTYLocalPTYLaunchTypesTests|AirTTYTerminalAttachmentClosingTests/testControllerCloseBareEOF|P209Closure1CoreTests/testR5|TerminalCheckpointReworkGroupATests/testB3Deinit|TerminalCheckpointReworkGroupBTests/testB5Deallocating'
# 并行负载，每轮使用新根
swift test --disable-sandbox --package-path Packages/SSHMonKit --scratch-path "$ROOT/.build/kit" --skip-build --parallel --num-workers 6 --filter 'TerminalSessionThroughputTests/testThroughputSanitySmallCorpus|AirTTYLocalPTYLaunchTypesTests|TerminalCheckpointReworkGroupATests/testB3Deinit|TerminalCheckpointReworkGroupBTests/testB5Deallocating'
# 两个内核测试分别启动，name 是 Class/testMethod
xcrun xctest -XCTest "SSHMonCoreTests.$name" .build/kit/out/Products/Debug/SSHMonCoreTests.xctest
# App 每轮的包装命令含唯一 -only-testing 选择器
bash .build/green.sh test-without-building
bash .build/appselected.sh
bash .build/runextra.sh
bash .build/edits.sh
bash .build/appfinal.sh
bash .build/term.sh
bash .build/term-final.sh
bash .build/kit-final.sh
bash .build/claim.sh
bash .build/diag-real.sh
bash scripts/check-go-file-size.sh
bash .build/standards-apple-novcs.sh
bash scripts/check-unwired-hooks.sh
bash scripts/check-data-isolation.sh
```

App 的所有额外 -only-testing 选择器、构建参数、循环、诊断输入及静态扫描替代命令见 [commands.txt](../phase-2-evidence/gate-determinism/commands.txt)。RED 用相同选择器指向改动前行为，两个 Kit 反例见 red-held.log。Bot 的去等待基线 bot-red.log 已通过，未复现其潜在竞态，不计为 RED。

|日志|实际输出摘要|
|---|---|
|selected.log、kit-final.log、claim.log|SSHMonKit 29 项 0 失败，追加自有脚本取消 1 项和移除内部状态断言后的 claim 1 项各通过|
|app-selected.log、app-extra.log、app-edits.log、app-appfinal.log|macOS 25、4、3、1 项均 TEST SUCCEEDED。含改动后复测，非去重计数|
|term.log、term-final.log|SwiftTerm macOS 测试模块编译成功，两个 RenderAccess 单例分别通过。沙箱内 Metal 编译失败后使用已安装工具链完成|
|ios-parse.log|五个 iOS Swift 文件语法检查 exit=0，未类型检查或运行|
|go-file-size.log|PASS，394 个非测试文件，69 个既有例外。另查此次改动的 Swift 文件最大 495 行|
|apple-standards.log|PASS，28 条提示。原脚本需要 Git 判断工作树及枚举受跟踪文件，因此只在 .build 临时副本替换这两行，用 rg 在明确的工作区目录扫描同一 IP 模式，0 命中。扫描范围与受跟踪文件集合可能不同，未修改正式检查脚本|
|unwired-hooks.log|PASS，135 个检查点，123 已接线，12 已在允许清单|
|data-isolation.log|PASS: AirTTY data isolation|

## 自查与质询

1. 所有权。无新增关联对象、单例、全局可变表、扩展状态、反射或 swizzle。测试事件只转交所有者信号。SSH 人数取自原集合，未维护第二套人数。
2. 豁免与特例。未加场景布尔值、重入标志、环境或进程类型生产分支。iOS 的选择器仅在 DEBUG 自检入口解释，作用是缩小失败重跑范围。未更改生产协议。
3. 事后对账。未加 didSet、自我回退或 reconcile 补偿。原 reconcile 测试仍在。
4. 依赖。未增加可选生产依赖、回退、兼容桥或过渡开关。等待允许附加失败诊断，未传时仍用操作标签和耗时。
5. 吞错。修复路径未用 try?、空 catch 或空结果表示成功。看门狗被取消时结束，诊断运行异常显示无有效结果。拆分原文件带过的清理代码仍有原有 try?，如 +Loopback:148 的 teardown，未将其引入判定。既有基准 Metrics:151 亦未改。
6. 暂态。未新增多游标或标志拼凑的中间状态。文件偏移只界定本轮，等待有效事件后仍核验业务结果。
7. 测试。未新增靠 yield 或睡眠证明先后、忽略失败或放宽断言。保留的时间窗口和未解决的截图限制逐项列在上文。未改用户确认流程、系统网络、分屏或搜索生产文件、AppModel、Store、LocalPTYSession，未新增 UI。

**质询及未完成项**　未运行全量、双轨、模拟器、真实 Metal 窗口性能组、涉及 Git 的测试或全部被修改的测试。无全量 summary，无法据此宣称所有门禁连续稳定。真实 iOS 筛选和帧驱动仍待设备验证。可选截图、UIKit 布局、延迟释放及负向静默观察仍依赖墙钟。若要消除这些窗口，需要相应呈现、分屏释放事件或生产计时器注入，涉及禁止修改的所有者时请 Claude 先裁定范围。匿名日志只在隔离的单拨号夹具中可作判据，若该夹具引入无关并行拨号需再评估。未操作版本库、提交或启动其他代理。

## 改动文件

下列为本卡代码和脚本，另交付本结果文件及证据目录。每项行数见 files.tsv。临时构建产物和本机包装脚本不作为源码交付。

**`App/Tests/SSHMonAppTests/`**

- `AirTTYLocalPTYLaunchClientTests.swift`
- `AirTTYNetdKillTests+Authentication.swift`
- `AirTTYNetdKillTests+Loopback.swift`
- `AirTTYNetdKillTests.swift`
- `AirTTYTerminalTestSupport.swift`
- `AppleStandardsRemediationTests.swift`
- `BilingualAndMeshIntegrationTests.swift`
- `HybridSSHEngineAndOperationsTests.swift`
- `M2Wave2WorkbenchSecurityTests.swift`
- `M4OrchestrationSecurityTests.swift`
- `MacAppStoreSandboxComplianceTests.swift`
- `MacOSAuthAndTwoFactorUXTests.swift`
- `MeshAppTests+PlanASync.swift`
- `MeshAppTests.swift`
- `MeshHostSSHAppTests+MonitoringAndUpgrade.swift`
- `ObservationAndActivitySnapshotTests.swift`
- `SFTPQuickLookAndExternalEditTests+ExternalEdit.swift`
- `SFTPQuickLookAndExternalEditTests.swift`
- `SFTPStagingAndAutoReconnectTests.swift`
- `SFTPWorkspaceAppTests.swift`
- `ServerSpritePersistenceTests.swift`
- `SettingsTokensAndSafeSaveTests.swift`
- `TerminalAIActivityStateTests+Sessions.swift`
- `TerminalArchitectureUpgradeTests.swift`
- `TerminalPerformanceBaselineBench+Workloads.swift`
- `TerminalPerformanceBaselineBench.swift`
- `TerminalSplitPolishTests.swift`
- `TerminalWorkspacePresentationTests.swift`

**`App/Tests/SSHMonAppTests/TestSupport/`**

- `SSHTerminalTestCase.swift`

**`App/Tests/SSHMonAppTests/`**

- `WorkbenchShellTests.swift`
- `WorkbenchV31BotConversationTests.swift`
- `WorkbenchWave2RedesignTests.swift`

**`App/iOS/Testing/`**

- `MobileIOSFeatureVerificationSuite+SFTPQueueTests.swift`
- `MobileIOSFeatureVerificationSuite.swift`
- `MobileTerminalSessionControllerTests.swift`

**`Packages/SSHMonKit/Sources/SSHMonCore/Testing/`**

- `FakePTYHandle.swift`

**`Packages/SSHMonKit/Sources/SSHMonSSHMac/Bot/`**

- `BotCLIRunner+Process.swift`
- `BotCLIRunner.swift`

**`Packages/SSHMonKit/Sources/SSHMonTestSupport/`**

- `AirTTYTestWait.swift`

**`Packages/SSHMonKit/Tests/SSHMonCoreTests/`**

- `AirTTYGenerationAdmissionTests.swift`
- `ConnectionNetdIntegrationTests.swift`
- `P209Closure1CoreTests.swift`
- `P209ProviderLifetimeTests.swift`

**`Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/`**

- `AirTTYLocalPTYLaunchTypesTests+Lifecycle.swift`
- `AirTTYLocalPTYLaunchTypesTests+Reconciliation.swift`
- `AirTTYLocalPTYLaunchTypesTests.swift`
- `LocalPTYLaunchFixtures.swift`
- `TerminalCheckpointReworkGroupATests.swift`
- `TerminalCheckpointReworkGroupBTests.swift`

**`Packages/SSHMonKit/Tests/SSHMonSSHMacTests/`**

- `BotCLIRunnerTests.swift`
- `GitAndGitHubCLIRunnerTests.swift`

**`Packages/SwiftTerm/Tests/SwiftTermTests/`**

- `MobileDisplayFrameWait.swift`
- `MobileTerminalMetalHostTests.swift`
- `TerminalRenderIntegrationDiagnosticsAndAccessibilityTests.swift`
- `TerminalRenderIntegrationPlatformHosts.swift`
- `TerminalRenderIntegrationUXContinuityBenchmarks.swift`
- `TerminalRenderIntegrationUXLatencyConditions.swift`

**`mesh/sshcore/`**

- `pool_flight.go`

**`scripts/lib/`**

- `test_all_diagnostics.py`
- `test_all_ios_suite.py`
- `test_all_report.py`
- `test_gate_diagnostics.py`

**`scripts/`**

- `test-all.sh`

## 附录　全量候选位置

按上文类别列出每一处，路径及逐行理由详见 waits.tsv。行号为本次交付版本，跨行调用的参数可能另列。

**`App/Tests/SSHMonAppTests/`**

- `AirTTYConcurrentAuthenticationScenario.swift`　E 135 · W 164
- `AirTTYDaemonStatusTests.swift`　D 97,114,120,187 · E 60,62,109 · O 67,107,126,223,246 · W 111,214,236
- `AirTTYLocalPTYLaunchClientTests.swift`　O 78,267,274,279,417,420
- `AirTTYMASRemoteProbe.swift`　W 64,70,86
- `AirTTYNetdKillTests+Authentication.swift`　D 69 · O 57,73,153,162,201,210,223,230,248 · W 207,258,259
- `AirTTYNetdKillTests+Loopback.swift`　W 157,191,193
- `AirTTYNetdKillTests.swift`　D 172,210 · O 61,83,107,113,119,124,309,315,320
- `AirTTYNetdSingleInstanceTests.swift`　O 153 · W 91,151
- `AirTTYTerminalConnectionTests.swift`　E 17,66,94,116,117,127,152,160,174,175,201,378 · O 18,20,25,47,72,124,155,161,214,220,222,227,229,240,253,276,284,289,312,342,351,368,411
- `AirTTYTerminalDirectoryTests.swift`　E 44,54 · O 38,51,55
- `AirTTYTerminalTestSupport.swift`　D 67 · E 16 · O 22,53,58,66 · W 56,72,91,93
- `AirTTYWorkbenchPromptScreenshotTests.swift`　O 66,69,83,96,103,135
- `AppleStandardsRemediationTests.swift`　E 243 · O 64,203,214,238
- `AutonomySettingsTests.swift`　D 35,48,56,59,62,65,66,67,68,69,70,837
- `BilingualAndMeshIntegrationTests.swift`　O 174,187,220,229
- `DemoTerminalPTYTransportTests.swift`　O 205,228
- `HybridSSHEngineAndOperationsTests.swift`　O 82
- `M2Wave2WorkbenchSecurityTests.swift`　E 121
- `M3DiffAndSourceControlAppTests+TerminalDelivery.swift`　E 51,53,69,91,93,107,139 · O 54,57,108,110,127,128
- `M3DiffAndSourceControlAppTests.swift`　E 241,244,248
- `M3DiffAndSourceControlSecurityTests.swift`　E 143,162,184,261
- `M4OrchestrationSecurityTests.swift`　E 244
- `MacAppStoreSandboxComplianceTests.swift`　D 247,261,266,276,317,324 · O 178,207,442,443 · W 331,354
- `MacColdRestoreAndLifecycleTests+RevocationAndWiring.swift`　E 294,345 · O 55,56,90,104,160,168,170,192,215,217,312
- `MacColdRestoreAndLifecycleTests.swift`　E 61,240,257,272,329 · O 64,87,227,229,250,261,326,330,335,349,351,362,366,379,383,393,440
- `MacDaemonLifecycleTests+Process.swift`　E 210 · O 72,95,186,245 · W 93,114,184,243,336
- `MacDaemonLifecycleTests+Regression.swift`　D 43,71,88,97,112,113,114,115,116,119,120,121,124,127,128,131 · O 157,159,162,164,168,203,207,212,215,244,249
- `MacDaemonLifecycleTests+RunModes.swift`　O 330,352,354,357
- `MacOSAuthAndTwoFactorUXTests.swift`　E 270 · O 268
- `MacP205CDFix1RegressionTests+ColdRestore.swift`　D 249 · E 212 · O 33,47,56,61,69,74,117,158,215,219,220,237,246,276
- `MacP205CDFix1RegressionTests.swift`　E 81,181,193,275 · O 54,84,110,140,278,284,285,297,307
- `MacP205CDFix2RegressionTests+Layout.swift`　O 29,30,64,99,150
- `MacP205CDFix2RegressionTests.swift`　E 226 · O 39,108,123,229,235,236,242,257,284,298,336,349
- `MacP205CDFix3RegressionTests+StageMatrix.swift`　E 32,46,319 · O 35,49,272,303,458,462
- `MacP205CDFix3RegressionTests.swift`　E 247,292,307,329,398,416 · O 35,58,185,250,256,332,349,376
- `MacP205CDFix4RegressionTests.swift`　E 80,117,181,204 · O 42,82,119,149,183,206,229
- `MacSessionDirectoryReviewTests.swift`　E 49,74,110,146 · O 25,50,53,72,111,128,137,183
- `MacSessionDirectoryTests.swift`　E 95,119,203,234,321 · O 62,81,89,100,120,123,185,204,207,212,235,271,296,322
- `MacSingleAuthMultiplexingTests.swift`　E 81,82,83,95,102,155 · O 88,98,105,135,158
- `MacTerminalBroadcastTargetAndViewportTests.swift`　D 117 · E 97,114
- `MacTerminalHostContractsTests.swift`　O 251
- `MacTerminalInputTestSupport+Fixtures.swift`　D 69,73,415 · E 70,74,424
- `MacTerminalP205CDScreenshotTests.swift`　E 300,313 · O 110,124,137,151,153,228 · S 401
- `MeshAppTests+PeerDirect.swift`　O 36,51
- `MeshAppTests+PlanASync.swift`　D 238,239,240,241,244,245,247,250,253,256,257,258,261,264,265,273 · E 71,141,185,215
- `MeshAppTests.swift`　O 138,157,347,361
- `MeshHostSSHAppTests+MonitoringAndUpgrade.swift`　D 371,372,373,374,375,376,377,378,381,382,383,386,389,390,393 · O 99,309
- `MeshHostSSHAppTests.swift`　D 179,403,404,405,406,407,408,410,418,435,436,437,440,443,444,447,450
- `MeshNodeManagementAppTests.swift`　D 17,24,372,373,374,375,376,377,378,379,382,383,384,387,390,391,400,407,410
- `ObservationAndActivitySnapshotTests.swift`　N 340,392 · O 142,171,175,178,183,185,188,194,203,205,209,214,335,347,369,375,398,404,411 · W 413
- `P209Closure1AppTests.swift`　E 77,128,276,277 · O 67,88,120,130,188
- `P209R2MacCallerTests.swift`　D 354 · E 372 · O 51,141
- `P209Rework1MacCallerTests.swift`　E 49,141,166 · O 147,169
- `SFTPQuickLookAndExternalEditTests+ExternalEdit.swift`　O 119,141,156,168,203,228,267,272
- `SFTPQuickLookAndExternalEditTests.swift`　O 72
- `SFTPStagingAndAutoReconnectTests.swift`　E 275
- `SFTPWorkspaceAppTests.swift`　O 88,96,119,175,317
- `SSHTerminalConversationAndStatusBarTests.swift`　O 24,100,106,112,115,124,128,157,164,168,183,190,256,262,273,275,296,314,317
- `ServerSpritePersistenceTests.swift`　O 139
- `SettingsTokensAndSafeSaveTests.swift`　E 323 · O 440
- `TerminalAIActivityStateTests+Sessions.swift`　N 93,106,223,237 · O 48,65,71,76,118,168,173,183,197,206,212,242,276,291,306,315,323,331,346,365,370,380
- `TerminalAICLIProtocolTests.swift`　E 108,117 · N 293 · O 40,45,50,55,60,65,71,125,129,163,202,229,235,237,239,245,256,265,271,273,276,282,288,290,298
- `TerminalAppearanceStoreMigrationTests+IsolationAndLimits.swift`　S 417,423,483,488
- `TerminalArchitectureUpgradeTests+PaletteAndSplits.swift`　E 57,115 · O 60,69,71,74,76,86,283,287,288
- `TerminalArchitectureUpgradeTests.swift`　E 296,316 · O 144,165
- `TerminalCoreEmulationTests.swift`　E 48 · O 40,52,63,66,71,87,105,106,112,118,119,128,144,145,162,166,248,275,310,311,325,326,361,366,411,414
- `TerminalCursorAndRenderLifecycleTests.swift`　E 66 · O 146,147,155,161,209,238,246
- `TerminalInputLatencyAndCoalescingTests.swift`　E 70,77 · O 47,83
- `TerminalPerformanceBaselineBench+Metrics.swift`　M 151,166
- `TerminalPerformanceBaselineBench+Workloads.swift`　M 30,39,47,84,173,244,249,253,264,280 · O 93,140,242
- `TerminalPerformanceBaselineBench.swift`　D 351 · O 292,296,300,302,310,321,322
- `TerminalSplitPolishTests.swift`　O 105
- `TerminalSplitTreeMigrationTests.swift`　E 595,602,628,640,904,919,937 · O 598,605,615,905,920,938 · S 708,719,1131,1136
- `TerminalTrailingProbeTests.swift`　O 31,33,38,41,69
- `TerminalWorkspacePresentationTests.swift`　O 21,55,57,84,86,156,158,270,272,340,342,363,366

**`App/Tests/SSHMonAppTests/TestSupport/`**

- `PolicyStubMeshIPCClient.swift`　D 18,19,20,25,29,33,35,41,45,46,48,52,56,58,62
- `SSHTerminalTestCase.swift`　O 37

**`App/Tests/SSHMonAppTests/`**

- `WorkbenchBrokerAndLocalPTYTests.swift`　D 344,352,356,380,384,388
- `WorkbenchV31BotConversationTests.swift`　O 37,236,269
- `WorkbenchV3ScreenshotTests.swift`　S 301
- `WorkbenchWave2RedesignTests.swift`　O 309
- `WorkbenchWave2ScreenshotTests.swift`　S 189

**`App/iOS/Testing/`**

- `MobileIOSFeatureVerificationSuite+CoreIntegrationTests.swift`　D 284 · O 113,116,119,122,128,155,170,204,236,310,335,351,382,417
- `MobileIOSFeatureVerificationSuite+DirectoryReworkTests.swift`　O 30
- `MobileIOSFeatureVerificationSuite+DirectoryTests.swift`　O 98,109,217,250,264,273,331
- `MobileIOSFeatureVerificationSuite+EcosystemTests.swift`　O 187
- `MobileIOSFeatureVerificationSuite+M3ReviewRegressions.swift`　O 192,194,217,226,235
- `MobileIOSFeatureVerificationSuite+ProtocolTests.swift`　O 163
- `MobileIOSFeatureVerificationSuite+RecoveryUIAndParityTests.swift`　O 198,213
- `MobileIOSFeatureVerificationSuite+Rework1Tests.swift`　O 216,220,233,282,289,304
- `MobileIOSFeatureVerificationSuite+SFTPQueueTests.swift`　O 88,121
- `MobileIOSFeatureVerificationSuite+TerminalAppearanceTests.swift`　O 155,159,163,168,190,202,206,219,269 · S 66
- `MobileIOSFeatureVerificationSuite+TerminalSplitTests.swift`　O 311,350,372,455,466 · S 68,75,77,278,282,295,379,384,388
- `MobileIOSFeatureVerificationSuite.swift`　O 68,118,150,163,175,202,236,244,255,265,270,298,302,328,354
- `MobileTerminalSessionControllerTests+Doubles.swift`　D 267 · O 266 · W 272,288
- `MobileTerminalSessionControllerTests+Flows.swift`　O 48,64,72,219,252,276,305,313,354,403,490
- `MobileTerminalSessionControllerTests+PasteAndClipboard.swift`　O 46,71,91,97,122,128,142,147,170,226,246,267,281,294,308,328,336,359,371,383,391
- `MobileTerminalSessionControllerTests.swift`　O 110,125,144,153,164,190,238,293,346

**`Packages/SSHMonKit/Sources/SSHMonTestSupport/`**

- `AirTTYTestWait.swift`　D 93 · E 76,86,122 · O 107 · W 4,5,7,27,29,41,62,74,83,96,102,109,125,127

**`Packages/SSHMonKit/Tests/Fixtures/TerminalCheckpointClient/`**

- `main.swift`　D 257 · O 255,381,410,423 · W 261,281

**`Packages/SSHMonKit/Tests/SSHMonCoreTests/`**

- `AirTTYAttachmentSocketTestHelpers.swift`　D 36,60,69,73,77 · E 315 · W 44,61,78
- `AirTTYGenerationAdmissionTests.swift`　D 28,31,41,79,91,99,111,142,150 · E 23,68,84,94,144 · W 64,131,145
- `AirTTYPTYHandoffBarrierTests.swift`　D 84,85,91,108,109,175,177,204,274,296,297,370,389,390,423,428,434 · E 66,70,93,99,169,171,178,179,184,267,276,282,372,373,380 · W 185,443,474
- `AirTTYPTYInputSafetyTests.swift`　D 48,73,84,130,143,157,168,197,228,276,303,343,374,414,422,432,433 · E 55,115,135,139,198,203,229,234,265,281,332,347,352,417 · W 297,364
- `AirTTYPromptPresenterTests.swift`　E 431 · O 425
- `AirTTYTerminalAttachmentAuthDedupTests.swift`　D 65,71,72,101,102,118,160,206,226,241,254,261,297,308,309,321,365,366,401 · E 119,161,298,310,322 · O 109,112,116,122,139,141,145,162,166,214,245,317,325,370,418,435
- `AirTTYTerminalAttachmentClause5RoleTests.swift`　D 48,63,128,138,187,193,198,199,249,256,261,262,263
- `AirTTYTerminalAttachmentClause6CloseTests.swift`　D 33,38,65,113,116,126,166,175,229,232,260,263,318,334 · E 107,120,160,172,177,188,312,326,332,335,339 · W 36,37,52,64,77,115,174,200,231,262,282,333,340
- `AirTTYTerminalAttachmentClosingTests.swift`　D 174,185,224,228,278,303,343,373,399,404,417,448 · E 37,75,112,167,168,175,225,279,286,344,359,360,361,400 · W 122,179,180,182,183,227,289,294,365,370
- `AirTTYTerminalAttachmentControlTests.swift`　D 130,145,148,189,202,221,252,254,277,285,313,330,331,395,397,427,428 · E 196,197,388,392,398,399,404 · W 201,220,253,276,284,334,405
- `AirTTYTerminalAttachmentDrainTests.swift`　D 78,84,89,190,195,199,269,352,358,360,410 · E 67,68,79,177,178,191,262,266,342,348,349,350,353,362,366,367,391,405,453 · W 365,373,450
- `AirTTYTerminalAttachmentFlushTests.swift`　D 62,73 · E 70 · W 87
- `AirTTYTerminalAttachmentOpeningDrainTests.swift`　D 283,289 · E 108,114,179,188,189,195,228,229,276,278,285,286,290,296,298 · W 57,102,136,198
- `AirTTYTerminalAttachmentRecoveryEdgeTests.swift`　D 252,253 · E 52,79,109,134,154,260,263,266,270 · W 28,43,55,88,113,127,136,147,156,192
- `AirTTYTerminalAttachmentRecoveryTests.swift`　D 31,82,93,94,138,148,222,232,267,268,291,341,348,349 · E 201,202,361
- `AirTTYTerminalAttachmentTests+HalfClose.swift`　D 28,37,69 · E 29,70
- `ConnectionClientSocketTests.swift`　D 33,55,87,229 · E 57,60,430,464 · W 187,199,220,228,265,268,296,304,348,359,412,417,422,429,432,440
- `ConnectionControlNegotiationRecoveryTests.swift`　E 15,22,79,111,121,137,152,158,184,188,215,293,298,325,340,344,374,393,405 · W 63,75,196,202,212,315
- `ConnectionControlNegotiationTests.swift`　E 83,92,121 · W 38,128,202,212
- `ConnectionCredentialSplitTests.swift`　E 489,510
- `ConnectionEngineTests.swift`　D 90
- `ConnectionEventBackoffTests.swift`　C 23,49 · W 27
- `ConnectionEventSocketTests.swift`　D 57,106,175,261 · E 85,104,162,206,263,299 · W 267,277
- `ConnectionGoldenRoundTripTests.swift`　D 229
- `ConnectionInvariantTests.swift`　D 334,388,404
- `ConnectionNetdIntegrationTests.swift`　D 44,133,161 · E 114,121,126,270 · W 11,50,56,64,78,115,122,127,131,140,146,167,260,261
- `ConnectionPTYBackpressureTests.swift`　D 408,409 · E 59,60,156,157,170,248,249,331,332,415,419,423,432,433,488,492
- `ConnectionPTYBudgetTests.swift`　E 235,245,287 · W 240,246
- `ConnectionPTYFrameSplittingTests.swift`　D 47 · W 48,107,172,216,327,393
- `ConnectionPTYInputTests.swift`　E 22,44,108,136,158,168,172,220,249,289,442 · W 497
- `ConnectionPTYProtocolTests.swift`　E 51,188,200 · W 135,154,203
- `ConnectionPTYReplayBoundaryTests.swift`　E 339,365 · W 64,346,369,379,440
- `ConnectionPTYSessionsTests.swift`　D 268,302,303,364,397 · E 239,263,357,369,370,376,465 · W 127,241,254,377,383,394
- `ConnectionSFTPEndTests.swift`　D 133,140,183 · E 15,23,63,134 · W 43,76,111,144
- `ConnectionScriptPrimitives.swift`　D 68 · W 69
- `ConnectionSocketScript.swift`　D 104,370 · E 89,93,94,378 · W 109,371
- `ConnectionStreamTerminationTests.swift`　D 63 · W 147
- `DarwinCollectorTests.swift`　F 403
- `FakeConnectionServiceTests+Maintenance.swift`　D 23,29,31,36,37,97,98
- `FakeConnectionServiceTests.swift`　D 19,154,267,268,272
- `P209Closure1CoreTests.swift`　E 53,121
- `P209ProviderBusinessTests.swift`　D 27,28,42 · W 52
- `P209ProviderEventTests.swift`　D 75,98,180,201,224 · E 81,108,182,196,207,212,226,243,245,247
- `P209ProviderLifetimeTests.swift`　E 111,119 · W 36,93,96,122,136
- `P209R2AuthorizationTests.swift`　D 14
- `P209R2TicketAndMetadataTests.swift`　D 41,81 · E 130
- `P209RetireTests.swift`　D 58,116,150
- `P209Rework1CoreTests.swift`　E 474
- `P209SFTPReadinessTests.swift`　D 32,48,50,156,166,185,216 · E 33,49,142,213 · W 64
- `SFTPStreamClientResumeAndLimitsTests.swift`　E 58,113,153,202
- `SFTPUploadResumeTests.swift`　E 40,66,130,151,184,194,228,246,268,276,320,354,379,389,423

**`Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/`**

- `AirTTYLocalPTYLaunchTypesTests+Lifecycle.swift`　D 74 · O 37,45,72,76,110,135,162,185,189,253,281,327 · W 337
- `AirTTYLocalPTYLaunchTypesTests+Reconciliation.swift`　O 78
- `AirTTYLocalPTYLaunchTypesTests.swift`　O 117,180,193,203,213,249,308,319
- `FakeTerminalPTYTransportTests.swift`　E 84
- `TerminalCheckpointBoundedTests.swift`　C 354
- `TerminalCheckpointClosureGroupBTests.swift`　E 345 · O 128,222,405
- `TerminalCheckpointClosureGroupCTests.swift`　E 104,204,223,309 · W 118
- `TerminalCheckpointDriverTests.swift`　C 173,183,265,278 · O 125,207,234
- `TerminalCheckpointFenceFixTests.swift`　C 110,119 · O 169
- `TerminalCheckpointLifecycleTests.swift`　D 249,350 · O 91,155,446
- `TerminalCheckpointNetdFixture.swift`　E 383 · W 187,188,201,461,462
- `TerminalCheckpointNetdIntegrationTests.swift`　E 117,119,296,299,326,347,366,400,403,410,423,431,471 · O 191,203,209,227,239,247,258,315,335,348,356,367,460,472 · W 120,411,418,419,429,432
- `TerminalCheckpointPolicyAndSchedulingTests.swift`　C 230,232,245,250,260,266,272,274,293,300,341,345,351,451,452,456,458 · O 234,295,356,460
- `TerminalCheckpointReworkGroupATests.swift`　C 162,166,167,184,235 · E 263 · O 98
- `TerminalCheckpointReworkGroupBTests.swift`　E 129,269 · O 153,200,325,404
- `TerminalCheckpointReworkGroupCTests.swift`　C 83,143
- `TerminalCheckpointServerTests.swift`　C 158
- `TerminalCheckpointStartRevocationTests.swift`　O 68
- `TerminalCheckpointTransactionCrashTests.swift`　E 96,127 · W 54
- `TerminalCheckpointTransactionTests.swift`　E 425
- `TerminalCloseTargetTests.swift`　D 109,426
- `TerminalColdRestoreAuthorizationTests.swift`　O 39,135
- `TerminalColdRestoreTests.swift`　C 407,408,435,463 · O 60
- `TerminalCommandCompletionTests.swift`　C 190,206 · O 159,372
- `TerminalConfirmTargetTests.swift`　O 314,341
- `TerminalDeferredAttachTests.swift`　E 453 · O 84,397,429
- `TerminalEngineConfigurationTests.swift`　E 307,324 · O 369
- `TerminalOutputBackpressureTests.swift`　E 28,69,92,187,217,221,225,251,272,298,321,346,357,364,389,398,421
- `TerminalPre0506InterfaceTests.swift`　O 141,185,306,336,343,350,379,386
- `TerminalProgressChainTests.swift`　C 277,279,287,289,384,416,427
- `TerminalSemanticSnapshotTests.swift`　C 225,279,283,285,288,291,293,296,298,301,309,314,346,350,354,406,411,416,420,435 · O 239
- `TerminalSessionAddendumTests.swift`　C 269 · D 405 · E 234 · O 136,227
- `TerminalSessionAdmissionTests.swift`　E 99,173
- `TerminalSessionB1bTests.swift`　D 258
- `TerminalSessionBarrierBudgetTests.swift`　D 20 · O 95
- `TerminalSessionBaselineTests.swift`　C 48,164
- `TerminalSessionCloseAndDetachTests.swift`　C 69 · D 135 · E 52,223
- `TerminalSessionConcurrencyTests.swift`　O 149
- `TerminalSessionCoreTests.swift`　C 52,99,105,108,114,126,132,138,141,146,153,185,189,200,222,421,436 · E 268,296,344,390,402
- `TerminalSessionDeferredAndIdentityTests.swift`　O 228,237,246,252,264,269,292,312,335,389
- `TerminalSessionDeliveryTests.swift`　C 132,143,169 · E 96
- `TerminalSessionFocusReportingTests.swift`　O 38,57,76,88,99
- `TerminalSessionPreStartTests.swift`　E 36,40
- `TerminalSessionReplayIsolationTests.swift`　C 82,119,128,129,130,139,148,197,232,244 · E 147 · O 194
- `TerminalSessionRework1ExtraTests.swift`　C 217,244 · E 98,141,145,181,190
- `TerminalSessionRework1Tests.swift`　C 231,254,263,432,445,462 · D 294,370 · E 30,211,304,345,356,483 · O 379
- `TerminalSessionSearchNavigationTests.swift`　O 410,471
- `TerminalSessionTestHelpers.swift`　C 464,465 · D 425 · O 247,423 · W 429,447
- `TerminalSessionThroughputTests.swift`　M 39 · O 122,165
- `TerminalUnboundSessionForgetTests.swift`　D 85 · O 102

**`Packages/SSHMonKit/Tests/SSHMonCoreTests/`**

- `TerminalIOPerformancePrimitivesTests.swift`　E 87,98,138,147
- `WorkspaceFileProviderTests.swift`　E 296

**`Packages/SSHMonKit/Tests/SSHMonSSHMacTests/`**

- `AgentBrokerIPCClientTests.swift`　D 69,76
- `AgentDiscoveryTests.swift`　D 261
- `AirTTYLocalPTYLaunchClientTests.swift`　D 344,474 · W 568
- `AirTTYSSHCoordinatorTests.swift`　D 19,39
- `BotCLIRunnerTests.swift`　F 120,153
- `GitAndGitHubCLIRunnerTests.swift`　D 339,342,348,380 · E 382 · F 362
- `MeshHostSSHTests.swift`　D 213,221
- `MeshIPCEcosystemTests.swift`　D 68,77,83,87,91,101,110,114
- `MeshIPCOrchestrationTests.swift`　D 66,68,71,73,75,77,79,82,84,95,98,100,102,118,124
- `MeshIPCRestartTests.swift`　D 29,31,45
- `MeshNodeManagementIPCTests.swift`　D 104,112,132,133,134,135,136,137,138,139,142,143,144,147,150,151,154
- `P209R34MacBookmarkTests.swift`　E 24
- `P209Rework1MacTests.swift`　D 74

**`Packages/SSHMonKit/Tests/SSHMonSharedTests/`**

- `HostSnapshotCatalogTests.swift`　D 162

**`Packages/SSHMonKit/Tests/SSHMonTestSupportTests/`**

- `ConnectionTestDeadlineTests.swift`　E 20,51,58 · W 21,25,36

**`Packages/SwiftTerm/Tests/SwiftTermTests/`**

- `MacTerminalSurfaceHostTests.swift`　C 223,245,374,383,435,482,494 · E 114,145,263
- `MacTerminalSurfaceIdentityAndTokenTests.swift`　C 200,213 · E 107,128,138,196
- `MacTerminalSurfaceRework2Tests.swift`　C 163,220,374,436,443,452,461,470 · E 101,117,124,291,318
- `MobileDisplayFrameWait.swift`　O 22 · W 30
- `MobileTerminalMetalHostTests.swift`　O 226,239,249,258,282,291,370,462
- `RenderTestAsyncSignalTests.swift`　E 9,14,27
- `TerminalFeedBenchmarkTests.swift`　M 43
- `TerminalFrameSchedulerTests.swift`　C 47,97,105,117,127,155,162,169,189,204,291,321,323,329
- `TerminalImageTextureCacheTests.swift`　E 196,242,277,293
- `TerminalMetalRendererTests.swift`　E 87,146,321
- `TerminalRenderAccessTests.swift`　C 185,195 · E 27,42,67,72,101,206,252,363
- `TerminalRenderFrameTests.swift`　E 186 · M 179
- `TerminalRenderIntegrationDebugHUD.swift`　M 131
- `TerminalRenderIntegrationDiagnosticsAndAccessibilityTests.swift`　C 111 · E 223,309,323,347 · M 220,236,242,306
- `TerminalRenderIntegrationHost.swift`　E 18,79,126,131 · W 26,91,127,406
- `TerminalRenderIntegrationLockBenchmarks.swift`　D 34,56 · E 176
- `TerminalRenderIntegrationLockConcurrentBenchmarks.swift`　E 52,94,99 · M 71
- `TerminalRenderIntegrationPlatformHostTests.swift`　E 49,98,127,186,219,273
- `TerminalRenderIntegrationPlatformHosts.swift`　D 293 · W 286
- `TerminalRenderIntegrationThreadAndFairnessTests.swift`　C 187,208,282,289,307,371,388,393,411,429 · E 55,56,112,116,117,118,136,144,197,212,245,258,270,340,406,416
- `TerminalRenderIntegrationUXContinuityBenchmarks.swift`　E 64,122,248,274,349 · M 103,120,266,328,401,439,443,460
- `TerminalRenderIntegrationUXLatencyBenchmarks.swift`　D 129 · E 81,156,182,225 · M 56,169,219
- `TerminalRenderIntegrationUXLatencyConditions.swift`　E 65,208,302 · M 79,81,216,226,240,316,338,366,394
- `TerminalRenderIntegrationUXLatencyHelpers.swift`　D 136,174,222,283 · E 196,260,317
- `TerminalRenderIsolationRealMetalTests.swift`　C 219,228,237,242,367,383,393 · E 189,298,313,337,397,405,449
- `TerminalRenderOcclusionTests.swift`　C 29,54,108,146,153,160,163,182,200
- `TerminalRenderSurfaceTests.swift`　C 51,61,69,114,130,165,231,261,351
- `TerminalSessionIsolationTests.swift`　E 185
- `TerminalWindowRenderThreadTests.swift`　C 87,174,197,233 · E 40,61,98,114,135,136

## 2026-12-24 补项 · 账号吊销与立即退出

**现场**　direct 20261224-071451-63967 的 testAccountLogoutAndSwitchSynchronouslySealRenderAccessAndPurgeCheckpointsAndLayout 在删除临时目录时遇到 EPERM，诊断重跑 3 次都通过。切号封存后，旧实现把检查点和布局删除交给无人持有的 Task。shutdown 不等它，目录在测试收尾中仍可能被打开或重建，真实退出也可能留下旧账号数据。

**新增反例**　状态写入和 Observation 回调之间还有一个窗口。若在同一主线程执行段内 applyStatus 后立即 shutdown，旧实现的 isShuttingDown 会使排队的回调直接返回，甚至没有清理任务可以等待。先在原实现运行新测试，确认退出后旧布局仍在、一个 .checkpoint 仍在、旧登录仍能读取，共 3 个断言失败，退出码 65。见 [red.log](../phase-2-evidence/gate-determinism/revocation/red.log)。该反例稳定暴露未清理的数据，没有依赖复现 EPERM。

### 改动和所有权

- `App/macOS/App/AppModel.swift:87、280–307` 增加唯一的 revocationPurge 任务尾。状态观察和退出复用 synchronizeMeshAccount 取得同一身份所有者的转换结果。注销继续等待本次吊销完成，切号同步提交同一入口。
- `App/macOS/App/AppModel+TerminalColdRestore.swift:355、387–405` 收窄同步封存为私有，先解绑渲染、清空会话，再把已捕获的旧 login、accountID 和两个存储交给新任务，先等上一项，再清检查点和布局。任务无需弱引用回取 AppModel 或重读当前账号。检查点删除失败仍记录错误并继续清布局。
- `App/macOS/App/AppModel+PanelsAndAppearance.swift:318–359` 退出前对仍有账号的模型同步最新状态。若发生吊销，不把退出中的布局写给新账号，也不启动新账号恢复。正常退出仍保存布局。meshController 关闭后、services.shutdown() 前等待清理链。
- `App/Tests/SSHMonAppTests/MacColdRestoreAndLifecycleTests+RevocationAndWiring.swift:20–158` 原用例增加 B 的真实存盘和退出后磁盘断言，复用原临时目录回收方法。新增 testImmediateShutdownAfterAccountSwitchFinishesRevocation，先确认确有一个检查点和布局，再切号并立即退出。返回时检查旧布局消失、目录为空或不存在。移除空目录后跨存储 actor 用旧登录读取，必须得到 staleWrite，目录仍不存在。两条路径均无按时长等待。
- `docs/refactor/BACKLOG.md` 记录 P2，现场估算 airtty-cp-test 约 5.7 万个、TemporaryDirectory 约 2.5 万个。未枚举或删除历史目录。另更新本报告并新增 [revocation 证据](../phase-2-evidence/gate-determinism/revocation/)。
- 删除独立的 purgeRevokedAccountStorage 和切号时无人持有的 Task。执行 `rg -n 'purgeRevokedAccountStorage' App` 零命中，退出码 1。调用方和行数见 symbols.log，四份 Swift 文件最大 479 行。

### 验证

[commands.txt](../phase-2-evidence/gate-determinism/revocation/commands.txt) 记录完整参数及选择器。三次 xcodebuild 均先执行 `export TEST_RUNNER_AIRTTY_DATA_ROOT="$(mktemp -d /tmp/airtty-app.XXXXXX)"`，同轮测试的 TMPDIR 和 CFFIXED_USER_HOME 指向该隔离根，沿用前项无 Git 操作的临时宿主。

|命令或范围|结果与日志|
|---|---|
|xcodebuild test，仅新增反例，修复前|1 项 3 处失败，red.log|
|xcodebuild test，MacColdRestoreAndLifecycleTests 全类及 AirTTYTerminalConnectionTests 两个 shutdown 用例|23 + 2 项，0 失败，19.590s，green.log。主机移除用例在前一类的扩展中，已计入 23 项|
|xcodebuild test-without-building -test-iterations 20，仅原用例和新用例|各 20/20，合计 40 项 0 失败，18.574s，repeat.log|
|bash scripts/check-go-file-size.sh|PASS，394 文件，69 个既有例外，go-file-size.log|
|bash .build/standards-apple-novcs.sh|PASS，28 条提示。沿用前项临时副本，以 rg 扫描明确目录代替 Git 枚举，IP 模式 0 命中，非精确跟踪文件集合。见 apple-standards.log|
|bash scripts/check-unwired-hooks.sh、bash scripts/check-data-isolation.sh|均 PASS，135 个检查点，123 已接线、12 已允许，见 unwired-hooks.log、data-isolation.log|

**自查**　未新增或修改锁体。未引入关联对象、单例、全局表、反射、扩展挂状态或 swizzle。无场景标志、环境分支、生产测试特例、didSet 对账、可选依赖回退、并存旧路径、吞错、暂态游标或靠 sleep/yield 证明顺序。断言针对真实磁盘、登录失效和会话封存。未改确认目标或迁移产品文件。

**边界**　未跑全量门禁。等待覆盖正常 shutdown，不承诺强制结束进程或磁盘 I/O 本身失败时一定删除成功。临时目录批量回收按要求留在 P2，本补项无其他待裁定事项。

## 2026-12-24 补项 · MAS 假终端输出送达与选区裁剪

**现场和根因**　MAS 20261224-074204-48821 高负载下，两个用例写入 1,150 行后都把已回收行的锚点判成了 applied。ControlledTerminalPTYTransport.emitOutput 计算 UTF-8 字节范围后只将事件 yield 到 AsyncStream。TerminalSessionStreamReader.swift:34 起才逐个取出并提交给合并器。TerminalSessionParserDriver.swift:338–354 的 drainIdle 只等待已进入合并器、解析队列和 writer 的工作。流里仍有未读事件时，下游可能已经空闲，历史尚未裁剪。

**修复**　`App/Tests/SSHMonAppTests/MacTerminalInputTestSupport+Fixtures.swift:156–167` 增加唯一的 `ControlledTerminalPTYTransport.waitForOutput(in:)`。在锁内只读一次 currentOffset，锁外通过现有 waitForAirTTYTerminalState 注册 Observation，等 `core.metrics.parsedOffset >= end` 再执行原有 waitUntilParserIdle。前者是解析器已消化的传输字节偏移，来自 TerminalSessionParserDriver.swift:248–251、451，由 TerminalSessionCore.swift:31–34、424–469 发布。使用该值能排除合成文本字节。30 秒只防挂死，超时报目标与实际偏移。没有新增 Core 状态、生产接口或测试分支，也没更改选择、裁剪、IME 和粘贴行为。

### 先扫描，再迁移

[证据目录](../phase-2-evidence/gate-determinism/terminal-delivery/) 中 initial-scan.log、fixtures-before.log 和 calls-before.log 为改前清单。先扫描 MacTerminal 系列，再按夹具类型和工厂覆盖整个 App 测试目录，命中 17 个候选文件。

```sh
rg -n 'emitOutput\(|waitUntilParserIdle\(' App/Tests/SSHMonAppTests/MacTerminal*.swift
rg -l 'ControlledTerminalPTYTransport|makeRealCoreForInputTests' App/Tests | sort
rg -nH 'emitOutput\(|waitUntilParserIdle\(' $(cat docs/refactor/phase-2-evidence/gate-determinism/terminal-delivery/fixtures-before.log)
```

下表是全部使用方改动，均在 `App/Tests/SSHMonAppTests/`。13 个原用例的 23 次等待，加新增用例 1 次，共 24 处。[migration.tsv](../phase-2-evidence/gate-determinism/terminal-delivery/migration.tsv) 逐条记录接收者、行号和测试名。

|文件|改动行|场景|
|---|---|---|
|MacTerminalBroadcastTargetAndViewportTests.swift|281、320、407|初始内容、1,150 行裁剪、滚动历史|
|MacTerminalInputIMEAccessibilityTests.swift|24、161、173（新增）|中日韩宽字符及换行、1,150 行裁剪、突发输出末行|
|MacTerminalInputIMEAccessibilityTests+DeliveryAndHost.swift|115、116、144|分别等两块目标面板和观察者的粘贴模式|
|MacTerminalSelectionScrollLinksTests.swift|152、248|双击、三击及扩展选区|
|MacAppStoreSandboxComplianceTests.swift|30|进程内终端首屏|
|M3DiffAndSourceControlSecurityTests.swift|105、126|Review 粘贴模式开关|
|TerminalCopyAndWorkspaceTests.swift|199|OSC 52 查询不能覆盖剪贴板|
|TerminalKeyboardAndTypingTests.swift|98、117、132、136、144、170|Kitty、modifyOtherKeys、DEC 2026|
|TerminalSplitAndPasteSanitizationTests.swift|46、66|括号粘贴及 Kitty 模式|
|TerminalTabsAndInputMethodTests.swift|41|中文输入和 Kitty 协议|

保留直接等可见事件的用法，包括 StageMatrix 等括号粘贴启用、OSC 52 等剪贴板变化、隐藏光标等视图状态。其余直接 drain 用于键盘或粘贴写出、绑定、选择和滚动操作，前面没有待确认的 fixture 输出。MacSessionDirectoryReviewTests 的 handle 是另一种传输。调用点复核见 calls-after.log。没有删除生产符号，移除了上述旧等待组合和临时注入的 allowRead，零命中命令及退出码见 symbols.log。

### RED、GREEN 与负载

- 新用例 testBurstOutputIncludesLastMultibyteLineAndModeChange 连发 8,192 段中文日志和含 emoji 的末行及括号粘贴转义，断言屏幕和模式都已更新。旧等待自然单跑通过（red.log 是首次基线），两条现场用例及新用例各加压 5 次也都通过（baseline.log）。未把这些记录算作 RED。
- **RED**　在测试夹具流读取边界临时阻塞 output 交付，直到两条断言结束才放行，见 red-injection.diff。旧 drain 仍返回，粘贴模式与末行同时失败，1 项 2 处失败、退出码 65，见 held-red.log。故障注入只用于证明顺序窗口，已移除。
- **GREEN**　新等待下，MAS Debug 的 14 个定向用例全部通过，0 失败，1.231 秒，见 green.log。原两项的 .rejectedTrimmed 和不得按行号回退等断言保持原样。
- **加压**　`python3 -B .build/td-stress.py` 启动 12 个独立 CPU 工作进程，全部就绪后运行 `xcodebuild ... -test-iterations 20 -only-testing:... -only-testing:... test-without-building`。所有进程在测试期间保持运行，9.18 秒合计使用 78.74 秒 CPU 时间。一分钟负载 13.21→24.03，未复刻现场约 100。finally 关闭自有管道并逐个 wait，两轮负载的工作进程均为 12/12 正常退出，存活 0。未操作其他进程。见 baseline-load.log、load.log、stress.log 和 verification.log。

|MAS 定向压力测试|连续通过|
|---|---:|
|MacTerminalBroadcastTargetAndViewportTests.testRejectedAnchoredSelectionClearsSelectionWithoutFallingBackToRowNumber|20/20|
|MacTerminalInputIMEAccessibilityTests.testAnchoredSelectionUsesPresentedSnapshotRejectsTrimmedAndHandlesCJKReverseSoftWrap|20/20|

全部命令、选择器与负载脚本在 [commands.txt](../phase-2-evidence/gate-determinism/terminal-delivery/commands.txt)。每次 xcodebuild 均先 `export TEST_RUNNER_AIRTTY_DATA_ROOT="$(mktemp -d /tmp/airtty-app.XXXXXX)"`，测试 TMPDIR 和 CFFIXED_USER_HOME 同根。沿用前项无版本库操作的临时工程，SSHMON_MAS_BUILD=YES，禁用签名。

|静态检查|输出|
|---|---|
|bash scripts/check-go-file-size.sh|PASS，394 文件、69 既有例外|
|bash .build/standards-apple-novcs.sh|PASS，28 条提示。临时副本沿用 rg 扫描替代 Git 枚举，IP 模式零命中，范围与受跟踪文件可能不同|
|bash scripts/check-unwired-hooks.sh|PASS，135 项，123 已接线、12 已允许|
|bash scripts/check-data-isolation.sh|PASS|

**自查与边界**　唯一新增的锁体为 fixture 第 159 行的 `stateLock.withLock { $0.currentOffset }`，无框架调用、回调或通知。11 个 Swift 测试文件最大 486 行。无关联对象、全局表、反射、单例、swizzle、环境特例、场景标志、重复状态、didSet 修补、可选依赖回退、吞错、暂态游标、按时长猜测、重试或放宽断言。另改本报告、证据及 `docs/refactor/BACKLOG.md`。Real Metal 跨会话迁移超时只登记 P2，未改未跑。未运行全量门禁，本补项无其他未完成项。
