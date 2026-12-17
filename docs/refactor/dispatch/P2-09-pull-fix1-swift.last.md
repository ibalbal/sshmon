四项回归已修复，已追加[门禁回归修复报告](docs/refactor/phase-2-evidence/p2-09-pull-fix1-swift.md)。

- Swift 源文件超 500 行数量为 0。
- Direct 全量 424 项，422 通过、1 跳过、1 失败。唯一失败的 Metal 同步测试单独复测通过。
- MAS 指定测试类 **8/8 通过**，真实 SSH 认证和连接复用验证通过。

未运行 git 或 test-all，未重跑全量。已停止。