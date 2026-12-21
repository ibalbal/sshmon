# GATE-sigpipe · `scripts/check-apple-standards.sh` SIGPIPE 修复报告

## 方案说明
- **根因**：`scripts/check-apple-standards.sh` 在 `set -euo pipefail` 下，第 7 步之后的 `max_app` 与 `max_pkg` 使用 `find … -exec wc -l {} + | grep -v ' total$' | sort -nr | head -n 1 | awk …`。当前仓库 `App/{macOS,iOS,Shared,Widgets,Helpers}` 的 `wc -l` 输出为 691 行 / 42,573 字节、`Packages/SSHMonKit/Sources` 为 294 行 / 25,016 字节，均超过 macOS 默认 16 KiB 管道缓冲与 stdio 写块大小；`head -n 1` 读完首行即退出并关闭读端，上游 `sort -nr` 仍在写剩余输出时触发 `SIGPIPE`（exit 141），在并发调度或输入超过 64 KiB 时导致整条管线失败（对应 `.build/test-all/20261221-210227-17965/summary.txt` 中 `apple-standards FAIL 141`）。
- **实现**：按卡片方案在 `scripts/check-apple-standards.sh` 提取单一辅助函数 `largest_swift_file()`（第 442–460 行），用 `find "$@" -name '*.swift' -exec wc -l {} + | awk '...'` 统一取代 `max_app` 与 `max_pkg` 两处四段管线：
  - 单个 `awk` 完整读至 EOF，无 `exit`，彻底消除「提前退出的读端」；
  - 在 `awk` 内过滤 `path == "total"`（覆盖 `find -exec wc -l {} +` 多批次输出的全部 `total` 行）、保留路径中的空格、用 `!seen` 兼容 0 行文件，并以 `path < max_path` 对同最大行数做确定性字典序消歧（消除对文件系统遍历顺序的依赖）；
  - 不使用 `|| true`、`set +o pipefail`、`2>/dev/null`，上游 `find`/`wc` 失败仍由 `pipefail` 严格传播。

## 改动文件清单
- `scripts/check-apple-standards.sh`（第 442–463 行：删除两处 `| grep -v ' total$' | sort -nr | head -n 1 | awk …` 管线，改为共享 `largest_swift_file()` 函数与调用）
- `docs/refactor/phase-2-evidence/gate-sigpipe.md`（本报告）

## 全脚本管线与 `| head` / `| grep -q` 逐项审计
对 `scripts/check-apple-standards.sh` 全文所有 `|`、`head`、`tail`、`grep`、`awk`、`sort`、`while`、`< <(` 逐行审计结果如下：

| 行号（改后） | 语句 | 审计结论 |
| --- | --- | --- |
| 72 | `if ! grep -qE "objectVersion = 7[0-9];" SSHMon.xcodeproj/project.pbxproj; then` | 直接读文件，无上游管道写端，不存在 SIGPIPE |
| 76 | `if ! grep -q "PBXFileSystemSynchronizedRootGroup" SSHMon.xcodeproj/project.pbxproj; then` | 直接读文件，无上游管道写端，不存在 SIGPIPE |
| 201 / 217 / 239 / 263 | `lines=$(wc -l < "$file" \| tr -d ' ')` | `tr` 读完全部 stdin 至 EOF，无提前退出 |
| 238 | `if grep -qE '^[[:space:]]*import[[:space:]]+SwiftUI([[:space:]]\|$)' "$file"; then` | 直接读文件，无上游管道写端，不存在 SIGPIPE |
| 244 | `done < <(find App/iOS -name '*.swift' -print0) \| sort -nr` | `while` 无 `break`/`return`/`exit`，完整消费 `find`；`sort -nr` 读完全部 stdin 至 EOF |
| 267 | `done < <(find App/macOS/Terminal/CommandPalette -name '*.swift' -print0) \| sort -nr` | `while` 无提前退出；`sort -nr` 读完全部 stdin 至 EOF |
| 443 | `find "$@" -name '*.swift' -exec wc -l {} + \| awk '...'` | **已修正**（原第 442–443 行两处 `\| head -n 1` 已删除）；`awk` 无 `exit`，完整消费至 EOF |

结论：本脚本中除原第 442–443 行的 `max_app`/`max_pkg` 外，无其他 `| head`、`| grep -q` 或「提前退出的读端」管线。

## 删除旧管线与零命中验证
- **删除模式**：`scripts/check-apple-standards.sh` 原第 442–443 行的两处 `| grep -v ' total$' | sort -nr | head -n 1 | awk '{print $1 " (" $2 ")"}'`。
- **实际执行验证命令**（沙箱内 `rg` 返回 `operation not permitted`，改用系统 `/usr/bin/grep` 验证，等价命令见括号）：
  ```sh
  grep -nE '\|[[:space:]]*(head|grep[[:space:]]+-[a-zA-Z]*q)' scripts/check-apple-standards.sh
  # 等价 rg 命令: rg -n '\|\s*(head|grep\s+-[a-zA-Z]*q)' scripts/check-apple-standards.sh
  ```
- **结果**：退出码 `1`（0 命中）。

## RED / GREEN 验证记录

### RED（修改前）
1. **既有门禁失败证据**：`.build/test-all/20261221-210227-17965/summary.txt` 记录 `apple-standards FAIL 141`，对应日志 `.build/test-all/20261221-210227-17965/logs/apple-standards.log` 停在 `==> [7/7]` 之后、`PASS:` 之前（即第 442–443 行位置）。
2. **输入规模测量**：
   ```sh
   find App/macOS App/iOS App/Shared App/Widgets App/Helpers -name '*.swift' -exec wc -l {} + | wc -lc
   # 691 lines, 42573 bytes (> 16 KiB 默认管道缓冲)
   find Packages/SSHMonKit/Sources -name '*.swift' -exec wc -l {} + | wc -lc
   # 294 lines, 25016 bytes (> 16 KiB 默认管道缓冲)
   ```
