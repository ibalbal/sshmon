# 5e-r 原型快照复验

Swift 6 严格并发下重编两端 `SSHMonCore`，供本地快照宿主链接。使用 `App/Tests/Prototypes/export-conn-prompt-snapshots.sh` 运行 macOS 宿主和 iPhone 模拟器宿主，英文矩阵输出至 `.build/p1-05e2/prototype-regenerated/`。脚本退出 0。每端均生成 45 个场景、每个场景 4 种外观，共 360 张 PNG。 [导出日志](export.log)

抽查两端各两张，覆盖浅色、深色、默认字号和大字号。四张与仓库基准的 RGBA 像素及 PNG 字节逐一相同。

| 场景 | 变体 | 尺寸 |
| --- | --- | --- |
| 连接请求离线 | [macOS 浅色默认字号](../../../design/conn-prompts/availability/offline/macos-light-default.png) | 990 × 640 |
| 等待主机列表 | [macOS 深色大字号](../../../design/conn-prompts/queue/hosts/macos-dark-large.png) | 990 × 640 |
| SFTP 访问被撤销 | [iPhone 深色默认字号](../../../design/conn-prompts/denied/sftp-revoked/iphone-dark-default.png) | 804 × 1704 |
| 终端开启新会话 | [iPhone 浅色大字号](../../../design/conn-prompts/reconnect/new-session/iphone-light-large.png) | 804 × 1704 |

360 张的相对路径和尺寸均一致。两端各 116 张 RGB 逐像素一致。其余 128 张来自 16 个场景，包含阶段二接线中的表单样式、主机指纹变化首步的安全操作层级，以及重连横幅显示输入将于会话恢复后发送。另抽查了跳板首次指纹、iPhone 指纹变化、钥匙串不可用、macOS 重连四处差异，确认对应表单操作字重、取消按钮层级、输入布局和重连文案。仓库阶段一基准保留。 [逐图像素差异](pixel-diff.log) · [阶段二 App 对照](../../p1-05e-c4/README.md)
