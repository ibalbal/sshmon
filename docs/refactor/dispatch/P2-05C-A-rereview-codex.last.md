**REJECT（只读复审）**。上轮五项的原始复现路径均已修复，另发现两项阻断。
- **P0** `MacTerminalSurfaceView+Layout.swift:207–220`、`TerminalSessionEventHandler.swift:174,375–377`：后台替换 PTY 后立即复权，迟到的拆层回调因新层已存在而跳过重置，旧 IME 仍可显示在新 PTY。
- **P1** `MacTerminalSurfaceView+Layout.swift:179–181`、`TerminalSessionIsolation.swift:329,341,355–356`：永久保存已撤销图层的对象地址，新图层复用旧地址时会被拒绝安装，导致黑屏。