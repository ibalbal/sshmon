# 复审卡（只读，省额度，≤ 20 行）：TERM-size 契约 + A 卡

你上一轮审了 TERM-observer-size（`dispatch/TERM-observer-size-card-codex.last.md`）。Claude 据你第 2/3/5/8 条改为：尺寸作为输出流中按偏移有序的 `outputSize` 控制帧（与 `outputGeneration` 同机制），netd 串行提交成功后才发布；拆成 A（Go）、B（Swift 核心 + Mac）、C（iOS）。
请读 `docs/refactor/cards/TERM-size-contract.md` 与 `.build/grok-tools/TERM-size-A.md`。只答：
1. 契约能否保证「每个字节按其产生时的尺寸解析」？还有漏洞吗（SSH 托管 PTY、Windows、冷恢复从存档偏移续接）？文件:行。
2. A 卡文件范围与要求能否原样派发？阻断项按 P0/P1。
不要改文件，不运行 git。中文。
