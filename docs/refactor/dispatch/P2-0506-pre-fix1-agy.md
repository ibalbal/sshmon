## P2-0506-pre · 返工 1：引擎逻辑只保留一份实现（agy，worktree `sshmon-wt/p2-0506-pre`）
**先读 `docs/refactor/cards/AGY-CODE-RULES.md`。** 在当前未提交的改动上继续做。存档访问与延迟附着部分 Claude 已读过，认可，不要改。所有命令前台运行，加 `timeout 1200`，不要在后台运行任何命令。不要执行 kill / pkill，不读 `.git`，不运行 git。

### 问题（Claude 读代码发现，同一类：复制了一份已有的引擎实现）
1. `TerminalStateGuard+Session.swift` 新增的 `clearScrollback()` 逐行复制了 `Terminal.cmdEraseInDisplay` 的 `case 3`（`Terminal.swift:2854–2880`），而且已经和原版不一致：少了 `pendingDestructiveErase`，少了同步输出时不发 `scrolled` 的处理，alternate 缓冲区的判断也不同。两份实现迟早会继续分叉。
2. `Terminal+MouseEncoding.swift` 的 `encode(_:)` 重写了一遍已有的 `encodeButton`（`Terminal.swift:6531`）、`sendEvent` / `sendMotion`（`:6567–6620`）的编码逻辑。测试只是在证明两份实现目前一致。

### 要求（单一实现：抽出共享函数，两边调用同一份）
1. **回滚清除**：把 `cmdEraseInDisplay` 中 `case 3` 的逻辑抽成 `Terminal` 的一个方法，例如 `eraseScrollback()`，作用于普通缓冲区。ED 3 与 `TerminalStateGuard.clearScrollback()` 都调用它，渲染失效（`eraseRevision`）由 guard 在锁内追加。删除 guard 里复制的那段。
2. **鼠标编码**：
   - 把 `sendEvent` / `sendMotion` 中按协议拼字节的部分抽成纯函数（不经 delegate 发送，只返回 `[UInt8]`）；
   - `sendEvent` / `sendMotion` 改为调用这个纯函数后再发送；
   - `encode(_ mouse:)` 只负责把 `TerminalMouseEvent` 映射成 `encodeButton` 的参数，然后调用同一个纯函数。
   - 删除 `encode` 里自己写的各协议分支。原有的「逐字节一致」测试保留，作为抽取后的回归测试。
3. SwiftTerm 与 SSHMonKit 全量测试，加上 `scripts/check-unwired-hooks.sh`，全部通过。
4. 在报告末尾追加「返工 1」一节：改了哪些文件，删了哪些重复代码。然后停止。