3. **当前仓库真实输入并发竞态复现（原第 442 行管线）**：
   ```sh
   for i in $(seq 1 200); do
     bash -c 'set -euo pipefail; find App/macOS App/iOS App/Shared App/Widgets App/Helpers -name "*.swift" -exec wc -l {} + | grep -v " total$" | sort -nr | head -n 1 | awk "{print \$1 \" (\" \$2 \")\"}"' >/dev/null 2>&1 &
   done
   ```
   结果：`5/200 failed`（与单跑 20 次空闲环境下 `0/20 failed` 对照，复现了随调度时序漂移的特性）。
4. **超过 64 KiB 管道缓冲确定性复现（原管线）**：
   ```sh
   bash -c "set -euo pipefail; seq 1 2000 | awk '{printf \"%8d App/macOS/File%04d.swift\n\", \$1, \$1}' | grep -v ' total\$' | sort -nr | head -n 1 | awk '{print \$1 \" (\" \$2 \")\"}'"
   ```
   结果：输出 `2000 (App/macOS/File2000.swift)` 后以 **`EXIT 141`**（SIGPIPE）失败。

### GREEN（修改后）
1. **语法检查**：
   ```sh
   bash -n scripts/check-apple-standards.sh
   ```
   结果：exit 0（PASS）。
2. **同反例与边界用例验证**（全部在 `set -euo pipefail` 下）：
   - 2000 行（~70 KiB，原 EXIT 141）：输出 `2000 (App/macOS/File2000.swift)`，**exit 0**。
   - 10000 行（~360 KiB + `total` 汇总行）：输出 `10000 (App/macOS/File10000.swift)`，**exit 0**。
   - 边界：0 行单文件 -> `0 (App/macOS/Empty.swift)`；含空格路径 -> `42 (App/macOS/My View.swift)`；同最大行数消歧 -> `100 (App/A.swift)`。
   - 上游失败不吞错：`find __nonexistent_dir_for_test__ -name "*.swift" -exec wc -l {} + | awk ...` -> **exit 1**（确认 `pipefail` 生效）。
   - 当前仓库真实输入 200 并发压测（原 5/200 失败）：**`0/200 failed`**。
3. **脚本连续运行 20 次验收**：
   ```sh
   bash -c '
   set -euo pipefail
   pass=0
   for i in $(seq 1 20); do
     out=$(./scripts/check-apple-standards.sh)
     rc=$?
     echo "run $i: EXIT $rc"
     if (( i == 1 || i == 20 )); then
       printf "%s\n" "$out" | tail -n 7
     fi
     if (( rc == 0 )); then
       pass=$((pass + 1))
     fi
   done
   echo "GREEN 20x summary: $pass/20 exit 0"
   '
   ```
   结果：**`20/20 exit 0`**（耗时 2m8s），第 1 次与第 20 次输出尾部完全一致：
   ```text
   PASS: All Apple development standard checks passed (with 15 advisory warning(s))!
     - Dual-track check: Official Website Direct Developer ID (Default, SSHMON_MAS_BUILD=NO)
     - Missing 'en' l10n: macOS 0/2597 (ceiling <= 0), iOS 0/839
     - Advisory >350-line warnings: iOS SwiftUI views=12, CommandPalette=3
     - Tracked 139.224.*.* / tuple check: 0 match(es) across 0 file(s) (hard-fail)
     - Largest App Swift file: 489 (App/Shared/ConnectionPrompts/AirTTYAuthenticationPromptView.swift)
     - Largest SSHMonKit file: 500 (Packages/SSHMonKit/Sources/SSHMonCore/Connection/AirTTYPTYHandshake.swift)
   ```
   注：`Packages/SSHMonKit/Sources` 下存在两个并列 500 行文件（`AirTTYPTYHandshake.swift` 与 `AirTTYStreamBuffer.swift`），新实现按 `path < max_path` 确定性输出前者。

## 自查：逐条确认 `AGY-CODE-RULES.md` 第 2 节无命中
- **绕过所有权**：无命中（最大值计算统一归口于 `largest_swift_file()`，无全局缓存或旁路状态）。
- **豁免与特例**：无命中（无新增布尔开关、环境变量分支或测试专用路径）。
- **事后对账**：无命中（单遍流式求最大值，无二次修正逻辑）。
- **可选依赖 + 回退**：无命中（旧管线已彻底删除，无新旧并存或兼容回退）。
- **吞错**：无命中（改动中无 `|| true`、`set +o pipefail`、`2>/dev/null`，且通过不存在目录测试验证上游非零退出码正常传播）。
- **暂态拼凑**：无命中（仅记录当前最大值单状态并在 `END` 一次性输出）。
- **测试补丁**：无命中（无 `sleep`/放宽断言，RED/GREEN 覆盖真实并发竞态、>64 KiB 确定性反例与 20 次全脚本连跑）。

## 质询 / 未完成项
- **未完成项**：无（按卡要求未运行 `test-all.sh`，未读 `.git`、未直接运行 `git`）。
- **说明**：`scripts/lib/dual-track.sh` 为本脚本 `source` 的共享库，不在本卡可改文件白名单内；顺带只读核查发现其中 `nm` 符号检测（第 206、212 行）已采用完整读入的 `awk '/SMMobile_Init/ { found = 1 } END { exit !found }'`，无同类 SIGPIPE 风险，无需扩大改动范围。
