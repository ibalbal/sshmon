P0：无。仅静态审查，未修改文件、未运行测试。  
P1｜`MeshDaemonController+NetdLifecycle.swift:234–248`：launchd 探测失败后才采集 `failedSocket`，若其间新 socket 已发布，会把新实例当旧实例，误等至超时。应在探测前采样。  
P2｜`control_unix.go:61–79,96–100`：假 netd 根因成立。真 netd 先监听、chmod 0600、原子 rename，但旧残留和关闭至 unlink 之间仍可能拒连。  
P2｜`MeshDaemonController+DaemonReadiness.swift:29,73–85`、`+NetdLifecycle.swift:275–285`：自启前记录旧身份，过滤残留；正常 76 路径无需增加重试。RED 证明该机制可复现，未证明原门禁唯一根因。  
P2｜`MacDaemonLifecycleTests+Process.swift:118–125`：`lockIsFree()` 会主动抢锁，继任者可能已经持锁，也可能因此退出 75。删除该断言，以继任者到达 parked 证明获锁。  
P2｜同文件 `:126–135`：未证明发布前恢复仍在等待，`status.running` 可沿用旧值。应断言恢复尚未完成，放行后验证新实例独有的状态。  
P2｜`AirTTYNetdLifecycleTestSupport.swift:179,235–255,356–394`：独立目录避免跨用例污染，但 gate 未消费字节、未删除，同实例可重复触发；`O_RDWR` 阻塞读无超时，子进程提前退出可永久挂起。改为一次性、可取消且有期限的握手。  
P2｜同文件 `:44–70,105–112`：同锁登记与快照保证不漏不重，弱引用及终止清理无明显循环泄漏；锁外回放可能被新事件超越。当前单次订阅可简化为一次性事件。  
P2｜`TerminalCursorAndRenderLifecycleTests.swift:246–248`、`FakePTYHandle.swift:56,203–204`：漏查 `pty.writtenData`，仅 NSLock 保护，滚动先归零后写入仍可超时。用 `setWriteAction` 等写入事件，分开观察滚动。  
P2｜`MacDaemonLifecycleTests+Process.swift:281–288`：kickstart 事件只证明发起请求，未证明后台实例应答。补验接管后的独立状态。  
REJECT