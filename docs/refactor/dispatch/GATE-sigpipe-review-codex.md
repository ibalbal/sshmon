# 门禁脚本微修审查（只读）
卡 `docs/refactor/dispatch/GATE-sigpipe-agy.md`；改动只在 `scripts/check-apple-standards.sh` 新增 `largest_swift_file()`（约 442–464 行），报告 `docs/refactor/phase-2-evidence/gate-sigpipe.md`。Claude 已读：单 awk 读完全部输入、无 exit、无吞错，判断为结构性修复。请只核对：1) 是否还会 SIGPIPE 或吞掉 find/wc 失败；2) 输出格式与原 `N (path)` 是否一致、有无下游解析依赖；3) 本脚本其他管线是否有同类问题被漏掉。结论 APPROVE/REJECT，中文半页内，只读，不运行 git，省额度。
