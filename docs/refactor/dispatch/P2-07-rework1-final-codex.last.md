两个 P1 均已解决。
- `SSHShellView+KeyboardAndPaste.swift:389–397`：自动重复校验原按下归属，先松 Shift 后 PageUp 不再漏发或回底。
- 同文件 `315–325`：已发往远端的按键在 IME 预编辑期间仍发送 release，不触发回底。
- 新增两项回归测试覆盖上述场景。未发现本次改动引入新的 P0/P1。
仅静态审查 `HEAD~3..HEAD`，未运行测试、未修改文件。

**APPROVE**