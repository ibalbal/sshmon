# P2-06A / P2-06B · 起草两张 agy 卡（只读，新会话）

用户 2026-12-21 指定 06A（iOS 分屏统一到 `TerminalSplitTree`）与 06B（iOS 外观统一到 `TerminalAppearanceStore`）**由两个 agy 进程并行执行**，各在独立 worktree（`sshmon-wt/p2-06a`、`sshmon-wt/p2-06b`，均从主仓库 `refactor/p1-03` 切出）。两卡最后都合入同一主线，所以**两卡可修改的文件必须完全不重叠**。

依据：`docs/refactor/dispatch/P2-0506-plan-codex.last.md`（§1.2 iOS 盘点、§2.3、§2.4、§3、§4.2 体验裁定）、已执行的 Mac 对应卡 `docs/refactor/dispatch/P2-05A-agy.md`（格式参照 `P2-0506-plan-codex.last.md` 中「P2-05A」节）与 `P2-05B-agy.md`、契约 `docs/refactor/cards/P2-00-interface.md` §7 §10、`SSHMonCore` 的 `TerminalSplitTree.swift`、`TerminalAppearanceStore.swift`（只读，已冻结；`scrollToBottomOnInput` 已由 2b-2 B1 使用）。以主仓库当前代码为准（P2-09 已合入，文件已释放）。

## 产出（写在你的最终消息里，Claude 会保存）
1. **文件归属表**：对照当前 iOS 代码，列出 06A 与 06B 各自必须修改的文件（生产 + 测试），并标出**两卡都想改**的文件（例如 `MobileTerminalSessionController*`、`TerminalSessionPage.swift`、`MobileAppModel.swift`、`SSHMonIOSApp.swift`、`TerminalSplitWorkspaceView.swift`、iOS 测试文件、`project.pbxproj` 若有）。对每个重叠文件给出**唯一归属**与另一卡的处理方式（只读 / 通过对方先落的接口 / 把该处改动整体划给一卡）；做不到不重叠就明确说明，并给最小串行点。
2. **06A 卡全文**与 **06B 卡全文**（各 ≤120 行，中文），结构同 `P2-05B-agy.md`：唯一目标；先读；范围（06A 要保留 iPad 伴随模式，不伪造 UUID；06B 保留手势临时缩放与动态字体语义）；允许修改（精确文件）；禁止（`mesh/**`、`Packages/**`、对方卡文件、连接 / 认证、渲染器、新页面 / 新设置项）；实现要求；必须删除（符号级，06B 删 `MobileTerminalFontStore` 及重复持久化，06A 删独立分屏模型）；RED-first 验收清单；验证命令（iOS 模拟器构建 / 测试命令以 `scripts/test-all.sh` 中 iOS 步骤为准，不跑 test-all）；交付（1 页报告到各自 worktree `docs/refactor/phase-2-evidence/p2-06<a|b>.md`）。
3. 卡内写明：agy 不拆卡、不开 `/swarm`、不启动子代理；不读 `.git`、不运行 git、不 commit；不打补丁（新实现 → 迁移全部调用方 → 删除旧实现，禁止豁免标志 / 调用点修复 / 新旧并存 / 吞错）；零假按钮；不修改系统网络配置。

只读；不运行 git；只读相关片段；省额度。
