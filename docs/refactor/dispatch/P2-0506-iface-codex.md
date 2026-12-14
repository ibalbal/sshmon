你是 Codex，**只读，不改任何文件**，中文回答。为 P2-05C / P2-06C 起草「平台接入接口增量」契约文本，供 Claude 审定后冻结（写入 `docs/refactor/cards/P2-00-interface.md` 新节）。

依据：你的方案 `docs/refactor/dispatch/P2-0506-plan-codex.last.md` 第四节 4.1 的 ①–⑨；用户裁定已写入 `P2-00-interface.md` 末尾「用户体验裁定（2026-12-14）」（A 存档失败持续低调显示、B iOS 终端 Tab 两组、D 关闭标签即结束进程并确认、E iPad 8 窗格）；现有契约 §2（Connection 冻结，Q1 写入代次例外）、§3 Core、§5 渲染内核、§6 存档；2b-1b-i worktree `/Users/y/data/ios/sshmon-wt/p2-02b1b`；2b-1b-ii 卡 `dispatch/P2-02b1b-ii-agy.md`；2b-2 卡 `dispatch/P2-02b2-codex.md`；Q1/Q2 卡 `dispatch/P2-02b1b-q12-agy.md`。

要求：
1. 对 ①–⑨ 逐项给出**可直接冻结的契约文本**（Swift 签名、语义、错误 / 拒绝结果、线程与顺序、与现有条款的关系），并标明归属哪张执行卡实施（2b-1b-ii、2b-2、Q1/Q2、05C/06C 或新卡），尽量并入已有卡，避免新增卡。
2. 若某项需要改冻结的 Connection（§2）或 Go 路由 / JSON，单独列出并说明为何不可避免（例如 ① 冷恢复后申请控制、⑤ 本机 cwd/command/env 创建）。
3. 标出与 2b-2 卡现有内容的重叠或冲突，给出合并后的归属。
4. 只给接口与语义，不给实现代码。
