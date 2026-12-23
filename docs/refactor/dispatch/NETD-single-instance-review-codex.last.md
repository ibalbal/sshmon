# REJECT

只读审查发现以下反例。Claude 对正常路径的判断成立，但单实例交接和自动恢复仍有缺口。

1. **P1｜收到 75 后，持锁者恰好退出，恢复失败。**  
   `MeshDaemonController+DaemonProcess.swift:100–122`、`daemon.go:440–458`  
   旧实例已关闭 socket、尚未释放锁，新实例退出 75；随后旧实例释放锁并退出。App 等不到任何持有者响应，进入 `.unreachable` 并返回失败。只有 `.replaced` 才允许第二次拉起。

2. **P1｜升级前的旧版 netd 仍可能与新版同时运行。**  
   `daemon_startup.go:43–51`、`control_unix.go:74–79`、`NETD-single-instance.result.md:147,153`  
   旧版本不持锁。只要旧实例探测超时或 socket 已丢失，新实例就能拿锁并覆盖路径。现场手动清理无法覆盖其他用户的首次升级。

3. **P1｜无法读取映射时，旧构建可以被无限期复用。**  
   `NetdImageIdentity.swift:31–34`、`MeshDaemonController+HotUpgrade.swift:29–34,64–73`  
   协议兼容、旧构建、每次首次 `proc_pidinfo` 都失败时，`nil == false` 不成立，App 直接复用并清除 pending。没有其他身份依据促成升级。

4. **P1｜协议不兼容的持锁实例可能永远无法升级。**  
   `AirTTYControlNegotiator.swift:109–123`、`MeshDaemonController+HotUpgrade.swift:23–29`、`+DaemonProcess.swift:100–122`  
   旧实例在 hello 阶段返回 `upgradeRequired`，协商器缓存失败，status 无法成功。因此进不了版本判断，重新拉起又得到 75，后续 ensure 仍可重复失败。

5. **P2｜锁最后释放，仍未证明所有状态写入已结束。**  
   `daemon.go:401–406,417,441–442,2805–2814`、`daemon_startup.go:246–257`  
   启动同步使用未纳入 `wg` 的 goroutine。若刷新成功后暂停在 `saveSession` 前，Close 可以先完成并交锁，旧写入随后恢复。HTTP Shutdown 超时也被忽略。存在跨代写入窗口，尚未证实实际数据损失。

6. **P2｜不同状态目录可以抢占同一个 socket。**  
   `main.go:129–149`、`control_unix.go:74–79,96–100`  
   macOS 仅指定不同 `--state-dir` 时仍可共用默认 socket。两者分别持锁，后启动者直接 rename 覆盖前者。`SameFile` 只能保护退出清理。

7. **P2｜关闭期间仍有 LaunchAgent 回退窗口。**  
   `MeshDaemonController+DaemonProcess.swift:143–168,391–408`  
   等待 LaunchAgent 时用户关闭 App，若恢复执行后抛出 `.launchAgentUnavailable`，回退至 detached spawn 前没有再次检查关闭状态。单独的 kill 等待分支有第 143 行保护。

**未发现直接反例的部分**  
- `control_protocol.go:111–123`、`AirTTYControlNegotiator.swift:194–208,243–269`：正常 428 在 handler 前返回，重放上限一次，已成功的 101 或流式响应不会直接触发重放。`beforeWrite`、`cancelDrain` 原对象会复用，其一次性语义无法在指定文件范围内验证。
- `+DaemonProcess.swift:100–122,139–143,391–396`：单次启动流程没有无限循环，等待退出期间正常关闭也不会直接重拉。

仅做静态审查，未运行 git、测试或修改文件，未访问凭据及应用数据目录。