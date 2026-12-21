## 门禁脚本微修 · check-apple-standards.sh SIGPIPE（agy，单进程）

**先读 `docs/refactor/cards/AGY-CODE-RULES.md`。** 主仓库 `/Users/y/data/ios/sshmon` 工作，只改 `scripts/check-apple-standards.sh`。

**缺陷**：主线门禁 `.build/test-all/20261221-210227-17965` 的 apple-standards 步骤 exit 141。`scripts/check-apple-standards.sh` 第 7 步之后的 `max_app` / `max_pkg`（`find … -exec wc -l {} + | grep -v ' total$' | sort -nr | head -n 1 | awk …`）在 `set -euo pipefail` 下：`head` 读一行即退出，`sort` 输出超过管道缓冲时收到 SIGPIPE，整条管线以 141 失败，结果随文件数量与时序漂移。

**要求**：消除「提前退出的读端」这一类写法，而不是忽略退出码——在本脚本中把求最大值改为读完全部输入的单个 `awk`（不 `exit`），不得用 `|| true`、`set +o pipefail`、`2>/dev/null` 等吞错方式。同时检查本脚本其他 `| head` / `| grep -q` 管线，同类问题一并结构性修正，并在报告列出。

**验证**：脚本连续运行 20 次全部 exit 0（记录命令与结果）；`bash -n` 通过。报告写到 `docs/refactor/phase-2-evidence/gate-sigpipe.md` 后停止。不读 `.git`、不运行 git、不跑 test-all.sh。
