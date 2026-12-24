P0/P1｜无。本次仅静态审查指定 diff，未修改文件、未运行测试。  
P2｜`MacDaemonLifecycleTests+Process.swift:119–139`、`TerminalCursorAndRenderLifecycleTests.swift:246–254`：抢锁、发布前恢复仍在等待、writtenData 三项已修好。  
P2｜`AirTTYNetdLifecycleTestSupport.swift:105–112,321–325`：launchd 未修彻底。kickstart 即使抛错也已入记录，随后无 socket 仍返回 8801，可能假通过。应独立控制应答就绪。  
P2｜`AirTTYSocketPublicationHold.swift:64–81,107–115`：目录创建通知可能早于退出码写入，读到空文件后没有再次通知，仍可能等满 90 秒。  
P2｜同文件 `:38–40,81–85`：取消是异步的，尚未执行完的 `look` 可能读取已关闭或复用的 fd；未见明确永久泄漏。  
P2｜`AirTTYNetdLifecycleTestSupport.swift:258–269`：子进程阻塞打开 gate 时无法响应 stdin EOF。建议改用非阻塞 FIFO，直接复用 `SpawnedDaemonHandle.swift:66–81` 的退出事件，删除退出码文件及目录监听。  
REJECT