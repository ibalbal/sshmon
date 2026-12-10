# 如何请 Claude 审查（agy 执行，用户在 agy 中启动 Claude）

每张卡做完后：
1. 执行方写 `cards/<ID>.result.md`，把 TASKS.md 中该卡状态改为 🔍。
2. 在仓库根启动 Claude 审查，二选一：
   - 交互式：运行 `claude`，输入「审查 <ID>」；
   - 一次性：运行 `claude -p "按 docs/refactor/REVIEW.md 审查 <ID>"`。
3. Claude 写 `cards/<ID>.review.md`，并把状态改为 ✅（通过）或 ⛔（列出必须修复项）。⛔ 修复后再次请求审查。
4. 刷新进度看板：`python3 scripts/refactor-board.py --open`。

## Claude 审查清单（Claude 读取本节执行）
1. 读该卡的 `cards/<ID>.md`、`.result.md` 和 `PLAN.md` 相关章节；涉及契约时读 `cards/P1-00-interface.md`（§7、§8）或对应阶段的 `Pn-00`。
2. 在沙箱外复跑卡里的全部验证命令，不只看结果文件里的说法。
3. **删除清单**：对卡中列出的旧符号执行 `git grep -w`，结果必须为空。
4. **接线**：新增的 UI 动作和回调必须接到真实后端；`scripts/check-unwired-hooks.sh` 必须通过；不允许只修改提示文字的按钮。
5. **禁止项**：不得修改系统网络配置（`conn/bypass/no_os_mutation_test.go` 必须通过）；不得「新旧并存 + 开关」；只改卡内文件。
6. **页面卡**：按 `.claude/skills/apple-design` 的五个维度审查，Critical / High 必须为 0；有原型的卡须有 PNG 快照并经用户审批。
7. **证据**：没有证据的项视为未完成。
8. 审查范围外发现的问题写入 `BACKLOG.md`。
