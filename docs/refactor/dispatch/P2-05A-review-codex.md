你是 Codex，**只读审查，不改任何文件**，中文回答。审查 **P2-05A**（worktree `/Users/y/data/ios/sshmon-wt/p2-05a`，未提交改动；基线 d1f7b29）。依据：派发卡 `docs/refactor/dispatch/P2-05A-agy.md`、契约 `cards/P2-00-interface.md` §7/§10、P2-02a 结果；worktree 内 `docs/refactor/cards/P2-05A.result.md` 与 `phase-2-evidence/p2-05a/`（含截图，可直接查看 PNG）。

审查范围与要求（首轮须看补丁代码、可维护性、架构，不只看完成度）：
1. `TerminalSplitContainer` 是否只持有一份 `TerminalSplitTree`，焦点 / 顺序 / 数量全部派生；是否存在第二套布局模型、包装旧树、typealias、重复 clamp、残留 6 叶 / 0.2–0.8。
2. 删除清单是否真正删除（`git grep`，含测试）。
3. A1–A16 证据是否真实（测试断言是否测到行为而非实现细节；截图是否真实 App；A16 无新增认证路径的论证）。
4. 行为保持：同主机 cwd 继承、跨主机不继承、关闭主窗格、第 9 次在创建会话前拒绝、广播恰好一次、单窗格关广播、分隔条双击只重置该分隔条、焦点与第一响应者一致、清理无残留 companion。
5. 是否越界修改禁止文件；是否引入假按钮 / 新 UI。
6. 裁定 **PASS** 或 **REJECT**：阻断只列正确性 / 行为回归 / 删除不彻底；其余列「非阻断」。逐条给文件:行与场景。
