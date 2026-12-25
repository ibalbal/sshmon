# 返工复审（只读，省额度，≤ 20 行）：MAC-restore-control 返工 1

你上一轮 REJECT（`docs/refactor/dispatch/MAC-restore-control-review-codex.last.md`）。返工在 `/Users/y/data/ios/sshmon-wt/mac-restore-control`（未提交，`git diff` 可看；结果见其中 result.md「返工 1」）。
只答：你上一轮的 P1-1/2/3 与 P2「降为旁观残留旧租约」是否都已结构性解决？有没有新引入的 P0/P1（尤其：会话结束时总是 `enqueueExplicitSave` 会不会在忘记/切号/历史只读后写回存档；`capturedLeaseByOrder` 旁表会不会错配）？文件:行。
Claude 已知并接受：`capturedLeaseByOrder` 旁表记 P2（更好的做法是提交结果带回已写存档的元数据）；2–30 秒落盘窗口记 P2。
不要改文件。中文。
